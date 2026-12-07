import Foundation
import wBlockCoreService

@main
@MainActor
struct BasicModeTests {
    static func main() {
        testAppModeDefaultsAndSeeding()
        testAnnoyanceChoiceOrdering()
        testBasicBundleDerivationAndStates()
        testCategoricalDefaultsSupport()
        testBasicBundlePartlyOnSnapshotIdentityAndReset()
        testBasicBundleUnownedActiveAndDirty()
        testRegionalLanguageMultiLanguageGroupToggle()
        testSafariHealthPriorityOrder()
        testSafariHealthHysteresisAndTransientNil()
        print("PASS — BasicMode, BasicBundle, and SafariHealth tests")
    }

    private static func testAppModeDefaultsAndSeeding() {
        let suiteName = "wblock.test.appmode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Fresh install seeds to .basic (Standard)
        let seededFresh = AppMode.seedIfNeeded(hasCompletedOnboarding: false, hasCustomContent: false, defaults: defaults)
        precondition(seededFresh == .basic, "Fresh install must seed to .basic")
        precondition(defaults.string(forKey: AppMode.storageKey) == "basic")

        // Stock 3.x upgrader with no custom lists/scripts seeds to .basic (Standard)
        defaults.removeObject(forKey: AppMode.storageKey)
        let seededStockUpgrader = AppMode.seedIfNeeded(hasCompletedOnboarding: true, hasCustomContent: false, defaults: defaults)
        precondition(seededStockUpgrader == .basic, "Stock upgrader without custom content must seed to .basic")
        precondition(defaults.string(forKey: AppMode.storageKey) == "basic")

        // Existing install with custom lists or scripts seeds to .advanced
        defaults.removeObject(forKey: AppMode.storageKey)
        let seededPowerUpgrader = AppMode.seedIfNeeded(hasCompletedOnboarding: true, hasCustomContent: true, defaults: defaults)
        precondition(seededPowerUpgrader == .advanced, "Existing install with custom content must seed to .advanced")
        precondition(defaults.string(forKey: AppMode.storageKey) == "advanced")

        // Explicit choice wins even when onboarding/custom flags differ
        defaults.set(AppMode.basic.rawValue, forKey: AppMode.storageKey)
        precondition(
            AppMode.seedIfNeeded(hasCompletedOnboarding: true, hasCustomContent: true, defaults: defaults) == .basic,
            "seedIfNeeded must preserve existing stored choice"
        )

        // Retired built-ins kept as custom (e.g. Adblock Warning Removal List) must not force Advanced mode
        let retired207 = FilterList(
            name: "Adblock Warning Removal List",
            url: URL(string: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/207_optimized.txt")!,
            category: .annoyances, isCustom: true, isSelected: true
        )
        let userCustom = FilterList(
            name: "My Custom List",
            url: URL(string: "https://example.com/custom.txt")!,
            category: .custom, isCustom: true, isSelected: true
        )
        precondition(
            !AppMode.detectCustomContent(filterLists: [retired207], isRetiredBuiltInURL: FilterListLoader.isRetiredBuiltInURL),
            "Retired built-in converted to custom must not count as user-added custom content"
        )
        precondition(
            AppMode.detectCustomContent(filterLists: [retired207, userCustom], isRetiredBuiltInURL: FilterListLoader.isRetiredBuiltInURL),
            "User-added custom list must still detect custom content"
        )
    }

    private static func testAnnoyanceChoiceOrdering() {
        precondition(
            AnnoyanceChoice.allCases == [.cookies, .popups, .banners, .social, .chat, .general, .ai],
            "Cookie Notices must lead AnnoyanceChoice.allCases"
        )
    }

    private static func testBasicBundleDerivationAndStates() {
        let loader = FilterListLoader()
        var lists = loader.getDefaultFilterLists()

        // Core bundles start .on with default recommended lists
        for core in CoreProtectionBundle.allCases {
            let bundle = BasicBundle.core(core)
            precondition(
                bundle.state(in: lists) == .on,
                "Default catalog should put core bundle \(core.rawValue) in .on state"
            )
        }

        // Security recommended member is strictly uBlock filters – Badware risks
        let securityMembers = BasicBundle.core(.security).memberFilters(in: lists).map(\.name)
        precondition(securityMembers == ["uBlock filters – Badware risks"], "Security members mismatch: \(securityMembers)")

        // Turning off one recommended Ads list puts Ads into .partlyOn
        if let idx = lists.firstIndex(where: { $0.name == "EasyList" }) {
            lists[idx].isSelected = false
        }
        precondition(BasicBundle.core(.ads).state(in: lists) == .partlyOn, "Subset of Ads members must be .partlyOn")

        // Turning off all Ads lists puts Ads into .off
        for idx in lists.indices where !lists[idx].isCustom && lists[idx].category == .ads {
            lists[idx].isSelected = false
        }
        precondition(BasicBundle.core(.ads).state(in: lists) == .off, "Empty Ads selection must be .off")

        // Enabling a non-recommended built-in list (AdGuard Base Filter) makes Ads .partlyOn
        if let idx = lists.firstIndex(where: { $0.name == "AdGuard Base Filter" }) {
            lists[idx].isSelected = true
        }
        precondition(BasicBundle.core(.ads).state(in: lists) == .partlyOn, "Non-recommended built-in Ads list must be .partlyOn")

        // Annoyances start .off in default catalog
        for choice in AnnoyanceChoice.allCases {
            precondition(
                BasicBundle.annoyance(choice).state(in: lists) == .off,
                "Annoyance \(choice.rawValue) should start .off"
            )
        }

        // Enabling only one of Cookie Notices' two lists makes it .partlyOn
        if let idx = lists.firstIndex(where: { $0.name == "AdGuard Cookie Notices" }) {
            lists[idx].isSelected = true
        }
        precondition(BasicBundle.annoyance(.cookies).state(in: lists) == .partlyOn, "One of two Cookie lists must be .partlyOn")

        // Enabling both makes it .on
        if let idx = lists.firstIndex(where: { $0.name == "uBlock filters – Cookie Notices" }) {
            lists[idx].isSelected = true
        }
        precondition(BasicBundle.annoyance(.cookies).state(in: lists) == .on, "Both Cookie lists must be .on")

        // Every Standard mode category toggle uses descriptive wording instead of generic "Enabled" (#1168)
        for bundle in BasicBundle.allCases {
            precondition(!bundle.toggleTitle.isEmpty, "Bundle \(bundle.id) must have a toggleTitle")
            precondition(bundle.toggleTitle != "Enabled", "Bundle \(bundle.id) must not use generic Enabled label")
        }
        precondition(BasicBundle.core(.ads).toggleTitle == "Block Ads")
        precondition(BasicBundle.annoyance(.cookies).toggleTitle == "Block Cookie Notices")

        // Concise peek notes omit redundant category restatements and keep differentiating notes
        if let easyList = lists.first(where: { $0.name == "EasyList" }) {
            precondition(BasicBundle.concisePeekNote(for: easyList) == nil, "EasyList should omit redundant description in Peek")
        }
        if let uboAds = lists.first(where: { $0.name == "uBlock filters – Ads" }) {
            precondition(BasicBundle.concisePeekNote(for: uboAds) != nil, "uBlock Ads should keep its Works alongside EasyList note")
        }
        if let adGuardOther = lists.first(where: { $0.name == "AdGuard Other Annoyances" }) {
            let note = BasicBundle.concisePeekNote(for: adGuardOther) ?? ""
            precondition(note.contains("Google AI Overviews"), "AdGuard Other Annoyances peek note should mention Google AI Overviews")
        }
    }

    private static func testCategoricalDefaultsSupport() {
        var lists = FilterListLoader().getDefaultFilterLists()

        // Only Annoyances and Regional open category picker sheets; core categories
        // use inline recommended checkmarks + Reset to Recommended directly in the list.
        precondition(
            FilterCategorySupport.pickerButtonTitle(for: .annoyances) == "Choose Annoyances",
            "Annoyances must expose Choose Annoyances picker button"
        )
        precondition(
            FilterCategorySupport.pickerButtonTitle(for: .foreign) == "Choose Languages",
            "Regional must expose Choose Languages picker button"
        )
        for category in [FilterListCategory.ads, .privacy, .security, .multipurpose, .experimental, .custom, .all] {
            precondition(
                FilterCategorySupport.pickerButtonTitle(for: category) == nil,
                "Category \(category.rawValue) must not open a category picker sheet"
            )
        }

        // Core category info defaults stay 1:1 with BasicBundle core members, and
        // Reset to Recommended only appears when a core category diverges from defaults.
        for core in CoreProtectionBundle.allCases {
            let fromSupport = FilterCategorySupport.recommendedFilters(for: core.category, in: lists).map(\.id)
            let fromBundle = BasicBundle.core(core).memberFilters(in: lists).map(\.id)
            precondition(!fromSupport.isEmpty, "Core category \(core.rawValue) must have recommended defaults")
            precondition(fromSupport == fromBundle, "FilterCategorySupport and BasicBundle must agree for \(core.rawValue)")
            precondition(!FilterCategorySupport.needsResetToRecommended(for: core.category, in: lists), "Default \(core.rawValue) must not show Reset to Recommended")
        }

        if let easyIdx = lists.firstIndex(where: { $0.name == "EasyList" }) {
            lists[easyIdx].isSelected = false
            precondition(FilterCategorySupport.needsResetToRecommended(for: .ads, in: lists), "Modified Ads must show Reset to Recommended")
            precondition(!FilterCategorySupport.needsResetToRecommended(for: .privacy, in: lists), "Unmodified Privacy must not show Reset to Recommended")
            lists[easyIdx].isSelected = true
        }
        if let baseIdx = lists.firstIndex(where: { $0.name == "AdGuard Base Filter" }) {
            lists[baseIdx].isSelected = true
            precondition(FilterCategorySupport.needsResetToRecommended(for: .ads, in: lists), "Extra optional Ads list must show Reset to Recommended")
            lists[baseIdx].isSelected = false
        }

        // Non-core categories return empty static core defaults and never show inline Reset.
        precondition(FilterCategorySupport.recommendedFilters(for: .multipurpose, in: lists).isEmpty)
        precondition(FilterCategorySupport.recommendedFilters(for: .experimental, in: lists).isEmpty)
        precondition(!FilterCategorySupport.needsResetToRecommended(for: .annoyances, in: lists))
        precondition(!FilterCategorySupport.needsResetToRecommended(for: .multipurpose, in: lists))

        // Out-of-the-box default checkmarks in Advanced mode cover core defaults + Cookie Notices only.
        for filter in lists {
            let isCookieDefault = filter.category == .annoyances && AnnoyanceChoice.cookies.filterNames.contains(filter.name)
            let expected = !filter.isCustom && (FilterListLoader.recommendedFilterNames.contains(filter.name) || isCookieDefault)
            precondition(
                FilterCategorySupport.isDefaultRecommended(filter) == expected,
                "Unexpected Advanced default checkmark for \(filter.name)"
            )
        }

        // Basic mode Customize Lists marks recommended lists whenever a bundle has multiple choices,
        // and omits redundant checkmarks on single-list opt-in bundles.
        for core in CoreProtectionBundle.allCases {
            let bundle = BasicBundle.core(core)
            let scoped = bundle.scopedFilters(in: lists)
            precondition(bundle.showsRecommendedBadges(in: scoped), "Core bundle \(core.rawValue) must show recommended checkmarks")
            for filter in scoped {
                let expected = !filter.isCustom && FilterListLoader.recommendedFilterNames.contains(filter.name)
                precondition(
                    bundle.isRecommendedMember(filter) == expected,
                    "Unexpected recommended membership for \(filter.name) in \(core.rawValue)"
                )
            }
        }

        let multiListAnnoyances: [AnnoyanceChoice] = [.cookies, .popups, .social, .chat, .general]
        for choice in multiListAnnoyances {
            let bundle = BasicBundle.annoyance(choice)
            let scoped = bundle.scopedFilters(in: lists)
            precondition(bundle.showsRecommendedBadges(in: scoped), "Multi-list annoyance \(choice.rawValue) must show recommended checkmarks")
            for filter in scoped {
                precondition(
                    bundle.isRecommendedMember(filter) == choice.filterNames.contains(filter.name),
                    "Unexpected recommended membership for \(filter.name) in \(choice.rawValue)"
                )
            }
        }

        for singleChoice in [AnnoyanceChoice.banners, .ai] {
            let bundle = BasicBundle.annoyance(singleChoice)
            let scoped = bundle.scopedFilters(in: lists)
            precondition(scoped.count == 1, "Expected single scoped list for \(singleChoice.rawValue)")
            precondition(!bundle.showsRecommendedBadges(in: scoped), "Single-list opt-in bundle \(singleChoice.rawValue) must not show recommended checkmark")
        }

        // Custom lists inside a core category are never marked recommended.
        var customAds = FilterList(
            id: UUID(),
            name: "uBlock filters – Ads",
            url: URL(string: "https://example.com/custom-ads.txt")!,
            category: .ads,
            isSelected: true
        )
        customAds.isCustom = true
        precondition(!BasicBundle.core(.ads).isRecommendedMember(customAds), "Custom list must never be marked recommended")
        precondition(!FilterCategorySupport.isDefaultRecommended(customAds), "Custom list must never be marked default recommended")
    }

    private static func testBasicBundlePartlyOnSnapshotIdentityAndReset() {
        var lists = FilterListLoader().getDefaultFilterLists()
        let adsBundle = BasicBundle.core(.ads)

        // Create a custom partly-on selection: EasyList + AdGuard Base Filter only
        for idx in lists.indices where !lists[idx].isCustom && lists[idx].category == .ads {
            lists[idx].isSelected = (lists[idx].name == "EasyList" || lists[idx].name == "AdGuard Base Filter")
        }
        let originalSelected = Set(lists.filter(\.isSelected).map(\.id))
        precondition(adsBundle.state(in: lists) == .partlyOn)

        var memory = BasicBundleToggleMemory()

        // Toggle OFF -> snapshots the exact partlyOn set
        let offChanges = memory.selectionChanges(for: adsBundle, turnOn: false, in: lists)
        apply(offChanges, to: &lists)
        precondition(adsBundle.state(in: lists) == .off, "Toggling partlyOn bundle off must yield .off")
        precondition(memory.hasSnapshot(for: adsBundle), "Snapshot must be recorded when turning off a partlyOn bundle")

        // Toggle ON -> restores exact original set (off -> on is identity)
        let onChanges = memory.selectionChanges(for: adsBundle, turnOn: true, in: lists)
        apply(onChanges, to: &lists)
        let restoredSelected = Set(lists.filter(\.isSelected).map(\.id))
        precondition(restoredSelected == originalSelected, "off -> on on a partlyOn bundle must be an exact identity")
        precondition(adsBundle.state(in: lists) == .partlyOn)

        // Reset to Recommended -> normalizes to recommended members and clears snapshot
        let resetChanges = memory.resetToRecommendedChanges(for: adsBundle, in: lists)
        apply(resetChanges, to: &lists)
        precondition(adsBundle.state(in: lists) == .on, "Reset to Recommended must normalize bundle to .on")
        precondition(!memory.hasSnapshot(for: adsBundle))

        // Custom list inside a core category puts the bundle in .partlyOn and
        // Reset to Recommended disables it (#1150).
        var customInAds = FilterList(
            id: UUID(),
            name: "Custom Ads List",
            url: URL(string: "https://example.com/custom-ads-reset.txt")!,
            category: .ads,
            isSelected: true
        )
        customInAds.isCustom = true
        lists.append(customInAds)
        precondition(adsBundle.state(in: lists) == .partlyOn, "Custom list enabled in Ads must yield .partlyOn")
        let resetCustomChanges = memory.resetToRecommendedChanges(for: adsBundle, in: lists)
        apply(resetCustomChanges, to: &lists)
        precondition(adsBundle.state(in: lists) == .on, "Reset to Recommended must normalize Ads with custom list to .on")
        precondition(!(lists.first { $0.id == customInAds.id }?.isSelected ?? true), "Reset to Recommended must disable custom lists in category")
    }

    private static func testBasicBundleUnownedActiveAndDirty() {
        var lists = FilterListLoader().getDefaultFilterLists()
        precondition(BasicBundle.unownedActiveFilters(in: lists).isEmpty, "Default recommended lists must have no unowned active lists")

        // Turn on a Multipurpose list, an Experimental list, and a custom list
        if let idx = lists.firstIndex(where: { $0.category == .multipurpose }) {
            lists[idx].isSelected = true
        }
        if let idx = lists.firstIndex(where: { $0.category == .experimental }) {
            lists[idx].isSelected = true
        }
        var custom = FilterList(
            id: UUID(),
            name: "My Custom List",
            url: URL(string: "https://example.com/custom.txt")!,
            category: .custom,
            isSelected: true
        )
        custom.isCustom = true
        var customAds = FilterList(
            id: UUID(),
            name: "My Custom Ad List",
            url: URL(string: "https://example.com/custom-ads.txt")!,
            category: .ads,
            isSelected: true
        )
        customAds.isCustom = true
        lists.append(contentsOf: [custom, customAds])

        let unowned = BasicBundle.unownedActiveFilters(in: lists)
        precondition(unowned.count == 3, "Expected 3 unowned active lists, got \(unowned.count)")
        precondition(unowned.contains { $0.id == custom.id }, "Custom list in Other must surface in Also on")
        precondition(!unowned.contains { $0.id == customAds.id }, "Custom list in Ads must stay in Ads scoped lists instead of duplicating in Also on")
        precondition(BasicBundle.core(.ads).scopedFilters(in: lists).contains { $0.id == customAds.id }, "Custom list in Ads must appear in Ads scoped lists")

        // Turning off an unowned custom list or a remembered unowned built-in list keeps it in Also on until explicitly removed.
        if let customIdx = lists.firstIndex(where: { $0.id == custom.id }),
           let multiIdx = lists.firstIndex(where: { $0.category == .multipurpose && $0.isSelected }) {
            let multiID = lists[multiIdx].id
            lists[customIdx].isSelected = false
            lists[multiIdx].isSelected = false
            let surfacedWhileOff = BasicBundle.unownedFilters(in: lists, rememberedIDs: [multiID])
            precondition(surfacedWhileOff.contains { $0.id == custom.id }, "Disabled unowned custom list must stay in Also on")
            precondition(surfacedWhileOff.contains { $0.id == multiID }, "Disabled remembered unowned built-in list must stay in Also on")
            let afterExplicitRemove = BasicBundle.unownedFilters(in: lists, rememberedIDs: [])
            precondition(!afterExplicitRemove.contains { $0.id == multiID }, "Explicitly removed unowned built-in list must leave Also on")
            lists[customIdx].isSelected = true
            lists[multiIdx].isSelected = true
        }

        // Bypass Paywalls Clean Filter is owned by the Extras toggle while BPC script is on,
        // and surfaces under "Also on" only if enabled standalone without the script.
        if let bpcIdx = lists.firstIndex(where: BasicBundle.isPairedBypassPaywallsFilter) {
            lists[bpcIdx].isSelected = true
            let withoutScript = BasicBundle.unownedActiveFilters(in: lists, isBypassPaywallsCleanEnabled: false)
            precondition(withoutScript.contains { $0.id == lists[bpcIdx].id }, "Standalone BPC filter must appear in Also on")
            let withScript = BasicBundle.unownedActiveFilters(in: lists, isBypassPaywallsCleanEnabled: true)
            precondition(!withScript.contains { $0.id == lists[bpcIdx].id }, "BPC filter owned by Extras toggle must stay out of Also on")
            lists[bpcIdx].isSelected = false
        }

        // Mobile App Banners is shown by default on both iOS and macOS in Standard mode.
        precondition(AnnoyanceChoice.defaultIncludesMobileAppBanners, "Mobile App Banners must be included by default on all platforms")
        precondition(AnnoyanceChoice.basicPrimaryChoices() == [.cookies, .popups, .banners])
        precondition(AnnoyanceChoice.basicPrimaryChoices(includeMobileAppBanners: false) == [.cookies, .popups])
        precondition(AnnoyanceChoice.basicStricterChoices == [.social, .chat, .general, .ai])
        if let bannerIdx = lists.firstIndex(where: { !$0.isCustom && $0.name == "AdGuard Mobile App Banners" }) {
            lists[bannerIdx].isSelected = true
            let ownedUnowned = BasicBundle.unownedActiveFilters(in: lists)
            precondition(!ownedUnowned.contains { $0.id == lists[bannerIdx].id }, "Mobile App Banners must be owned in Standard mode")
            let omittedUnowned = BasicBundle.unownedActiveFilters(in: lists, includesMobileAppBannersBundle: false)
            precondition(omittedUnowned.contains { $0.id == lists[bannerIdx].id }, "Mobile App Banners must surface in Also on when omitted")
            lists[bannerIdx].isSelected = false
        }

        // Dirty tracking
        let baseline = Set(lists.filter(\.isSelected).map(\.id))
        precondition(!BasicBundle.core(.privacy).isDirty(in: lists, appliedSelectedIDs: baseline))
        if let idx = lists.firstIndex(where: { $0.name == "EasyPrivacy" }) {
            lists[idx].isSelected = false
        }
        precondition(BasicBundle.core(.privacy).isDirty(in: lists, appliedSelectedIDs: baseline))
        precondition(!BasicBundle.core(.ads).isDirty(in: lists, appliedSelectedIDs: baseline))
    }

    private static func testRegionalLanguageMultiLanguageGroupToggle() {
        let czechSlovak = FilterList(
            id: UUID(),
            name: "EasyList Czech and Slovak",
            url: URL(string: "https://example.com/cs-sk.txt")!,
            category: .foreign,
            isSelected: true,
            languages: ["cs", "sk"]
        )
        let japanese = FilterList(
            id: UUID(),
            name: "AdGuard Japanese Filter",
            url: URL(string: "https://example.com/ja.txt")!,
            category: .foreign,
            isSelected: true,
            languages: ["ja"]
        )
        let lists = [czechSlovak, japanese]

        // Selecting Czech alone must not auto-check Slovak in the picker
        let activeForCzech = BasicBundle.activeRegionalLanguageCodes(in: lists, storedCodes: ["cs", "ja"])
        precondition(activeForCzech == ["cs", "ja"], "Single language from multi-language list must not pull in siblings")

        // Unchecking Czech removes Czech cleanly
        let afterRemovingCzech = BasicBundle.updatedStoredRegionalLanguageCodes(
            previousVisible: activeForCzech,
            newVisible: ["ja"],
            storedCodes: ["cs", "ja"],
            in: lists
        )
        precondition(afterRemovingCzech == ["ja"], "Unchecking Czech must leave only Japanese")

        // Synced/untracked multi-language list shows its languages, and unchecking one removes the whole group without touching other languages
        let activeSynced = BasicBundle.activeRegionalLanguageCodes(in: lists, storedCodes: [])
        precondition(activeSynced == ["cs", "sk", "ja"])
        let afterRemovingSyncedCzech = BasicBundle.updatedStoredRegionalLanguageCodes(
            previousVisible: activeSynced,
            newVisible: ["sk", "ja"],
            storedCodes: [],
            in: lists
        )
        precondition(afterRemovingSyncedCzech == ["ja"], "Unchecking one code from an untracked multi-language list must disable its group while preserving unrelated languages")

        // Fallback language (Catalan -> Spanish/Portuguese, Kashmiri -> IndianList, Luxembourgish -> German+French)
        // must show only the selected fallback language, never auto-check main sibling languages (#1155).
        let spanishPortuguese = FilterList(
            id: UUID(),
            name: "AdGuard Spanish/Portuguese filter",
            url: URL(string: "https://example.com/es-pt.txt")!,
            category: .foreign,
            isSelected: true,
            languages: ["es", "pt"],
            trustLevel: "full"
        )
        let indian = FilterList(
            id: UUID(),
            name: "IndianList",
            url: URL(string: "https://example.com/indian.txt")!,
            category: .foreign,
            isSelected: true,
            languages: ["hi", "bn", "ta", "te"],
            trustLevel: "high"
        )
        let albanianLowTrust = FilterList(
            id: UUID(),
            name: "Adblock List for Albania",
            url: URL(string: "https://example.com/sq.txt")!,
            category: .foreign,
            isSelected: false,
            languages: ["sq"],
            trustLevel: "low"
        )
        let fallbackCatalog = [spanishPortuguese, indian, albanianLowTrust]

        let activeCatalan = BasicBundle.activeRegionalLanguageCodes(in: [spanishPortuguese], storedCodes: ["ca"])
        precondition(activeCatalan == ["ca"], "Fallback language Catalan must display itself rather than Spanish/Portuguese")

        let activeKashmiri = BasicBundle.activeRegionalLanguageCodes(in: [indian], storedCodes: ["ks"])
        precondition(activeKashmiri == ["ks"], "Fallback language Kashmiri must display itself rather than all Indic languages")

        let afterRemovingCatalan = BasicBundle.updatedStoredRegionalLanguageCodes(
            previousVisible: activeCatalan,
            newVisible: [],
            storedCodes: ["ca"],
            in: [spanishPortuguese]
        )
        precondition(afterRemovingCatalan.isEmpty, "Unchecking fallback language Catalan must clear stored selection")

        // Languages whose only available list has low trust must still resolve to a selectable list (#1155).
        let albanianIDs = BasicBundle.recommendedRegionalFilterIDs(for: ["sq"], in: fallbackCatalog)
        precondition(albanianIDs == [albanianLowTrust.id], "Low-trust-only language must still select its list")

        let catalanIDs = BasicBundle.recommendedRegionalFilterIDs(for: ["ca"], in: fallbackCatalog)
        precondition(catalanIDs == [spanishPortuguese.id], "Fallback language must select its fallback filter")
    }

    private static func testSafariHealthPriorityOrder() {
        let now = Date()

        // 1. All blockers off beats everything (even paused, rule limit, applying, failed)
        let s1 = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [false, false, false, false, false],
            scriptsEnabled: false,
            isScriptsStateKnowable: true,
            isWelded: false,
            pausedComponents: .all,
            hasHitRuleLimit: true,
            isApplying: true,
            hasFailed: true,
            failedDuringUpdate: true,
            lastUpdatedDate: now
        ))
        precondition(s1 == .allBlockersOff && s1.action == .openSafariSettings)

