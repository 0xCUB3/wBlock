import Foundation
import SwiftProtobuf
@testable import wBlockCoreService

// Consolidated Cloud Sync suite: custom filter reconciliation & inline reads,
// local/remote userscript reconciliation & policies, status policy, regex
// redirect policy/merge/notifications, and duplicate userscript resolution & repair.

private func expect(_ condition: Bool, _ message: String) { if !condition { fputs("FAIL: \(message)\n", stderr); exit(1) } }
private func makeRedirectRule(id: UUID = UUID(), pattern: String, replacement: String, excludePattern: String? = nil, isEnabled: Bool = true, isDocumentOnly: Bool = true) -> RegexRedirectPreference.Rule {
    .init(id: id, pattern: pattern, replacement: replacement, excludePattern: excludePattern, isEnabled: isEnabled, isDocumentOnly: isDocumentOnly)
}

@main
@MainActor
struct CloudSyncSuite {
    static func main() async throws {
        try await testCustomFilters()
        try testLocalUserScripts()
        testRemoteUserScripts()
        testStatusAndRegexRedirects()
        try await testUserScriptDuplicates()
        print("PASS: cloud sync suite (5 sections)")
    }

    // MARK: - 1. Custom Filters

    private static func testCustomFilters() async throws {
        let gitflic = "https://gitflic.ru/bpc.txt"
        let mirror = "https://r2.example/bpc.txt"
        let selection = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
            local: [], baseline: [], remote: [gitflic, "https://example.com/base.txt"],
            remoteKnown: [mirror, "https://example.com/base.txt"],
            remoteCustomURLs: [gitflic], canonicalize: { $0 == gitflic ? mirror : $0 }, olderVersionsReconcile: { _ in true }
        )
        expect(selection.selected == ["https://example.com/base.txt"] && !selection.known.contains(mirror), "pre-3.1.3 custom URL excluded from built-in selection (#871)")
        expect(CloudSyncCustomFilterReconciler.deletedURLsToMergeDuringUploadReconciliation(
            remoteDeletedURLs: [" https://example.com/list ", ""], localCustomURLs: ["https://example.com/list"]
        ).isEmpty, "whitespace-padded deleted URL matches local custom URL")

        expect(!CloudSyncCustomFilterReconciler.isImportable("https://curbengh.github.io/malware-filter/urlhaus-filter-vivaldi-online.txt", builtInURLs: [], canonicalize: { $0 }), "purged copy rejected")
        expect(!CloudSyncCustomFilterReconciler.isImportable("https://CURBENGH.github.io/malware-filter/urlhaus-filter-vivaldi-online.txt/#copy", builtInURLs: [], canonicalize: { $0 }), "purged copy variant rejected")
        expect(CloudSyncCustomFilterReconciler.isImportable("https://curbengh.github.io/malware-filter/other.txt", builtInURLs: [], canonicalize: { $0 }), "non-purged importable")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-cs-inline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let readable = dir.appendingPathComponent("list"), empty = dir.appendingPathComponent("empty"), invalid = dir.appendingPathComponent("invalid")
        try "||example.com^".write(to: readable, atomically: true, encoding: .utf8)
        try "".write(to: empty, atomically: true, encoding: .utf8)
        try Data([0xff]).write(to: invalid)
        expect(try await CloudSyncInlineFilterContents.read([("list", readable), ("empty", empty)]) == ["list": "||example.com^", "empty": ""], "inline filter reads")
        for file in [dir.appendingPathComponent("missing"), invalid] {
            do { _ = try await CloudSyncInlineFilterContents.read([("list", readable), ("failed", file)]); expect(false, "unreadable inline file must fail") } catch {}
        }
        // Inline write errors must propagate so sync never advances its base past a failed write.
        let written = dir.appendingPathComponent("written.txt")
        try CloudSyncInlineFilterContents.write("||written.example^", to: written)
        expect(try String(contentsOf: written, encoding: .utf8) == "||written.example^", "inline filter write succeeds")
        let unwritableDir = dir.appendingPathComponent("not-a-file")
        try FileManager.default.createDirectory(at: unwritableDir, withIntermediateDirectories: true)
        do { try CloudSyncInlineFilterContents.write("||fail.example^", to: unwritableDir); expect(false, "inline write failure must throw") } catch {}

