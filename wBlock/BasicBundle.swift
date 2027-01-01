import Foundation
import SwiftUI
import wBlockCoreService

/// Core Protection instrument bundles shown in Basic mode's 3-up trio.
/// Members are derived directly from `FilterListLoader.recommendedFilterNames`
/// split by category so there is never a duplicate filter table.
enum CoreProtectionBundle: String, CaseIterable, Identifiable, Hashable, Sendable {
    case ads, privacy, security

    var id: String { rawValue }
    var tint: Color { .accentColor }

    var category: FilterListCategory {
        switch self { case .ads: .ads; case .privacy: .privacy; case .security: .security }
    }

    var titleKey: String {
        switch self { case .ads: "Ads"; case .privacy: "Privacy"; case .security: "Security" }
    }

    var localizedTitle: String { NSLocalizedString(titleKey, comment: "Core protection bundle title") }

    var toggleTitle: String {
        switch self {
        case .ads: NSLocalizedString("Block Ads", comment: "Core protection bundle toggle title")
        case .privacy: NSLocalizedString("Block Trackers", comment: "Core protection bundle toggle title")
        case .security: NSLocalizedString("Block Malware & Scams", comment: "Core protection bundle toggle title")
        }
    }

    var subtitle: String {
        switch self {
        case .ads: NSLocalizedString("Blocks most ads on websites and videos.", comment: "Ads core bundle description")
        case .privacy: NSLocalizedString("Stops most trackers that follow you around the web and strips tracking from links.", comment: "Privacy core bundle description")
        case .security: NSLocalizedString("Blocks sites known to carry malware, scams, and phishing attempts.", comment: "Security core bundle description")
        }
    }

    var examples: [String] {
        switch self {
        case .ads: [
            NSLocalizedString("Stops online ads from bothering you", comment: "Ads example 1"),
            NSLocalizedString("Prevents sneaky hidden ads", comment: "Ads example 2"),
            NSLocalizedString("Removes annoying banner ads", comment: "Ads example 3"),
        ]
        case .privacy: [
            NSLocalizedString("Keeps your info safe from trackers", comment: "Privacy example 1"),
            NSLocalizedString("Blocks websites from spying on you", comment: "Privacy example 2"),
            NSLocalizedString("Limits how much is tracked about you", comment: "Privacy example 3"),
        ]
        case .security: [
            NSLocalizedString("Guards against dangerous website tricks", comment: "Security example 1"),
            NSLocalizedString("Shields your device from bad sites", comment: "Security example 2"),
            NSLocalizedString("Reduces the risk of nasty surprises online", comment: "Security example 3"),
        ]
        }
    }

    /// Shield glyphs are reserved strictly for the Hero medallion.
    var symbolName: String {
        switch self { case .ads: "nosign"; case .privacy: "eye.slash.fill"; case .security: "lock.fill" }
    }
}

/// Visual metadata for `AnnoyanceChoice` rows in Basic mode and Onboarding.
extension AnnoyanceChoice {
    var symbolName: String {
        switch self {
        case .cookies: "doc.plaintext.fill"
        case .popups: "macwindow.badge.plus"
        case .banners: "iphone"
        case .social: "bubble.left.and.bubble.right.fill"
        case .chat: "message.fill"
        case .general: "sparkles.rectangle.stack.fill"
        case .ai: "cpu.fill"
        }
    }

    var tint: Color {
        .accentColor
    }

    var toggleTitle: String {
        switch self {
        case .cookies: NSLocalizedString("Block Cookie Notices", comment: "Annoyance bundle toggle title")
        case .popups: NSLocalizedString("Block Pop-ups", comment: "Annoyance bundle toggle title")
        case .banners: NSLocalizedString("Block Mobile App Banners", comment: "Annoyance bundle toggle title")
        case .social: NSLocalizedString("Block Social Widgets", comment: "Annoyance bundle toggle title")
        case .chat: NSLocalizedString("Block Chat Widgets", comment: "Annoyance bundle toggle title")
        case .general: NSLocalizedString("Block General Annoyances", comment: "Annoyance bundle toggle title")
        case .ai: NSLocalizedString("Block AI Content", comment: "Annoyance bundle toggle title")
        }
    }