        // 2. Some blockers off beats scripts off, paused, etc.
        let s2 = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, false, true, true],
            scriptsEnabled: false,
            isScriptsStateKnowable: true,
            isWelded: false,
            pausedComponents: .all,
            hasHitRuleLimit: true,
            isApplying: true,
            hasFailed: true,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s2 == .someBlockersOff)

        // 3. Scripts extension off beats paused
        let s3 = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, true, true, true],
            scriptsEnabled: false,
            isScriptsStateKnowable: true,
            isWelded: false,
            pausedComponents: .all,
            hasHitRuleLimit: true,
            isApplying: true,
            hasFailed: true,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s3 == .scriptsExtensionOff)

        // 4. Paused (full vs partial) beats rule limit
        let s4Full = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, true, true, true],
            scriptsEnabled: true,
            isScriptsStateKnowable: true,
            isWelded: true,
            pausedComponents: .all,
            hasHitRuleLimit: true,
            isApplying: true,
            hasFailed: true,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s4Full == .paused(components: .all) && s4Full.action == .resume && s4Full.isPaused)
        precondition(s4Full.title == "Protection Paused", "Paused title must be capitalized")
        precondition(s4Full.tone == .orange, "Paused tone must match orange pause banners")

        let s4Partial = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, true, true, true],
            scriptsEnabled: true,
            isScriptsStateKnowable: true,
            isWelded: true,
            pausedComponents: [.filters],
            hasHitRuleLimit: true,
            isApplying: true,
            hasFailed: true,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s4Partial == .paused(components: [.filters]) && s4Partial.isPaused)

        // Pause copy reflects paused parts and keeps the Settings hint for full pauses only (#1162, #1190, #1201)
        let fullSummary = PauseBlockingCopy.pausedSummary(for: .all)
        precondition(fullSummary == "All blocking features are paused.", "Unexpected full pause summary: \(fullSummary)")
        let fullMessage = PauseBlockingCopy.message(for: .all, appMode: .basic, isMacOS: true)
        precondition(
            fullMessage == "All blocking features are paused. Adjust individual components in Settings.",
            "Unexpected full pause message: \(fullMessage)"
        )
        let singleFilterSummary = PauseBlockingCopy.pausedSummary(for: [.filters])
        precondition(singleFilterSummary == "Content Filtering is paused.", "Unexpected single filter summary: \(singleFilterSummary)")
        precondition(
            PauseBlockingCopy.message(for: [.filters], appMode: .basic, isMacOS: false) == "Content Filtering is paused.",
            "Component-specific pause message must omit the Settings hint"
        )
        let singleScriptsSummary = PauseBlockingCopy.pausedSummary(for: [.userScripts])
        precondition(singleScriptsSummary == "Userscripts & Userstyles are paused.", "Unexpected scripts summary: \(singleScriptsSummary)")
        let partialSummary = PauseBlockingCopy.pausedSummary(for: [.filters, .elementZapper])
        precondition(partialSummary.contains("Content Filtering") && partialSummary.contains("Element Zapper") && partialSummary.hasSuffix("are paused.") && !partialSummary.contains("Userscripts"), "Unexpected partial summary: \(partialSummary)")
        precondition(
            PauseBlockingCopy.message(for: [.filters, .elementZapper], appMode: .advanced, isMacOS: true) == partialSummary,
            "Partial pause message must omit the Settings hint"
        )
        precondition(PauseBlockingCopy.componentPickerHint(appMode: .basic, isMacOS: false).contains("Settings"))
        precondition(PauseBlockingCopy.componentPickerHint(appMode: .advanced, isMacOS: false).contains("Settings"))
        precondition(PauseBlockingCopy.componentPickerHint(appMode: .basic, isMacOS: true).contains("Settings"))
        precondition(PauseBlockingCopy.componentPickerHint(appMode: .advanced, isMacOS: true).contains("Settings"))

        // 5. Rule limit hit beats applying & failed
        let s5 = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, true, true, true],
            scriptsEnabled: true,
            isScriptsStateKnowable: true,
            isWelded: true,
            pausedComponents: [],
            hasHitRuleLimit: true,
            isApplying: true,
            hasFailed: true,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s5 == .ruleLimitHit && s5.action == .reviewRuleLimit)

        // 6. Applying beats failed
        let s6 = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, true, true, true],
            scriptsEnabled: true,
            isScriptsStateKnowable: true,
            isWelded: true,
            pausedComponents: [],
            hasHitRuleLimit: false,
            isApplying: true,
            hasFailed: true,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s6 == .applying && s6.action == nil)
        precondition(s6.title == "Applying Filters…", "Applying title must be capitalized")

        // 7. Failed beats protected
        let s7 = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, true, true, true],
            scriptsEnabled: true,
            isScriptsStateKnowable: true,
            isWelded: true,
            pausedComponents: [],
            hasHitRuleLimit: false,
            isApplying: false,
            hasFailed: true,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s7 == .failed(isUpdate: false) && s7.action == .tryAgain)

        // 8. Protected
        let s8 = SafariHealthResolver.resolve(SafariHealthInput(
            hasReadExtensions: true,
            blockerStates: [true, true, true, true, true],
            scriptsEnabled: true,
            isScriptsStateKnowable: true,
            isWelded: true,
            pausedComponents: [],
            hasHitRuleLimit: false,
            isApplying: false,
            hasFailed: false,
            failedDuringUpdate: false,
            lastUpdatedDate: now
        ))
        precondition(s8 == .protected(lastUpdated: now) && s8.action == nil)
    }

    private static func testSafariHealthHysteresisAndTransientNil() {
        var h = SafariExtensionHysteresis()

        // First read degraded -> not welded
        h.record(blockerStates: [true, true, false, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true)
        precondition(!h.isWelded, "Degraded initial read must not weld")

        // All on -> welds immediately
        h.record(blockerStates: [true, true, true, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true)
        precondition(h.isWelded, "All-on must weld immediately")

        // Transient nil scripts read keeps last known true -> stays welded
        h.record(blockerStates: [true, true, true, true, true], rawScriptsEnabled: nil, isScriptsStateKnowable: true)
        precondition(h.isWelded && h.effectiveScriptsEnabled == true, "Transient nil must keep last known scripts state")

        // First off read while welded -> STILL welded (anti-flicker hysteresis)
        h.record(blockerStates: [true, true, false, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true)
        precondition(h.isWelded, "Single off read must NOT un-weld")

        // Recovery resets counter -> stays welded
        h.record(blockerStates: [true, true, true, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true)
        precondition(h.isWelded && h.consecutiveOffReads == 0)

        // Two consecutive off reads -> un-welds!
        h.record(blockerStates: [true, true, false, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true)
        precondition(h.isWelded, "First of two off reads must stay welded")
        precondition(h.isAwaitingOffConfirmation, "First off read while welded must request confirmation poll")
        h.record(blockerStates: [true, true, false, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true)
        precondition(!h.isWelded, "Second consecutive off read must un-weld")
        precondition(!h.isAwaitingOffConfirmation, "Once un-welded, confirmation state clears")

        // OS where scripts state is not knowable (iOS < 26.2): welds on 5/5 blockers alone
        var iosLegacy = SafariExtensionHysteresis()
        iosLegacy.record(blockerStates: [true, true, true, true, true], rawScriptsEnabled: nil, isScriptsStateKnowable: false)
        precondition(iosLegacy.isWelded, "iOS < 26.2 must weld on 5/5 blockers with nil scripts state")
    }

    private static func apply(_ changes: [(id: UUID, selected: Bool)], to lists: inout [FilterList]) {
        for change in changes {
            if let idx = lists.firstIndex(where: { $0.id == change.id }) {
                lists[idx].isSelected = change.selected
            }
        }
    }
}
