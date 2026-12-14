import Foundation
import wBlockCoreService

/// Local-only opt-in policy for syncing Regex Redirects through iCloud.
enum CloudSyncRegexRedirectPolicy {
    static let preferenceKey = "cloudSyncSyncRegexRedirects"

    static func syncEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: preferenceKey) as? Bool ?? true
    }

    static func setSyncEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: preferenceKey)
    }

    /// Returns the redirect list to include in an outgoing CloudKit payload:
    /// local rules when syncing redirects, or the last-known remote rules when
    /// opted out so this device never clobbers other devices' redirects.
    static func projectedRules(
        syncEnabled: Bool,
        local: [RegexRedirectPreference.Rule],
        shared: [RegexRedirectPreference.Rule]?
    ) -> [RegexRedirectPreference.Rule]? {
        syncEnabled ? local : shared
    }

    /// Baseline for merging rules when re-enabling redirect sync: keeps only rules from
    /// the pre-opt-out baseline that still exist locally, so untouched rules adopt remote
    /// deletions/disables while local edits and additions survive and local-only deletes
    /// during opt-out still union with remote.
    static func rejoinBaseline(
        savedBaseline: [RegexRedirectPreference.Rule]?,
        local: [RegexRedirectPreference.Rule]
    ) -> [RegexRedirectPreference.Rule]? {
        guard let savedBaseline else { return nil }
        let localIDs = Set(local.map(\.id))
        return savedBaseline.filter { localIDs.contains($0.id) }
    }
}

enum CloudSyncPrivacyPolicy {
    static func mergeGPC(local: Bool, baseline: Bool?, remote: Bool?) -> Bool {
        local == (baseline ?? false) ? (remote ?? local) : local
    }
}

/// Three-way reconciler for `RegexRedirectPreference.Rule` lists across devices.
enum CloudSyncRegexRedirectReconciler {
    /// Merges `local` and `remote` redirect rules against a common `baseline`:
    /// - Changes on only one side (add, edit, toggle, delete) win cleanly.
    /// - Edits beat concurrent deletes; concurrent edits keep `local` (followed by upload).
    /// - Brand-new local additions whose definition already exists in `remote` (such as the
    ///   same built-in preset added independently on two devices) are deduplicated.
    static func merge(
        local: [RegexRedirectPreference.Rule],
        baseline: [RegexRedirectPreference.Rule]?,
        remote: [RegexRedirectPreference.Rule]?
    ) -> [RegexRedirectPreference.Rule] {
        guard let remote else { return local }
        let baseline = baseline ?? []
        let localByID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let baseByID = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let remoteByID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        var merged: [RegexRedirectPreference.Rule] = []
        var seenIDs = Set<UUID>()

        for remoteRule in remote {
            guard seenIDs.insert(remoteRule.id).inserted else { continue }
            let localRule = localByID[remoteRule.id]
            let baseRule = baseByID[remoteRule.id]

            if let resolved = resolve(local: localRule, baseline: baseRule, remote: remoteRule) {
                merged.append(resolved)
            }
        }

        for localRule in local {
            guard seenIDs.insert(localRule.id).inserted else { continue }
            let baseRule = baseByID[localRule.id]
            let remoteRule = remoteByID[localRule.id]

            guard let resolved = resolve(local: localRule, baseline: baseRule, remote: remoteRule) else {
                continue
            }

            // Avoid duplicating a rule (e.g. a built-in preset) that both devices
            // independently added before syncing.
            let isNewLocalAddition = baseRule == nil && remoteRule == nil
            if isNewLocalAddition, merged.contains(where: { $0.matchesDefinition(of: resolved) }) {
                continue
            }

            merged.append(resolved)
        }

        return merged
    }

    private static func resolve(
        local: RegexRedirectPreference.Rule?,
        baseline: RegexRedirectPreference.Rule?,
        remote: RegexRedirectPreference.Rule?
    ) -> RegexRedirectPreference.Rule? {
        if local == remote { return remote }
        if local == baseline { return remote }
        if remote == baseline { return local }
        // Both sides changed this ID differently: keep an edit over a concurrent delete,
        // and prefer local on a concurrent edit (a follow-up upload converges peers).
        if let local { return local }
        return remote
    }
}