    var examples: [String] {
        switch self {
        case .cookies:
            [
                NSLocalizedString("Hides annoying cookie choice banners", comment: "Cookies example 1"),
                NSLocalizedString("Skips those \"We use cookies\" pop-ups", comment: "Cookies example 2"),
                NSLocalizedString("Lets you avoid cookie consent clicks", comment: "Cookies example 3"),
            ]
        case .popups:
            [
                NSLocalizedString("Stops those sudden window pop-ups", comment: "Popups example 1"),
                NSLocalizedString("Hides newsletter and promo pop-ups", comment: "Popups example 2"),
                NSLocalizedString("Blocks site notification prompts", comment: "Popups example 3"),
            ]
        case .banners:
            [
                NSLocalizedString("Removes the \"Install app\" pushy banners", comment: "Banners example 1"),
                NSLocalizedString("Hides those irritating download prompts", comment: "Banners example 2"),
                NSLocalizedString("Stops sites from forcing you to get apps", comment: "Banners example 3"),
            ]
        case .social:
            [
                NSLocalizedString("Takes off social media buttons", comment: "Social example 1"),
                NSLocalizedString("Erases \"Like\" and share icons on sites", comment: "Social example 2"),
                NSLocalizedString("Removes those distracting social links", comment: "Social example 3"),
            ]
        case .chat:
            [
                NSLocalizedString("Skips those intrusive chat windows", comment: "Chat example 1"),
                NSLocalizedString("Hides chat invitations on sites", comment: "Chat example 2"),
                NSLocalizedString("Removes pushy \"Talk to us\" pop-ups", comment: "Chat example 3"),
            ]
        case .general:
            [
                NSLocalizedString("Makes web pages cleaner and neater", comment: "General annoyances example 1"),
                NSLocalizedString("Removes distracting elements from sites", comment: "General annoyances example 2"),
                NSLocalizedString("Helps pages look less cluttered", comment: "General annoyances example 3"),
            ]
        case .ai:
            [
                NSLocalizedString("Hides AI summaries on search pages", comment: "AI example 1"),
                NSLocalizedString("Hides AI chat and assistant buttons on sites", comment: "AI example 2"),
                NSLocalizedString("Removes AI sidebars and widgets", comment: "AI example 3"),
            ]
        }
    }

    /// Primary everyday annoyances shown directly in Standard Filters and Onboarding.
    static func basicPrimaryChoices(includeMobileAppBanners: Bool = defaultIncludesMobileAppBanners) -> [AnnoyanceChoice] {
        includeMobileAppBanners ? [.cookies, .popups, .banners] : [.cookies, .popups]
    }

    static let basicStricterChoices: [AnnoyanceChoice] = [.social, .chat, .general, .ai]
    static var defaultIncludesMobileAppBanners: Bool { true }

    var legacyEquivalentFilterNames: Set<String> {
        let targets = Set(filterNames)
        var names = Set(FilterListLoader.adGuardAnnoyanceSwaps.compactMap { targets.contains($1) ? $0 : nil })
        names.formUnion(FilterListLoader.adGuardTopicAnnoyanceSwaps.compactMap { targets.isDisjoint(with: $1) ? nil : $0 })
        return names
    }
}

enum BasicBundleState: Equatable, Sendable {
    case off, on, partlyOn

    var accessibilityLabel: String {
        switch self {
        case .off: NSLocalizedString("Off", comment: "Bundle state")
        case .on: NSLocalizedString("On", comment: "Bundle state")
        case .partlyOn: NSLocalizedString("Custom", comment: "Bundle state")
        }
    }
}

enum BasicBundle: Hashable, Identifiable, Sendable {
    case core(CoreProtectionBundle)
    case annoyance(AnnoyanceChoice)

    var id: String {
        switch self { case .core(let c): "core.\(c.rawValue)"; case .annoyance(let a): "annoyance.\(a.rawValue)" }
    }
    static var allCases: [BasicBundle] { CoreProtectionBundle.allCases.map(Self.core) + AnnoyanceChoice.allCases.map(Self.annoyance) }
    var titleKey: String { switch self { case .core(let c): c.titleKey; case .annoyance(let a): a.title } }
    var localizedTitle: String { NSLocalizedString(titleKey, comment: "Basic bundle title") }
    var toggleTitle: String { switch self { case .core(let c): c.toggleTitle; case .annoyance(let a): a.toggleTitle } }
    var subtitle: String { switch self { case .core(let c): c.subtitle; case .annoyance(let a): a.subtitle } }
    var examples: [String] { switch self { case .core(let c): c.examples; case .annoyance(let a): a.examples } }
    var symbolName: String { switch self { case .core(let c): c.symbolName; case .annoyance(let a): a.symbolName } }
    var tint: Color { switch self { case .core(let c): c.tint; case .annoyance(let a): a.tint } }
    var category: FilterListCategory { switch self { case .core(let c): c.category; case .annoyance: .annoyances } }

