import Foundation
import wBlockCoreService

struct ApplyFilterConfiguration: Equatable {
    let id: UUID
    let name: String
    let url: URL
    let category: FilterListCategory
    let isCustom: Bool
    let hasUserProvidedName: Bool
    let excludedSites: [String]
    let selectedSites: [String]?

    init(_ filter: FilterList) {
        id = filter.id
        name = filter.name
        url = filter.url
        category = filter.category
        isCustom = filter.isCustom
        hasUserProvidedName = filter.hasUserProvidedName
        excludedSites = filter.appliedExcludedSites
        selectedSites = filter.appliedSelectedSites
    }
}

extension ApplyFilterConfiguration {
    /// Adds one configuration to the applied baseline at its current list position,
    /// so acknowledgements arriving in any order match `current` and leave other pending edits pending.
    static func acknowledging(_ id: UUID, in current: [Self], baseline: [Self]) -> [Self] {
        guard let index = current.firstIndex(where: { $0.id == id }) else { return baseline }
        var result = baseline.filter { $0.id != id }
        let anchor = current[..<index].reversed().lazy.compactMap { previous in result.firstIndex { $0.id == previous.id } }.first
        result.insert(current[index], at: anchor.map { $0 + 1 } ?? 0)
        return result
    }

    /// Baseline configurations after a full auto-update rebuild from `compiled`, kept in
    /// `current` order while ignoring header-derived renames on custom lists.
    static func adopting(_ compiled: [FilterList], in current: [FilterList]) -> [Self] {
        let compiledByID = Dictionary(compiled.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return current.compactMap { list -> Self? in
            guard var applied = compiledByID[list.id] else { return nil }
            if !applied.hasUserProvidedName { applied.name = list.name }
            return Self(applied)
        }
    }
}

enum ApplyRetryPolicy {
    /// Returns true when tapping Retry or Try Again after a failed run must
    /// re-run `resumeBlocking()` instead of reloading targets against a paused
    /// state that was rolled back to empty rules.
    static func shouldResumeOnRetry(
        failedDuringResume: Bool,
        pausedComponents: BlockingPauseComponents
    ) -> Bool {
        failedDuringResume && !pausedComponents.isEmpty
    }

    /// Returns true only when a targeted reload retry finished uncancelled and
    /// left no failed blockers, so committing the snapshot and acking revisions
    /// cannot race a cancellation unwind.
    static func shouldCommitRetry(
        isCancelled: Bool,
        failedReloadCount: Int
    ) -> Bool {
        !isCancelled && failedReloadCount == 0
    }
}

/// Pure rule-count merge shared by full apply and targeted reload retry so both
/// keep previously loaded counts for failed blockers and recompute the total
/// across every platform target.
enum ApplyRuleCountMerge {
    static func merge(
        allTargetIDs: [String],
        settledIDs: Set<String>,
        existingCounts: [String: Int],
        existingApproaching: Set<String>,
        publishedCounts: [String: Int],
        publishedApproaching: Set<String>
    ) -> (counts: [String: Int], approaching: Set<String>, total: Int) {
        var counts = existingCounts
        var approaching = existingApproaching
        for id in allTargetIDs where settledIDs.contains(id) {
            if let count = publishedCounts[id] { counts[id] = count }
            if publishedApproaching.contains(id) { approaching.insert(id) }
            else { approaching.remove(id) }
        }
        let total = allTargetIDs.reduce(0) { $0 + (counts[$1] ?? 0) }
        return (counts, approaching, total)
    }
}
