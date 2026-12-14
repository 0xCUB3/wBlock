import Foundation
import wBlockCoreService

extension AppFilterManager {
    /// Pairs already answered on this device, so each one is asked about once.
    private static let answeredDuplicatePairsKey = "wBlock.answeredDuplicateListPairs"

    private var answeredDuplicatePairs: Set<String> {
        get {
            let defaults = UserDefaults(suiteName: GroupIdentifier.shared.value) ?? .standard
            return Set(defaults.stringArray(forKey: Self.answeredDuplicatePairsKey) ?? [])
        }
        set {
            let defaults = UserDefaults(suiteName: GroupIdentifier.shared.value) ?? .standard
            defaults.set(newValue.sorted(), forKey: Self.answeredDuplicatePairsKey)
        }
    }

    /// Asks about the first custom list that copies another downloaded list.
    func checkForDuplicateLists() async {
        guard duplicateListPair == nil, let containerURL = loader.getSharedContainerURL() else { return }
        // Sort custom lists by URL so synced devices pick the same kept list.
        let lists = filterLists.sorted { lhs, rhs in
            if lhs.isCustom != rhs.isCustom { return !lhs.isCustom }
            return lhs.isCustom && lhs.url.absoluteString < rhs.url.absoluteString
        }
        let answered = answeredDuplicatePairs
        let pair = await Task.detached(priority: .utility) { () -> FilterListDuplicates.Pair? in
            var skipped = answered
            while let candidate = FilterListDuplicates.firstPair(in: lists, dismissed: skipped, rules: { list in
                guard let url = ContentBlockerIncrementalCache.existingLocalFileURL(for: list, containerURL: containerURL),
                      let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
                return FilterRuleAnalysis.literalRules(in: text)
            }) {
                if !candidate.original.isSelected || !candidate.copy.isSelected
                    || Self.coversSites(candidate.original, of: candidate.copy) {
                    return candidate
                }
                skipped.insert(candidate.key)
            }
            return nil
        }.value
        guard let pair, duplicateListPair == nil,
              let original = filterLists.first(where: { $0.id == pair.original.id }),
              let copy = filterLists.first(where: { $0.id == pair.copy.id }),
              !original.isSelected || !copy.isSelected || Self.coversSites(original, of: copy)
        else { return }
        duplicateListPair = pair
    }

    /// Records the answer. Removing the copy transfers its site and update
    /// settings if the kept list was off, and skips deletion if the kept list
    /// vanished or no longer covers the copy's sites.
    func resolveDuplicateLists(_ pair: FilterListDuplicates.Pair, removeCopy: Bool) {
        answeredDuplicatePairs.insert(pair.key)
        duplicateListPair = nil
        guard removeCopy,
              let originalIndex = filterLists.firstIndex(where: { $0.id == pair.original.id }),
              let copy = filterLists.first(where: { $0.id == pair.copy.id })
        else { return }
        let original = filterLists[originalIndex]
        if copy.isSelected {
            if !original.isSelected {
                filterLists[originalIndex].excludedSites = copy.excludedSites
                filterLists[originalIndex].onlySelectedSites = copy.onlySelectedSites
                filterLists[originalIndex].selectedSites = copy.selectedSites
                filterLists[originalIndex].updatesAutomatically = copy.updatesAutomatically
                filterLists[originalIndex].autoUpdateOptIn = copy.updatesAutomatically && copy.autoUpdateOptIn
                setFilterListSelection(id: original.id, selected: true)
            } else if !Self.coversSites(original, of: copy) {
                return
            }
        }
        removeCustomFilterList(copy)
    }

    nonisolated private static func coversSites(_ original: FilterList, of copy: FilterList) -> Bool {
        if original.onlySelectedSites {
            return copy.onlySelectedSites && Set(copy.selectedSites).isSubset(of: Set(original.selectedSites))
        }
        if copy.onlySelectedSites {
            guard !original.excludedSites.isEmpty else { return true }
            return copy.selectedSites.allSatisfy { site in
                !original.excludedSites.contains { excluded in
                    site == excluded || site.hasSuffix("." + excluded)
                        || (excluded.hasSuffix(".*") && (site.hasPrefix(String(excluded.dropLast(1)))
                            || site.contains("." + String(excluded.dropLast(1)))))
                }
            }
        }
        return Set(original.excludedSites).isSubset(of: Set(copy.excludedSites))
    }
}
