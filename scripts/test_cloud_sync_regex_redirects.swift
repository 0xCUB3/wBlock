import Foundation
import wBlockCoreService

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    precondition(condition(), message)
}

private func makeRule(
    id: UUID = UUID(),
    pattern: String,
    replacement: String,
    excludePattern: String? = nil,
    isEnabled: Bool = true,
    isDocumentOnly: Bool = true
) -> RegexRedirectPreference.Rule {
    RegexRedirectPreference.Rule(
        id: id,
        pattern: pattern,
        replacement: replacement,
        excludePattern: excludePattern,
        isEnabled: isEnabled,
        isDocumentOnly: isDocumentOnly
    )
}

@main struct CloudSyncRegexRedirectAndStatusTests {
    static func main() {
        testCloudSyncStatusNeverStucksInFlight()
        testRegexRedirectPolicy()
        testRegexRedirectMerge()
        testRegexRedirectNotification()
        print("CloudSyncRegexRedirectAndStatusTests: all checks passed")
    }

    private static func testCloudSyncStatusNeverStucksInFlight() {
        var state = CloudSyncStatusState()
        state.refreshFromDefaults(isCloudKitAvailable: true, isEnabled: true)
        expect(state.status == .on && !state.isSyncing, "initial enabled state should be idle .on")

        // Reproduce the historical bug: upload finishes after refreshFromDefaults() while syncing.
        expect(state.beginSync(phase: .uploading), "beginSync should start upload")
        expect(state.isSyncing && state.status == .uploading, "uploading state should be active")
        state.refreshFromDefaults(isCloudKitAvailable: true, isEnabled: true)
        state.finishSyncCycle()
        expect(!state.isSyncing, "finishSyncCycle must clear isSyncing")
        expect(!state.status.isInFlight, "idle state must never stay stuck in an in-flight status (got \(state.status))")
        expect(state.status == .on, "unmarked finished cycle should settle to .on")

        // Successful upload / download path lands on .upToDate and stays there after finishSyncCycle.
        expect(state.beginSync(phase: .uploading), "beginSync should start second upload")
        state.markUpToDate()
        state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .upToDate, "completed upload should stay .upToDate")