        // Zapper reconciliation: live popup additions survive, rule-less disabled hosts re-enable,
        // and 3.x payloads preserve switch-only disabled hosts without stale-snapshot deletions.
        let zapperPlan = CloudSyncZapperReconciler.planApply(
            localRules: ["www.new.example": [".ad"], "gone.example": [".old"]],
            localDisabled: ["switch-only.example"],
            baselineRules: ["gone.example": [".old"]],
            baselineDisabled: ["switch-only.example"],
            remoteRules: ["remote.example": [".banner"]],
            remoteDisabled: [],
            isLegacyRemotePayload: false
        )
        expect(zapperPlan.rulesByHost == ["new.example": [".ad"], "remote.example": [".banner"]], "zapper merge keeps popup add and normalizes host")
        expect(zapperPlan.hostsToDelete == ["gone.example", "switch-only.example"], "only baseline-deleted or cleared live hosts deleted")
        expect(zapperPlan.disabledByHost?["switch-only.example"] == false && zapperPlan.disabledByHost?["new.example"] == false, "rule-less disabled host explicitly re-enabled")
        expect(zapperPlan.didMutateBlockingState, "zapper plan flags mutation")
        let legacyZapper = CloudSyncZapperReconciler.planApply(
            localRules: [:], localDisabled: ["switch-only.example"],
            baselineRules: [:], baselineDisabled: [],
            remoteRules: [:], remoteDisabled: [],
            isLegacyRemotePayload: true
        )
        expect(legacyZapper.hostsToDelete.isEmpty && legacyZapper.rulesByHost["switch-only.example"] == [] && legacyZapper.disabledByHost?["switch-only.example"] == true, "legacy 3.x payload preserves switch-only disabled host")
        expect(!legacyZapper.didMutateBlockingState, "unchanged legacy zapper plan reports no mutation")

