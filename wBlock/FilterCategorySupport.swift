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

    /// Only categories with interactive pickers expose a category picker button:
    /// Regional picks languages, and Annoyances groups lists by topic (#1087, #1203).
    /// Ads, Privacy, and Security show inline checkmarks and Reset to Recommended
    /// directly in the list instead.
    static func pickerButtonTitle(for category: FilterListCategory) -> String? {
        switch category {
        case .annoyances: "Choose Annoyances"
        case .foreign: "Choose Languages"
        default: nil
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

    /// True when a core category differs from its recommended defaults, so
    /// Advanced mode surfaces a direct inline "Reset to Recommended" action.
    static func needsResetToRecommended(
        for category: FilterListCategory,
        in filterLists: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> Bool {
        guard let core = coreBundle(for: category) else { return false }
        return BasicBundle.core(core).state(in: filterLists, recommendedNames: recommendedNames) != .on
    }

    /// What Fix This Site leaves on: the defaults, the built-in malware and scam lists, and every
    /// regional list when no languages were ever chosen to tell them apart.
    static func staysOnInSiteFix(_ filter: FilterList, selectedLanguages: Set<String>? = nil) -> Bool {
        guard !filter.isCustom else { return false }
        if filter.category == .security || isDefaultRecommended(filter, selectedLanguages: selectedLanguages) { return true }
        let languages = selectedLanguages
            ?? Set(UserDefaults(suiteName: GroupIdentifier.shared.value)?.stringArray(forKey: "onboardingSelectedLanguages") ?? [])
        return filter.category == .foreign && languages.isEmpty
    }

    /// True for built-in lists enabled in wBlock's out-of-the-box defaults:
    /// Ads, Privacy, Security (`FilterListLoader.recommendedFilterNames`) and
    /// Cookie Notices (`AnnoyanceChoice.recommended`).
    static func isDefaultRecommended(
        _ filter: FilterList,
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames,
        selectedLanguages: Set<String>? = nil
    ) -> Bool {
        guard !filter.isCustom else { return false }
        if recommendedNames.contains(filter.name) {
            return true
        }
        if filter.category == .annoyances {
            return AnnoyanceChoice.recommended.contains { $0.filterNames.contains(filter.name) }
        }
        if filter.category == .foreign {
            let codes = selectedLanguages ?? Set(
                (UserDefaults(suiteName: GroupIdentifier.shared.value)?
                    .stringArray(forKey: "onboardingSelectedLanguages") ?? [])
                    .map(RegionalLanguageOption.canonicalCode)
            )
            guard !codes.isEmpty else { return false }
            let expanded = RegionalLanguageOption.expanding(codes)
            let filterCodes = Set(filter.languages.map(RegionalLanguageOption.canonicalCode))
            return !filterCodes.isDisjoint(with: expanded) && ForeignFilterOrganizer.isRecommended(filter)
        }
        return false
    }
}
