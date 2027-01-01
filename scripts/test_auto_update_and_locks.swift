import Combine
import CryptoKit
import Darwin
import Foundation
@testable import wBlockCoreService

// Consolidated auto-update & locking suite: FilterUpdateWorkLifetime,
// FilterUpdatePopupStatus, AutoUpdateStateStore, auto-update rule counts,
// PendingFilterUpdateRevisions, StagedFilterDownloads, SharedAutoUpdateLease,
// and FileLock / SuspensionGuard / SuspensionShield.

private func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }
private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected { fail("\(message): actual=\(String(describing: actual)) expected=\(String(describing: expected))") }
}
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var events: [String] = []
    func record(_ e: String) { lock.withLock { events.append(e) } }
    func snapshot() -> [String] { lock.withLock { events } }
}
private actor Gate {
    private var opened = false, cont: CheckedContinuation<Void, Never>?
    func wait() async { if !opened { await withCheckedContinuation { cont = $0 } } }
    func release() { opened = true; cont?.resume(); cont = nil }
}
private actor CompletionFlag { private(set) var completed = false; func mark() { completed = true } }
private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock(); private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
private final class FakeActivitySystem: @unchecked Sendable {
    private let serialQueue: DispatchQueue?
    let condition = NSCondition()
    var bodies: [@Sendable (Bool) -> Void] = [], openActivities = 0, totalStarted = 0, noBackgroundTime = false
    init(serial: Bool = false) { self.serialQueue = serial ? DispatchQueue(label: "test.serial.expiring-activity") : nil }
    func begin(_ body: @escaping @Sendable (Bool) -> Void) {
        condition.lock(); let expiredAtOnce = noBackgroundTime; bodies.append(body); openActivities += 1; totalStarted += 1; condition.broadcast(); condition.unlock()
        let work: @Sendable () -> Void = { [self] in body(expiredAtOnce); condition.lock(); openActivities -= 1; condition.broadcast(); condition.unlock() }
        if let q = serialQueue { q.async(execute: work) } else { Thread.detachNewThread(work) }
    }
    func expire() {
        condition.lock(); let body = bodies.last!; openActivities += 1; condition.unlock()
        Thread.detachNewThread { [self] in body(true); condition.lock(); openActivities -= 1; condition.broadcast(); condition.unlock() }
    }
    func waitForActivities(_ count: Int, timeout: TimeInterval = 2) -> Bool {
        condition.lock(); defer { condition.unlock() }; let deadline = Date().addingTimeInterval(timeout)
        while openActivities != count { if !condition.wait(until: deadline) { return false } }; return true
    }
}
@MainActor private func openStore(_ dir: URL) async -> ProtobufDataManager {
    let m = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: dir); await m.loadData(); return m
}

@main
@MainActor
struct AutoUpdateAndLocksSuite {
    /// Only popover runs apply waiting settings without a list update (#1289); scheduled ones leave them for Apply.
    private static func testPendingChangesTriggers() {
        let popup = ["Popup", "Headless-popup-update"]
        let others = ["Headless-staged-downloads", "XPCService", "LaunchAgent", "PeriodicTimer", "AppLaunch", "BecomeActive", "BGProcessingTask"]
        precondition(popup.allSatisfy(SharedAutoUpdateManager.appliesPendingChanges) && !others.contains(where: SharedAutoUpdateManager.appliesPendingChanges),
                     "only popover runs apply waiting settings")
    }

