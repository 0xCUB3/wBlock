import Foundation
@testable import wBlockCoreService

// wBlock 4 upgrade: a blocker cache AdGuard's converter left behind is never
// reused, every compiled output is one WebKit accepts, and a rule WebKit
// rejects costs only that rule.
@main
struct WbeUpgradeTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
            exit(1)
        }
    }

    static func main() async throws {
        // File-backed UpgradeStateStore gates background work until current signature applies.
        let gateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-upgrade-gate-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: gateURL) }
        check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: gateURL) != ContentBlockerService.upgradeSignature, "background work waits for the first apply")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        for stale in ["3.2.3|9", "\(version)|old|\(ContentBlockerService.compilerIdentity)",
                      "\(version)|\(ContentBlockerService.embeddedCompatibilityRulesVersion)|old"] {
            UpgradeStateStore.setLastAppliedUpgradeSignature(stale, storeURL: gateURL)
            check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: gateURL) != ContentBlockerService.upgradeSignature, "background work waits for the full upgrade signature: \(stale)")
        }
        UpgradeStateStore.setLastAppliedUpgradeSignature(ContentBlockerService.upgradeSignature, storeURL: gateURL)
        check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: gateURL) == ContentBlockerService.upgradeSignature, "background work resumes after this compiler has applied")

        // File-backed UpgradeStateStore persists without UserDefaults, migrates legacy keys once, and resets cleanly.
        let stateURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-upgrade-state-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: stateURL) }
        check(!UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL), "notice starts unseen")
        check(UpgradeStateStore.adGuardHandoverPending(legacyKey: "wBlock.adGuardHandoverPending.4", storeURL: stateURL) == nil, "handover starts unrecorded")
        let legacySuite = "wblock.upgrade-legacy.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(true, forKey: "wBlock.upgradeNotice.4.0")
        legacyDefaults.set("legacy-sig", forKey: SharedAutoUpdateManager.lastAppliedUpgradeSignatureKey)
        legacyDefaults.set(true, forKey: "wBlock.changedDefaults.4.0.2")
        let handoverID = UUID()
        legacyDefaults.set([handoverID.uuidString], forKey: "wBlock.adGuardHandoverPending.4")
        check(UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL, legacyDefaults: legacyDefaults), "migrates legacy notice")
        check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: stateURL, legacyDefaults: legacyDefaults) == "legacy-sig", "migrates legacy signature")
        check(UpgradeStateStore.hasCompletedMigration("wBlock.changedDefaults.4.0.2", storeURL: stateURL, legacyDefaults: legacyDefaults), "migrates legacy migration flag")
        check(UpgradeStateStore.adGuardHandoverPending(legacyKey: "wBlock.adGuardHandoverPending.4", storeURL: stateURL, legacyDefaults: legacyDefaults) == [handoverID], "migrates legacy handover")
        // Clear legacy defaults and verify every value survives in the file alone.
        legacyDefaults.removePersistentDomain(forName: legacySuite)
        check(UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL), "notice persists in file")
        check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: stateURL) == "legacy-sig", "signature persists in file")
        check(UpgradeStateStore.hasCompletedMigration("wBlock.changedDefaults.4.0.2", storeURL: stateURL), "migration flag persists in file")
        check(UpgradeStateStore.adGuardHandoverPending(legacyKey: "wBlock.adGuardHandoverPending.4", storeURL: stateURL) == [handoverID], "handover persists in file")
        UpgradeStateStore.setLastAppliedUpgradeSignature(ContentBlockerService.upgradeSignature, storeURL: stateURL)
        check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: stateURL) == ContentBlockerService.upgradeSignature, "signature updates atomically")
        UpgradeStateStore.reset(storeURL: stateURL)
        check(!UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL) && UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: stateURL) == nil, "reset clears file")
        // Corrupt upgrade-state.json is never silently overwritten with empty state, and legacy failed key is cleared on migration.
        let failLegacySuite = "wblock.upgrade-fail-legacy.\(UUID().uuidString)"
        let failLegacyDefaults = UserDefaults(suiteName: failLegacySuite)!
        defer { failLegacyDefaults.removePersistentDomain(forName: failLegacySuite) }
        failLegacyDefaults.set("stale-fail", forKey: "wBlock.lastFailedUpgradeSignature")
        check(UpgradeStateStore.lastFailedUpgradeSignature(storeURL: stateURL, legacyDefaults: failLegacyDefaults) == "stale-fail", "migrates legacy failed sig")
        check(failLegacyDefaults.string(forKey: "wBlock.lastFailedUpgradeSignature") == nil, "removes legacy failed key once persisted")
        UpgradeStateStore.setLastFailedUpgradeSignature(nil, storeURL: stateURL)
        check(UpgradeStateStore.lastFailedUpgradeSignature(storeURL: stateURL, legacyDefaults: failLegacyDefaults) == nil, "cleared failed sig never resurrects")
        try Data("{corrupt".utf8).write(to: stateURL)
        UpgradeStateStore.markUpgradeNoticeSeen(storeURL: stateURL)
        let corruptURL = stateURL.appendingPathExtension("corrupt")
        defer { try? FileManager.default.removeItem(at: corruptURL) }
        check(try String(contentsOf: corruptURL, encoding: .utf8) == "{corrupt", "corrupt store file is quarantined before healing")
        check(UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL), "store heals after quarantining corrupt JSON")
        UpgradeStateStore.reset(storeURL: stateURL)

        // Persisted unapplied filter changes survive relaunch and reject stale clears (#1213).
        check(!UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL), "unapplied changes start clean")
        let token1 = UpgradeStateStore.markUnappliedFilterChanges(storeURL: stateURL)
        check(UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL), "unapplied changes persist to disk")
        check(UpgradeStateStore.unappliedFilterChangesToken(storeURL: stateURL) == token1, "persisted token round-trips")
        let token2 = UpgradeStateStore.markUnappliedFilterChanges(storeURL: stateURL)
        check(token2 != token1, "subsequent edits rotate the token")
        UpgradeStateStore.clearUnappliedFilterChanges(ifMatching: token1, storeURL: stateURL)
        check(UpgradeStateStore.unappliedFilterChangesToken(storeURL: stateURL) == token2, "stale apply token never clears a newer edit")
        UpgradeStateStore.clearUnappliedFilterChanges(ifMatching: token2, storeURL: stateURL)
        check(!UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL), "matching token clears persisted unapplied changes")
        _ = UpgradeStateStore.markUnappliedFilterChanges(storeURL: stateURL)
        UpgradeStateStore.reset(storeURL: stateURL)
        check(!UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL), "reset clears persisted unapplied changes")
        check(
            UpgradeStateStore.startupPendingAction(
                hasCompletedOnboarding: true, needsRebuild: false, hasPersistedPendingChanges: true,
                isAdvancedMode: true, isHeadless: false
            ) == .keepPending,
            "advanced mode keeps Apply visible across relaunch"
        )
        check(
            UpgradeStateStore.startupPendingAction(
                hasCompletedOnboarding: true, needsRebuild: false, hasPersistedPendingChanges: true,
                isAdvancedMode: false, isHeadless: false
            ) == .scheduleBasicAutoApply,
            "basic mode schedules auto-apply for stranded persisted edits"
        )
        check(
            UpgradeStateStore.startupPendingAction(
                hasCompletedOnboarding: false, needsRebuild: true, hasPersistedPendingChanges: true,
                isAdvancedMode: true, isHeadless: false
            ) == .none,
            "pre-onboarding launch ignores persisted pending edits"
        )

        for hasEngine in [false, true] {
            check(ContentBlockerService.automaticRebuildDelay(
                signatureMismatch: true, failedCurrentUpgrade: false,
                handoverPending: false, hasPublishedEngine: hasEngine
            ) == 0, "interrupted upgrades resume immediately, including after engine publication")
            check(ContentBlockerService.automaticRebuildDelay(
                signatureMismatch: true, failedCurrentUpgrade: true,
                handoverPending: false, hasPublishedEngine: hasEngine
            ) == nil, "a failed upgrade must not retry on every launch")
        }
        check(ContentBlockerService.automaticRebuildDelay(
            signatureMismatch: false, failedCurrentUpgrade: false,
            handoverPending: false, hasPublishedEngine: true
        ) == 60, "ordinary catalog changes retain their debounce")
        check(ContentBlockerService.automaticRebuildDelay(
            signatureMismatch: true, failedCurrentUpgrade: true,
            handoverPending: true, hasPublishedEngine: true
        ) == 0, "newly pending handover can retry after a failure")

        let groupIdentifier = "group.wblock.test.wbe-upgrade.\(UUID().uuidString.prefix(8))"
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-wbe-upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }

        let target = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)[0]
        let list = FilterList(name: "upgrade", url: URL(string: "https://example.com/list.txt")!, category: .ads, isSelected: true)
        // Syntax that has tripped converters: regexes, entities, :has(),
        // procedural and scriptlet rules, denyallow, badfilter, hosts lines.
        try """
        ||ads.example^
        0.0.0.0 tracker.example
        /banner\\d{2,3}x/$image
        /x{0}/$script,domain=example.org
        google.*##.sponsored
        example.com##div:has(> .ad)
        example.com##.promo:has-text(Sponsored)
        example.com##+js(set-constant, ads, false)
        *$script,3p,denyallow=cdn.example|static.example,domain=site.example
        ||bad.example^$badfilter
        ||bad.example^
        @@||ads.example/ok^$document
        """.write(to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: list)), atomically: true, encoding: .utf8)

        // What 3.x left: a base cache and advanced rules with no compiler sidecar.
        let base = ContentBlockerIncrementalCache.baseRulesFilename(for: target.rulesFilename)
        let legacyJSON = #"[{"trigger":{"url-filter":"legacy"},"action":{"type":"block"}}]"#
        try legacyJSON.write(to: container.appendingPathComponent(base), atomically: true, encoding: .utf8)
        try "1".write(to: container.appendingPathComponent("\(base).count"), atomically: true, encoding: .utf8)
        try "example.com#%#//scriptlet('legacy')".write(
            to: container.appendingPathComponent(ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: target.rulesFilename)),
            atomically: true, encoding: .utf8
        )
        check(!ContentBlockerIncrementalCache.hasCoherentBaseRulesCache(
            targetRulesFilename: target.rulesFilename, groupIdentifier: groupIdentifier, containerURL: container
        ), "a cache without this engine's sidecar is not reused")

        let ordered = ContentBlockerMappingService.orderedForCompilation([list])
        let result = try ContentBlockerService.compileTargetRules(
            filters: [list], orderedSelectedFilters: ordered,
            targetInfo: target, allTargets: [target], disabledSites: ["example.*"], extraRulesText: nil,
            groupIdentifier: groupIdentifier, containerURL: container
        )
        check(!result.reusedCachedBase, "the legacy base was recompiled")
        let output = try Data(contentsOf: container.appendingPathComponent(target.rulesFilename))
        check(!String(decoding: output, as: UTF8.self).contains("legacy"), "no legacy rule survives")
        check(ContentBlockerIncrementalCache.hasCoherentBaseRulesCache(
            targetRulesFilename: target.rulesFilename, groupIdentifier: groupIdentifier, containerURL: container
        ), "the new base is marked with this engine")
        check(!(result.advancedRulesText ?? "").contains("legacy"), "legacy advanced rules are not carried over")
        // Trust markers between lists never become rules themselves.
        let outputText = String(decoding: output, as: UTF8.self)
        check(!outputText.contains("wbe-trust") && !outputText.contains(#""url-filter":"on""#) && !outputText.contains(#""url-filter":"off""#),
              "trust markers stay out of the output")
        check((result.advancedRulesText ?? "").contains("+js(set-constant"), "scriptlets reach the runtime: \(result.advancedRulesText ?? "nil")")
        let accepted = await ContentBlockerRuleRepair.repaired(output)
        check(accepted == nil, "WebKit compiles the output as is")

        // A blocker with no native rules still gets a list Safari can load.
        let scriptsOnly = FilterList(name: "scripts only", url: URL(string: "https://example.com/s.txt")!, category: .ads, isSelected: true)
        try "example.com##+js(set-constant, a, 1)\n! nothing native\n".write(
            to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: scriptsOnly)), atomically: true, encoding: .utf8
        )
        let second = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)[1]
        let scriptsOrdered = ContentBlockerMappingService.orderedForCompilation([scriptsOnly])
        _ = try ContentBlockerService.compileTargetRules(
            filters: [scriptsOnly], orderedSelectedFilters: scriptsOrdered,
            targetInfo: second, allTargets: [second], disabledSites: [], extraRulesText: nil,
            groupIdentifier: groupIdentifier, containerURL: container
        )
        let emptyOutput = try Data(contentsOf: container.appendingPathComponent(second.rulesFilename))
        let emptyAccepted = await ContentBlockerRuleRepair.repaired(emptyOutput)
        check(emptyAccepted == nil && String(decoding: emptyOutput, as: UTF8.self) != "[]", "an empty blocker loads: \(String(decoding: emptyOutput, as: UTF8.self))")

        // One rule WebKit rejects (an empty url-filter) among good ones.
        let rules = #"[{"trigger":{"url-filter":"a"},"action":{"type":"block"}},{"trigger":{"url-filter":""},"action":{"type":"block"}},{"trigger":{"url-filter":"b"},"action":{"type":"block"}}]"#
        let repair = await ContentBlockerRuleRepair.repaired(Data(rules.utf8))
        check(repair?.dropped.count == 1, "exactly the rejected rule is dropped: \(repair?.dropped ?? [])")
        let kept = (try? JSONSerialization.jsonObject(with: repair?.data ?? Data())) as? [[String: Any]]
        check(kept?.count == 2, "the other rules stay")
        print("PASS: wbe upgrade outputs")
    }
}
