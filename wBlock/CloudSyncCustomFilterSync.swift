import Foundation
import wBlockCoreService

/// An inline list is required payload content; a failed read must not become an empty cloud copy.
enum CloudSyncInlineFilterContents {
    static func read(_ fileURLs: [(String, URL)]) async throws -> [String: String] {
        try await Task.detached(priority: .utility) {
            var contents: [String: String] = [:]
            for (urlString, fileURL) in fileURLs {
                contents[urlString] = try String(contentsOf: fileURL, encoding: .utf8)
            }
            return contents
        }.value
    }

    static func write(_ content: String, to fileURL: URL) throws {
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
    }
}

enum CloudSyncCustomFilterReconciler {
    static func normalizedURL(_ url: String) -> String {
        url.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func deletedURLsToMergeDuringUploadReconciliation(
        remoteDeletedURLs: Set<String>,
        localCustomURLs: Set<String>
    ) -> Set<String> {
        deletedURLsToMerge(
            remoteDeletedURLs: remoteDeletedURLs,
            liveCustomURLs: normalizedURLs(localCustomURLs)
        )
    }

    static func deletedURLsToMergeDuringRemoteApply(
        remoteDeletedURLs: Set<String>,
        remoteCustomURLs: Set<String>,
        localCustomURLs: Set<String>
    ) -> Set<String> {
        deletedURLsToMerge(
            remoteDeletedURLs: remoteDeletedURLs,
            liveCustomURLs: normalizedURLs(remoteCustomURLs).union(normalizedURLs(localCustomURLs))
        )
    }

    /// A tombstone must not delete a custom list that appeared after the
    /// snapshot used to merge that tombstone. That is a local add in flight.
    static func tombstonedURLsToDelete(
        tombstonedURLs: Set<String>,
        snapshotCustomURLs: Set<String>,
        liveCustomURLs: Set<String>
    ) -> Set<String> {
        let addedSinceSnapshot = normalizedURLs(liveCustomURLs)
            .subtracting(normalizedURLs(snapshotCustomURLs))
        return normalizedURLs(tombstonedURLs).subtracting(addedSinceSnapshot)
    }

    static func deletedURLsToClearDuringReconciliation(
        existingDeletedURLMarkers: [String: TimeInterval],
        remoteCustomURLs: Set<String>,
        localCustomURLs: Set<String>,
        remoteUpdatedAt: TimeInterval
    ) -> Set<String> {
        let normalizedRemoteCustomURLs = normalizedURLs(remoteCustomURLs)
        let normalizedLocalCustomURLs = normalizedURLs(localCustomURLs)
        return Set(
            existingDeletedURLMarkers.compactMap { rawURL, deletedAt in
                let normalized = normalizedURL(rawURL)
                guard !normalized.isEmpty else { return nil }
                if normalizedLocalCustomURLs.contains(normalized) {
                    return normalized
                }
                guard remoteUpdatedAt > 0 else { return nil }
                guard normalizedRemoteCustomURLs.contains(normalized) else { return nil }
                guard deletedAt <= remoteUpdatedAt else { return nil }
                return normalized
            }
        )
    }

    /// The current addresses a payload's built-in list entries name usably.
    /// Two kinds of entry are left out, so they switch nothing:
    /// - An old address, unless `olderVersionsReconcile` its current one. 3.x
    ///   stores some lists under old addresses; for most it cannot match this
    ///   device's choice to its own entry and keeps its own (an AdGuard list
    ///   handed over to uBO lists stays on there).
    /// - A list the remote also has as a custom list (`customURLs`). Payloads
    ///   before 3.1.3 put custom lists in selectedURLs too (#871), so its entry
    ///   is ambiguous.
    static func usableAddresses(
        _ urls: [String], customURLs: Set<String>,
        canonicalize: (String) -> String, olderVersionsReconcile: (String) -> Bool
    ) -> [String] {
        let customs = Set(customURLs.map(canonicalize))
        return urls.compactMap { url in
            let address = canonicalize(url)
            guard !customs.contains(address), address == url || olderVersionsReconcile(address) else { return nil }
            return address
        }
    }

    /// The built-in selection a remote payload asks for, by current address:
    /// this device's change since the last sync (`baseline`) wins over the
    /// remote's (CloudSyncMerge.strings), and the remote's choice applies to the
    /// lists it names usably (usableAddresses).
    ///
    /// This device's own `local` and `baseline` are canonicalized unconditionally
    /// (never filtered by `olderVersionsReconcile`): when this device upgrades
    /// from 3.2.3, its saved sync base still holds 3.x addresses, and filtering
    /// those out would turn unchanged lists into fake local additions that undo
    /// another 4.0 device's deselections.
    ///
    /// When `adoptLegacyAddresses` is true (a fresh 4.0 device adopting a 3.x
    /// iCloud setup with no local base), every canonicalized remote address is
    /// accepted so the user's 3.x choices migrate cleanly instead of dropping.
    static func remoteBuiltInSelection(
        local: [String],
        baseline: [String],
        remote: [String],
        remoteKnown: [String]?,
        remoteCustomURLs: Set<String>,
        canonicalize: (String) -> String,
        olderVersionsReconcile: (String) -> Bool,
        adoptLegacyAddresses: Bool = false
    ) -> (selected: Set<String>, known: Set<String>) {
        let customs = Set(remoteCustomURLs.map(canonicalize))
        func canonicalNonCustom(_ urls: [String]) -> [String] {
            urls.compactMap { url in
                let address = canonicalize(url)
                return customs.contains(address) ? nil : address
            }
        }
        func remoteUsable(_ urls: [String]) -> [String] {
            if adoptLegacyAddresses {
                return canonicalNonCustom(urls)
            }
            return usableAddresses(urls, customURLs: remoteCustomURLs, canonicalize: canonicalize,
                                   olderVersionsReconcile: olderVersionsReconcile)
        }
        let selected = CloudSyncMerge.strings(
            local: canonicalNonCustom(local),
            baseline: canonicalNonCustom(baseline),
            remote: remoteUsable(remote)
        )
        return (Set(selected), Set(remoteKnown.map(remoteUsable) ?? selected))
    }

    /// The built-in selection to keep as the sync baseline after applying a
    /// remote payload, by current address. It moves to the remote's choice only
    /// for lists the remote names usably. For the rest (a 3.x payload names
    /// moved lists by addresses this device leaves out) it keeps the previous
    /// baseline's (fully canonicalized), so a change made here still reads as
    /// one and another device's later change still applies. A list neither names
    /// takes this device's choice from before the apply.
    static func baselineSelection(
        remote: (selected: [String], known: [String]?),
        previous: (selected: [String], known: [String]?),
        local: (selected: [String], known: [String]),
        remoteCustomURLs: Set<String>,
        canonicalize: (String) -> String,
        olderVersionsReconcile: (String) -> Bool,
        adoptLegacyAddresses: Bool = false
    ) -> (selected: [String], known: [String]) {
        func remoteUsable(_ urls: [String]) -> Set<String> {
            if adoptLegacyAddresses {
                let customs = Set(remoteCustomURLs.map(canonicalize))
                return Set(urls.map(canonicalize).filter { !customs.contains($0) })
            }
            return Set(usableAddresses(urls, customURLs: remoteCustomURLs, canonicalize: canonicalize,
                                       olderVersionsReconcile: olderVersionsReconcile))
        }
        func canonical(_ urls: [String]) -> Set<String> {
            Set(urls.map(canonicalize))
        }
        let remoteSource = (
            named: remoteUsable(remote.known ?? remote.selected),
            selected: remoteUsable(remote.selected)
        )
        let previousSource = (
            named: canonical(previous.known ?? previous.selected),
            selected: canonical(previous.selected)
        )
        let localSource = (
            named: canonical(local.known),
            selected: canonical(local.selected)
        )
        let sources = [remoteSource, previousSource, localSource]
        let lists = sources.reduce(into: Set<String>()) { $0.formUnion($1.named) }
        let selected = lists.filter { list in sources.first { $0.named.contains(list) }!.selected.contains(list) }
        return (selected.sorted(), lists.sorted())
    }

    /// Whether `address` matches `builtIn` or any of its mirrors (`FilterListURLMirror.fallbackURLs`),
    /// matching the address set `FilterListSetup.hydrate` folds into the catalog entry at launch.
    static func isBuiltInCopy(_ address: URL, of builtIn: URL) -> Bool {
        let key = FilterListURLSupport.identityKey(for: address)
        return ([builtIn] + FilterListURLMirror.fallbackURLs(for: builtIn))
            .contains { FilterListURLSupport.identityKey(for: $0) == key }
    }

    /// Built-in catalog URLs whose custom copy in `baselineSelectedCustomURLs` has since been
    /// folded into a built-in entry by an app update, so the folded entry isn't misread as a new
    /// local addition that overrides another device's deletion or deselection.
    static func foldedBuiltInBaselineURLs(
        baselineSelectedCustomURLs: [String],
        currentCustomURLs: Set<String>,
        currentDeletedURLs: Set<String>,
        remoteSelectedCustomURLs: Set<String>,
        builtInURLs: [URL],
        canonicalize: (String) -> String
    ) -> [String] {
        baselineSelectedCustomURLs.compactMap { urlString in
            guard !currentCustomURLs.contains(urlString),
                  !currentDeletedURLs.contains(urlString),
                  !remoteSelectedCustomURLs.contains(urlString),
                  let address = URL(string: canonicalize(urlString)) else { return nil }
            return builtInURLs.first { isBuiltInCopy(address, of: $0) }?.absoluteString
        }
    }

    /// A remote custom list this device may import. A custom list at a built-in
    /// list's address or any of its mirrors is that list: 4.0 folds such copies
    /// into the catalog entry (FilterListSetup.hydrate), and a 3.x device still
    /// sends them as custom. A purged list is never imported either.
    static func isImportable(_ url: String, builtInURLs: Set<String>, canonicalize: (String) -> String) -> Bool {
        guard let address = URL(string: canonicalize(url)) else { return false }
        let isBuiltIn = builtInURLs.compactMap(URL.init(string:)).contains { isBuiltInCopy(address, of: $0) }
        return !isBuiltIn && !PurgedFilterLists.contains(address, isCustom: true)
    }

    private static func deletedURLsToMerge(
        remoteDeletedURLs: Set<String>,
        liveCustomURLs: Set<String>
    ) -> Set<String> {
        normalizedURLs(remoteDeletedURLs).filter { remoteURL in
            !remoteURL.isEmpty && !liveCustomURLs.contains(remoteURL)
        }
    }

    private static func normalizedURLs(_ urls: Set<String>) -> Set<String> {
        Set(urls.map(normalizedURL).filter { !$0.isEmpty })
    }
}

enum CloudSyncMerge {
    /// Three-way merge of string sets: the remote set, with this device's
    /// additions and removals since the last sync (`baseline`) applied on top.
    static func strings(local: [String], baseline: [String], remote: [String]) -> [String] {
        let baselineSet = Set(baseline)
        let localSet = Set(local)
        var merged = Set(remote)
        merged.subtract(baselineSet.subtracting(localSet))
        merged.formUnion(localSet.subtracting(baselineSet))
        return merged.sorted()
    }
}

/// Pure normalization, three-way merge, and batch-apply planning for element zapper state.
/// Computing `hostsToDelete` from the exact live snapshot merged against prevents a
/// concurrent Safari-popup write from being deleted and tombstoned mid-sync.
enum CloudSyncZapperReconciler {
    struct ApplyPlan: Equatable, Sendable {
        let hostsToDelete: [String]
        let rulesByHost: [String: [String]]
        let disabledByHost: [String: Bool]?
        let didMutateBlockingState: Bool
    }

