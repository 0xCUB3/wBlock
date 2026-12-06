import Foundation
import wBlockCoreService

enum FilterCategorySupport {
    /// Core protection bundle backing a category with static default lists.
    static func coreBundle(for category: FilterListCategory) -> CoreProtectionBundle? {
        switch category {
        case .ads: .ads
        case .privacy: .privacy
        case .security: .security
        default: nil
        }
    }

    /// Categories with recommended defaults explain themselves and expose those
    /// defaults in a category info sheet: Ads, Privacy, Security, Annoyances,
    /// and Regional. Categories with no defaults have no info button.
    static func description(for category: FilterListCategory) -> String? {
        if let core = coreBundle(for: category) {
            return core.subtitle
        }
        switch category {
        case .annoyances:
            return NSLocalizedString(
                "Removes cookie notices, pop-ups, banners, and other distracting elements.",
                comment: "Annoyances category description"
            )
        case .foreign:
            return NSLocalizedString(
                "Lists for websites and languages of specific regions.",
                comment: "Regional category description"
            )
        default:
            return nil
        }
    }

    /// Built-in default lists for a core category (Ads, Privacy, Security),
    /// derived from `BasicBundle` so Basic and Advanced modes always agree.
    static func recommendedFilters(
        for category: FilterListCategory,
        in filterLists: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> [FilterList] {
        guard let core = coreBundle(for: category) else { return [] }
        return BasicBundle.core(core).memberFilters(in: filterLists, recommendedNames: recommendedNames)
    }
}
