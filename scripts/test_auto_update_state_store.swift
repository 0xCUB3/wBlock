import Combine
import Foundation
@testable import wBlockCoreService

@main
struct AutoUpdateStateStoreTests {
    static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    static func expect(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    @MainActor
    static func main() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-auto-update-sidecar-test-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Direct sidecar round-trip, no-op skip, and disjoint concurrent mutations.
        var seed = AutoUpdateStateStore.State()
        seed.enabled = true
        seed.intervalHours = 12
        seed.lastCheckTime = 100
        seed.filterEtags["legacy"] = "\"e1\""

        let first = try! AutoUpdateStateStore.mutate(in: dir, seed: { seed }) { state in
            state.lastSuccessfulTime = 200
        }
        expect(first.didWrite, "initial sidecar mutate must write")
        expect(first.state.lastCheckTime == 100, "seed must copy volatile lastCheckTime")
        expect(first.state.filterEtags["legacy"] == "\"e1\"", "seed must copy volatile filterEtags")
        expect(first.state.lastSuccessfulTime == 200, "mutate must persist new field")
        expect(!first.state.enabled && first.state.intervalHours == 0, "sidecar must not store synced settings")

        let noop = try! AutoUpdateStateStore.mutate(in: dir, seed: { AutoUpdateStateStore.State() }) { _ in }
        expect(!noop.didWrite, "unchanged sidecar mutate must skip disk write")

        // Disjoint concurrent writers must compose without losing either update.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try! AutoUpdateStateStore.mutate(in: dir, seed: { AutoUpdateStateStore.State() }) { state in
                    state.filterEtags["f1"] = "\"etag-1\""
                }
            }
            group.addTask {
                _ = try! AutoUpdateStateStore.mutate(in: dir, seed: { AutoUpdateStateStore.State() }) { state in
                    state.scriptLastChecked["s1"] = 999
                }
            }
        }
        let merged = AutoUpdateStateStore.read(in: dir)
        expect(merged?.state.filterEtags["f1"] == "\"etag-1\"", "concurrent writer 1 preserved")
        expect(merged?.state.scriptLastChecked["s1"] == 999, "concurrent writer 2 preserved")

        // 2. ProtobufDataManager integration: seeding, zero didSaveData, zero version bump, strip on organic write.
        let mgrDir = dir.appendingPathComponent("manager", isDirectory: true)
        try! FileManager.default.createDirectory(at: mgrDir, withIntermediateDirectories: true)

        // Seed a legacy wblock_data.pb containing volatile fields (no sidecar yet).
        var legacyPb = Wblock_Data_AppData()
        legacyPb.autoUpdate.enabled = true
        legacyPb.autoUpdate.intervalHours = 8
        legacyPb.autoUpdate.backgroundAgentDisabled = true
        legacyPb.autoUpdate.lastCheckTime = 555
        legacyPb.autoUpdate.filterEtags["f-old"] = "\"old-etag\""
        let pbURL = mgrDir.appendingPathComponent("wblock_data.pb")
        let verURL = mgrDir.appendingPathComponent("wblock_data.version")
        try! legacyPb.serializedData().write(to: pbURL)
        try! "7".write(to: verURL, atomically: true, encoding: .utf8)

        let managerA = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: mgrDir)
        await managerA.loadData()
        expect(managerA.autoUpdateLastCheckTime == 555, "pre-migration read sees legacy pb lastCheckTime")
        expect(managerA.getFilterEtag("f-old") == "\"old-etag\"", "pre-migration read sees legacy pb etag")
        expect(!AutoUpdateStateStore.exists(in: mgrDir), "loading does not write sidecar prematurely")

        var saveEvents = 0
        let cancellable = managerA.didSaveData.sink { saveEvents += 1 }
        defer { cancellable.cancel() }

        let versionBefore = try! String(contentsOf: verURL, encoding: .utf8)
        let pbBytesBefore = try! Data(contentsOf: pbURL)

        await managerA.setAutoUpdateIsRunning(true)
        await managerA.recordFilterCheckProgress(
            validators: ["f-new": (etag: "\"new-etag\"", lastModified: "Mon, 01 Jan 2026 00:00:00 GMT")],
            checkedTimes: ["f-new": 777]
        )
        await managerA.recordAutoUpdateTaskStart(.appRefresh)

        expect(AutoUpdateStateStore.exists(in: mgrDir), "first volatile mutation creates sidecar")
        expect(saveEvents == 0, "volatile mutations must emit zero didSaveData events (got \(saveEvents))")
        expect((try! String(contentsOf: verURL, encoding: .utf8)) == versionBefore, "volatile mutations must not bump wblock_data.version")
        expect((try! Data(contentsOf: pbURL)) == pbBytesBefore, "volatile mutations must not rewrite wblock_data.pb")
        expect(managerA.getFilterEtag("f-old") == "\"old-etag\"", "seeding preserved legacy etag")
        expect(managerA.getFilterEtag("f-new") == "\"new-etag\"", "new etag stored in sidecar")
        expect(managerA.getFilterLastChecked("f-new") == 777, "new checked time stored in sidecar")
        expect(managerA.autoUpdateIsRunning, "isRunning stored in sidecar")

        // Second process picks up sidecar changes via refreshFromDiskIfModified() without firing didSaveData.
        let managerB = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: mgrDir)
        await managerB.loadData()
        expect(managerB.getFilterEtag("f-new") == "\"new-etag\"", "second process reads sidecar on load")
        await managerA.setAutoUpdateLastSuccessfulTime(888)
        var bSaveEvents = 0
        let bCancel = managerB.didSaveData.sink { bSaveEvents += 1 }
        defer { bCancel.cancel() }
        let pbChanged = await managerB.refreshFromDiskIfModified()
        expect(!pbChanged, "sidecar-only update must not report pb changed")
        expect(bSaveEvents == 0, "sidecar-only refresh must not fire didSaveData")
        expect(managerB.autoUpdateLastSuccessfulTime == 888, "second process refreshes sidecar value")

        // Next organic non-volatile write strips volatile fields from wblock_data.pb while keeping settings.
        await managerA.setIsBadgeCounterEnabled(false)
        _ = await managerA.saveDataImmediately()
        let strippedPb = try! Wblock_Data_AppData(serializedBytes: Data(contentsOf: pbURL))
        expect(strippedPb.autoUpdate.enabled == true, "synced setting enabled preserved in pb")
        expect(strippedPb.autoUpdate.intervalHours == 8, "synced setting intervalHours preserved in pb")
        expect(strippedPb.autoUpdate.backgroundAgentDisabled == true, "synced setting backgroundAgentDisabled preserved in pb")
        expect(strippedPb.autoUpdate.lastCheckTime == 0, "volatile lastCheckTime stripped from pb on organic write")
        expect(strippedPb.autoUpdate.filterEtags.isEmpty, "volatile filterEtags stripped from pb on organic write")
        expect(managerA.getFilterEtag("f-new") == "\"new-etag\"", "sidecar retains volatile etags after pb strip")

        // Reset removes the sidecar and clears in-memory volatile state.
        let resetOK = await managerA.resetToDefaultData()
        expect(resetOK, "resetToDefaultData must succeed")
        expect(!AutoUpdateStateStore.exists(in: mgrDir), "reset must delete sidecar file")
        expect(managerA.autoUpdateLastSuccessfulTime == 0 && managerA.getFilterEtag("f-new") == nil, "reset clears in-memory volatile state")

        print("PASS")
    }
}