    static func normalizedHost(_ host: String) -> String {
        DisabledSitesNormalizer.normalizedDomain(host)
            ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func normalizedRules(_ rulesByDomain: [String: [String]]) -> [String: [String]] {
        var normalized: [String: [String]] = [:]
        for (domain, rules) in rulesByDomain {
            let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedDomain.isEmpty else { continue }
            let cleanedRules = Array(Set(rules.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
            if !cleanedRules.isEmpty { normalized[trimmedDomain] = cleanedRules }
        }
        return normalized
    }

    static func rulesByStoredHost(_ rulesByHost: [String: [String]]) -> [String: [String]] {
        var rekeyed: [String: [String]] = [:]
        for (host, rules) in rulesByHost {
            let key = normalizedHost(host)
            guard !key.isEmpty else { continue }
            rekeyed[key, default: []] += rules
        }
        return normalizedRules(rekeyed)
    }

    static func mergeRules(
        local: [String: [String]],
        baseline: [String: [String]],
        remote: [String: [String]]
    ) -> [String: [String]] {
        let local = rulesByStoredHost(local)
        let baseline = rulesByStoredHost(baseline)
        let remote = rulesByStoredHost(remote)
        var merged: [String: [String]] = [:]
        for host in Set(local.keys).union(baseline.keys).union(remote.keys) {
            let rules = CloudSyncMerge.strings(local: local[host] ?? [], baseline: baseline[host] ?? [], remote: remote[host] ?? [])
            if !rules.isEmpty { merged[host] = rules }
        }
        return merged
    }

    static func planApply(
        localRules: [String: [String]],
        localDisabled: [String],
        baselineRules: [String: [String]],
        baselineDisabled: [String],
        remoteRules: [String: [String]]?,
        remoteDisabled: [String]?,
        isLegacyRemotePayload: Bool
    ) -> ApplyPlan {
        let liveRules = rulesByStoredHost(localRules)
        let liveDisabled = Array(Set(localDisabled.map(normalizedHost).filter { !$0.isEmpty })).sorted()
        let mergedRules = remoteRules.map {
            mergeRules(local: liveRules, baseline: baselineRules, remote: $0)
        } ?? liveRules
        var mergedDisabled = remoteDisabled.map { remote in
            CloudSyncMerge.strings(
                local: liveDisabled,
                baseline: baselineDisabled.map(normalizedHost).filter { !$0.isEmpty },
                remote: remote.map(normalizedHost).filter { !$0.isEmpty }
            )
        } ?? liveDisabled

        if remoteDisabled != nil, isLegacyRemotePayload {
            // 3.2.3 omits switch-only disabled Zapper hosts (hosts with no saved rules).
            let hostsWithRules = Set(liveRules.keys).union(rulesByStoredHost(remoteRules ?? [:]).keys)
            let switchOnlyDisabled = Set(liveDisabled).subtracting(hostsWithRules)
            if !switchOnlyDisabled.isEmpty {
                mergedDisabled = Array(Set(mergedDisabled).union(switchOnlyDisabled)).sorted()
            }
        }

        let didMutate = mergedRules != liveRules || mergedDisabled != liveDisabled
        var batchRules = mergedRules
        let disabledSet = Set(mergedDisabled)
        for host in disabledSet where batchRules[host] == nil {
            batchRules[host] = []
        }

        // Delete only hosts present in the exact live snapshot we merged from so any
        // host added concurrently by the Safari popup stays untouched on disk.
        let liveDomains = Set(liveRules.keys).union(liveDisabled)
        let plannedDomains = Set(batchRules.keys)
        let hostsToDelete = liveDomains.subtracting(plannedDomains).sorted()

        let disabledByHost: [String: Bool]? = remoteDisabled.map { _ in
            let hostsToUpdate = plannedDomains.union(liveDomains.intersection(liveDisabled))
            return Dictionary(uniqueKeysWithValues: hostsToUpdate.map { ($0, disabledSet.contains($0)) })
        }

        return ApplyPlan(
            hostsToDelete: hostsToDelete,
            rulesByHost: batchRules,
            disabledByHost: disabledByHost,
            didMutateBlockingState: didMutate
        )
    }
}
