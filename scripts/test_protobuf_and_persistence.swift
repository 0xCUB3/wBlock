import Foundation
import SwiftProtobuf
@testable import wBlockCoreService

// Consolidated protobuf & persistence suite: ProtobufDataManager reliability,
// corruption recovery, 3-way merges, selected sites, auto-update categories,
// issue #508 (import identity, oversized import, backup matching, protobuf round-trip),
// stable record identifiers, and userscript persistence race contracts.

private func expect(_ condition: Bool, _ message: String) {
    if !condition { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

@main
@MainActor
struct ProtobufAndPersistenceSuite {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-protobuf-suite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        await testFilterAutomaticUpdates(root: root.appendingPathComponent("filter-updates"))
        await testCustomRegionalLanguages(root: root.appendingPathComponent("custom-languages"))
        await testBackgroundMetadataPreservesConfiguration(root: root.appendingPathComponent("background-metadata"))
        await testUnchangedMetadataPreservesForegroundDownload(root: root.appendingPathComponent("untouched-metadata"))
        await testSourceTimestampOwnership(root: root.appendingPathComponent("source-timestamp"))
        await testInlineFilterSelection(root: root.appendingPathComponent("inline-filters"))
        await testCorruptionRecovery(root: root.appendingPathComponent("recovery"))
        await testMidSessionCorruptionHealsOnNextSave(root: root.appendingPathComponent("mid-session"))
        await testMissingMainAndScriptTimestamp(root: root.appendingPathComponent("missing-main"))
        await testCorruptMainWithoutBackup(root: root.appendingPathComponent("no-backup"))
        await testInitialization(root: root.appendingPathComponent("init"))
        await testThreeWayDeletionAndInsertion(root: root.appendingPathComponent("merge"))
        await testConditionalCloudDisabledHosts(root: root.appendingPathComponent("cloud-disabled-hosts"))
        await testSelectedSites(root: root.appendingPathComponent("selected-sites"))
        await testUserScriptMetadataOverrides(root: root.appendingPathComponent("metadata-overrides"))
        await testLegacyBpcURLMigration(root: root.appendingPathComponent("bpc-url"))
        await testDebouncedEditSurvivesExternalWrite(root: root.appendingPathComponent("debounced"))
        await testUpdateIntervalSurvivesOtherSaves(root: root.appendingPathComponent("update-interval"))
        await testAutoUpdateCategorySeparationAndOptIn(root: root.appendingPathComponent("auto-update-sep"))

        try testIssue508Contracts()
        testStableRecordIdentifiers()
        testUserScriptPersistenceRaces()

        print("PASS: protobuf and persistence suite (22 sections)")
    }

    private static func makeManager(root: URL) -> ProtobufDataManager { ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: root) }
    private static func openManager(root: URL) async -> ProtobufDataManager { let m = makeManager(root: root); await m.loadData(); return m }

    private static func testFilterAutomaticUpdates(root: URL) async {
        let writer = await openManager(root: root)
        let lists = [false, true].map { FilterList(name: $0 ? "Custom" : "Built-in", url: URL(string: "https://example.com/\($0).txt")!, category: .ads, isCustom: $0, isSelected: true) }
        await writer.updateFilterLists(lists)
        let bg = await openManager(root: root)
        expect(bg.getFilterLists().count == 2 && bg.getFilterLists().allSatisfy(\.updatesAutomatically), "default auto-update true")
        var optedOut = writer.getFilterLists(); for i in optedOut.indices { optedOut[i].updatesAutomatically = false }; await writer.updateFilterLists(optedOut)
        var meta = bg.getFilterLists(); for i in meta.indices { meta[i].version = "2" }; await bg.updateFilterLists(meta)
        let restarted = await openManager(root: root)
        expect(restarted.getFilterLists().count == 2 && restarted.getFilterLists().allSatisfy { !$0.updatesAutomatically && $0.version == "2" }, "metadata writer preserves opt-outs")
        var enabled = restarted.getFilterLists(); for i in enabled.indices { enabled[i].updatesAutomatically = true }; await restarted.updateFilterLists(enabled)
        let verifier = await openManager(root: root)
        expect(verifier.getFilterLists().allSatisfy(\.updatesAutomatically), "re-enabling persists")
        await restarted.removeFilterList(withId: lists[1].id); verifier.setUserScriptShowEnabledOnly(true); _ = await verifier.saveDataImmediately()
        expect(!(await openManager(root: root)).getFilterLists().contains { $0.id == lists[1].id }, "stale writer must not resurrect removed filter")
    }

    private static func testCustomRegionalLanguages(root: URL) async {
        let custom = FilterList(name: "Custom", url: URL(string: "https://example.com/fa.txt")!, category: .foreign, isCustom: true, isSelected: true, languages: ["fa", "ps"])
        let builtIn = FilterList(name: "Built-in", url: URL(string: "https://example.com/de.txt")!, category: .foreign, isSelected: true, languages: ["de"])
        let w = await openManager(root: root); await w.updateFilterLists([custom, builtIn]); let r = await openManager(root: root)
        expect(r.getFilterLists().first { $0.id == custom.id }?.languages == ["fa", "ps"] && r.getFilterLists().first { $0.id == builtIn.id }?.languages == [], "custom vs built-in regional languages")
    }

    private static func testBackgroundMetadataPreservesConfiguration(root: URL) async {
        let bg = makeManager(root: root); await bg.loadData()
        let filter = FilterList(name: "Remote title", url: URL(string: "https://example.com/list.txt")!, category: .custom, isCustom: true, isSelected: true)
        let inlineID = UUID()
        let inline = FilterList(id: inlineID, name: "Local rules", url: URL(string: "wblock://userlist/\(inlineID)")!, category: .custom, isCustom: true)
        expect(await bg.updateFilterLists([filter, inline]), "seed")
        let dlBase = bg.getFilterLists()
        var downloaded = dlBase; downloaded[0].version = "downloaded"
        expect(await bg.updateFilterMetadata(downloaded, baseline: dlBase), "first meta save")

        let editor = makeManager(root: root); await editor.loadData()
        var edited = editor.getFilterLists()
        edited[0].category = .privacy; edited[1].category = .annoyances
        edited[0].name = "My title"; edited[0].hasUserProvidedName = true
        edited[0].isSelected = false; edited[0].excludedSites = ["example.com"]; edited[0].selectedSites = ["selected.example"]; edited[0].updatesAutomatically = false
        edited[1].version = "v2-foreground"; edited[1].sourceRuleCount = 200; edited[1].uniqueRuleCount = 150
        let inserted = FilterList(name: "Added", url: URL(string: "https://example.com/new.txt")!, category: .security, isCustom: true)
        edited.append(inserted)
        expect(await editor.updateFilterLists(edited), "user edits")

        _ = await bg.setBlockedRequestCountEnabled(true)
        expect(bg.getFilterLists()[0].category == .privacy, "bg baseline refreshed")
        let admBase = downloaded; downloaded[0].uniqueRuleCount = 7
        expect(await bg.updateFilterMetadata(downloaded, baseline: admBase), "second meta save")

        let r = makeManager(root: root); await r.loadData()
        let res = r.getFilterLists().first { $0.id == filter.id }!
        let fg = r.getFilterLists().first { $0.id == inlineID }!
        expect(res.category == .privacy && res.name == "My title" && res.hasUserProvidedName && !res.isSelected && !res.updatesAutomatically
               && res.excludedSites == ["example.com"] && res.selectedSites == ["selected.example"] && res.version == "downloaded" && res.uniqueRuleCount == 7, "bg meta preserves user config")
        expect(fg.version == "v2-foreground" && fg.sourceRuleCount == 200 && fg.uniqueRuleCount == 150 && fg.category == .annoyances
               && r.getFilterLists().contains { $0.id == inserted.id }, "preserves foreground Get & concurrent additions")

        let downloadedSnap = downloaded
        var concurrentEdit = r.getFilterLists(); concurrentEdit[0].category = .security
        let editSnap = concurrentEdit
        async let s1 = bg.updateFilterMetadata(downloadedSnap, baseline: admBase)
        async let s2 = r.updateFilterLists(editSnap)
        let (ok1, ok2) = await (s1, s2); expect(ok1 && ok2, "concurrent saves")
        await r.refreshFromDiskIfModified(forceRead: true)
        expect(r.getFilterLists().first { $0.id == filter.id }?.category == .security, "category survives race")

        var retargeted = r.getFilterLists()
        retargeted[0].url = URL(string: "https://example.com/replacement.txt")!; retargeted[0].version = "replacement"
        let rSaved = await r.updateFilterLists(retargeted)
        let bgSaved = await bg.updateFilterMetadata(downloadedSnap, baseline: admBase)
        expect(rSaved && bgSaved, "retarget")
        await r.refreshFromDiskIfModified(forceRead: true)
        expect(r.getFilterLists().first { $0.id == filter.id }?.version == "replacement", "metadata requires matching URL")

        await r.removeFilterList(withId: filter.id)
        expect(await bg.updateFilterMetadata(downloaded, baseline: admBase), "meta after delete")
        await r.refreshFromDiskIfModified(forceRead: true)
        expect(!r.getFilterLists().contains { $0.id == filter.id }, "metadata must not resurrect deleted list")
    }

    private static func testUnchangedMetadataPreservesForegroundDownload(root: URL) async {
        let bg = makeManager(root: root); await bg.loadData()
        var old = FilterList(name: "Untouched", url: URL(string: "https://example.com/untouched.txt")!, category: .ads, isCustom: true, isSelected: true)
        old.version = "v1"; old.sourceRuleCount = 100; old.uniqueRuleCount = 90
        await bg.updateFilterLists([old])
        let base = bg.getFilterLists()
        let fg = makeManager(root: root); await fg.loadData()
        var dl = fg.getFilterLists()
        dl[0].version = "v2"; dl[0].sourceRuleCount = 200; dl[0].uniqueRuleCount = 150; dl[0].lastUpdated = Date(timeIntervalSince1970: 2_000)
        await fg.updateFilterLists(dl)
        let expected = fg.getFilterLists()[0]

        _ = await bg.setBlockedRequestCountEnabled(true)
        expect(await bg.updateFilterMetadata(base, baseline: base), "unchanged meta save")
        await fg.refreshFromDiskIfModified(forceRead: true)
        expect(fg.getFilterLists()[0] == expected, "unchanged row preserves newer foreground download")

        var admitted = base; admitted[0].uniqueRuleCount = 80
        _ = await bg.updateFilterMetadata(admitted, baseline: base)
        await fg.refreshFromDiskIfModified(forceRead: true)
        let res = fg.getFilterLists()[0]
        expect(res.version == "v2" && res.sourceRuleCount == 200 && res.uniqueRuleCount == 80 && res.lastUpdated == expected.lastUpdated, "admission changes only uniqueRuleCount")
    }

    private static func testSourceTimestampOwnership(root: URL) async {
        let m = makeManager(root: root); await m.loadData()
        var seed = FilterList(name: "Unversioned", url: URL(string: "https://example.com/unversioned.txt")!, category: .custom, isCustom: true)
        seed.sourceRuleCount = 10; seed.lastUpdated = Date(timeIntervalSince1970: 1_000)
        await m.updateFilterLists([seed])
        let base = m.getFilterLists()
        var fetched = base; let fetchedAt = Date(timeIntervalSince1970: 1_600); fetched[0].lastUpdated = fetchedAt
        expect(await m.updateFilterMetadata(fetched, baseline: base) && m.getFilterLists()[0].lastUpdated == fetchedAt, "fetch timestamp recorded")
        let hydBase = m.getFilterLists(); var hyd = hydBase; hyd[0].sourceRuleCount = 11
        expect(await m.updateFilterMetadata(hyd, baseline: hydBase), "hydration persists")
        var cfg = m.getFilterLists(); cfg[0].isSelected = true; cfg[0].updatesAutomatically = false; cfg[0].lastUpdated = nil
        expect(await m.updateFilterLists(cfg), "config with nil date persists")
        let r = makeManager(root: root); await r.loadData()
        expect(r.getFilterLists()[0].sourceRuleCount == 11 && r.getFilterLists()[0].lastUpdated == fetchedAt, "timestamp preserved across restart")
    }

    private static func testInlineFilterSelection(root: URL) async {
        let id = UUID(), url = URL(string: "wblock://userlist/\(id.uuidString)")!
        var filter = FilterList(id: id, name: "User Rules", url: url, category: .custom, isCustom: true, isSelected: true)
        var m = makeManager(root: root); await m.loadData()
        for selected in [true, false, true] {
            filter.isSelected = selected
            expect(await m.updateFilterLists([filter]), "save inline")
            m = makeManager(root: root); await m.loadData()
            let loaded = m.getFilterLists().first { $0.id == id }!
            expect(loaded.url == url && loaded.isInlineUserList && loaded.isSelected == selected, "inline reload")
            let rebased = FilterSelectionRebaser.rebaseSelection(snapshot: [filter], latestPersisted: [loaded])
            let rebasedSaved = await m.updateFilterLists(rebased)
            expect(rebased[0].isSelected == selected && rebasedSaved, "rebased inline")
        }

        // Legacy placeholder recovery
        var comps = URLComponents(); comps.scheme = "wblock-invalid-filter"; comps.path = "unavailable"
        comps.queryItems = [URLQueryItem(name: "source", value: url.absoluteString)]
        filter.url = comps.url!; filter.isCustom = false; filter.category = .ads; filter.description = ""; filter.isSelected = true
        expect(await m.updateFilterLists([filter]), "legacy enabled")
        m = makeManager(root: root); await m.loadData()
        let recOn = m.getFilterLists().first { $0.id == id }!
        expect(recOn.url == url && recOn.isInlineUserList && recOn.isCustom && recOn.isSelected, "recover enabled placeholder")

        filter.isSelected = false; expect(await m.updateFilterLists([filter]), "legacy disabled")
        let file = root.appendingPathComponent("wblock_data.pb")
        let bytes = try! Data(contentsOf: file); try! (bytes + bytes).write(to: file, options: .atomic)
        m = makeManager(root: root); await m.loadData()
        let recOff = m.getFilterLists().first { $0.id == id }!
        expect(m.getFilterLists().count == 1 && recOff.url == url && recOff.isInlineUserList && recOff.isCustom && !recOff.isSelected, "dedup & recover disabled placeholder")

        var builtIn = FilterList(name: "Built-in", url: URL(string: "https://example.com/builtin.txt")!, category: .custom)
        expect(await m.updateFilterLists([filter, builtIn]), "category move")
        m = makeManager(root: root); await m.loadData()
        let moved = m.getFilterLists().first { $0.id == builtIn.id }!
        expect(moved.category == .custom && !moved.isCustom, "custom placement keeps built-in ownership")
        for (only, selected) in [(true, [String]()), (true, ["example.com"]), (false, ["example.com"]), (false, [])] {
            builtIn.selectedSites = selected; builtIn.onlySelectedSites = only
            expect(await m.updateFilterLists([filter, builtIn]), "save site mode")
            m = makeManager(root: root); await m.loadData()
            let loaded = m.getFilterLists().first { $0.id == builtIn.id }
            expect(loaded?.selectedSites == selected && loaded?.onlySelectedSites == only, "site mode persists (#1035)")
        }
        for bad in ["", "not a URL", "https:///", "ftp://example.com/filter.txt", "wblock://other/123"] {
            let r = PersistedFilterURL.resolve(bad)
            expect(!r.isUsable && !PersistedFilterURL.resolve(r.url.absoluteString).isUsable, "bad URL disabled \(bad)")
        }
        for good in ["https://example.com/filter.txt", "http://example.com/filter.txt", "file:///tmp/rules.txt", "WBLOCK://USERLIST/\(id.uuidString)"] {
            expect(PersistedFilterURL.resolve(good).isUsable, "good URL usable \(good)")
        }
    }

    private static func testMissingMainAndScriptTimestamp(root: URL) async {
        let first = makeManager(root: root); await first.loadData()
        await first.setSelectedBlockingLevel("recover-me"); _ = await first.saveDataImmediately()
        await first.setSelectedBlockingLevel("newer"); _ = await first.saveDataImmediately()
        let main = root.appendingPathComponent("wblock_data.pb"), backup = root.appendingPathComponent("wblock_data_backup.pb")
        let knownGood = try! Data(contentsOf: backup)
        try! Data([0xff, 0x00, 0xff]).write(to: main, options: .atomic)
        try! FileManager.default.moveItem(at: main, to: main.appendingPathExtension("corrupt"))
        let r = makeManager(root: root); await r.loadData()
        expect(r.selectedBlockingLevel == "recover-me" && (try! Data(contentsOf: backup)) == knownGood, "missing main recovers backup")

        try! Data().write(to: main, options: .atomic)
        let z = makeManager(root: root); await z.loadData()
        expect(z.selectedBlockingLevel == "recover-me" && !z.didRecoverToDefaultData, "zero-byte main recovers backup")

        var script = UserScript(name: "Dated", url: URL(string: "https://example.com/dated.user.js"))
        script.lastUpdated = Date()
        expect(await r.updateUserScripts([script]) && r.getUserScripts().first { $0.id == script.id }?.lastUpdated != nil, "script lastUpdated persists")
    }

    private static func testUserScriptMetadataOverrides(root: URL) async {
        let first = makeManager(root: root); await first.loadData()
        var script = UserScript(name: "Meta", url: URL(string: "https://example.com/metadata.user.js"))
        script.metadataAuthorOverride = "Local author"; script.metadataHomepageOverride = "https://example.com/local-home"
        script.author = script.metadataAuthorOverride; script.homepage = script.metadataHomepageOverride
        expect(await first.updateUserScripts([script]), "update meta overrides")
        let u = makeManager(root: root); await u.loadData()
        let l = u.getUserScripts().first { $0.id == script.id }!
        expect(l.metadataAuthorOverride == "Local author" && l.author == "Local author" && l.metadataHomepageOverride == "https://example.com/local-home" && l.homepage == "https://example.com/local-home", "update overrides survive")

        script.metadataAuthorOverride = "Replacement author"; script.metadataHomepageOverride = "https://example.com/replacement-home"
        script.author = script.metadataAuthorOverride; script.homepage = script.metadataHomepageOverride
        expect(await u.replaceUserScripts([script]), "replace meta overrides")
        let r = makeManager(root: root); await r.loadData()
        let rep = r.getUserScripts().first { $0.id == script.id }!
        expect(rep.metadataAuthorOverride == "Replacement author" && rep.metadataHomepageOverride == "https://example.com/replacement-home", "replace overrides survive")

        let builtIn = UserScript(name: "Return YouTube Dislike", url: URL(string: "https://raw.githubusercontent.com/Anarios/return-youtube-dislike/main/Extensions/UserScript/Return%20Youtube%20Dislike.user.js"))
        _ = await r.updateUserScripts([builtIn])
        let rel = makeManager(root: root); await rel.loadData()
        let cred = rel.getUserScripts().first { $0.id == builtIn.id }!
        expect(cred.author == "Anarios & JRWR" && cred.homepage == "https://www.returnyoutubedislike.com/", "built-in credits survive reload (#1106)")
    }

    private static func testSelectedSites(root: URL) async {
        let first = makeManager(root: root); await first.loadData()
        let script = UserScript(name: "Selected", url: URL(string: "https://example.com/test.user.js")), id = script.id.uuidString
        _ = await first.updateUserScripts([script])
        expect(first.userScriptSiteAccess(forScriptID: id).allows(host: "any.example"), "unrestricted default")
        let empty = UserScriptSiteAccess(onlySelectedSites: true)
        _ = await first.setUserScriptSiteAccess(empty, forScriptID: id)
        let second = makeManager(root: root); await second.loadData()
        expect(second.getUserScriptAllowedHosts()[id] == [] && !second.userScriptSiteAccess(forScriptID: id).allows(host: "example.com"), "empty allowlist persists")

        let selected = UserScriptSiteAccess(onlySelectedSites: true, hosts: ["https://Example.COM/path", "example.com"])
        expect(selected.hosts == ["example.com"] && selected.allows(host: "news.example.com") && !selected.allows(host: "notexample.com")
               && !selected.allows(host: "example.com.evil.test") && !selected.allows(host: "example.com", excludedHosts: ["example.com"])
               && !selected.allows(host: "") && selected.intersecting(empty) == empty, "site access matching")

        let base = second.getUserScriptAllowedHosts()
        _ = await second.setUserScriptSiteAccess(selected, forScriptID: id)
        _ = await first.applyCloudUserScriptSiteAccess(desired: [id: .init()], baseline: base)
        await first.loadData()
        expect(first.userScriptSiteAccess(forScriptID: id) == selected, "stale cloud cannot overwrite")
        _ = await first.applyCloudUserScriptSiteAccess(desired: [:], baseline: first.getUserScriptAllowedHosts())
        expect(first.userScriptSiteAccess(forScriptID: id) == selected, "legacy cloud keeps restriction")
        _ = await first.applyCloudUserScriptSiteAccess(desired: [id: empty], baseline: first.getUserScriptAllowedHosts())
        expect(first.userScriptSiteAccess(forScriptID: id) == empty, "explicit empty authoritative")
        _ = await first.applyCloudUserScriptSiteAccess(desired: [id: .init()], baseline: first.getUserScriptAllowedHosts())
        expect(first.getUserScriptAllowedHosts()[id] == nil, "explicit all-sites clears restriction")
        _ = await first.setUserScriptSiteAccess(selected, forScriptID: id)
        await first.removeUserScript(withId: script.id)
        expect(first.getUserScriptAllowedHosts()[id] == nil, "delete removes site access")
    }

    private static func testConditionalCloudDisabledHosts(root: URL) async {
        let first = makeManager(root: root); await first.loadData()
        let sChanged = UserScript(name: "Changed", url: URL(string: "https://example.com/c.user.js"))
        let sUnchanged = UserScript(name: "Unchanged", url: URL(string: "https://example.com/u.user.js"))
        let sDeleted = UserScript(name: "Deleted", url: URL(string: "https://example.com/d.user.js"))
        expect(await first.updateUserScripts([sChanged, sUnchanged, sDeleted]), "seed scripts")
        let cID = sChanged.id.uuidString, uID = sUnchanged.id.uuidString, dID = sDeleted.id.uuidString
        let base = [cID: ["baseline-changed.example"], uID: ["baseline-unchanged.example"]]
        await first.setAllUserScriptDisabledHosts(base)

        let second = makeManager(root: root); await second.loadData()
        await second.setUserScriptDisabledHosts(["popup-newer.example"], forScriptID: cID)
        await second.removeUserScript(withId: sDeleted.id)
        await second.setUserScriptDisabledHosts(["unrelated.example"], forScriptID: "unrelated-key")

        expect(await first.applyCloudUserScriptDisabledHosts(
            desired: [cID: ["remote-lose.example"], uID: ["remote-applied.example"], dID: ["no-resurrect.example"]],
            baseline: base), "cloud apply")
        let v = makeManager(root: root); await v.loadData()
        let final = v.getUserScriptDisabledHosts()
        expect(final[cID] == ["popup-newer.example"] && final[uID] == ["remote-applied.example"]
               && final[dID] == nil && final["unrelated-key"] == ["unrelated.example"], "conditional merge")
        expect(await v.applyCloudUserScriptDisabledHosts(desired: [uID: []], baseline: final) && v.getUserScriptDisabledHosts()[uID] == nil, "explicit empty clears")
    }

    private static func testCorruptMainWithoutBackup(root: URL) async {
        let m = makeManager(root: root); await m.loadData()
        let dataURL = root.appendingPathComponent("wblock_data.pb"), backupURL = root.appendingPathComponent("wblock_data_backup.pb")
        try! FileManager.default.removeItem(at: backupURL)
        let corrupt = Data([0xff, 0x01, 0xff]); try! corrupt.write(to: dataURL, options: .atomic)
        await m.loadData()
        expect((try! Data(contentsOf: dataURL)) != corrupt && FileManager.default.fileExists(atPath: backupURL.path), "fallback repairs and seeds backup")
        let r = makeManager(root: root); await r.loadData()
        expect(r.selectedBlockingLevel == "recommended", "fallback survives restart")
    }

    private static func testCorruptionRecovery(root: URL) async {
        let m = makeManager(root: root); await m.loadData()
        await m.setSelectedBlockingLevel("backup-level"); _ = await m.saveDataImmediately()
        let dataURL = root.appendingPathComponent("wblock_data.pb"), backupURL = root.appendingPathComponent("wblock_data_backup.pb")
        expect(FileManager.default.fileExists(atPath: dataURL.path) && FileManager.default.fileExists(atPath: backupURL.path), "main + backup created")
        await m.setSelectedBlockingLevel("newer-level"); expect(await m.saveDataImmediately(), "save newer")
        let corrupt = Data([0xff, 0x00, 0xff]), goodBackup = try! Data(contentsOf: backupURL)
        try! corrupt.write(to: dataURL, options: .atomic)

        try! FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: backupURL.path)
        await m.loadData()
        expect((try! Data(contentsOf: dataURL)) == corrupt, "unreadable backup leaves main for retry")
        try! FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        expect((try! Data(contentsOf: backupURL)) == goodBackup, "backup untouched")

        await m.loadData(); expect(m.selectedBlockingLevel == "backup-level", "recovers backup")
        await m.setSelectedBlockingLevel("after-recovery"); expect(await m.saveDataImmediately(), "writable after recovery")
        let r = makeManager(root: root); await r.loadData()
        expect(r.selectedBlockingLevel == "after-recovery", "survives restart")
    }

    private static func testMidSessionCorruptionHealsOnNextSave(root: URL) async {
        let m = makeManager(root: root); await m.loadData()
        await m.setSelectedBlockingLevel("before-corruption"); expect(await m.saveDataImmediately(), "initial save")
        let dataURL = root.appendingPathComponent("wblock_data.pb")
        try! Data([0xff, 0x00, 0xff]).write(to: dataURL, options: .atomic)
        await m.setSelectedBlockingLevel("after-corruption")
        expect(await m.saveDataImmediately() && FileManager.default.fileExists(atPath: dataURL.appendingPathExtension("corrupt").path), "heals & quarantines")
        expect(try! FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }.isEmpty, "no .tmp leftovers")
        let r = makeManager(root: root); await r.loadData()
        expect(r.selectedBlockingLevel == "after-corruption", "healed state survives")
    }

    private static func testInitialization(root: URL) async {
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try! FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        let failing = makeManager(root: root); await failing.loadData()
        expect(failing.lastError != nil && !FileManager.default.fileExists(atPath: root.appendingPathComponent("wblock_data.pb").path), "read-only init fails cleanly")
        try! FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)

        let a = makeManager(root: root), b = makeManager(root: root)
        async let la: Void = a.loadData(); async let lb: Void = b.loadData(); _ = await (la, lb)
        expect(a.selectedBlockingLevel == b.selectedBlockingLevel, "concurrent init converges")
        await a.setSelectedBlockingLevel("canonical"); expect(await a.saveDataImmediately(), "writable")
        await b.loadData(); expect(b.selectedBlockingLevel == "canonical", "canonical persists")
    }

    private static func testThreeWayDeletionAndInsertion(root: URL) async {
        let seed = await openManager(root: root), base = FilterList(name: "Base", url: URL(string: "https://example.com/base.txt")!, category: .ads, isSelected: true)
        await seed.updateFilterLists([base])
        let del = await openManager(root: root), stale = await openManager(root: root)
        await del.removeFilterList(withId: base.id); stale.setUserScriptShowEnabledOnly(true); expect(await stale.saveDataImmediately(), "stale save")
        let v1 = await openManager(root: root); expect(v1.getFilterLists().isEmpty, "stale save does not resurrect deleted filter")

        await v1.updateFilterLists([base])
        let ins = await openManager(root: root), staleCol = await openManager(root: root)
        let extra = FilterList(name: "Concurrent", url: URL(string: "https://example.com/concurrent.txt")!, category: .privacy)
        await ins.updateFilterLists([base, extra]); await staleCol.updateFilterLists([base])
        expect(Set((await openManager(root: root)).getFilterLists().map(\.id)) == [base.id, extra.id], "stale collection preserves concurrent insert")

        let s1 = UserScript(name: "One", url: URL(string: "https://example.com/1.user.js")!, content: "// 1")
        let s2 = UserScript(name: "Two", url: URL(string: "https://example.com/2.user.js")!, content: "// 2")
        _ = await (await openManager(root: root)).updateUserScripts([s1, s2])
        let usDel = await openManager(root: root), usStale = await openManager(root: root)
        await usDel.removeUserScript(withId: s1.id); _ = await usStale.updateUserScripts([s1, s2]); _ = await usStale.updateUserScripts([s1, s2])
        expect((await openManager(root: root)).getUserScripts().map(\.id) == [s2.id], "repeated stale updateUserScripts must not resurrect deleted script")
    }

    private static func testLegacyBpcURLMigration(root: URL) async {
        let gitflic = URL(string: "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=bpc-paywall-filter.txt")!
        let custom = FilterList(name: "BPC", url: gitflic, category: .custom, isCustom: true, isSelected: true)
        let builtIn = FilterList(name: "Bypass Paywalls Clean Filter", url: gitflic, category: .annoyances)
        _ = await (await openManager(root: root)).updateFilterLists([custom, builtIn])
        let r = await openManager(root: root)
        expect(r.getFilterLists().first { $0.id == custom.id }?.url == gitflic && r.getFilterLists().first { $0.id == builtIn.id }?.url.host == "pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev", "BPC URL migration (#871)")
    }

    private static func testDebouncedEditSurvivesExternalWrite(root: URL) async {
        let app = await openManager(root: root), ext = await openManager(root: root)
        await app.setIsForeignFiltersExpanded(true); await ext.setZapperRules(forHost: "example.com", rules: ["#ad"]); await app.setIsBadgeCounterEnabled(true)
        expect(app.isForeignFiltersExpanded && app.getZapperRules(forHost: "example.com") == ["#ad"], "debounced edit merges with external write")
    }

    private static func testUpdateIntervalSurvivesOtherSaves(root: URL) async {
        // Another save is on its way to disk when the interval changes (#1259).
        let overlap = root.appendingPathComponent("overlap"), app = await openManager(root: overlap)
        let otherSave = Task { @MainActor in _ = await app.setBlockedRequestCountEnabled(true) }
        await Task.yield()
        await app.setAutoUpdateIntervalHours(168)
        expect(app.hasPendingSave, "quitting now must wait for the interval")
        await otherSave.value
        expect(app.autoUpdateIntervalHours == 168, "overlapping save keeps the new interval")
        _ = await app.saveDataImmediately()
        expect(!app.hasPendingSave, "an immediate save leaves nothing pending")
        let reopened = await openManager(root: overlap)
        expect(reopened.autoUpdateIntervalHours == 168 && reopened.isBlockedRequestCountEnabled, "both overlapping edits reach disk")

        // Two overlapping saves of one setting still end on the later value.
        let first = Task { @MainActor in _ = await app.setBlockedRequestCountEnabled(false) }
        await Task.yield()
        await app.setBlockedRequestCountEnabled(true); await first.value
        expect(app.isBlockedRequestCountEnabled, "the later of two overlapping saves wins")

        // A helper holding older data must not write the old interval back.
        let shared = root.appendingPathComponent("shared"), writer = await openManager(root: shared), helper = await openManager(root: shared)
        await writer.setAutoUpdateIntervalHours(168); _ = await writer.saveDataImmediately()
        _ = await helper.clearEmbeddedUserScriptContentIfPresent(); _ = await helper.saveDataImmediately()
        let final = await openManager(root: shared)
        expect(final.autoUpdateIntervalHours == 168, "a stale helper save keeps the new interval")
    }

    private static func testAutoUpdateCategorySeparationAndOptIn(root: URL) async {
        let m = await openManager(root: root)
        var filter = FilterList(name: "EasyList", url: URL(string: "https://example.com/easylist.txt")!, category: .ads, isSelected: true)
        await m.updateFilterLists([filter])
        expect(m.autoUpdateEnabled && m.autoUpdateFiltersEnabled && m.autoUpdateUserScriptsEnabled && m.isAutoUpdateScheduleActive, "defaults enabled")
        await m.setAutoUpdateCategories(filtersEnabled: false, userScriptsEnabled: true)
        expect(m.autoUpdateEnabled && !m.autoUpdateFiltersEnabled && m.autoUpdateUserScriptsEnabled, "filters off, scripts on")
        await m.setAutoUpdateCategories(filtersEnabled: false, userScriptsEnabled: false)
        expect(!m.autoUpdateEnabled && !m.isAutoUpdateScheduleActive, "both off deactivates schedule")
        filter.applyAutoUpdateToggle(true, categoryEnabled: false)
        expect(filter.updatesAutomatically && filter.autoUpdateOptIn, "per-filter opt-in")
        await m.updateFilterLists([filter]); _ = await m.saveDataImmediately()
        let r = await openManager(root: root), loaded = r.getFilterLists().first { $0.id == filter.id }!
        expect(loaded.updatesAutomatically && loaded.autoUpdateOptIn && !r.autoUpdateFiltersEnabled && r.hasOptedInAutoUpdateFilters && r.isAutoUpdateScheduleActive, "opt-in persists & activates schedule")
        await r.setAutoUpdateEnabled(true); expect(r.autoUpdateFiltersEnabled && r.autoUpdateUserScriptsEnabled, "master re-enables both")
    }

    // MARK: - Issue #508: Backup Matching, Import Identity, Oversized Import & Protobuf Round-Trip

    private static func testIssue508Contracts() throws {
        // Backup restore matching
        var stable = UserScript(name: "Display Override", content: "source"); stable.isLocal = true; stable.localImportIdentity = "file:/tmp/source.user.js"; stable.category = .custom
        var other = UserScript(name: "Display Override", content: "other"); other.isLocal = true; other.localImportIdentity = "file:/tmp/other.user.js"
        expect(UserScriptRestoreMatcher.matchingIndex(for: stable, in: [other, stable]) == 1, "prefers stable identity over display name")
        var leg1 = UserScript(name: "Dup", content: "1"); leg1.isLocal = true
        var leg2 = UserScript(name: "Dup", content: "2"); leg2.isLocal = true
        var legB = UserScript(name: "Dup", content: "b"); legB.isLocal = true
        expect(UserScriptRestoreMatcher.matchingIndex(for: legB, in: [leg1, leg2]) == nil, "ambiguous legacy names do not cross-apply")
        var remote = UserScript(name: "Display Override", url: URL(string: "https://example.com/script.user.js"), content: "remote"); remote.isLocal = false
        expect(UserScriptRestoreMatcher.matchingIndex(for: remote, in: [stable]) == nil, "remote never matches local")

        // Local import identity
        let source = "// ==UserScript==\n// @name Source Name\n// @match https://example.com/*\n// ==/UserScript==\nconsole.log('source');"
        let identity = UserScriptImportIdentity.forContent(source)
        var imported = UserScript(name: "Display Override", content: source); imported.isLocal = true; imported.localImportIdentity = identity; imported.description = "Preserved"; imported.category = .custom
        expect(UserScript.matchesLocalImport(existing: imported, stableIdentity: identity, canonicalName: "Source Name"), "display-name override matches by identity")
        var legacy = UserScript(name: "Legacy Name", content: source); legacy.isLocal = true
        expect(UserScript.matchesLocalImport(existing: legacy, stableIdentity: identity, canonicalName: "Legacy Name"), "legacy name fallback")
        var remoteSame = UserScript(name: "Display Override", url: URL(string: "https://remote.example/script.js"), content: source); remoteSame.isLocal = false; remoteSame.localImportIdentity = identity
        expect(!UserScript.matchesLocalImport(existing: remoteSame, stableIdentity: identity, canonicalName: remoteSame.name), "remote not conflated")
        expect(!UserScript.matchesLocalImport(existing: other, stableIdentity: identity, canonicalName: other.name), "distinct stable imports share name safely")
        expect(UserScript.matchesLocalImport(existing: other, stableIdentity: "   ", canonicalName: other.name), "blank identity falls back to name")

        // Oversized local import rejected before read
        let oversizedURL = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-508-oversized-\(UUID()).user.js")
        defer { try? FileManager.default.removeItem(at: oversizedURL) }
        try Data(repeating: 0x20, count: UserScriptImportLimits.maximumSourceFileBytes + 1).write(to: oversizedURL)
        do { _ = try UserScriptManager.stageUserScriptImport(fromLocalFile: oversizedURL); expect(false, "oversized accepted") }
        catch UserScriptImportError.fileTooLarge {}

        // Protobuf additive field round-trip
        var msg = Wblock_Data_UserScriptData()
        msg.id = UUID().uuidString; msg.name = "Display Override"; msg.isLocal = true; msg.category = .custom; msg.localImportIdentity = "file:/tmp/example.user.js"
        let dec = try Wblock_Data_UserScriptData(serializedBytes: msg.serializedData())
        expect(dec.id == msg.id && dec.name == msg.name && dec.isLocal && dec.category == .custom && dec.hasLocalImportIdentity && dec.localImportIdentity == msg.localImportIdentity, "userscript pb round-trip")

        var fl = Wblock_Data_FilterListData()
        fl.id = UUID().uuidString; fl.name = "Manual"; fl.url = "https://example.com/f.txt"; fl.category = .custom; fl.userProvidedName = true; fl.userProvidedDescription = true
        let decFl = try Wblock_Data_FilterListData(serializedBytes: fl.serializedData())
        expect(decFl.userProvidedName && decFl.userProvidedDescription && decFl.hasUserProvidedName && decFl.hasUserProvidedDescription, "filter pb flags round-trip")

        var legFl = Wblock_Data_FilterListData(); legFl.id = UUID().uuidString; legFl.name = "Legacy"; legFl.url = "https://example.com/l.txt"; legFl.category = .custom
        let decLegFl = try Wblock_Data_FilterListData(serializedBytes: legFl.serializedData())
        expect(!decLegFl.hasUserProvidedName && !decLegFl.hasUserProvidedDescription, "legacy filter pb unset")

        var legUs = Wblock_Data_UserScriptData(); legUs.id = UUID().uuidString; legUs.name = "Legacy"; legUs.isLocal = true; legUs.category = .unspecified
        let decLegUs = try Wblock_Data_UserScriptData(serializedBytes: legUs.serializedData())
        expect(!decLegUs.hasLocalImportIdentity && decLegUs.category == .unspecified, "legacy userscript pb unset")
    }

    // MARK: - Stable Record Identifiers

    private static func testStableRecordIdentifiers() {
        let valid = UUID()
        expect(StableRecordIdentifier.uuid(rawValue: valid.uuidString.lowercased(), namespace: "filter", source: "anything") == valid, "valid UUID preserved")
        for raw in ["", "corrupt", "not-a-uuid", "0000"] {
            let repaired = StableRecordIdentifier.uuid(rawValue: raw, namespace: "filter", source: "https://example.com/a.txt")
            for _ in 0..<20 {
                expect(StableRecordIdentifier.uuid(rawValue: raw, namespace: "filter", source: "https://example.com/a.txt") == repaired, "deterministic repair")
            }
            expect(StableRecordIdentifier.uuid(rawValue: raw, namespace: "script", source: "https://example.com/a.txt") != repaired, "namespace separation")
            expect(StableRecordIdentifier.uuid(rawValue: raw, namespace: "filter", source: "https://example.com/b.txt") != repaired, "source separation")
            expect(StableRecordIdentifier.uuid(rawValue: repaired.uuidString, namespace: "filter", source: "changed") == repaired, "idempotent once repaired")
        }
    }

    // MARK: - UserScript Persistence Race Contracts

    private static func testUserScriptPersistenceRaces() {
        func rec(_ id: String, _ enabled: Bool, _ name: String, url: String = "", isLocal: Bool = false) -> Wblock_Data_UserScriptData {
            var v = Wblock_Data_UserScriptData()
            v.id = id; v.isEnabled = enabled; v.name = name; v.url = url; v.isLocal = isLocal
            return v
        }
        let a = rec("A", false, "old A"), b = rec("B", true, "old B"), c = rec("C", true, "external C")
        let staleMeta = rec("A", true, "new A metadata")
        let merged = UserScriptPersistence.merge(persisted: [a, b, c], incoming: [staleMeta], explicitEnabledStates: [:])
        expect(merged.map(\.id) == ["A", "B", "C"] && merged[0].isEnabled == false && merged[0].name == "new A metadata" && merged[2].name == "external C", "ID merge preserves external & enabled")
        expect(UserScriptPersistence.merge(persisted: merged, incoming: [staleMeta], explicitEnabledStates: ["A": true])[0].isEnabled == true, "explicit enable rebases")
        expect(UserScriptPersistence.merge(persisted: [b], incoming: [a, b], allowedInsertIDs: []).map(\.id) == ["B"], "no resurrection")
        expect(UserScriptPersistence.merge(persisted: [b], incoming: [a], allowedInsertIDs: ["A"]).map(\.id) == ["B", "A"], "explicit insert")

        let disabledB = rec("B", false, "old B")
        let rebased = UserScriptPersistence.rebase(persisted: [b], incoming: [a, disabledB, c], baseline: [a, b])
        expect(rebased.map(\.id) == ["B", "C"] && rebased[0].isEnabled == false, "stale snapshot rebase")

        let remoteX = "https://example.com/scripts/x.user.js"
        let persistedRemote = rec("remote-A", false, "persisted X", url: "HTTPS://EXAMPLE.COM:443/scripts/x.user.js#old")
        let concurrentRemote = rec("remote-B", true, "incoming X", url: remoteX)
        let unrelatedRemote = rec("remote-C", true, "incoming Y", url: "https://example.com/scripts/y.user.js")
        let localSameURL = rec("local-D", true, "local X", url: remoteX, isLocal: true)
        let emptyRemote = rec("empty-E", true, "empty remote")
        let race = UserScriptPersistence.merge(persisted: [persistedRemote], incoming: [concurrentRemote, unrelatedRemote, localSameURL, emptyRemote], allowedInsertIDs: ["remote-B", "remote-C", "local-D", "empty-E"])
        expect(race.map(\.id) == ["remote-A", "remote-C", "local-D", "empty-E"] && race[0].name == "incoming X" && !race[0].isEnabled, "same-remote-URL race retains persisted ID")
        expect(UserScriptPersistence.merge(persisted: [persistedRemote], incoming: [concurrentRemote], allowedInsertIDs: []) == [persistedRemote], "stale remote respects deletion")

        let repeated = [a, b, staleMeta, staleMeta]
        let repaired = UserScriptPersistence.uniqueRecords(repeated)
        expect(repaired == [staleMeta, b] && UserScriptPersistence.uniqueRecords(repaired) == repaired
               && UserScriptPersistence.replace(with: repeated) == repaired && UserScriptPersistence.merge(persisted: repeated, incoming: []) == repaired, "repeated UUID repair")
        expect(UserScriptPersistence.uniqueRecords([a, rec("local-2", true, a.name, isLocal: true)]).count == 2, "distinct imports not collapsed by name")
        expect(UserScriptPersistence.replace(with: [a, b]).map(\.id) == ["A", "B"], "authoritative replace")
    }
}