        // Early return while checking (e.g. pending AdGuard handover) settles to .on instead of .checking.
        expect(state.beginSync(phase: .checking), "beginSync should start checking")
        state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .on, "early exit from checking must settle to .on")

        // Diverged remote apply (still in .downloading when finishing) settles to .on while deferred upload waits.
        expect(state.beginSync(phase: .checking), "beginSync should start two-way sync")
        state.setPhase(.downloading)
        expect(state.status == .downloading, "phase should transition to .downloading")
        state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .on, "diverged download must settle to .on before deferred upload")

        // Failure path preserves .error while enabled.
        expect(state.beginSync(phase: .uploading), "beginSync should start failing upload")
        state.markError()
        state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .error, "error state should remain .error while enabled")

        // Disabling sync while a cycle is in flight always settles to .off.
        expect(state.beginSync(phase: .downloading), "beginSync should start download")
        state.refreshFromDefaults(isCloudKitAvailable: true, isEnabled: false)
        expect(state.status == .off, "disabling mid-sync should set .off")
        state.markError()
        expect(state.status == .off, "errors after disabling must stay .off")
        state.finishSyncCycle()
        expect(!state.isSyncing && state.status == .off, "finishing after disabling must stay .off")
    }

    private static func testRegexRedirectPolicy() {
        let suite = "CloudSyncRegexRedirectTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        expect(CloudSyncRegexRedirectPolicy.syncEnabled(in: defaults), "Sync Regex Redirects should default to on")
        CloudSyncRegexRedirectPolicy.setSyncEnabled(false, in: defaults)
        expect(!CloudSyncRegexRedirectPolicy.syncEnabled(in: defaults), "Sync Regex Redirects should persist false")
        CloudSyncRegexRedirectPolicy.setSyncEnabled(true, in: defaults)
        expect(CloudSyncRegexRedirectPolicy.syncEnabled(in: defaults), "Sync Regex Redirects should persist true")

        let local = [makeRule(pattern: "^https://a\\.example/(.*)$", replacement: "https://b.example/$1")]
        let shared = [makeRule(pattern: "^https://c\\.example/(.*)$", replacement: "https://d.example/$1")]

        expect(
            CloudSyncRegexRedirectPolicy.projectedRules(syncEnabled: true, local: local, shared: shared) == local,
            "Enabled policy must project local rules"
        )
        expect(
            CloudSyncRegexRedirectPolicy.projectedRules(syncEnabled: false, local: local, shared: shared) == shared,
            "Disabled policy must project last-known shared rules so remote peers are preserved"
        )
        expect(
            CloudSyncRegexRedirectPolicy.projectedRules(syncEnabled: false, local: local, shared: nil) == nil,
            "Disabled policy with no shared snapshot must project nil instead of clobbering remote"
        )
    }

    private static func testRegexRedirectMerge() {
        let idA = UUID()
        let idB = UUID()
        let idC = UUID()

        let ruleA = makeRule(id: idA, pattern: "^https://a\\.example/(.*)$", replacement: "https://a2.example/$1")
        let ruleB = makeRule(id: idB, pattern: "^https://b\\.example/(.*)$", replacement: "https://b2.example/$1")
        let ruleC = makeRule(id: idC, pattern: "^https://c\\.example/(.*)$", replacement: "https://c2.example/$1")

        // Remote deletion of ruleB removes it when local didn't edit ruleB.
        expect(
            CloudSyncRegexRedirectReconciler.merge(local: [ruleA, ruleB], baseline: [ruleA, ruleB], remote: [ruleA]) == [ruleA],
            "Remote deletion should remove unchanged local rule"
        )

        // Deleting the last rule propagates empty array.
        expect(
            CloudSyncRegexRedirectReconciler.merge(local: [ruleA], baseline: [ruleA], remote: []).isEmpty,
            "Remote deletion of the last rule should leave an empty list"
        )

        // Concurrent edits on distinct rules both survive.
        var ruleAEdited = ruleA
        ruleAEdited.isEnabled = false
        var ruleBEdited = ruleB
        ruleBEdited.excludePattern = "^https://b\\.example/login"
        expect(
            CloudSyncRegexRedirectReconciler.merge(
                local: [ruleAEdited, ruleB],
                baseline: [ruleA, ruleB],
                remote: [ruleA, ruleBEdited]
            ) == [ruleAEdited, ruleBEdited],
            "Independent edits on different rules must both survive"
        )

        // Concurrent additions on two devices both survive.
        expect(
            CloudSyncRegexRedirectReconciler.merge(local: [ruleA, ruleB], baseline: [ruleA], remote: [ruleA, ruleC]) == [ruleA, ruleC, ruleB],
            "Concurrent additions on two devices must both survive"
        )

        // Re-enabling redirect sync merges with empty baseline: unions local and remote without duplicates.
        let presetRemote = makeRule(
            id: UUID(),
            pattern: RegexRedirectPreference.presets[0].rule.pattern,
            replacement: RegexRedirectPreference.presets[0].rule.replacement,
            excludePattern: RegexRedirectPreference.presets[0].rule.excludePattern
        )
        let presetLocalSameDefDifferentID = makeRule(
            id: UUID(),
            pattern: RegexRedirectPreference.presets[0].rule.pattern,
            replacement: RegexRedirectPreference.presets[0].rule.replacement,
            excludePattern: RegexRedirectPreference.presets[0].rule.excludePattern
        )
        let unionMerged = CloudSyncRegexRedirectReconciler.merge(
            local: [presetLocalSameDefDifferentID, ruleB],
            baseline: [],
            remote: [presetRemote, ruleC]
        )
        expect(
            unionMerged == [presetRemote, ruleC, ruleB],
            "Duplicate built-in presets with different UUIDs must deduplicate while keeping unique local additions"
        )

        // Edit beats concurrent delete in both directions.
        expect(
            CloudSyncRegexRedirectReconciler.merge(local: [ruleAEdited], baseline: [ruleA], remote: []) == [ruleAEdited],
            "Local edit must survive a concurrent remote delete"
        )
        expect(
            CloudSyncRegexRedirectReconciler.merge(local: [], baseline: [ruleB], remote: [ruleBEdited]) == [ruleBEdited],
            "Remote edit must survive a concurrent local delete"
        )
    }

    private static func testRegexRedirectNotification() {
        let suite = "CloudSyncRegexRedirectNotify.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        var notifiedGroups: [String] = []
        let observer = NotificationCenter.default.addObserver(
            forName: .regexRedirectRulesDidChange,
            object: nil,
            queue: nil
        ) { note in
            if let group = note.object as? String {
                notifiedGroups.append(group)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let rule = makeRule(pattern: "^https://old\\.example/(.*)$", replacement: "https://new.example/$1")
        RegexRedirectPreference.setRules([rule], groupIdentifier: suite)
        expect(notifiedGroups == [suite], "setRules must post regexRedirectRulesDidChange with group identifier")
        expect(RegexRedirectPreference.rules(groupIdentifier: suite) == [rule], "rules must round-trip in UserDefaults")
    }
}
