import Foundation
import wBlockCoreService

/// Finds custom lists that are copies of another list, such as a uBO list a
/// user added by hand in 3.x next to the built-in one, so both stop compiling
/// the same rules twice.
enum FilterListDuplicates {
    /// At least 90% of the union, without rounding at the boundary.
    static func overlaps(shared: Int, union: Int) -> Bool {
        shared >= union - union / 10
    }

    struct Pair: Equatable {
        /// The list to keep: the built-in one, or the earlier of two custom lists.
        let original: FilterList
        /// The custom list that copies it.
        let copy: FilterList
        var key: String { [original.url.absoluteString, copy.url.absoluteString].sorted().joined(separator: "\n") }
    }

    /// The first pair whose rules overlap by 90% or more of their union. Every
    /// pair has a custom side, and pairs in `dismissed` are skipped. `rules`
    /// returns a list's downloaded rules, or nil before its first download.
    static func firstPair(
        in lists: [FilterList], dismissed: Set<String>, rules: (FilterList) -> Set<String>?
    ) -> Pair? {
        var cache: [UUID: Set<String>?] = [:]
        func ruleSet(_ list: FilterList) -> Set<String>? {
            if let cached = cache[list.id] { return cached }
            let loaded = rules(list).flatMap { $0.isEmpty ? nil : $0 }
            cache[list.id] = loaded
            return loaded
        }
        for (index, later) in lists.enumerated() {
            candidate: for earlier in lists[..<index] where later.isCustom || earlier.isCustom {
                let pair = later.isCustom
                    ? Pair(original: earlier, copy: later) : Pair(original: later, copy: earlier)
                guard !dismissed.contains(pair.key), countsCanMatch(earlier, later),
                      let a = ruleSet(earlier), let b = ruleSet(later) else { continue }
                let (small, large) = a.count <= b.count ? (a, b) : (b, a)
                // Assume every remaining rule matches. Stop as soon as even
                // that best case falls short, without building an intersection.
                var shared = small.count
                var union = large.count
                guard overlaps(shared: shared, union: union) else { continue }
                for rule in small where !large.contains(rule) {
                    shared -= 1
                    union += 1
                    guard overlaps(shared: shared, union: union) else { continue candidate }
                }
                return pair
            }
        }
        return nil
    }

    /// Lists this far apart in size can't reach the threshold, so skip reading them.
    private static func countsCanMatch(_ a: FilterList, _ b: FilterList) -> Bool {
        guard let x = a.sourceRuleCount, let y = b.sourceRuleCount, x > 0, y > 0 else { return true }
        return overlaps(shared: min(x, y), union: max(x, y))
    }
}