        let reg118 = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/118_optimized.txt"
        let ep4 = "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easyprivacy.txt"
        let upgraded = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
            local: [ep4], baseline: [reg118], remote: [], remoteKnown: [ep4], remoteCustomURLs: [],
            canonicalize: { $0 == reg118 ? ep4 : $0 }, olderVersionsReconcile: { _ in false }
        )
        expect(upgraded.selected.isEmpty && upgraded.known == [ep4], "3.x baseline canonicalizes for 4.0 deselection")
        let adopted = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
            local: [], baseline: [], remote: [reg118], remoteKnown: [reg118], remoteCustomURLs: [],
            canonicalize: { $0 == reg118 ? ep4 : $0 }, olderVersionsReconcile: { _ in false }, adoptLegacyAddresses: true
        )
        expect(adopted.selected == [ep4] && adopted.known == [ep4], "fresh 4.0 adopts moved 3.x lists")

        // Mirror copies of built-in lists are refused by isImportable (ANT-2026-KYGS1H2N).
        let uBlockAds = "https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt"
        let uBlockAdsMirror = "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt"
        for copy in [uBlockAds, uBlockAdsMirror, uBlockAdsMirror + "/#copy"] {
            expect(!CloudSyncCustomFilterReconciler.isImportable(copy, builtInURLs: [uBlockAds], canonicalize: { $0 }), "mirror copy rejected: \(copy)")
        }
        expect(CloudSyncCustomFilterReconciler.isImportable(uBlockAdsMirror, builtInURLs: [], canonicalize: { $0 }), "mirror importable without built-in")
        expect(CloudSyncCustomFilterReconciler.isImportable("https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/other.txt", builtInURLs: [uBlockAds], canonicalize: { $0 }), "sibling on mirror host importable")

        // Custom list folded into built-in enters baseline so remote deselection holds (ANT-2026-0CJ80U89).
        let folded = CloudSyncCustomFilterReconciler.foldedBuiltInBaselineURLs(
            baselineSelectedCustomURLs: [uBlockAdsMirror], currentCustomURLs: [], currentDeletedURLs: [],
            remoteSelectedCustomURLs: [], builtInURLs: [URL(string: uBlockAds)!], canonicalize: { $0 }
        )
        expect(folded == [uBlockAds], "folded custom list included in built-in baseline")
        let afterFoldDeselect = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
            local: [uBlockAds], baseline: folded, remote: [], remoteKnown: [uBlockAds], remoteCustomURLs: [],
            canonicalize: { $0 }, olderVersionsReconcile: { _ in false }
        )
        expect(afterFoldDeselect.selected.isEmpty, "folded built-in honors remote deselection")
        expect(CloudSyncCustomFilterReconciler.foldedBuiltInBaselineURLs(
            baselineSelectedCustomURLs: [uBlockAdsMirror], currentCustomURLs: [], currentDeletedURLs: [uBlockAdsMirror],
            remoteSelectedCustomURLs: [], builtInURLs: [URL(string: uBlockAds)!], canonicalize: { $0 }
        ).isEmpty, "locally deleted custom copy excluded from folded baseline")
    }

    // MARK: - 2. Local UserScripts

    private static func testLocalUserScripts() throws {
        for access in [UserScriptSiteAccess(), .init(onlySelectedSites: true), .init(onlySelectedSites: true, hosts: ["example.com"])] {
            let rec = CloudSyncLocalUserScript(name: "Scope", content: "source", isEnabled: true, description: "desc", siteAccess: access)
            expect(try JSONDecoder().decode(CloudSyncLocalUserScript.self, from: JSONEncoder().encode(rec)) == rec, "siteAccess round-trip")
        }
        let legacy = try JSONDecoder().decode(CloudSyncLocalUserScript.self, from: Data(#"{"name":"Legacy Name","content":"source","isEnabled":true}"#.utf8))
        expect(legacy.description == nil && legacy.siteAccess == nil && legacy.category == nil && legacy.resolvedUpdatesAutomatically && legacy.resolvedCategory == .scripts, "legacy JSON defaults")

        var existing = UserScript(name: "Old", url: nil, content: "source"); existing.description = "old"
        for desc: String? in [nil, "", "new"] {
            let meta = CloudSyncLocalUserScriptReconciler.metadataOverrides(existing: existing, remote: .init(name: "Renamed", content: "source", isEnabled: true, description: desc))
            expect(meta.name == "Renamed" && meta.description == (desc ?? "old"), "metadata override \(String(describing: desc))")
        }

        func rec(_ id: String?, name: String = "Duplicate") -> CloudSyncLocalUserScript {
            .init(name: name, content: id ?? "source", isEnabled: true, localImportIdentity: id)
        }
        let a = rec("a"), b = rec("b"), named = rec(nil, name: "Legacy Name")
        expect(CloudSyncLocalUserScriptReconciler.normalizedName(" Legacy NAME ") == "legacy name", "normalized name")
        expect(CloudSyncLocalUserScriptReconciler.matches(existing: rec("  ", name: "Legacy Name"), remote: legacy), "blank identity matches legacy")
        for tombNames: Set<String> in [[], ["duplicate"], ["legacy name"]] {
            for tombIDs: Set<String> in [[], ["a"], ["b"]] {
                let candidates = [a, b, named]
                let expected = candidates.filter { r in r.localImportIdentity.map { !tombIDs.contains($0) } ?? !tombNames.contains("legacy name") }
                expect(CloudSyncLocalUserScriptReconciler.remoteScriptsAllowedAfterTombstones(candidates, deletedNames: tombNames, deletedIdentities: tombIDs) == expected, "tombstone filter")
                expect(CloudSyncLocalUserScriptReconciler.missingRemoteScriptsToRestore(remoteScripts: candidates, localScripts: [b], deletedNames: tombNames, deletedIdentities: tombIDs) == expected.filter { $0 != b }, "missing to restore")
            }
        }
        expect(CloudSyncLocalUserScriptReconciler.localScriptsNeverSyncedToUpload(localScripts: [a, b], remoteScripts: [b], deletedNames: [], deletedIdentities: [], lastSyncedNames: [], lastSyncedIdentities: []) == [a], "never synced upload")
        expect(CloudSyncLocalUserScriptReconciler.localScriptsToDeleteDuringRemoteApply(localScripts: [a, b], remoteScripts: [b], deletedNames: ["duplicate"], lastSyncedNames: ["duplicate"]).isEmpty, "identity protects from name tombstone")

        // Identity tombstone blocks matching legacy identity-less remote by content hash or deletedIdentityNames (ANT-2026-2JH0VFDU).
        let contentHashID = UserScriptImportIdentity.forContent(named.content)
        expect(CloudSyncLocalUserScriptReconciler.remoteScriptsAllowedAfterTombstones([named], deletedNames: [], deletedIdentities: [contentHashID]).isEmpty, "content identity tombstone blocks legacy remote")
        expect(CloudSyncLocalUserScriptReconciler.remoteScriptsAllowedAfterTombstones([named], deletedNames: [], deletedIdentities: ["file:/old.js"], deletedIdentityNames: ["legacy name"]).isEmpty, "deleted identity name blocks legacy remote")

        let suite = "CloudSyncSuite.LocalUserScript.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        expect(CloudSyncUserScriptEnabledStatePolicy.syncEnabled(in: defaults), "sync enabled default")
        for enabled in [true, false] {
            CloudSyncUserScriptEnabledStatePolicy.setSyncEnabled(enabled, in: defaults)
            expect(CloudSyncUserScriptEnabledStatePolicy.syncEnabled(in: UserDefaults(suiteName: suite)!) == enabled, "persist sync enabled")
        }
        for initial in [true, false] {
            var shared: [String: Bool] = [:]
            for v in [initial, !initial, initial] {
                expect(CloudSyncUserScriptEnabledStatePolicy.projectedState(localValue: v, key: "k", sharedValues: &shared) == initial, "projected keeps initial")
            }
            shared["k"] = !initial
            expect(CloudSyncUserScriptEnabledStatePolicy.projectedState(localValue: initial, key: "k", sharedValues: &shared) == !initial, "projected follows shared")
        }
        // Gaining an import identity inherits frozen local-name state instead of leaking local value (ANT-2026-STV0LFV8).
        var migratedShared = ["local-name:page helper": false]
        expect(!CloudSyncUserScriptEnabledStatePolicy.projectedState(
            localValue: true, key: "local-identity:content:abc", fallbackKey: "local-name:page helper", sharedValues: &migratedShared
        ) && migratedShared["local-identity:content:abc"] == false, "fallback key migrates frozen state on identity gain")
        expect(CloudSyncUserScriptEnabledStatePolicy.localKey(identity: " stable-id ", name: "Renamed") == "local-identity:stable-id", "local identity key")
        expect(CloudSyncUserScriptEnabledStatePolicy.localKey(identity: nil, name: " Legacy Name ") == "local-name:legacy name", "local legacy name key")
        expect(CloudSyncUserScriptEnabledStatePolicy.remoteKey("https://bundled.wblock.invalid/tube-cleaner.user.js") == "remote:https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/tube-cleaner/dist/tube-cleaner.user.js", "remote canonical key")
        expect(CloudSyncUserScriptEnabledStatePolicy.remoteKey("https://cdn.jsdelivr.net/npm/@filteringdev/tinyshield@latest/dist/grouped/example.user.js") == nil, "retired remote key nil")
    }

    // MARK: - 3. Remote UserScripts

    private static func testRemoteUserScripts() {
        let script = UserScript(name: "probe", url: URL(string: "https://example.com/probe.user.js"))
        for origin: UserScriptMutationOrigin in [.local, .remoteSync] {
            for isNew in [false, true] {
                let info = UserScriptManagerNotificationKey.userInfo(for: script, origin: origin, isNewAddition: isNew)
                expect(UserScriptManagerNotificationKey.identifiesLocalAddition(info) == (origin == .local && isNew), "notification key")
            }
        }
        expect(!UserScriptManagerNotificationKey.identifiesLocalAddition(nil) && !UserScriptManagerNotificationKey.identifiesLocalAddition([UserScriptManagerNotificationKey.isRemoteSync: false]), "incomplete notification info")

        for retired in [
            "https://cdn.jsdelivr.net/npm/@filteringdev/tinyshield@latest/dist/grouped/a/tinyShield-ar.user.js",
            "https://raw.githubusercontent.com/SysAdminDoc/YoutubeAdblock/main/YoutubeAdblock.user.js",
            "https://cdn.jsdelivr.net/gh/adamlui/youtube-classic/greasemonkey/youtube-classic.user.js",
            "https://cdn.jsdelivr.net/gh/adamlui/youtube-classic/dist/youtube-classic.user.js",
        ] {
            expect(CloudSyncRemoteUserScriptReconciler.normalizedURL(" \(retired) ").isEmpty && CloudSyncRemoteUserScriptReconciler.canonicalURL(retired) == nil, "retired remote \(retired)")
        }
        for live in [
            "https://codeberg.org/adamlui/youtube-classic/raw/branch/main/greasemonkey/youtube-classic.user.js",
            "https://scriptcat.org/scripts/code/6345/youtube-classic.user.js",
            "https://example.com/adamlui/youtube-classic/custom.user.js",
            "https://cdn.jsdelivr.net/npm/@filteringdev/tinyshield@latest/dist/tinyShield.user.js",
            "https://example.com/live.user.js",
        ] {
            expect(CloudSyncRemoteUserScriptReconciler.normalizedURL(" \(live) ") == live && CloudSyncRemoteUserScriptReconciler.canonicalURL(live)?.absoluteString == live, "live remote \(live)")
        }
        // Non-http(s) URLs must never be accepted as synced remote userscript sources (ANT-2026-M193PXA3).
        for unsafe in ["file:///etc/hosts", "FILE:///etc/hosts", "data:text/javascript,void%200", "ftp://example.com/live.user.js", "example.com/live.user.js"] {
            expect(CloudSyncRemoteUserScriptReconciler.canonicalURL(unsafe) == nil, "reject non-web URL: \(unsafe)")
        }
        expect(CloudSyncRemoteUserScriptReconciler.canonicalURL("HTTP://example.com/live.user.js")?.host == "example.com", "accept uppercase HTTP")

        // Pending additions older than a remote deletion do not override the deletion (ANT-2026-2QRGMSOE).
        let u = "https://example.com/tracker.user.js"
        let oldAdd = [u: CloudSyncRemoteUserScriptReconciler.makePendingAdditionToken(at: 100)]
        let newAdd = [u: CloudSyncRemoteUserScriptReconciler.makePendingAdditionToken(at: 300)]
        expect(CloudSyncRemoteUserScriptReconciler.activeLocallyAddedURLs(pendingAdditions: oldAdd, remoteDeletedTimes: [u: 200], remoteUpdatedAt: 200, hasSyncBase: false).isEmpty, "older offline add yields to newer remote delete")
        expect(CloudSyncRemoteUserScriptReconciler.activeLocallyAddedURLs(pendingAdditions: newAdd, remoteDeletedTimes: [u: 200], remoteUpdatedAt: 200, hasSyncBase: true) == [u], "newer re-add beats older remote delete")
        expect(CloudSyncRemoteUserScriptReconciler.activeLocallyAddedURLs(pendingAdditions: oldAdd, remoteDeletedTimes: nil, remoteUpdatedAt: 200, hasSyncBase: false).isEmpty, "no-base older add yields to remoteUpdatedAt")
        for name in ["tube-cleaner", "player-cleaner", "dark-reader"] {
            let old = "https://bundled.wblock.invalid/\(name).user.js"
            let canonical = "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/\(name)/dist/\(name).user.js"
            expect(CloudSyncRemoteUserScriptReconciler.normalizedURL(" \(old) ") == canonical && CloudSyncRemoteUserScriptReconciler.canonicalURL(old)?.absoluteString == canonical, "migrated \(name)")
            expect(CloudSyncRemoteUserScriptReconciler.deletedURLsToMergeDuringRemoteApply(remoteDeletedURLs: [old], remoteRemoteScriptURLs: [canonical], localRemoteScriptURLs: []).isEmpty, "canonical supersedes legacy tombstone")
        }
    }

    // MARK: - 4. Sync Status Policy & Regex Redirects

    private static func testStatusAndRegexRedirects() {
        var state = CloudSyncStatusState(); state.refreshFromDefaults(isCloudKitAvailable: true, isEnabled: true)
        expect(state.status == .on && !state.isSyncing && state.beginSync(phase: .uploading) && state.isSyncing && state.status == .uploading, "idle & upload")
        state.refreshFromDefaults(isCloudKitAvailable: true, isEnabled: true); state.finishSyncCycle()
        expect(!state.isSyncing && !state.status.isInFlight && state.status == .on, "unmarked cycle settles to .on")
        expect(state.beginSync(phase: .uploading), "second upload"); state.markUpToDate(); state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .upToDate, "marked upToDate stays")
        expect(state.beginSync(phase: .checking), "checking"); state.finishSyncCycle(); expect(!state.isSyncing && state.status == .on, "early checking exit -> .on")
        expect(state.beginSync(phase: .checking), "two-way"); state.setPhase(.downloading); expect(state.status == .downloading, "downloading"); state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .on, "diverged download -> .on")
        expect(state.beginSync(phase: .uploading), "failing upload"); state.markError(); state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .error, "error stays while enabled")
        expect(state.beginSync(phase: .downloading), "download then disable"); state.refreshFromDefaults(isCloudKitAvailable: true, isEnabled: false)
        expect(state.status == .off, "disabled mid-sync -> .off"); state.markError(); expect(state.status == .off, "error while off stays .off")
        state.finishSyncCycle(); expect(!state.isSyncing && state.status == .off, "finish while off stays .off")

        let suite = "CloudSyncSuite.RegexRedirect.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        expect(CloudSyncRegexRedirectPolicy.syncEnabled(in: defaults), "redirect sync defaults on")
        CloudSyncRegexRedirectPolicy.setSyncEnabled(false, in: defaults); expect(!CloudSyncRegexRedirectPolicy.syncEnabled(in: defaults), "persists false")
        CloudSyncRegexRedirectPolicy.setSyncEnabled(true, in: defaults); expect(CloudSyncRegexRedirectPolicy.syncEnabled(in: defaults), "persists true")

        let local = [makeRedirectRule(pattern: "^https://a\\.example/(.*)$", replacement: "https://b.example/$1")]
        let shared = [makeRedirectRule(pattern: "^https://c\\.example/(.*)$", replacement: "https://d.example/$1")]
        expect(CloudSyncRegexRedirectPolicy.projectedRules(syncEnabled: true, local: local, shared: shared) == local
               && CloudSyncRegexRedirectPolicy.projectedRules(syncEnabled: false, local: local, shared: shared) == shared
               && CloudSyncRegexRedirectPolicy.projectedRules(syncEnabled: false, local: local, shared: nil) == nil, "projectedRules")

        let rA = makeRedirectRule(pattern: "^https://a\\.example/(.*)$", replacement: "https://a2.example/$1")
        let rB = makeRedirectRule(pattern: "^https://b\\.example/(.*)$", replacement: "https://b2.example/$1")
        let rC = makeRedirectRule(pattern: "^https://c\\.example/(.*)$", replacement: "https://c2.example/$1")
        for (phone, tablet) in [([rA], []), ([], [rA])] {
            expect(CloudSyncRegexRedirectReconciler.merge(local: phone, baseline: nil, remote: tablet) == [rA], "empty first sync keeps other device rules")
        }
        var rAEdit = rA; rAEdit.isEnabled = false; var rBEdit = rB; rBEdit.excludePattern = "^https://b\\.example/login"
        let p0 = RegexRedirectPreference.presets[0].rule
        let presetRemote = makeRedirectRule(pattern: p0.pattern, replacement: p0.replacement, excludePattern: p0.excludePattern)
        let presetLocal = makeRedirectRule(pattern: p0.pattern, replacement: p0.replacement, excludePattern: p0.excludePattern)
        let rejoinBase = CloudSyncRegexRedirectPolicy.rejoinBaseline(savedBaseline: [rA, rB], local: [rA, rB, rC])
        expect(CloudSyncRegexRedirectReconciler.merge(local: [rA], baseline: nil, remote: [rB]) == [rB, rA]
               && CloudSyncRegexRedirectReconciler.merge(local: [rA], baseline: [rA], remote: nil) == [rA]
               && CloudSyncRegexRedirectReconciler.merge(local: [], baseline: [rA], remote: [rA]).isEmpty
               && CloudSyncPrivacyPolicy.mergeGPC(local: true, baseline: nil, remote: false)
               && CloudSyncPrivacyPolicy.mergeGPC(local: false, baseline: nil, remote: true)
               && !CloudSyncPrivacyPolicy.mergeGPC(local: true, baseline: true, remote: false)
               && CloudSyncRegexRedirectReconciler.merge(local: [rA, rB], baseline: [rA, rB], remote: [rA]) == [rA]
               && CloudSyncRegexRedirectReconciler.merge(local: [rA], baseline: [rA], remote: []).isEmpty
               && CloudSyncRegexRedirectReconciler.merge(local: [rAEdit, rB], baseline: [rA, rB], remote: [rA, rBEdit]) == [rAEdit, rBEdit]
               && CloudSyncRegexRedirectReconciler.merge(local: [rA, rB], baseline: [rA], remote: [rA, rC]) == [rA, rC, rB]
               && CloudSyncRegexRedirectReconciler.merge(local: [presetLocal, rB], baseline: [], remote: [presetRemote, rC]) == [presetRemote, rC, rB]
               && CloudSyncRegexRedirectReconciler.merge(local: [rAEdit], baseline: [rA], remote: []) == [rAEdit]
               && CloudSyncRegexRedirectReconciler.merge(local: [], baseline: [rB], remote: [rBEdit]) == [rBEdit]
               && CloudSyncRegexRedirectReconciler.merge(local: [rA, rB, rC], baseline: rejoinBase, remote: [rBEdit]) == [rBEdit, rC], "3-way redirect & GPC merge")

        var notified: [String] = []
        let obs = NotificationCenter.default.addObserver(forName: .regexRedirectRulesDidChange, object: nil, queue: nil) { if let g = $0.object as? String { notified.append(g) } }
        defer { NotificationCenter.default.removeObserver(obs) }
        RegexRedirectPreference.setRules([rA], groupIdentifier: suite)
        expect(notified == [suite] && RegexRedirectPreference.rules(groupIdentifier: suite) == [rA], "notification + round-trip")
    }

    // MARK: - 5. UserScript Duplicate Resolution & Protobuf Repair

    private static func testUserScriptDuplicates() async throws {
        func mk(_ ver: String, enabled: Bool = true, url: String? = nil, name: String = "Videos default at 2x speed") -> UserScript {
            var v = UserScript(name: name, url: url.flatMap(URL.init(string:)), content: "source")
            v.version = ver; v.isEnabled = enabled; v.isLocal = url == nil
            return v
        }
        let a = mk("1"), b = mk("2"), c = mk("3")
        for perm in [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]] {
            let pairs = UserScriptDuplicateResolver.removalPairs(in: perm)
            expect(pairs.count == 2 && Set(pairs.map(\.older.id)) == [a.id, b.id] && pairs.allSatisfy { $0.newer.id == c.id }, "newest survives regardless of order")
        }
        expect(UserScriptDuplicateResolver.removalPairs(in: [a, a, a]).isEmpty, "repeated UUID never removed")
        let off = mk("3", enabled: false)
        expect(UserScriptDuplicateResolver.removalPairs(in: [off, c]).first?.newer.id == c.id, "prefer enabled at equal version")
        expect(UserScriptDuplicateResolver.removalPairs(in: [a, c], protectedIDs: [a.id]).first?.newer.id == a.id, "retain built-in")

        let builtInAmp = mk("1", enabled: false, url: "https://userscripts.adtidy.org/release/disable-amp/1.0/disable-amp.user.js", name: "Disable AMP")
        let userAmpBeta = mk("2", enabled: true, url: "https://userscripts.adtidy.org/beta/disable-amp/1.0/disable-amp.user.js", name: "Disable AMP")
        let userAmpLocal = mk("2", enabled: true, url: nil, name: "Disable AMP")
        expect(UserScriptDuplicateResolver.removalPairs(in: [builtInAmp, userAmpBeta], protectedIDs: [builtInAmp.id]).isEmpty, "custom channel allowed alongside built-in")
        expect(UserScriptDuplicateResolver.removalPairs(in: [builtInAmp, userAmpLocal], protectedIDs: [builtInAmp.id]).isEmpty, "local allowed alongside built-in")

        let rA = mk("1", url: "https://example.com/a.user.js"), rB = mk("3", url: "https://example.com/a.user.js"), rC = mk("2", url: "https://example.com/c.user.js")
        let mixed = UserScriptDuplicateResolver.removalPairs(in: [rA, rB, rC])
        expect(mixed.count == 2 && mixed.allSatisfy { $0.newer.id == rB.id }, "mixed URL/name no cycle")
        let unrelated = mk("1", name: "Another script")
        expect(UserScriptDuplicateResolver.removalPairs(in: [a, unrelated]).isEmpty, "keep unrelated")

        var stable = a; stable.localImportIdentity = "file:kept"
        expect(!CloudSyncLocalUserScriptReconciler.shouldRecordDeletion(name: a.name, identity: "file:kept", survivingScripts: [stable]), "shared identity not tombstoned")
        expect(CloudSyncLocalUserScriptReconciler.shouldRecordDeletion(name: a.name, identity: "file:removed", survivingScripts: [stable]), "distinct removed tombstoned")
        expect(!CloudSyncLocalUserScriptReconciler.shouldRecordDeletion(name: "  " + a.name.uppercased(), identity: nil, survivingScripts: [a]), "legacy duplicate retains identity")
        expect(CloudSyncLocalUserScriptReconciler.shouldRecordDeletion(name: a.name, identity: nil, survivingScripts: []), "last legacy emits tombstone")

        // Persistence & corrupt duplicate UUID repair
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-dup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func store() -> ProtobufDataManager { ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: root) }

        let s1 = store(); await s1.loadData()
        expect(await s1.replaceUserScripts([a, b, c]), "seed store")
        await s1.setAllUserScriptDisabledHosts([a.id.uuidString: ["removed.example"], c.id.uuidString: ["kept.example"]])
        let stale = store(); await stale.loadData()
        let concurrent = store(); await concurrent.loadData()
        await concurrent.updateUserScript(unrelated)
        expect(await s1.removeDuplicateUserScripts(withIDs: [a.id, b.id]), "remove duplicates")
        await stale.updateUserScripts([a, b, c])

        let restarted = store(); await restarted.loadData()
        expect(Set(restarted.getUserScripts().map(\.id)) == [c.id, unrelated.id], "preserves concurrent insert; stale cannot resurrect")
        expect(restarted.getUserScriptDisabledHosts() == [c.id.uuidString: ["kept.example"]], "preserves survivor site state")
        expect(await restarted.replaceUserScripts([c, c, c]) && restarted.getUserScripts().count == 1, "replace repairs repeated UUIDs")

        let file = root.appendingPathComponent("wblock_data.pb")
        var raw = try Wblock_Data_AppData(serializedBytes: Data(contentsOf: file))
        var copy = raw.userScripts[0]; copy.id = copy.id.lowercased()
        raw.userScripts.append(copy); raw.userScripts.append(raw.userScripts[0])
        try raw.serializedData().write(to: file, options: .atomic)

        let repaired = store(); await repaired.loadData()
        expect(repaired.getUserScripts().map(\.id) == [c.id], "decode repairs case-variant duplicate UUIDs")
        expect(try Wblock_Data_AppData(serializedBytes: Data(contentsOf: file)).userScripts.count == 1, "repair written to disk")
        expect(repaired.getUserScriptDisabledHosts() == [c.id.uuidString: ["kept.example"]], "repair preserves site prefs")
    }
}