    static func main() async throws {
        // Subprocess entry points for cross-process / hard-exit tests.
        let args = CommandLine.arguments
        if args.count == 5, args[1] == "--claim-child" {
            let token = FilterUpdatePopupStatus.beginIfIdle(
                groupIdentifier: args[2],
                lockDirectory: URL(fileURLWithPath: args[3], isDirectory: true)
            )
            try (token.map { "won:\($0.rawValue)" } ?? "lost").write(to: URL(fileURLWithPath: args[4]), atomically: true, encoding: .utf8)
            return
        }
        if args.count == 6, args[1] == "--crash-child" {
            _ = PendingFilterUpdateRevisions.markDownloaded(
                filterID: "crash-filter", version: "2", sourceSHA256: args[5],
                sourceFilename: args[3], stagedFilename: args[4], token: "crash-token",
                storeURL: URL(fileURLWithPath: args[2]), publish: { _exit(77) }
            )
            fatalError("hard-exit child unexpectedly returned")
        }
        if let flag = args.firstIndex(of: "--hold-lock") {
            let container = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
            let fd = open(container.appendingPathComponent("auto-update.run.lock").path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
            precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "hold lease")
            try Data("ready".utf8).write(to: container.appendingPathComponent("lease-test.ready"))
            dispatchMain()
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-autoupdate-locks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        testPendingChangesTriggers()
        expectEqual([Double.nan, .infinity, -1, 0, 0.5, 3, 200].map(BackgroundUpdateSchedule.intervalHours),
                    [6, 6, 6, 6, 1, 3, 168], "shared scheduler interval")
        let now = Date(timeIntervalSince1970: 100_000)
        for (next, last, delay): (Int64, Int64, TimeInterval) in [
            (0, 0, 60), (0, 99_900, 3500), (100_900, 99_900, 900), (103_600, 100_000, 3600),
            (0, 999_999, 60), (999_999, 999_999, 60), (99_950, 99_900, 60)
        ] {
            let date = BackgroundUpdateSchedule.earliestBeginDate(
                now: now, intervalHours: 1, nextEligibleTime: next, lastCheckTime: last)
            expectEqual(date.timeIntervalSince(now), delay, "schedule after clock change or retry")
        }
        let logURL = root.appendingPathComponent("test.log")
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            SharedLogFile.append("line-\(i)", to: "test.log", containerURL: root)
        }
        let lines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n")
        expectEqual(Set(lines.compactMap { $0.split(separator: " ").last.map(String.init) }),
                    Set((0..<100).map { "line-\($0)" }), "concurrent log lines stay intact")
        expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".test.log.lock").path),
               "diagnostics must not take an app group file lock")
        try Data(repeating: 65, count: SharedLogFile.byteLimit).write(to: logURL)
        SharedLogFile.append("trim", to: "test.log", containerURL: root)
        let trimmed = try Data(contentsOf: logURL)
        expect(trimmed.count <= SharedLogFile.byteLimit / 2, "log is still bounded")

        await testWorkLifetime()
        testPopupStatus(root: root.appendingPathComponent("popup-status"))
        await testAutoUpdateStateStore(root: root.appendingPathComponent("state-store"))
        try await testAutoUpdateRuleCounts(root: root.appendingPathComponent("rule-counts"))
        testPendingFilterUpdateRevisions(root: root.appendingPathComponent("pending-revs"))
        try testStagedFilterDownloads(root: root.appendingPathComponent("staged-dl"))
        try await testSharedAutoUpdateLease(container: root.appendingPathComponent("lease"))
        testFileLockSuspension(root: root.appendingPathComponent("file-lock"))
        testUpgradeStateStoreLockContention(root: root.appendingPathComponent("upgrade-store-lock"))

        print("PASS: auto-update & locks suite (9 sections)")
    }

    // MARK: - 1. FilterUpdateWorkLifetime

    private static func testWorkLifetime() async {
        #if os(macOS)
        let log = EventLog(), gate = Gate()
        FilterUpdateWorkLifetime.start(
            acknowledge: { log.record("ack") }, begin: { log.record("begin") }, end: { log.record("end") }
        ) { await gate.wait(); log.record("published") }
        expectEqual(log.snapshot(), ["begin", "ack"], "owns work before ack")
        await gate.release()
        for _ in 0..<200 where log.snapshot().last != "end" { try? await Task.sleep(nanoseconds: 10_000_000) }
        expectEqual(log.snapshot(), ["begin", "ack", "published", "end"], "ends after publication")
        await withCheckedContinuation { cont in FilterUpdateWorkLifetime.start { cont.resume() } }
        #endif
    }

    // MARK: - 2. FilterUpdatePopupStatus

    private static func testPopupStatus(root: URL) {
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "test.wblock.popup-status.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let claim = FilterUpdatePopupStatus.beginIfIdle(groupIdentifier: suite, lockDirectory: root)!
        let completion = SharedAutoUpdateManager.AutoUpdateCompletion(
            result: .noFilterUpdates, checkedFilters: 12, updatedFilters: 0, updatedScripts: 0, failedScripts: 0
        )
        expect(FilterUpdatePopupStatus.finish(.completed(completion), claim: claim, groupIdentifier: suite, lockDirectory: root), "owner finishes")
        expectEqual(FilterUpdatePopupStatus.consumeSnapshot(groupIdentifier: suite, lockDirectory: root).checkedFilters, 12, "terminal keeps stats")
        let reopened = FilterUpdatePopupStatus.snapshot(groupIdentifier: suite, lockDirectory: root)
        expect(reopened.checkedFilters == 0 && reopened.updatedFilters == 0, "ack clears counts")

        // Cross-process exclusive claim
        let concSuite = "test.wblock.popup-status.conc.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: concSuite)?.removePersistentDomain(forName: concSuite) }
        let r1 = root.appendingPathComponent("claim-1.txt"), r2 = root.appendingPathComponent("claim-2.txt")
        let children = [r1, r2].map { out -> Process in
            let p = Process(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            p.arguments = ["--claim-child", concSuite, root.path, out.path]; try! p.run(); return p
        }
        children.forEach { $0.waitUntilExit() }
        let winners = [r1, r2].map { (try? String(contentsOf: $0, encoding: .utf8)) ?? "" }.filter { $0.hasPrefix("won:") }
        expectEqual(winners.count, 1, "exactly one process wins claim")
    }

    // MARK: - 3. AutoUpdateStateStore Sidecar

    private static func testAutoUpdateStateStore(root: URL) async {
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var seed = AutoUpdateStateStore.State()
        seed.enabled = true; seed.intervalHours = 12; seed.lastCheckTime = 100; seed.filterEtags["legacy"] = "\"e1\""
        let first = try! AutoUpdateStateStore.mutate(in: root, seed: { seed }) { $0.lastSuccessfulTime = 200 }
        expect(first.didWrite && first.state.lastCheckTime == 100 && first.state.filterEtags["legacy"] == "\"e1\""
               && first.state.lastSuccessfulTime == 200 && !first.state.enabled && first.state.intervalHours == 0, "sidecar seed & volatile-only")
        expect(!(try! AutoUpdateStateStore.mutate(in: root, seed: { .init() }) { _ in }).didWrite, "no-op skips write")

        await withTaskGroup(of: Void.self) { g in
            g.addTask { _ = try! AutoUpdateStateStore.mutate(in: root, seed: { .init() }) { $0.filterEtags["f1"] = "\"etag-1\"" } }
            g.addTask { _ = try! AutoUpdateStateStore.mutate(in: root, seed: { .init() }) { $0.scriptLastChecked["s1"] = 999 } }
        }
        let merged = AutoUpdateStateStore.read(in: root)
        expect(merged?.state.filterEtags["f1"] == "\"etag-1\"" && merged?.state.scriptLastChecked["s1"] == 999, "concurrent disjoint mutations compose")

        // ProtobufDataManager integration
        let mgrDir = root.appendingPathComponent("mgr", isDirectory: true)
        try! FileManager.default.createDirectory(at: mgrDir, withIntermediateDirectories: true)
        var legacyPb = Wblock_Data_AppData()
        legacyPb.autoUpdate.enabled = true; legacyPb.autoUpdate.intervalHours = 8; legacyPb.autoUpdate.backgroundAgentDisabled = true
        legacyPb.autoUpdate.lastCheckTime = 555; legacyPb.autoUpdate.filterEtags["f-old"] = "\"old-etag\""
        let pbURL = mgrDir.appendingPathComponent("wblock_data.pb"), verURL = mgrDir.appendingPathComponent("wblock_data.version")
        try! legacyPb.serializedData().write(to: pbURL); try! "7".write(to: verURL, atomically: true, encoding: .utf8)

        let mA = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: mgrDir); await mA.loadData()
        expect(mA.autoUpdateLastCheckTime == 555 && mA.getFilterEtag("f-old") == "\"old-etag\"" && !AutoUpdateStateStore.exists(in: mgrDir), "pre-migration read")

        var saves = 0; let cA = mA.didSaveData.sink { saves += 1 }; defer { cA.cancel() }
        let verBefore = try! String(contentsOf: verURL, encoding: .utf8), pbBefore = try! Data(contentsOf: pbURL)
        await mA.recordAutoUpdateAttempt(at: 600, staging: false)
        let interrupted = AutoUpdateStateStore.read(in: mgrDir)?.state
        expect(interrupted?.lastCheckTime == 600 && interrupted?.nextEligibleTime == 600 &&
               interrupted?.runningSinceTimestamp == 600 && interrupted?.isRunning == true,
               "interrupted first attempt stays due")
        await mA.setAutoUpdateNextEligibleTime(800)
        await mA.recordAutoUpdateAttempt(at: 650, staging: true)
        expect(mA.autoUpdateNextEligibleTime == 800 && mA.autoUpdateRunningSinceTimestamp == 600,
               "extension preserves existing deadline and app ownership")
        await mA.recordFilterCheckProgress(validators: ["f-new": ("\"new-etag\"", "Mon, 01 Jan 2026 00:00:00 GMT")], checkedTimes: ["f-new": 777])
        await mA.recordAutoUpdateTaskStart(.appRefresh)
        expect(AutoUpdateStateStore.exists(in: mgrDir) && saves == 0
               && (try! String(contentsOf: verURL, encoding: .utf8)) == verBefore && (try! Data(contentsOf: pbURL)) == pbBefore
               && mA.getFilterEtag("f-old") == "\"old-etag\"" && mA.getFilterEtag("f-new") == "\"new-etag\""
               && mA.getFilterLastChecked("f-new") == 777 && mA.autoUpdateIsRunning, "volatile writes stay in sidecar")

        let mB = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: mgrDir); await mB.loadData()
        expectEqual(mB.getFilterEtag("f-new"), "\"new-etag\"", "second process reads sidecar")
        await mA.setAutoUpdateLastSuccessfulTime(888)
        var bSaves = 0; let cB = mB.didSaveData.sink { bSaves += 1 }; defer { cB.cancel() }
        let pbChanged = await mB.refreshFromDiskIfModified()
        expect(!pbChanged && bSaves == 0 && mB.autoUpdateLastSuccessfulTime == 888, "sidecar refresh silent")

        await mA.setIsBadgeCounterEnabled(false); _ = await mA.saveDataImmediately()
        let stripped = try! Wblock_Data_AppData(serializedBytes: Data(contentsOf: pbURL))
        expect(stripped.autoUpdate.enabled && stripped.autoUpdate.intervalHours == 8 && stripped.autoUpdate.backgroundAgentDisabled
               && stripped.autoUpdate.lastCheckTime == 0 && stripped.autoUpdate.filterEtags.isEmpty
               && mA.getFilterEtag("f-new") == "\"new-etag\"", "organic write strips volatile fields from pb")

        expect(await mA.resetToDefaultData() && !AutoUpdateStateStore.exists(in: mgrDir)
               && mA.autoUpdateLastSuccessfulTime == 0 && mA.getFilterEtag("f-new") == nil, "reset removes sidecar")
    }

    // MARK: - 4. Auto-Update Rule Counts

    private static func testAutoUpdateRuleCounts(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let groupID = "group.wblock.test.rulecounts.\(UUID().uuidString.prefix(8))"
        CosmeticFilteringPreference.setEnabled(false, groupIdentifier: groupID)
        let targets = Array(ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS).prefix(2))
        let (bA, bB) = (targets[0], targets[1])
        let (idA, idB) = (bA.bundleIdentifier, bB.bundleIdentifier)

        func makeFilter(_ name: String) -> FilterList {
            FilterList(name: name, url: URL(string: "https://example.com/\(name).txt")!, category: .ads, isSelected: true, lastUpdated: Date(timeIntervalSince1970: 1_000))
        }
        func compile(_ f: FilterList, _ rules: String, target: ContentBlockerTargetInfo) throws -> ContentBlockerService.ContentBlockerTargetOutcome {
            try rules.write(to: root.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: f)), atomically: true, encoding: .utf8)
            return try ContentBlockerService.compileTargetRules(
                filters: [f], orderedSelectedFilters: ContentBlockerMappingService.orderedForCompilation([f]),
                targetInfo: target, allTargets: [target], disabledSites: [], extraRulesText: nil, groupIdentifier: groupID, containerURL: root
            )
        }
        let oA = try compile(makeFilter("a"), "||a1.example^\n||a2.example^\n||a3.example^\n", target: bA)
        let oB = try compile(makeFilter("b"), "||b1.example^\n", target: bB)
        expect(oA.safariRulesCount != oB.safariRulesCount, "distinct counts")
        let outcomes = [idA: oA, idB: oB], newTotal = oA.safariRulesCount + oB.safariRulesCount

        let dataDir = root.appendingPathComponent("data", isDirectory: true)
        let app = await openStore(dataDir)
        _ = await app.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 900, idB: 800], approachingIdentifiers: [], targets: targets)
        _ = await app.saveDataImmediately()
        let helper = await openStore(dataDir)

        expect(!(await SharedAutoUpdateManager.recordRebuiltRuleCounts(targets: targets, outcomes: [idA: oA], dataManager: helper))
               && helper.lastRuleCount == 1700 && helper.ruleCountsByCategory[idA] == 900, "unfinished rebuild stores nothing")
        var appSawSave = false; let obs = app.didSaveData.sink { appSawSave = true }; defer { obs.cancel() }
        let recorded = await SharedAutoUpdateManager.recordRebuiltRuleCounts(targets: targets, outcomes: outcomes, dataManager: helper)
        let refreshedApp = await app.refreshFromDiskIfModified()
        let reopenedCount = await openStore(dataDir).lastRuleCount
        expect(recorded && helper.lastRuleCount == newTotal && refreshedApp && appSawSave && app.lastRuleCount == newTotal
               && app.ruleCountsByCategory[idA] == Int32(oA.safariRulesCount) && app.ruleCountsByCategory[idB] == Int32(oB.safariRulesCount)
               && reopenedCount == newTotal, "finished rebuild records & syncs total")

        let revBefore = helper.ruleCountsRevision
        _ = await helper.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 5, idB: newTotal - 5], approachingIdentifiers: [], targets: targets); _ = await helper.saveDataImmediately()
        let refreshedRev = await app.refreshFromDiskIfModified()
        expect(helper.ruleCountsRevision == revBefore + 1 && helper.lastRuleCount == newTotal && refreshedRev
               && app.ruleCountsRevision == helper.ruleCountsRevision && app.ruleCountsByCategory[idA] == 5, "same-total advances revision")

        expect(await SharedAutoUpdateManager.recordClearedRuleCounts(targets: targets, dataManager: helper) && helper.lastRuleCount == 0 && helper.ruleCountsByCategory[idA] == 0, "cleared zeros")
        _ = await app.refreshFromDiskIfModified(); expectEqual(app.lastRuleCount, 0, "app sees cleared total")

        let threshold = ContentBlockerService.approachingRuleLimitThreshold; expectEqual(threshold, 120_000, "80% Safari limit")
        _ = await helper.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: threshold, idB: 5], approachingIdentifiers: [], targets: targets)
        expectEqual(helper.categoriesApproachingLimit, [], "unflagged stays unflagged")
        _ = await helper.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: threshold, idB: 5], approachingIdentifiers: [idA], targets: targets)
        expectEqual(helper.categoriesApproachingLimit, [idA], "flagged stored")

        let concDir = root.appendingPathComponent("conc", isDirectory: true), seed = await openStore(concDir)
        _ = await seed.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 900, idB: 800], approachingIdentifiers: [], targets: targets)
        _ = await seed.saveDataImmediately(); let baseRev = seed.ruleCountsRevision
        let rdr = await openStore(concDir), w1 = await openStore(concDir), w2 = await openStore(concDir)
        async let c1 = w1.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 1000, idB: 700], approachingIdentifiers: [], targets: targets)
        async let c2 = w2.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 650, idB: 1050], approachingIdentifiers: [], targets: targets)
        let (s1, s2) = await (c1, c2); expect(s1 && s2, "concurrent commits")
        let fresh = await openStore(concDir), split = (fresh.ruleCountsByCategory[idA], fresh.ruleCountsByCategory[idB])
        expect(fresh.ruleCountsRevision == baseRev + 2 && fresh.lastRuleCount == 1700 && (split == (1000, 700) || split == (650, 1050)), "atomic split & unique revisions")
        _ = await rdr.refreshFromDiskIfModified(); expectEqual(rdr.ruleCountsRevision, fresh.ruleCountsRevision, "reader converges")

        let durDir = root.appendingPathComponent("durable", isDirectory: true), dw = await openStore(durDir)
        _ = await dw.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 1234, idB: 5], approachingIdentifiers: [], targets: targets)
        let dr = await openStore(durDir); expect(dr.lastRuleCount == 1239 && dr.ruleCountsByCategory[idA] == 1234, "durable before return")

        let refDir = root.appendingPathComponent("refused", isDirectory: true), rApp = await openStore(refDir), rHelp = await openStore(refDir)
        var sync = ProtobufDataManager.AppliedRuleCountsSync()
        expect(await rApp.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 900, idB: 800], approachingIdentifiers: [], targets: targets), "seed refused")
        sync.matched(storeRevision: rApp.ruleCountsRevision); let seedRev = rApp.ruleCountsRevision
        try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: refDir.path)
        let refused = await rApp.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 1, idB: 2], approachingIdentifiers: [], targets: targets)
        let refusedRebuild = await SharedAutoUpdateManager.recordRebuiltRuleCounts(targets: targets, outcomes: outcomes, dataManager: rApp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: refDir.path)
        expect(!refused && !refusedRebuild, "read-only reports false")
        sync.refused(storeRevision: rApp.ruleCountsRevision); _ = await rApp.refreshFromDiskIfModified()
        expect(sync.isUnsaved && !sync.shouldAdopt(storeRevision: rApp.ruleCountsRevision, runInProgress: false), "own echo ignored")
        _ = await rHelp.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 1000, idB: 700], approachingIdentifiers: [], targets: targets)
        _ = await rApp.refreshFromDiskIfModified()
        expect(rApp.ruleCountsRevision == seedRev + 1 && !sync.shouldAdopt(storeRevision: rApp.ruleCountsRevision, runInProgress: true)
               && sync.shouldAdopt(storeRevision: rApp.ruleCountsRevision, runInProgress: false) && rApp.ruleCountsByCategory[idA] == 1000, "adopts foreign helper revision")
        sync.matched(storeRevision: rApp.ruleCountsRevision); expect(!sync.isUnsaved, "matched clears unsaved")

        let verDir = root.appendingPathComponent("refused-ver", isDirectory: true), vApp = await openStore(verDir)
        _ = await vApp.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 900, idB: 800], approachingIdentifiers: [], targets: targets)
        var vSync = ProtobufDataManager.AppliedRuleCountsSync(); vSync.matched(storeRevision: vApp.ruleCountsRevision)
        let verURL = verDir.appendingPathComponent("wblock_data.version")
        try? FileManager.default.removeItem(at: verURL); try? FileManager.default.createDirectory(at: verURL, withIntermediateDirectories: true)
        expect(!(await vApp.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 5, idB: 6], approachingIdentifiers: [], targets: targets)), "blocked version reports false")
        vSync.refused(storeRevision: vApp.ruleCountsRevision)
        expect((await openStore(verDir)).lastRuleCount == 11 && !vSync.shouldAdopt(storeRevision: vApp.ruleCountsRevision, runInProgress: false), "data written; held until read-back")
        _ = await vApp.refreshFromDiskIfModified()
        expect(vSync.shouldAdopt(storeRevision: vApp.ruleCountsRevision, runInProgress: false) && vApp.ruleCountsByCategory[idA] == 5, "adopted on read-back")
        try? FileManager.default.removeItem(at: verURL)
        expect(await vApp.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 7, idB: 8], approachingIdentifiers: [], targets: targets) && vApp.lastRuleCount == 15, "retry succeeds")

        let pStore = await openStore(root.appendingPathComponent("partial", isDirectory: true))
        _ = await pStore.updateAppliedRuleCounts(countsByBundleIdentifier: [idA: 900, idB: 800], approachingIdentifiers: [idB], targets: targets)
        expect(await SharedAutoUpdateManager.recordClearedRuleCounts(targets: targets, keepingStored: [idB], dataManager: pStore)
               && pStore.ruleCountsByCategory[idA] == 0 && pStore.ruleCountsByCategory[idB] == 800 && pStore.lastRuleCount == 800 && pStore.categoriesApproachingLimit == [idB], "partial pause")
        let o1200 = ContentBlockerService.ContentBlockerTargetOutcome(safariRulesCount: 1200, truncatedRuleCount: 0, advancedRulesText: nil, reusedCachedBase: false, outputChanged: true, admittedSourceRuleCountsByFilterID: [:])
        let o1400 = ContentBlockerService.ContentBlockerTargetOutcome(safariRulesCount: 1400, truncatedRuleCount: 0, advancedRulesText: nil, reusedCachedBase: false, outputChanged: true, admittedSourceRuleCountsByFilterID: [:])
        expect(await SharedAutoUpdateManager.recordRebuiltRuleCounts(targets: targets, outcomes: [idA: o1200, idB: o1400], keepingStored: [idB], dataManager: pStore)
               && pStore.ruleCountsByCategory[idA] == 1200 && pStore.ruleCountsByCategory[idB] == 800 && pStore.lastRuleCount == 2000 && pStore.categoriesApproachingLimit == [idB], "partial rebuild")

        let inertBytes = Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8)
        let inertURL = root.appendingPathComponent("inert.json"), sameSizeURL = root.appendingPathComponent("same.json"), realURL = root.appendingPathComponent("real.json")
        try inertBytes.write(to: inertURL); try Data(repeating: UInt8(ascii: " "), count: inertBytes.count).write(to: sameSizeURL)
        try Data("[{\"trigger\":{\"url-filter\":\"a\"},\"action\":{\"type\":\"block\"}}]".utf8).write(to: realURL)
        expect(!SharedAutoUpdateManager.outputFileContainsRules(at: inertURL) && SharedAutoUpdateManager.outputFileContainsRules(at: sameSizeURL)
               && SharedAutoUpdateManager.outputFileContainsRules(at: realURL) && !SharedAutoUpdateManager.outputFileContainsRules(at: root.appendingPathComponent("missing.json")), "outputFileContainsRules")
    }

    // MARK: - 5. PendingFilterUpdateRevisions

    private static func testPendingFilterUpdateRevisions(root: URL) {
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent(PendingFilterUpdateRevisions.filename)

        let badDir = root.appendingPathComponent("not-a-file")
        try! FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        expect(PendingFilterUpdateRevisions.markDownloaded(filterID: UUID().uuidString, token: "t", storeURL: badDir) == nil
               && PendingFilterUpdateRevisions.load(storeURL: badDir).isEmpty, "unwritable store fails cleanly")

        let id1 = UUID().uuidString, id2 = UUID().uuidString, delID = UUID().uuidString
        let r1 = PendingFilterUpdateRevisions.markDownloaded(filterID: id1, etag: "etag-1", lastModified: "lm-1", version: "1", token: "token-1", now: 100, storeURL: storeURL)
        expect(r1?.token == "token-1" && PendingFilterUpdateRevisions.contains(filterID: id1, storeURL: storeURL)
               && PendingFilterUpdateRevisions.load(storeURL: storeURL)[id1]?.etag == "etag-1", "mark & reload")
        expect(PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: [id1, id2], storeURL: storeURL) == [id1]
               && PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: [id2], storeURL: storeURL).isEmpty, "selected filter intersection")

        expect(!PendingFilterUpdateRevisions.snapshot(filterIDs: [id1], storeURL: storeURL).isEmpty && PendingFilterUpdateRevisions.contains(filterID: id1, storeURL: storeURL), "snapshot non-consuming")
        PendingFilterUpdateRevisions.markDownloaded(filterID: id2, version: "2", token: "token-2", now: 200, storeURL: storeURL)
        PendingFilterUpdateRevisions.acknowledge(PendingFilterUpdateRevisions.snapshot(filterIDs: [id1, id2], storeURL: storeURL), storeURL: storeURL)
        expect(PendingFilterUpdateRevisions.load(storeURL: storeURL).isEmpty, "ack clears")

        PendingFilterUpdateRevisions.markDownloaded(filterID: id1, version: "old", token: "old-token", now: 300, storeURL: storeURL)
        let oldSnap = PendingFilterUpdateRevisions.snapshot(filterIDs: [id1], storeURL: storeURL)
        PendingFilterUpdateRevisions.markDownloaded(filterID: id1, version: "new", token: "new-token", now: 400, storeURL: storeURL)
        PendingFilterUpdateRevisions.acknowledge(oldSnap, storeURL: storeURL)
        expectEqual(PendingFilterUpdateRevisions.load(storeURL: storeURL)[id1]?.token, "new-token", "old ack preserves newer token")

        let legID = UUID().uuidString
        PendingFilterUpdateRevisions.markDownloaded(filterID: legID, token: "legacy", now: 450, storeURL: storeURL)
        expect(PendingFilterUpdateRevisions.publishedRevision(filterID: legID, storeURL: storeURL) == nil && !PendingFilterUpdateRevisions.contains(filterID: legID, storeURL: storeURL), "legacy pruned")

        PendingFilterUpdateRevisions.markDownloaded(filterID: delID, token: "del", now: 500, storeURL: storeURL)
        PendingFilterUpdateRevisions.remove(filterIDs: [delID], storeURL: storeURL)
        expect(!PendingFilterUpdateRevisions.contains(filterID: delID, storeURL: storeURL), "remove drops revision")

        let beforeFail = PendingFilterUpdateRevisions.load(storeURL: storeURL)
        expect(PendingFilterUpdateRevisions.markDownloaded(filterID: id1, token: "fail", storeURL: storeURL, publish: { throw CocoaError(.fileWriteNoPermission) }) == nil
               && PendingFilterUpdateRevisions.load(storeURL: storeURL) == beforeFail, "failed publish preserves previous")

        let srcURL = root.appendingPathComponent("source.txt")
        let snapDone = DispatchSemaphore(value: 0)
        let pub = PendingFilterUpdateRevisions.markDownloaded(filterID: id1, token: "pub-token", storeURL: storeURL, publish: {
            DispatchQueue.global().async {
                let s = PendingFilterUpdateRevisions.snapshot(filterIDs: [id1], storeURL: storeURL)
                expect(s.tokensByFilterID[id1] == "pub-token" && (try? String(contentsOf: srcURL, encoding: .utf8)) == "new source", "snapshot sees new token+source atomically")
                snapDone.signal()
            }
            expect(snapDone.wait(timeout: .now() + 0.05) == .timedOut, "snapshot waits for publish lock")
            try "new source".write(to: srcURL, atomically: true, encoding: .utf8)
        })
        expect(pub != nil && snapDone.wait(timeout: .now() + 2) == .success, "transactional publish")

        // Crash recovery via hard-exit child
        let crashDir = root.appendingPathComponent("crash", isDirectory: true)
        try! FileManager.default.createDirectory(at: crashDir, withIntermediateDirectories: true)
        let crashStore = crashDir.appendingPathComponent(PendingFilterUpdateRevisions.filename)
        let crashSrc = crashDir.appendingPathComponent("source.txt"), crashStaged = crashDir.appendingPathComponent(".pending-source.txt")
        let crashBase = crashDir.appendingPathComponent("diff-baseline-source.txt")
        let newSrc = Data("||new.example^\n".utf8)
        try! Data("||old.example^\n".utf8).write(to: crashSrc); try! newSrc.write(to: crashStaged); try! Data("stale".utf8).write(to: crashBase)
        let digest = SHA256.hash(data: newSrc).map { String(format: "%02x", $0) }.joined()
        let child = Process(); child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--crash-child", crashStore.path, crashSrc.lastPathComponent, crashStaged.lastPathComponent, digest]
        try! child.run(); child.waitUntilExit()
        expect(child.terminationStatus == 77 && (try? String(contentsOf: crashSrc, encoding: .utf8))?.contains("old.example") == true, "hard-exit before publish")

        let rec = PendingFilterUpdateRevisions.snapshotPublished(filterIDs: ["crash-filter"], storeURL: crashStore)
        expect(rec.tokensByFilterID["crash-filter"] == "crash-token" && (try? Data(contentsOf: crashSrc)) == newSrc
               && !FileManager.default.fileExists(atPath: crashStaged.path) && !FileManager.default.fileExists(atPath: crashBase.path)
               && PendingFilterUpdateRevisions.publishedRevision(filterID: "crash-filter", storeURL: crashStore)?.version == "2", "crash recovery promotes staged & drops baseline")

        PendingFilterUpdateRevisions.markDownloaded(filterID: "orphan", sourceSHA256: String(repeating: "0", count: 64), sourceFilename: "missing.txt", stagedFilename: ".pending-missing.txt", token: "o", storeURL: crashStore)
        expect(PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: ["orphan"], storeURL: crashStore).isEmpty && !PendingFilterUpdateRevisions.contains(filterID: "orphan", storeURL: crashStore), "orphan pruned")

        // Digest cache invalidation
        let freshStore = root.appendingPathComponent("has-pending.json")
        expect(!PendingFilterUpdateRevisions.hasPendingRevisions(storeURL: freshStore), "empty store")
        let bigURL = root.appendingPathComponent("big.txt"), bigData = Data(repeating: 0x61, count: 3 * 1024 * 1024)
        try! bigData.write(to: bigURL)
        let bigDigest = SHA256.hash(data: bigData).map { String(format: "%02x", $0) }.joined()
        PendingFilterUpdateRevisions.markDownloaded(filterID: "big", sourceSHA256: bigDigest, sourceFilename: bigURL.lastPathComponent, token: "bt", storeURL: freshStore)
        expect(PendingFilterUpdateRevisions.hasPendingRevisions(storeURL: freshStore)
               && PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: ["big"], storeURL: freshStore) == ["big"]
               && PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: ["big"], storeURL: freshStore) == ["big"], "digest cache hits")
        try! Data(repeating: 0x62, count: 3 * 1024 * 1024 + 1).write(to: bigURL)
        expect(PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: ["big"], storeURL: freshStore).isEmpty && !PendingFilterUpdateRevisions.hasPendingRevisions(storeURL: freshStore), "replaced source invalidates digest")
    }

    // MARK: - 6. StagedFilterDownloads

    private static func testStagedFilterDownloads(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent(StagedFilterDownloads.filename)
        let first = StagedFilterDownloads.save(filterIDs: ["first"], storeURL: storeURL)!
        let second = StagedFilterDownloads.save(filterIDs: ["second"], storeURL: storeURL)!
        expect(first.generation != second.generation, "unique generation")
        expect(!StagedFilterDownloads.clear(ifMatches: first, storeURL: storeURL) && StagedFilterDownloads.load(storeURL: storeURL) == second, "stale CAS fails")
        expect(StagedFilterDownloads.clear(ifMatches: second, storeURL: storeURL) && StagedFilterDownloads.load(storeURL: storeURL) == nil, "matching CAS clears")

        let legacy = StagedFilterDownloads.Marker(filterIDs: ["legacy"], stagedAt: 123, generation: nil)
        try JSONEncoder().encode(legacy).write(to: storeURL, options: .atomic)
        expect(StagedFilterDownloads.load(storeURL: storeURL) == legacy && StagedFilterDownloads.clear(ifMatches: legacy, storeURL: storeURL), "legacy marker")
    }

    // MARK: - 7. SharedAutoUpdateLease

    private static func testSharedAutoUpdateLease(container: URL) async throws {
        // A temporary container: the installed app can hold the real lease, and
        // macOS can refuse this process the real app group.
        let groupID = "group.wblock.test.lease"
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let readyURL = container.appendingPathComponent("lease-test.ready")

        do { expect(await SharedAutoUpdateLease.acquire(groupIdentifier: groupID, timeout: 0.5, containerURL: container) != nil, "uncontended acquire") }

        let child = Process(); child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); child.arguments = ["--hold-lock", container.path]
        try child.run()
        defer { if child.isRunning { child.terminate() } }

        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: readyURL.path) {
            expect(Date() < deadline, "lease child started")
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let progress = CompletionFlag()
        let pTask = Task { try await Task.sleep(nanoseconds: 50_000_000); await progress.mark() }
        let start = Date()
        let contended = await SharedAutoUpdateLease.acquire(groupIdentifier: groupID, timeout: 0.2, containerURL: container)
        let elapsed = Date().timeIntervalSince(start)
        _ = try? await pTask.value
        let didProgress = await progress.completed
        expect(contended == nil && didProgress && elapsed >= 0.15 && elapsed < 0.8, "contended async poll times out cleanly")

        child.terminate(); child.waitUntilExit()
        expect(await SharedAutoUpdateLease.acquire(groupIdentifier: groupID, timeout: 0.5, containerURL: container) != nil, "succeeds after holder exits")
    }

    // MARK: - 8. FileLock & SuspensionGuard / SuspensionShield (0xDEAD10CC)

    private static func testFileLockSuspension(root: URL) {
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appendingPathComponent("a.lock").path, otherPath = root.appendingPathComponent("b.lock").path

        let sys = FakeActivitySystem(), guardObj = SuspensionGuard(beginActivity: sys.begin)
        let lock = FileLock(filePath: path, suspension: guardObj)!
        expect(lock.tryLock() && sys.waitForActivities(1), "held lock opens activity")
        lock.unlock(); expect(sys.waitForActivities(0), "unlock closes activity")

        expect(lock.tryLock(), "relocks"); sys.expire(); Thread.sleep(forTimeInterval: 0.1)
        let other = FileLock(filePath: otherPath, suspension: guardObj)!
        expect(!other.tryLock() && !other.lock(before: Date().addingTimeInterval(5)), "refuses new locks during expiration")
        let t0 = Date(); lock.unlock()
        expect(sys.waitForActivities(0) && Date().timeIntervalSince(t0) < 1, "unwinds immediately on unlock")

        sys.noBackgroundTime = true; expect(!other.tryLock() && sys.waitForActivities(0), "refuses with no bg time")
        sys.noBackgroundTime = false; expect(other.tryLock(), "works after resume"); other.unlock(); expect(sys.waitForActivities(0), "balanced")

        // Kernel exclusion & single activity for contended wait
        let f1 = FileLock(filePath: path, suspension: guardObj)!, f2 = FileLock(filePath: path, suspension: guardObj)!
        expect(f1.tryLock() && !f2.tryLock(), "kernel exclusion"); f1.unlock(); expect(f2.tryLock(), "second acquires"); f2.unlock(); expect(sys.waitForActivities(0), "balanced")

        let holder = FileLock(filePath: path, suspension: nil)!; expect(holder.tryLock(), "bare holder")
        let contender = FileLock(filePath: path, suspension: guardObj)!, opened = sys.bodies.count
        expect(!contender.lock(before: Date().addingTimeInterval(0.3)) && sys.bodies.count - opened == 1 && sys.waitForActivities(0), "contended wait opens 1 activity")
        // Make the file available after expiration but before the next flock retry.
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let waiter = FileLock(filePath: path, suspension: guardObj)!
            expect(!waiter.lock(before: Date().addingTimeInterval(2)), "expired waiter must not enter the critical section")
            finished.signal()
        }
        expect(sys.waitForActivities(1), "waiter started")
        usleep(2_000)
        sys.expire()
        let expirationLimit = Date().addingTimeInterval(1)
        while !guardObj.isRefusing && Date() < expirationLimit { usleep(50) }
        expect(guardObj.isRefusing, "activity expired")
        holder.unlock()
        expect(finished.wait(timeout: .now() + 1) == .success, "expired waiter stopped")
        expect(holder.tryLock(), "expired waiter returned the kernel lock")
        holder.unlock()
        expect(sys.waitForActivities(0), "expired wait balanced")

        // Stalled activity & slow start recovery
        let stalledBegins = AtomicCounter()
        let stalledLock = FileLock(filePath: otherPath, suspension: SuspensionGuard { _ in stalledBegins.increment() })!
        expect(!stalledLock.tryLock(), "stalled refused")
        let bare = FileLock(filePath: otherPath, suspension: nil)!; expect(bare.tryLock(), "kernel lock untouched"); bare.unlock()
        expect(!stalledLock.tryLock() && stalledBegins.value == 2, "abandoned activity reopened")

        let slowLock = FileLock(filePath: otherPath, suspension: SuspensionGuard(startTimeout: 0.15, maxStartTimeout: 2) { b in Thread.detachNewThread { Thread.sleep(forTimeInterval: 0.35); b(false) } })!
        expect(!slowLock.tryLock() && slowLock.lock(before: Date().addingTimeInterval(1.5)), "timed lock waits past tryLock timeout")
        slowLock.unlock()

        // Concurrent waiter recovers after first waiter abandons stalled activity
        let attempts = AtomicCounter()
        let retryGuard = SuspensionGuard(startTimeout: 0.15, maxStartTimeout: 2) { body in
            attempts.increment(); if attempts.value == 1 { return }; Thread.detachNewThread { body(false) }
        }
        let d1 = DispatchSemaphore(value: 0), d2 = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var longOK = false
        Thread.detachNewThread { expect(!FileLock(filePath: path, suspension: retryGuard)!.lock(before: Date().addingTimeInterval(0.15)), "short times out"); d1.signal() }
        Thread.sleep(forTimeInterval: 0.03)
        Thread.detachNewThread { let l = FileLock(filePath: otherPath, suspension: retryGuard)!; longOK = l.lock(before: Date().addingTimeInterval(1.5)); l.unlock(); d2.signal() }
        expect(d1.wait(timeout: .now() + 2) == .success && d2.wait(timeout: .now() + 2) == .success && longOK && attempts.value == 2, "concurrent waiter recovers")

        // Typed FileLockError cases
        let lockURL = root.appendingPathComponent("typed.lock")
        sys.noBackgroundTime = true
        do { try FileLock.withLock(at: lockURL, timeout: 0.5, suspension: guardObj) {}; fail("expected suspensionImminent") }
        catch let e as FileLockError { expectEqual(e, .suspensionImminent(filename: "typed.lock"), "suspensionImminent") } catch { fail("\(error)") }
        sys.noBackgroundTime = false

        do { try FileLock.withLock(at: lockURL, timeout: 0.5, suspension: SuspensionGuard(startTimeout: 0.1, maxStartTimeout: 0.1) { _ in }) {}; fail("expected startTimedOut") }
        catch let e as FileLockError { expectEqual(e, .suspensionStartTimedOut(filename: "typed.lock"), "suspensionStartTimedOut") } catch { fail("\(error)") }

        let cHolder = FileLock(filePath: lockURL.path, suspension: nil)!; expect(cHolder.tryLock(), "typed holder")
        do { try FileLock.withLock(at: lockURL, timeout: 0.15, suspension: guardObj) {}; fail("expected contendedTimedOut") }
        catch let e as FileLockError { expectEqual(e, .contendedTimedOut(filename: "typed.lock"), "contendedTimedOut") } catch { fail("\(error)") }
        cHolder.unlock(); expect(sys.waitForActivities(0), "typed errors balanced")

        // Serial queue + nested SuspensionShield + FileLock reuse single activity
        let serial = FakeActivitySystem(serial: true)
        let shared = SuspensionGuard(startTimeout: 0.5, maxStartTimeout: 0.5, beginActivity: serial.begin)
        let exp1 = AtomicCounter(), exp2 = AtomicCounter()
        let s1 = SuspensionShield(reason: "apply", suspension: shared) { exp1.increment() }
        let s2 = SuspensionShield(reason: "nested", suspension: shared) { exp2.increment() }
        expect(!s1.isExpired && (try! FileLock.withLock(at: lockURL, timeout: 0.5, suspension: shared) { 42 }) == 42 && serial.totalStarted == 1, "nested shield & FileLock share 1 activity")

        serial.expire()
        let dl = Date().addingTimeInterval(1)
        while (exp1.value < 1 || exp2.value < 1) && Date() < dl { Thread.sleep(forTimeInterval: 0.01) }
        expect(s1.isExpired && s2.isExpired && exp1.value == 1 && exp2.value == 1, "both shields notified once")
        do { try FileLock.withLock(at: lockURL, timeout: 0.5, suspension: shared) {}; fail("expected refused") }
        catch let e as FileLockError { expectEqual(e, .suspensionImminent(filename: "typed.lock"), "refused during expiring shield") } catch { fail("\(error)") }
        s2.release(); s1.release(); expect(serial.waitForActivities(0), "releasing shields closes activity")

        serial.noBackgroundTime = true
        let expImm = AtomicCounter()
        let imm = SuspensionShield(reason: "no-time", suspension: shared) { expImm.increment() }
        Thread.sleep(forTimeInterval: 0.05)
        expect(imm.isExpired && expImm.value == 1, "immediate expiration")
        imm.release(); expect(serial.waitForActivities(0), "immediate shield leaves 0 activities")
    }

    // MARK: - 9. UpgradeStateStore Lock Ownership

    private static func testUpgradeStateStoreLockContention(root: URL) {
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storeURL = root.appendingPathComponent("upgrade-state.json")
        _ = UpgradeStateStore.markUnappliedFilterChanges(token: "before", storeURL: storeURL)
        expectEqual(UpgradeStateStore.unappliedFilterChangesToken(storeURL: storeURL), "before", "initial token persisted")

        let holder = FileLock(filePath: storeURL.appendingPathExtension("lock").path, suspension: nil)!
        expect(holder.tryLock(), "upgrade store lock acquired externally")
        _ = UpgradeStateStore.markUnappliedFilterChanges(token: "after-unlocked", storeURL: storeURL)
        UpgradeStateStore.clearUnappliedFilterChanges(storeURL: storeURL)
        UpgradeStateStore.reset(storeURL: storeURL)
        expectEqual(UpgradeStateStore.unappliedFilterChangesToken(storeURL: storeURL), "before", "contended lock skips unlocked writes and reset")

        holder.unlock()
        _ = UpgradeStateStore.markUnappliedFilterChanges(token: "after-unlock", storeURL: storeURL)
        expectEqual(UpgradeStateStore.unappliedFilterChangesToken(storeURL: storeURL), "after-unlock", "writes resume after lock release")
    }
}