    /// Built-in lists owned by this bundle.
    func ownedFilters(
        in filters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> [FilterList] {
        switch self {
        case .core(let core):
            return filters.filter { !$0.isCustom && $0.category == core.category }
        case .annoyance(let choice):
            let names = Set(choice.filterNames).union(choice.legacyEquivalentFilterNames)
            return filters.filter { !$0.isCustom && $0.category == .annoyances && names.contains($0.name) }
        }
    }

    /// True when `filter` belongs to this bundle's recommended default set.
    func isRecommendedMember(
        _ filter: FilterList,
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> Bool {
        guard !filter.isCustom else { return false }
        switch self {
        case .core(let core):
            return filter.category == core.category && recommendedNames.contains(filter.name)
        case .annoyance(let choice):
            return filter.category == .annoyances && choice.filterNames.contains(filter.name)
        }
    }

    /// Built-in lists that turning this bundle ON (fresh / reset) enables.
    func memberFilters(
        in filters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> [FilterList] {
        filters.filter { isRecommendedMember($0, recommendedNames: recommendedNames) }
    }

    /// Show per-list recommended checkmarks in Customize Lists whenever a bundle
    /// has more than one list to choose between (recommended vs optional/legacy).
    func showsRecommendedBadges(
        in scopedFilters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> Bool {
        scopedFilters.count > 1 && scopedFilters.contains { isRecommendedMember($0, recommendedNames: recommendedNames) }
    }

    /// Tooltip/popover explanation for the gray recommended checkmark inside
    /// Customize Lists: default-on bundles say "defaults", opt-in annoyance
    /// bundles explain the list is recommended when that category is enabled.
    var recommendedIndicatorMessage: LocalizedStringKey {
        switch self {
        case .core:
            "Recommended by default"
        case .annoyance(let choice):
            AnnoyanceChoice.recommended.contains(choice)
                ? "Recommended by default"
                : "Recommended for this category"
        }
    }

    /// Derives `.off`, `.on`, or `.partlyOn` directly from `filters`.
    /// Core bundles inspect `scopedFilters` so custom lists placed in that
    /// category also participate in custom state and Reset to Recommended.
    /// AdGuard Mobile Ads is recommended on iPhone only, and iCloud Sync turns
    /// it on for an iPad too, so there it doesn't count as a customization (#1308).
    func state(
        in filters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> BasicBundleState {
        let scoped = scopedFilters(in: filters, recommendedNames: recommendedNames)
        let selectedScopedIDs = Set(scoped.filter(\.isSelected).map(\.id))
        if selectedScopedIDs.isEmpty {
            return .off
        }
        let memberIDs = Set(memberFilters(in: filters, recommendedNames: recommendedNames).map(\.id))
        let iPhoneOnlyIDs = Set(scoped.filter {
            !$0.isCustom && $0.name == FilterListLoader.mobileAdsFilterName && !memberIDs.contains($0.id)
        }.map(\.id))
        if !memberIDs.isEmpty && selectedScopedIDs.subtracting(iPhoneOnlyIDs) == memberIDs {
            return .on
        }
        return .partlyOn
    }

    /// Lists shown in this bundle's scoped "All N lists" sheet.
    /// Core bundles include custom lists placed in that category so they live
    /// in their category instead of being duplicated under "Also on".
    func scopedFilters(
        in filters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> [FilterList] {
        switch self {
        case .core(let core):
            return filters.filter { $0.category == core.category }
        case .annoyance(let choice):
            let owned = ownedFilters(in: filters, recommendedNames: recommendedNames)
            if !owned.isEmpty { return owned }
            return filters.filter { !$0.isCustom && $0.category == .annoyances && choice.filterNames.contains($0.name) }
        }
    }

    /// Concise differentiating note for a filter list inside Standard mode's
    /// inline bundle list dropdown. Returns `nil` when the bundle header and
    /// examples already cover what the list does.
    static func concisePeekNote(for filter: FilterList) -> String? {
        if filter.isCustom {
            let trimmed = filter.localizedDisplayDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        switch filter.name {
        case "uBlock filters – Ads", "AdGuard Base Filter", "EasyPrivacy":
            return NSLocalizedString("Works alongside EasyList.", comment: "Concise bundle list note")
        case "AdGuard Mobile Filter":
            return NSLocalizedString("Recommended for iPhone.", comment: "Concise bundle list note")
        case "uBlock filters – Quick fixes":
            return NSLocalizedString("Fixes sites broken by other lists.", comment: "Concise bundle list note")
        case "uBlock filters – Unbreak":
            return NSLocalizedString("Keeps sites working when other lists break them.", comment: "Concise bundle list note")
        case "uBlock filters – Privacy":
            return NSLocalizedString("Also removes tracking parameters from URLs.", comment: "Concise bundle list note")
        case "AdGuard URL Tracking Protection Filter":
            return NSLocalizedString("Removes tracking parameters from URLs.", comment: "Concise bundle list note")
        case "Actually Legitimate URL Shortener Tool":
            return NSLocalizedString("Cleans unneeded parameters from links.", comment: "Concise bundle list note")
        case "wBlock Ad and Tracking Hosts":
            return NSLocalizedString("Catches hosts other lists miss.", comment: "Concise bundle list note")
        case "Block Outsider Intrusion into LAN":
            return NSLocalizedString("Stops public sites from reaching your local network.", comment: "Concise bundle list note")
        case "Phishing URL Blocklist":
            return NSLocalizedString("Blocks phishing pages.", comment: "Concise bundle list note")
        case "Dandelion Sprout's Anti-Malware List":
            return NSLocalizedString("Blocks malware redirects and scams.", comment: "Concise bundle list note")
        case "uBlock filters – Cookie Notices", "uBlock filters – Annoyances":
            return NSLocalizedString("Works alongside AdGuard or EasyList.", comment: "Concise bundle list note")
        case "AdGuard Other Annoyances":
            return NSLocalizedString("Hides Google AI Overviews and other distractions.", comment: "Concise bundle list note")
        case "EasyList – Newsletter Notices":
            return NSLocalizedString("Hides newsletter sign-up prompts.", comment: "Concise bundle list note")
        case "EasyList – Notifications":
            return NSLocalizedString("Hides notification prompts.", comment: "Concise bundle list note")
        default:
            return nil
        }
    }

    /// True iff any filter surfaced under this bundle differs from `appliedSelectedIDs`.
    func isDirty(
        in filters: [FilterList],
        appliedSelectedIDs: Set<UUID>,
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> Bool {
        let scoped = scopedFilters(in: filters, recommendedNames: recommendedNames)
        return scoped.contains { $0.isSelected != appliedSelectedIDs.contains($0.id) }
    }

    /// Built-in filter paired with the Bypass Paywalls Clean extra.
    static func isPairedBypassPaywallsFilter(_ filter: FilterList) -> Bool {
        guard !filter.isCustom else { return false }
        let candidates = ["Bypass Paywalls Clean Filter", "Bypass Paywalls Filter", "Bypass Paywalls"]
        return candidates.contains(where: { filter.name.localizedCaseInsensitiveContains($0) })
    }

    /// Every selected list that no Basic bundle shown on this platform, no
    /// built-in Regional language filter, and no paired Extras toggle owns
    /// (custom lists, Multipurpose, Experimental, standalone Bypass Paywalls
    /// Clean Filter when its Extras script is off, and Mobile App Banners on
    /// macOS if synced from iOS).
    static func unownedActiveFilters(
        in filters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames,
        isBypassPaywallsCleanEnabled: Bool = false,
        includesMobileAppBannersBundle: Bool = AnnoyanceChoice.defaultIncludesMobileAppBanners
    ) -> [FilterList] {
        unownedFilters(
            in: filters,
            rememberedIDs: [],
            recommendedNames: recommendedNames,
            isBypassPaywallsCleanEnabled: isBypassPaywallsCleanEnabled,
            includesMobileAppBannersBundle: includesMobileAppBannersBundle
        ).filter(\.isSelected)
    }

    /// Every list surfaced under Standard mode's "Also on" row: unowned custom
    /// lists stay listed even when turned off until explicitly deleted, and
    /// unowned built-in lists stay listed while selected or in `rememberedIDs`
    /// until explicitly removed.
    static func unownedFilters(
        in filters: [FilterList],
        rememberedIDs: Set<UUID> = [],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames,
        isBypassPaywallsCleanEnabled: Bool = false,
        includesMobileAppBannersBundle: Bool = AnnoyanceChoice.defaultIncludesMobileAppBanners
    ) -> [FilterList] {
        let ownedIDs = ownedFilterIDs(
            in: filters,
            recommendedNames: recommendedNames,
            isBypassPaywallsCleanEnabled: isBypassPaywallsCleanEnabled,
            includesMobileAppBannersBundle: includesMobileAppBannersBundle
        )
        return filters.filter { filter in
            guard !ownedIDs.contains(filter.id) else { return false }
            return filter.isSelected || filter.isCustom || rememberedIDs.contains(filter.id)
        }
    }

    /// True iff any built-in Regional list differs from `appliedSelectedIDs`.
    static func isLanguagesDirty(in filters: [FilterList], appliedSelectedIDs: Set<UUID>) -> Bool {
        filters.contains { !$0.isCustom && $0.category == .foreign && ($0.isSelected != appliedSelectedIDs.contains($0.id)) }
    }

    /// Returns the built-in `.foreign` filter IDs to enable for `languages` in
    /// Standard mode. Uses recommended filters for each language, falling back
    /// to non-superseded optional filters when a language only has low-trust
    /// lists (such as Albanian or Dhivehi) so every picker entry is selectable.
    static func recommendedRegionalFilterIDs(
        for languages: Set<String>,
        in filters: [FilterList]
    ) -> Set<UUID> {
        let foreignLists = filters.filter { !$0.isCustom && $0.category == .foreign }
        guard !languages.isEmpty, !foreignLists.isEmpty else { return [] }

        var selectedIDs = Set<UUID>()
        for code in Set(languages.map(RegionalLanguageOption.canonicalCode)) {
            let targets = RegionalLanguageOption.expanding([code])
            let matching = foreignLists.filter { filter in
                !Set(filter.languages.map(RegionalLanguageOption.canonicalCode)).isDisjoint(with: targets)
            }
            guard !matching.isEmpty else { continue }
            let buckets = ForeignFilterOrganizer.recommendationBuckets(from: matching)
            if !buckets.recommended.isEmpty {
                selectedIDs.formUnion(buckets.recommended.map(\.id))
            } else {
                let fallback = buckets.optional.filter { !ForeignFilterOrganizer.isSuperseded($0) }
                selectedIDs.formUnion((fallback.isEmpty ? buckets.optional : fallback).map(\.id))
            }
        }
        return selectedIDs
    }

    private static func expandedStoredCodes(_ storedCodes: Set<String>) -> (normalized: Set<String>, expanded: [String: Set<String>]) {
        let normalized = Set(storedCodes.map(RegionalLanguageOption.canonicalCode))
        let expanded = Dictionary(uniqueKeysWithValues: normalized.map { ($0, RegionalLanguageOption.expanding([$0])) })
        return (normalized, expanded)
    }

    static func activeRegionalLanguageCodes(in filters: [FilterList], storedCodes: Set<String>) -> Set<String> {
        let foreignSelected = filters.filter { !$0.isCustom && $0.category == .foreign && $0.isSelected }
        guard !foreignSelected.isEmpty else { return [] }
        let (normalizedStored, expandedByStored) = expandedStoredCodes(storedCodes)
        var active = Set<String>()
        for filter in foreignSelected {
            let filterCodes = Set(filter.languages.map(RegionalLanguageOption.canonicalCode))
            let matchedStored = normalizedStored.filter { !(expandedByStored[$0] ?? [$0]).isDisjoint(with: filterCodes) }
            active.formUnion(matchedStored.isEmpty ? filterCodes : matchedStored)
        }
        return active
    }

    static func updatedStoredRegionalLanguageCodes(
        previousVisible: Set<String>,
        newVisible: Set<String>,
        storedCodes: Set<String>,
        in filters: [FilterList]
    ) -> Set<String> {
        let (normalizedStored, expandedByStored) = expandedStoredCodes(storedCodes)
        let removed = previousVisible.subtracting(newVisible)
        var next = normalizedStored.intersection(previousVisible).union(newVisible.subtracting(previousVisible)).subtracting(removed)
        for filter in filters where !filter.isCustom && filter.category == .foreign && filter.isSelected {
            let filterCodes = Set(filter.languages.map(RegionalLanguageOption.canonicalCode))
            guard !normalizedStored.contains(where: { !(expandedByStored[$0] ?? [$0]).isDisjoint(with: filterCodes) }) else { continue }
            if filterCodes.isDisjoint(with: removed) { next.formUnion(filterCodes.intersection(newVisible)) }
        }
        return next
    }

    /// True iff any unowned list differs from `appliedSelectedIDs`.
    static func isUnownedDirty(
        in filters: [FilterList],
        appliedSelectedIDs: Set<UUID>,
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames,
        isBypassPaywallsCleanEnabled: Bool = false,
        includesMobileAppBannersBundle: Bool = AnnoyanceChoice.defaultIncludesMobileAppBanners
    ) -> Bool {
        let ownedIDs = ownedFilterIDs(
            in: filters,
            recommendedNames: recommendedNames,
            isBypassPaywallsCleanEnabled: isBypassPaywallsCleanEnabled,
            includesMobileAppBannersBundle: includesMobileAppBannersBundle
        )
        return filters.contains { !ownedIDs.contains($0.id) && ($0.isSelected != appliedSelectedIDs.contains($0.id)) }
    }

    private static func ownedFilterIDs(
        in filters: [FilterList],
        recommendedNames: Set<String>,
        isBypassPaywallsCleanEnabled: Bool,
        includesMobileAppBannersBundle: Bool
    ) -> Set<UUID> {
        var ownedIDs = Set<UUID>()
        for bundle in allCases {
            if !includesMobileAppBannersBundle, case .annoyance(.banners) = bundle {
                continue
            }
            ownedIDs.formUnion(bundle.scopedFilters(in: filters, recommendedNames: recommendedNames).map(\.id))
        }
        for filter in filters where !filter.isCustom && filter.category == .foreign {
            ownedIDs.insert(filter.id)
        }
        if isBypassPaywallsCleanEnabled {
            for filter in filters where isPairedBypassPaywallsFilter(filter) {
                ownedIDs.insert(filter.id)
            }
        }
        return ownedIDs
    }
}

/// In-memory snapshot memory so turning a bundle whose lists differ from its
/// recommended ones off and back on is an exact identity. Only Reset to Recommended normalizes to `members(b)`.
struct BasicBundleToggleMemory: Sendable {
    private var snapshots: [String: Set<UUID>] = [:]

    private static func diffSelection(_ scoped: [FilterList], targetIDs: Set<UUID>) -> [(id: UUID, selected: Bool)] {
        scoped.compactMap { let desired = targetIDs.contains($0.id); return $0.isSelected == desired ? nil : ($0.id, desired) }
    }

    mutating func selectionChanges(
        for bundle: BasicBundle,
        turnOn: Bool,
        in filters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> [(id: UUID, selected: Bool)] {
        let scoped = bundle.scopedFilters(in: filters, recommendedNames: recommendedNames)
        if !turnOn {
            let selectedIDs = Set(scoped.filter(\.isSelected).map(\.id))
            let memberIDs = Set(bundle.memberFilters(in: filters, recommendedNames: recommendedNames).map(\.id))
            if !selectedIDs.isEmpty && selectedIDs != memberIDs {
                snapshots[bundle.id] = selectedIDs
            } else {
                snapshots.removeValue(forKey: bundle.id)
            }
            return scoped.filter(\.isSelected).map { ($0.id, false) }
        }
        let validSaved = snapshots.removeValue(forKey: bundle.id)?.intersection(Set(scoped.map(\.id)))
        let targetIDs = (validSaved?.isEmpty == false ? validSaved! : nil)
            ?? Set(bundle.memberFilters(in: filters, recommendedNames: recommendedNames).map(\.id))
        return Self.diffSelection(scoped, targetIDs: targetIDs)
    }

    mutating func resetToRecommendedChanges(
        for bundle: BasicBundle,
        in filters: [FilterList],
        recommendedNames: Set<String> = FilterListLoader.recommendedFilterNames
    ) -> [(id: UUID, selected: Bool)] {
        snapshots.removeValue(forKey: bundle.id)
        let scoped = bundle.scopedFilters(in: filters, recommendedNames: recommendedNames)
        let memberIDs = Set(bundle.memberFilters(in: filters, recommendedNames: recommendedNames).map(\.id))
        return Self.diffSelection(scoped, targetIDs: memberIDs)
    }

    func hasSnapshot(for bundle: BasicBundle) -> Bool { snapshots[bundle.id] != nil }
}
