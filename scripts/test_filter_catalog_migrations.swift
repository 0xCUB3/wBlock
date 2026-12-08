import Foundation
import wBlockCoreService

private final class TestLoader: FilterListLoader {
    let container: URL
    init(container: URL) { self.container = container }
    override func getSharedContainerURL() -> URL? { container }
}

@main struct FilterCatalogMigrationTests {
    static func main() throws {
        let fm = FileManager.default
        let container = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: container) }
        let loader = TestLoader(container: container)
        for (url, trusted) in [
            ("https://filters.adtidy.org/extension/chromium/filters/2.txt", true),
            ("https://filters.adtidy.org/extension/ublock/filters/2_without_easylist.txt", true),
            ("https://filters.adtidy.org/extension/ublock/filters/4.txt", true),
            ("https://filters.adtidy.org/ios/filters/20.txt", true),
            ("https://filters.adtidy.org/ios/filters/101.txt", false),
            ("https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/17_optimized.txt", true),
            ("https://raw.githubusercontent.com/AdguardTeam/AdguardFilters/master/BaseFilter/sections/general.txt", true),
            ("https://filters.adtidy.org/extension/chromium/filters/101.txt", false),
            ("https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/118_optimized.txt", false),
            ("https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt", true),
            ("https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/filters/filters.txt", true),
            ("http://ublockorigin.github.io/uAssets/filters/filters.txt", false),
            ("https://raw.githubusercontent.com/uBlockOrigin/../other/repo/main/list.txt", false),
            ("https://raw.githubusercontent.com/uBlockOrigin/%2e%2e/other/repo/main/list.txt", false),
            ("https://cdn.jsdelivr.net/gh/uBlockOrigin/../other/repo/list.txt", false),
        ] {
            let list = FilterList(name: "test", url: URL(string: url)!, category: .ads)
            precondition(list.isTrustedSource == trusted, "incorrect trust for \(url)")
        }
        let defaults = loader.getDefaultFilterLists()
        let replacements = [
            ("Fanboy's Anti-AI Suggestions", "https://raw.githubusercontent.com/easylist/easylist/refs/heads/master/fanboy-addon/fanboy_ai_suggestions.txt", "Stevo's AI Blocklist"),
        ]
        for (oldName, oldURL, newName) in replacements {
            let current = defaults.first { $0.name == newName }!
            for selected in [false, true] {
                var old = FilterList(name: oldName, url: URL(string: oldURL)!, category: .foreign, isSelected: selected)
                old.etag = "old-etag"
                old.serverLastModified = "old-date"
                let migrated = loader.migrateFilterURLs(in: [old])
                let hydrated = FilterListSetup.hydrate(migrated, defaults: defaults)[0]
                precondition(hydrated.url == current.url && hydrated.name == newName)
                precondition(hydrated.id == old.id && hydrated.isSelected == selected)
                precondition(hydrated.etag == nil && hydrated.serverLastModified == nil)
                precondition(loader.migrateFilterURLs(in: [hydrated]) == [hydrated])
                old.isCustom = true
                precondition(loader.migrateFilterURLs(in: [old]) == [old])
            }
            let filename = ContentBlockerIncrementalCache.localFilename(for: current)
            let newURL = container.appendingPathComponent(filename)
            let newBaseline = container.appendingPathComponent("diff-baseline-\(filename)")
            for prefix in ["", "diff-baseline-"] {
                let oldFile = ContentBlockerIncrementalCache.safeLegacyFileURL(name: oldName, containerURL: container, prefix: prefix)!
                try "! Title: \(oldName)\n||old.example^".write(to: oldFile, atomically: true, encoding: .utf8)
            }
            try "! Title: \(oldName)\n||old.example^".write(to: newURL, atomically: true, encoding: .utf8)
            try "old baseline".write(to: newBaseline, atomically: true, encoding: .utf8)
            loader.migrateBuiltInFilterFilesIfNeeded(current)
            precondition(!fm.fileExists(atPath: newURL.path) && !fm.fileExists(atPath: newBaseline.path))
            for prefix in ["", "diff-baseline-"] {
                let oldFile = ContentBlockerIncrementalCache.safeLegacyFileURL(name: oldName, containerURL: container, prefix: prefix)!
                precondition(!fm.fileExists(atPath: oldFile.path), "replaced source must be downloaded, never renamed")
            }
            try "! Title: \(newName)\n||new.example^".write(to: newURL, atomically: true, encoding: .utf8)
            try "new baseline".write(to: newBaseline, atomically: true, encoding: .utf8)
            loader.migrateBuiltInFilterFilesIfNeeded(current)
            precondition(fm.fileExists(atPath: newURL.path) && fm.fileExists(atPath: newBaseline.path))
        }
        // wBlock 4: replaced AdGuard lists hand their selection to the uBO lists once. Those uBO's
        // own picker offers stay in the catalog, off; the rest leave it. AdGuard Mobile Filter is
        // iOS-only, so on macOS it leaves the catalog and hands over/removes for existing v4 installs.
        let byName = Dictionary(defaults.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        #if os(iOS)
        let uBOOffered: Set<String> = ["AdGuard Base Filter", "AdGuard Mobile Filter", "AdGuard URL Tracking Protection Filter",
                                       "AdGuard Cookie Notices", "AdGuard Popups", "AdGuard Other Annoyances",
                                       "AdGuard Mobile App Banners", "AdGuard Widgets"]
        #else
        let uBOOffered: Set<String> = ["AdGuard Base Filter", "AdGuard URL Tracking Protection Filter",
                                       "AdGuard Cookie Notices", "AdGuard Popups", "AdGuard Other Annoyances",
                                       "AdGuard Mobile App Banners", "AdGuard Widgets"]
        precondition(byName["AdGuard Mobile Filter"] == nil, "AdGuard Mobile Filter must not be in the macOS catalog")
        #endif
        for (adGuard, replacements) in FilterListLoader.listReplacements {
            precondition((byName[adGuard] != nil) == uBOOffered.contains(adGuard), "\(adGuard) catalog presence")
            precondition(byName[adGuard]?.isSelected != true, "\(adGuard) is off by default")
            precondition(Set(replacements).isSubset(of: Set(byName.keys)), "unknown list in \(adGuard) handover")
        }
        // One regional list per language (#1079): a list another list for its language contains
        // hands over to that list, and the AdGuard lists that contain them stay.
        for (included, kept) in [
            ("EasyList Germany", "AdGuard German filter"),
            ("EasyList Italy", "AdGuard Italian filter"),
            ("Official Polish filters for AdBlock, uBlock Origin & AdGuard", "AdGuard Polish filter"),
            ("EasyList Spanish", "AdGuard Spanish/Portuguese filter"),
            ("EasyDutch", "AdGuard Dutch filter"),
            ("AdGuard Russian filter", "RU AdList"),
            ("AdGuard Ukrainian filter", "RU AdList"),
        ] {
            precondition(FilterListLoader.listReplacements[included] == [kept] && byName[included] == nil && byName[kept] != nil,
                         "\(included) must hand over to \(kept)")
        }
        precondition(byName["Raajje AdList"]?.languages == ["dv"] && !FilterListLoader.isRetiredBuiltIn(byName["Raajje AdList"]!))
        precondition(byName["Fanboy – Anti-Facebook"] == nil
                     && FilterListLoader.isRetiredBuiltInURL(URL(string: "https://secure.fanboy.co.nz/fanboy-antifacebook.txt")!))

        // A catalog URL that is also a migration source would reset its validators on every launch.
        for list in defaults {
            var probe = list
            probe.etag = "kept"
            precondition(loader.migrateFilterURLs(in: [probe])[0].etag == "kept", "\(list.name) is migrated away from its own URL")
        }
        func adGuard(_ name: String, selected: Bool, custom: Bool = false) -> FilterList {
            FilterList(name: name, url: URL(string: "https://example.com/\(UUID())")!, category: .ads, isCustom: custom, isSelected: selected)
        }
        func catalogList(_ name: String, selected: Bool) -> FilterList {
            let c = byName[name]!
            return FilterList(name: c.name, url: c.url, category: c.category, isSelected: selected)
        }
        let catalogURLs = Set(defaults.map(\.url))
        var base = catalogList("AdGuard Base Filter", selected: true)
        base.updatesAutomatically = false
        base.excludedSites = ["a.com"]
        var tracking = adGuard("AdGuard Tracking Protection Filter", selected: true)
        tracking.excludedSites = ["b.com"]
        let popups = catalogList("AdGuard Popups", selected: false)
        let russian = adGuard("AdGuard Russian filter", selected: false)
        let widgets = catalogList("AdGuard Widgets", selected: true)
        var stored = defaults.filter { !$0.name.hasPrefix("AdGuard ") || !uBOOffered.contains($0.name) }
            .map { list -> FilterList in var list = list; list.isSelected = false; return list } + [
            base, tracking, popups, russian, widgets, adGuard("AdGuard Cookie Notices", selected: true, custom: true),
        ]
        // The user already runs EasyPrivacy with their own settings.
        let easyPrivacy = stored.firstIndex { $0.name == "EasyPrivacy" }!
        stored[easyPrivacy].isSelected = true
        stored[easyPrivacy].excludedSites = ["mine.com"]
        // Base was on when the handover was recorded; Popups is no longer replaced,
        // and Widgets was turned on later, so neither hands over.
        let pending: Set<UUID> = [base.id, popups.id]

        // Offline: no replacement has content, so only the withdrawn list that is off goes.
        let offline = FilterListLoader.handingOverReplacedAdGuardLists(stored, pending: pending, catalogURLs: catalogURLs, hasContent: { _ in false })
        precondition(offline.handedOver.isEmpty, "offline: \(offline.handedOver.map(\.name))")
        precondition(offline.removed.map(\.id) == [russian.id], "a withdrawn list that is off goes at once: \(offline.removed.map(\.name))")
        precondition(offline.lists.contains { $0.id == popups.id && !$0.isSelected }, "a uBO-offered list stays in the catalog")
        precondition(offline.settled == [popups.id], "a list turned off leaves the handover: \(offline.settled)")
        precondition(offline.lists.contains { $0.id == base.id && $0.isSelected }, "a list keeps protecting until it can hand over")
        precondition(offline.lists.contains { $0.name == "AdGuard Cookie Notices" && $0.isCustom }, "a custom list is never touched")

        // AdGuard Russian and Ukrainian both hand over to RU AdList: each waits for it, and their settings combine.
        var overlapRussian = adGuard("AdGuard Russian filter", selected: true)
        overlapRussian.excludedSites = ["b.com"]
        var overlapUkrainian = adGuard("AdGuard Ukrainian filter", selected: true)
        overlapUkrainian.excludedSites = ["url.example"]
        let overlapPending: Set<UUID> = [overlapRussian.id, overlapUkrainian.id]
        let overlap = defaults.map { list -> FilterList in var list = list; list.isSelected = false; return list }
            + [overlapRussian, overlapUkrainian]
        let first = FilterListLoader.handingOverReplacedAdGuardLists(overlap, pending: overlapPending, catalogURLs: catalogURLs,
                                                                     hasContent: { _ in false })
        precondition(first.handedOver.isEmpty, "a list waits until every replacement has content")
        let second = FilterListLoader.handingOverReplacedAdGuardLists(first.lists, pending: overlapPending, catalogURLs: catalogURLs,
                                                                      hasContent: { $0.name == "RU AdList" })
        precondition(second.lists.first { $0.name == "RU AdList" }!.excludedSites == ["b.com", "url.example"], "overlapping handovers must combine settings regardless of download order")

        // Only Base's replacements arrived: Base hands over, Tracking waits.
        let remaining = pending.subtracting(offline.settled)
        let baseReplacements = Set(FilterListLoader.listReplacements["AdGuard Base Filter"]!)
        let partial = FilterListLoader.handingOverReplacedAdGuardLists(offline.lists, pending: remaining, catalogURLs: catalogURLs,
                                                                       hasContent: { baseReplacements.contains($0.name) })
        precondition(partial.handedOver.map(\.name) == ["AdGuard Base Filter"], "partial: \(partial.handedOver.map(\.name))")
        precondition(partial.lists.contains { $0.id == base.id && !$0.isSelected }, "a handed-over uBO-offered list is turned off, not removed")
        let ads = partial.lists.first { $0.name == "uBlock filters – Ads" }!
        precondition(ads.isSelected && !ads.updatesAutomatically && ads.excludedSites == ["a.com"], "settings move with the selection: \(ads)")

        let done = FilterListLoader.handingOverReplacedAdGuardLists(partial.lists, pending: remaining.subtracting(partial.settled),
                                                                    catalogURLs: catalogURLs, hasContent: { _ in true })
        precondition(done.handedOver.map(\.name) == ["AdGuard Tracking Protection Filter"])
        precondition(!done.lists.contains { $0.id == tracking.id }, "a handed-over withdrawn list is removed")
        precondition(remaining.subtracting(partial.settled).subtracting(done.settled).isEmpty, "the handover finishes")
        let selected = Set(done.lists.filter(\.isSelected).map(\.name))
        let expected: Set<String> = ["uBlock filters – Ads", "uBlock filters – Badware risks", "uBlock filters – Quick fixes",
                                     "uBlock filters – Unbreak", "EasyList",
                                     "uBlock filters – Privacy", "EasyPrivacy", "AdGuard Cookie Notices", "AdGuard Widgets"]
        precondition(selected == expected, "handover: \(selected)")
        precondition(done.lists.first { $0.name == "uBlock filters – Privacy" }!.excludedSites == ["b.com"])
        precondition(done.lists.first { $0.name == "EasyPrivacy" }!.excludedSites == ["mine.com"], "a list the user set up keeps its settings")
        // Turned on again after the handover: nothing is pending, so it stays on.
        var reenabled = done.lists
        reenabled[reenabled.firstIndex { $0.id == base.id }!].isSelected = true
        precondition(FilterListLoader.handingOverReplacedAdGuardLists(reenabled, pending: [], catalogURLs: catalogURLs, hasContent: { _ in true }).lists == reenabled,
                     "an AdGuard list turned back on stays on")

        // Existing installs get the defaults 4.0 changed; custom lists and other lists are untouched.
        precondition(FilterListLoader.defaultsTurnedOn.isSubset(of: Set(defaults.map(\.name))))
        let before = defaults.map { list -> FilterList in var list = list; list.isSelected = list.name == "EasyList"; return list }
            + [FilterList(name: "AdGuard URL Tracking Protection Filter", url: URL(string: "https://example.com/mine")!, category: .privacy, isCustom: true, isSelected: false)]
        let after = FilterListLoader.applyingChangedDefaults(before)
        precondition(Set(after.filter { $0.isSelected && !$0.isCustom }.map(\.name)) == ["EasyList", "AdGuard URL Tracking Protection Filter"], "changed defaults")
        precondition(!after.last!.isSelected, "a custom list keeps its selection")
        precondition(FilterListLoader.recommendedFilterNames.isSuperset(of: FilterListLoader.defaultsTurnedOn), "changed defaults match the defaults")

        // 4.0 alpha installs on EasyList's cookie and annoyance lists move to AdGuard's with their settings (#1112).
        var alpha = defaults.map { list -> FilterList in
            var list = list
            list.isSelected = ["EasyList – Cookie Notices", "EasyList – Other Annoyances", "AdGuard Other Annoyances"].contains(list.name)
            if list.name == "EasyList – Cookie Notices" { list.excludedSites = ["a.com"]; list.updatesAutomatically = false }
            return list
        }
        alpha = FilterListLoader.swappingToAdGuardAnnoyances(alpha)
        let alphaByName = Dictionary(alpha.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        precondition(Set(alpha.filter(\.isSelected).map(\.name)) == ["AdGuard Cookie Notices", "AdGuard Other Annoyances"], "annoyance swap")
        precondition(alphaByName["AdGuard Cookie Notices"]!.excludedSites == ["a.com"]
                     && !alphaByName["AdGuard Cookie Notices"]!.updatesAutomatically, "settings move with the swap")
        precondition(FilterListLoader.swappingToAdGuardAnnoyances(alpha) == alpha, "the swap leaves AdGuard users alone")
        precondition(Set(FilterListLoader.adGuardAnnoyanceSwaps.flatMap { [$0.key, $0.value] }).isSubset(of: Set(defaults.map(\.name))))

        // 4.0 installs on EasyList's pop-up, social, and chat lists move to AdGuard's with combined settings (#1112).
        var topicAlpha = defaults.map { list -> FilterList in
            var list = list
            list.isSelected = [
                "EasyList – Newsletter Notices", "EasyList – Notifications",
                "EasyList – Social Widgets", "EasyList – Chat Widgets",
                "AdGuard Social Media Filter",
            ].contains(list.name)
            if list.name == "EasyList – Newsletter Notices" { list.excludedSites = ["a.com"]; list.updatesAutomatically = false }
            if list.name == "EasyList – Notifications" { list.excludedSites = ["b.com"] }
            if list.name == "AdGuard Social Media Filter" { list.excludedSites = ["kept.com"] }
            if list.name == "EasyList – Chat Widgets" { list.excludedSites = ["chat.com"] }
            return list
        }
        topicAlpha = FilterListLoader.swappingToAdGuardTopicAnnoyances(topicAlpha)
        let topicByName = Dictionary(topicAlpha.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        precondition(
            Set(topicAlpha.filter(\.isSelected).map(\.name))
                == ["AdGuard Popups", "AdGuard Social Media Filter", "AdGuard Widgets"],
            "topic annoyance swap: \(topicAlpha.filter(\.isSelected).map(\.name))"
        )
        precondition(topicByName["AdGuard Popups"]!.excludedSites == ["a.com", "b.com"]
                     && !topicByName["AdGuard Popups"]!.updatesAutomatically, "popups inherits combined settings")
        precondition(topicByName["AdGuard Social Media Filter"]!.excludedSites == ["kept.com"], "existing AdGuard list keeps its settings")
        precondition(topicByName["AdGuard Widgets"]!.excludedSites == ["chat.com"], "widgets inherits chat settings")
        precondition(FilterListLoader.swappingToAdGuardTopicAnnoyances(topicAlpha) == topicAlpha, "topic swap is idempotent")
        precondition(Set(FilterListLoader.adGuardTopicAnnoyanceSwaps.keys).isSubset(of: Set(defaults.map(\.name))))
        precondition(Set(FilterListLoader.adGuardTopicAnnoyanceSwaps.values.flatMap { $0 }).isSubset(of: Set(defaults.map(\.name))))
        // AdGuard lists lead EasyList in Pop-ups & Banners and Social & Chat too (#1112).
        let popupsOrder = defaults.filter { AnnoyanceTopic.topic(for: $0) == .popups }.map(\.name)
        precondition(popupsOrder == ["AdGuard Popups", "AdGuard Mobile App Banners", "EasyList – Newsletter Notices", "EasyList – Notifications"],
                     "popups catalog order: \(popupsOrder)")
        let socialOrder = defaults.filter { AnnoyanceTopic.topic(for: $0) == .social }.map(\.name)
        precondition(socialOrder == ["AdGuard Social Media Filter", "AdGuard Widgets", "EasyList – Social Widgets", "EasyList – Chat Widgets"],
                     "social catalog order: \(socialOrder)")
        // General goes off for 4.0 alphas; a 3.2.3 AdGuard Other Annoyances user keeps it.
        let general = Set(AnnoyanceChoice.general.filterNames)
        let withGeneral = defaults.map { list -> FilterList in
            var list = list; list.isSelected = general.contains(list.name) || list.name == "AdGuard Cookie Notices"; return list
        }
        precondition(Set(AnnoyanceChoice.turningOffGeneral(withGeneral).filter(\.isSelected).map(\.name))
                     == ["AdGuard Cookie Notices"], "General goes off")
        let upgraded = defaults.map { list -> FilterList in
            var list = list; list.isSelected = list.name == "AdGuard Other Annoyances"; return list
        }
        precondition(AnnoyanceChoice.turningOffGeneral(upgraded) == upgraded, "3.2.3 choice stays")
        precondition(general.isSubset(of: Set(defaults.map(\.name))), "General names in catalog")
        // An annoyance handover must never enable a General list, or General would turn it back off.
        for (adGuard, targets) in FilterListLoader.listReplacements {
            precondition(Set(targets).isDisjoint(with: general), "\(adGuard) hands over to General: \(targets)")
        }

        // A renamed annoyance list would silently fall into Other.
        let topical = defaults.filter { $0.category == .annoyances && AnnoyanceTopic.topic(for: $0) != .other }
        precondition(topical.count == 14, "annoyance topics lost a list: \(topical.map(\.name))")

        // A default name that matches no catalog entry would silently drop that list from the defaults.
        let catalogNames = Set(defaults.map(\.name))
        for names in [FilterListLoader.recommendedFilterNames, FilterListLoader.essentialFilterNames] {
            precondition(names.isSubset(of: catalogNames), "default names missing from catalog: \(names.subtracting(catalogNames))")
        }
        // Lists whose source moved to uBlock Origin's copy, or that were renamed, keep their users' selection.
        let registry = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms"
        let moved = [
            ("\(registry)/extension/safari/filters/118_optimized.txt", "EasyPrivacy", "EasyPrivacy"),
            ("\(registry)/extension/safari/filters/204_optimized.txt", "Peter Lowe's Blocklist", "Peter Lowe's Blocklist"),
            // Regional lists that now come from uBlock Origin's sources: the AdGuard copy and the old upstream URL.
            ("\(registry)/extension/safari/filters/112_optimized.txt", "Liste AR", "Liste AR"),
            ("https://adblock.ee/list.txt", "Estonian List", "Estonian List"),
            ("\(registry)/extension/safari/filters/258_optimized.txt", "Block Outsider Intrusion into LAN", "Block Outsider Intrusion into LAN"),
            ("\(registry)/extension/safari/filters/123_optimized.txt", "Fanboy's Social Blocking List", "EasyList – Social Widgets"),
            ("https://easylist.to/easylist/fanboy-social.txt", "Fanboy's Social Blocking List", "EasyList – Social Widgets"),
            ("\(registry)/extension/safari/filters/4_optimized.txt", "AdGuard Social Media Filter", "AdGuard Social Media Filter"),
            ("https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-annoyances.txt", "EasyList – Annoyances", "EasyList – Other Annoyances"),
            ("\(registry)/mac_v3/filters/251_optimized.txt", "Actually Legitimate URL Shortener Tool", "Actually Legitimate URL Shortener Tool"),
            ("\(registry)/extension/safari/filters/259_optimized.txt", "Dandelion Sprout's Anti-Malware List", "Dandelion Sprout's Anti-Malware List"),
            ("\(registry)/extension/safari/filters/120_optimized.txt", "AdBlockID", "AdBlockID"),
            ("\(registry)/extension/safari/filters/232_optimized.txt", "KAD - Anti-Scam", "KAD - Anti-Scam"),
            // Persian Blocker's entry merged into PersianBlockerNG, which is the same project's list at uBlock Origin's address.
            ("\(registry)/extension/safari/filters/235_optimized.txt", "Persian Blocker", "PersianBlockerNG"),
        ]
        for (oldURL, oldName, name) in moved {
            let current = defaults.first { $0.name == name }!
            for selected in [false, true] {
                let old = FilterList(name: oldName, url: URL(string: oldURL)!, category: .privacy, isSelected: selected)
                let hydrated = FilterListSetup.hydrate(loader.migrateFilterURLs(in: [old]), defaults: defaults)[0]
                precondition(hydrated.url == current.url && hydrated.name == name && hydrated.isSelected == selected,
                             "moved list \(name) lost its URL, name, or selection")
            }
        }
        // A renamed list keeps its cached copy under the new name. A list whose source moved drops the old copy.
        let annoyances = defaults.first { $0.name == "EasyList – Other Annoyances" }!
        let annoyancesOld = container.appendingPathComponent("EasyList – Annoyances.txt")
        try "! Title: EasyList – Annoyances\n||old.example^".write(to: annoyancesOld, atomically: true, encoding: .utf8)
        loader.migrateBuiltInFilterFilesIfNeeded(annoyances)
        precondition(fm.fileExists(atPath: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: annoyances)).path)
                     && !fm.fileExists(atPath: annoyancesOld.path), "renamed cache was not carried over")
        // Persian Blocker's cached copy came from another source, so PersianBlockerNG downloads its own.
        let persian = defaults.first { $0.name == "PersianBlockerNG" }!
        let persianOld = container.appendingPathComponent("Persian Blocker.txt")
        try "! Title: Persian Blocker (Optimized)\n||old.example^".write(to: persianOld, atomically: true, encoding: .utf8)
        loader.migrateBuiltInFilterFilesIfNeeded(persian)
        precondition(!fm.fileExists(atPath: persianOld.path)
                     && !fm.fileExists(atPath: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: persian)).path),
                     "a Persian Blocker copy from another source must not carry over")
        // Moved lists on raw GitHub keep a jsDelivr fallback, derived from the same address.
        for name in ["Actually Legitimate URL Shortener Tool", "Dandelion Sprout's Anti-Malware List", "AdBlockID", "KAD - Anti-Scam"] {
            let url = defaults.first { $0.name == name }!.url
            precondition(FilterListURLMirror.fallbackURLs(for: url).contains { $0.host == "cdn.jsdelivr.net" }, "\(name) has no jsDelivr fallback")
        }
        let social = defaults.first { $0.name == "EasyList – Social Widgets" }!
        let socialOld = container.appendingPathComponent("Fanboy's Social Blocking List.txt")
        try "! Title: Fanboy's Social Blocking List\n||old.example^".write(to: socialOld, atomically: true, encoding: .utf8)
        loader.migrateBuiltInFilterFilesIfNeeded(social)
        precondition(!fm.fileExists(atPath: socialOld.path)
                     && !fm.fileExists(atPath: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: social)).path),
                     "a list whose source moved must not carry its old copy")

        // Every registry address of a kept AdGuard list moves to uBlock Origin's copy, which the catalog uses.
        // A replaced list moves there too, so it keeps protecting until it hands over.
        #if os(iOS)
        let catalogAdGuardIDs = [2, 4, 5, 6, 7, 8, 9, 11, 13, 16, 17, 18, 19, 20, 21, 22, 26, 27, 224]
        let replacedAdGuardIDs = [1, 23]
        #else
        let catalogAdGuardIDs = [2, 4, 5, 6, 7, 8, 9, 13, 16, 17, 18, 19, 20, 21, 22, 26, 27, 224]
        let replacedAdGuardIDs = [1, 11, 23]
        #endif
        for id in catalogAdGuardIDs {
            let migrated = FilterListLoader.migratedURL(for: "\(registry)/extension/safari/filters/\(id)_optimized.txt")
            precondition(migrated.map(catalogURLs.contains) == true, "AdGuard \(id) does not migrate to a catalog URL")
        }
        for id in replacedAdGuardIDs {
            let migrated = FilterListLoader.migratedURL(for: "\(registry)/extension/safari/filters/\(id)_optimized.txt")
            precondition(migrated?.path.contains("/extension/chromium/filters/") == true, "replaced AdGuard \(id) must load AdGuard's Chromium build")
        }
        // Tracking Protection's uBO copy compiles to over 50 MB, so a copy waiting to hand over keeps the Safari build.
        let trackingSafari = "\(registry)/extension/safari/filters/3_optimized.txt"
        precondition(FilterListLoader.migratedURL(for: trackingSafari) == nil, "Tracking Protection must keep its Safari build")
        precondition(FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/3.txt")?.absoluteString
                     == trackingSafari, "Tracking Protection's uBO copy must move back to the Safari build")
        let urlTracking = URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/privacy-removeparam.txt")!
        let cookieNotices = URL(string: "https://filters.adtidy.org/extension/chromium/filters/18.txt")!
        let mobileAppBanners = URL(string: "https://filters.adtidy.org/ios/filters/20.txt")!
        for list in defaults where list.name.hasPrefix("AdGuard ")
            && list.name != "AdGuard URL Tracking Protection Filter"
            && list.name != "AdGuard Mobile App Banners" {
            precondition(list.url.host == "filters.adtidy.org" && list.url.path.contains("/extension/chromium/filters/"),
                         "\(list.name) should load AdGuard's Chromium build, got \(list.url)")
            precondition(list.isTrustedSource, "\(list.name) must remain a trusted source")
        }
        // URL Tracking Protection is uBO's own fork, and the AdGuard copy moves to it.
        precondition(byName["AdGuard URL Tracking Protection Filter"]?.url == urlTracking)
        precondition(FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/17.txt") == urlTracking)
        // Cookie Notices and other AdGuard lists use AdGuard's Chromium build so trusted scriptlets and $redirect stay intact (#1226).
        precondition(byName["AdGuard Cookie Notices"]?.url == cookieNotices)
        precondition(byName["AdGuard Cookie Notices"]?.isTrustedSource == true)
        precondition(FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/18.txt") == cookieNotices)
        precondition(FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/safari/filters/18.txt") == cookieNotices)
        precondition(FilterListLoader.migratedURL(for: "\(registry)/extension/safari/filters/18_optimized.txt") == cookieNotices)
        precondition(FilterListLoader.migratedURL(for: cookieNotices.absoluteString) == nil)
        // Mobile App Banners uses AdGuard's iOS build so mobile-only rules and trusted scriptlets are preserved (#1226).
        precondition(byName["AdGuard Mobile App Banners"]?.url == mobileAppBanners)
        precondition(byName["AdGuard Mobile App Banners"]?.isTrustedSource == true)
        precondition(FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/20.txt") == mobileAppBanners)
        precondition(FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/2_without_easylist.txt")?.absoluteString
                     == "https://filters.adtidy.org/extension/chromium/filters/2.txt")
        // Payloads name the lists 3.x maps back by 3.x's address, and read it back as the catalog list.
        let catalogAddresses = Set(defaults.map(\.url.absoluteString))
        for (current, old) in FilterListLoader.threeXAddresses {
            precondition(catalogAddresses.contains(current), "\(current) is not in the catalog")
            precondition(FilterListLoader.canonicalFilterURLString(old) == current, "\(old) does not migrate to \(current)")
            precondition(FilterListLoader.syncAddress(current) == old && FilterListLoader.syncAddress(old) == old)
        }
        // 3.x saved AdGuard Mobile at its registry source address too, and any spelling of an old address migrates.
        let mobileUBlockURL = URL(string: "https://filters.adtidy.org/extension/chromium/filters/11.txt")!
        precondition(FilterListLoader.migratedURL(
            for: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/filters/filter_11_Mobile/filter.txt")
            == mobileUBlockURL)
        #if !os(iOS)
        // Existing v4 macOS installs drop AdGuard Mobile Filter whether it was off or on (even with empty pending).
        let macMobileOff = FilterList(name: "AdGuard Mobile Filter", url: mobileUBlockURL, category: .ads, isSelected: false)
        let macOffResult = FilterListLoader.handingOverReplacedAdGuardLists(
            defaults + [macMobileOff], pending: [], catalogURLs: catalogURLs, hasContent: { _ in false })
        precondition(macOffResult.removed.map(\.id) == [macMobileOff.id]
                     && !macOffResult.lists.contains { $0.id == macMobileOff.id },
                     "macOS must remove unselected AdGuard Mobile Filter on launch")
        let macMobileOn = FilterList(name: "AdGuard Mobile Filter", url: mobileUBlockURL, category: .ads, isSelected: true)
        let macCandidates = FilterListLoader.adGuardHandoverCandidates(
            defaults + [macMobileOn], pending: [], catalogURLs: catalogURLs)
        precondition(macCandidates.map(\.id) == [macMobileOn.id],
                     "macOS must schedule handover for selected AdGuard Mobile Filter even without pending")
        let macOnResult = FilterListLoader.handingOverReplacedAdGuardLists(
            defaults + [macMobileOn], pending: [], catalogURLs: catalogURLs, hasContent: { _ in true })
        precondition(macOnResult.handedOver.map(\.id) == [macMobileOn.id]
                     && macOnResult.removed.map(\.id) == [macMobileOn.id]
                     && !macOnResult.lists.contains { $0.id == macMobileOn.id },
                     "macOS must hand over and remove selected AdGuard Mobile Filter")
        #endif
        precondition(FilterListLoader.migratedURL(for: "\(registry)/extension/safari/filters/%34_optimized.txt/#copy")
            == byName["AdGuard Social Media Filter"]?.url)
        precondition(FilterListLoader.migratedURL(
            for: "https://raw.githubusercontent.com/./AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/4_optimized.txt")
            == byName["AdGuard Social Media Filter"]?.url)
        // A custom copy of a catalog list folds into the catalog entry, whatever registry address it was saved with.
        let registryCustom = FilterList(name: "AdGuard Social Media Filter", url: URL(string: "\(registry)/extension/safari/filters/4_optimized.txt")!,
                                        category: .annoyances, isCustom: true, isSelected: true)
        precondition(loader.migrateFilterURLs(in: [registryCustom])[0].url == registryCustom.url, "custom list was migrated by the built-in table")
        let folded = FilterListSetup.hydrate([registryCustom], defaults: defaults)[0]
        precondition(folded.id == registryCustom.id && folded.isSelected && !folded.isCustom && folded.name == "AdGuard Social Media Filter"
                     && folded.url == defaults.first { $0.name == "AdGuard Social Media Filter" }!.url, "custom registry copy must fold into its catalog entry")

        // Retired built-ins leave the catalog and are recognized by address, so they go without errors.
        let retired = [
            ("\(registry)/extension/safari/filters/207_optimized.txt", "Adblock Warning Removal List"),
            // #1088: every address the list was ever stored under.
            ("https://filters.adtidy.org/extension/ublock/filters/25.txt", "AdGuard Mail Tracking Protection Filter"),
            ("\(registry)/extension/safari/filters/25_optimized.txt", "AdGuard Mail Tracking Protection Filter"),
            ("\(registry)/extension/safari/filters/25.txt", "AdGuard Mail Tracking Protection Filter"),
        ]
        for (url, name) in retired {
            precondition(!defaults.contains { $0.name == name }, "\(name) is still in the catalog")
            for selected in [false, true] {
                let filter = FilterList(name: name, url: URL(string: url)!, category: .annoyances, isSelected: selected)
                precondition(FilterListLoader.isRetiredBuiltIn(filter), "\(name) is not retired")
            }
            let custom = FilterList(name: name, url: URL(string: url)!, category: .custom, isCustom: true, isSelected: true)
            precondition(!FilterListLoader.isRetiredBuiltIn(custom), "a custom copy of \(name) must stay")
        }

        // Online Malicious URL Blocklist and the two allowlists go even when on, with the custom copies earlier
        // releases kept (#1088).
        for (url, name) in [
            ("https://curbengh.github.io/malware-filter/urlhaus-filter-vivaldi-online.txt", "Online Malicious URL Blocklist"),
            ("\(registry)/extension/safari/filters/208_optimized.txt", "Online Malicious URL Blocklist"),
            ("\(registry)/extension/safari/filters/10_optimized.txt", "AdGuard Allowlist"),
            ("\(registry)/extension/safari/filters/10.txt", "AdGuard Allowlist"),
            ("https://raw.githubusercontent.com/hagezi/dns-blocklists/main/adblock/whitelist-referral.txt", "HaGeZi Referral Allowlist"),
        ] {
            precondition(!defaults.contains { $0.url.absoluteString == url }, "\(url) is still in the catalog")
            for isCustom in [false, true] {
                let filter = FilterList(name: name, url: URL(string: url)!, category: .security,
                                        isCustom: isCustom, isSelected: true)
                precondition(FilterListLoader.isRetiredBuiltIn(filter) && FilterListLoader.isPurgedBuiltIn(filter),
                             "\(url) custom:\(isCustom) is not purged")
            }
        }
        let addedHaGeZi = FilterList(name: "Pro Mini", url: URL(string: "https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/adblock/pro.mini.txt")!,
                                     category: .custom, isCustom: true, isSelected: true)
        precondition(!FilterListLoader.isRetiredBuiltIn(addedHaGeZi), "a HaGeZi list the user added must stay")

        // Quick fixes and Unbreak moved to Ads. A user's stored copy takes the catalog category and keeps its selection.
        for name in ["uBlock filters – Quick fixes", "uBlock filters – Unbreak"] {
            let storedList = FilterList(name: name, url: defaults.first { $0.name == name }!.url, category: .custom, isSelected: true)
            let hydrated = FilterListSetup.hydrate([storedList], defaults: defaults)[0]
            precondition(hydrated.category == .ads && hydrated.isSelected, "\(name) did not move to Ads")
        }
        precondition(!defaults.contains { $0.name.contains("AI Widgets") }, "EasyList AI Widgets must not be added")
        // New lists are off by default.
        for name in ["EasyList – Chat Widgets", "EasyList – Newsletter Notices", "EasyList – Notifications",
                     "uBlock filters – Experimental", "Phishing URL Blocklist", "Dan Pollock's hosts file"] {
            precondition(byName[name]?.isSelected == false, "\(name) must default to off")
        }
        precondition(byName["EasyList – Chat Widgets"]?.category == .annoyances)
        precondition(byName["uBlock filters – Experimental"]?.category == .experimental && byName["Phishing URL Blocklist"]?.category == .security
                     && byName["Dan Pollock's hosts file"]?.category == .multipurpose)
        // Albanian and Slovenian lists were retired into custom copies. When uBO's lists come back, a copy folds into the catalog entry.
        for (name, url) in [
            ("Adblock List for Albania", "https://raw.githubusercontent.com/AnXh3L0/blocklist/master/albanian-easylist-addition/Albania.txt"),
            ("Slovenian List", "https://raw.githubusercontent.com/betterwebleon/slovenian-list/master/filters.txt"),
        ] {
            let entry = defaults.first { $0.name == name }!
            precondition(entry.url == URL(string: url)! && entry.category == .foreign && !entry.isSelected, "\(name) must return to Regional, off")
            precondition(!FilterListLoader.isRetiredBuiltIn(entry), "\(name) is still retired")
            for selected in [false, true] {
                let retiredCopy = FilterList(name: "\(name) (retired)", url: entry.url, category: .custom, isCustom: true,
                                             isSelected: selected, hasUserProvidedName: true)
                let hydrated = FilterListSetup.hydrate([retiredCopy], defaults: defaults)
                precondition(hydrated.count == 1 && hydrated[0].id == retiredCopy.id && !hydrated[0].isCustom, "\(name) copy must fold into the catalog entry")
                precondition(hydrated[0].isSelected == selected && hydrated[0].name == name && hydrated[0].languages == entry.languages,
                             "\(name) copy must keep its selection and take the catalog metadata")
                precondition(FilterListSetup.hydrate(hydrated, defaults: defaults) == hydrated, "\(name) fold must be idempotent")
                let withEntry = FilterListSetup.hydrate([retiredCopy, entry], defaults: defaults)
                precondition(withEntry.count == 1 && withEntry[0].isSelected == selected, "\(name) copy and entry must leave one list")
            }
        }
        // A registry address of a list the catalog carries under another URL is that list. Stored as a built-in, or as the
        // custom copy the retired-list conversion left behind, it must end as one catalog entry that keeps its selection.
        let registryCopies = [
            (101, "EasyList"), (255, "Phishing URL Blocklist"),
            (212, "RU AdList: Counters"), (257, "uBlock filters – Badware risks"),
        ]
        for (id, name) in registryCopies {
            let catalog = defaults.first { $0.name == name }!
            let addresses = ["\(registry)/extension/safari/filters/\(id)_optimized.txt",
                             "https://filters.adtidy.org/extension/safari/filters/\(id)_optimized.txt"]
            for address in addresses.map({ URL(string: $0)! }) {
                for custom in [false, true] {
                    for selected in [false, true] {
                        for copyFirst in [false, true] {
                            let copy = FilterList(name: name, url: address, category: .security, isCustom: custom, isSelected: selected,
                                                  hasUserProvidedName: custom)
                            if !custom { precondition(!FilterListLoader.isRetiredBuiltIn(copy), "\(name) registry copy is retired") }
                            let catalogEntries = defaults.map { list -> FilterList in var list = list; list.isSelected = false; return list }
                            let stored = copyFirst ? [copy] + catalogEntries : catalogEntries + [copy]
                            let result = FilterListSetup.hydrate(loader.migrateFilterURLs(in: stored), defaults: defaults)
                            let entries = result.filter { $0.url == catalog.url }
                            precondition(entries.count == 1 && !entries[0].isCustom && entries[0].isSelected == selected && entries[0].name == name,
                                         "\(address) custom=\(custom) selected=\(selected) must fold into one catalog entry: \(entries.map(\.name))")
                            precondition(result.count == defaults.count && !result.contains { $0.url == address || $0.isCustom },
                                         "\(address) left a duplicate behind")
                        }
                    }
                }
            }
        }
        // Former 3.x RU AdList / Counters URLs retired in #882 returned to the catalog under new URLs;
        // both built-in and custom-kept copies must fold into the single catalog entry without clobbering live metadata.
        for (oldURLString, name) in [
            ("https://easylist-downloads.adblockplus.org/advblock.txt", "RU AdList"),
            ("https://easylist-downloads.adblockplus.org/cntblock.txt", "RU AdList: Counters"),
        ] {
            let oldURL = URL(string: oldURLString)!
            let catalog = defaults.first { $0.name == name }!
            precondition(!FilterListLoader.isRetiredBuiltInURL(oldURL), "\(oldURLString) must migrate instead of staying retired")
            for custom in [false, true] {
                for copyFirst in [false, true] {
                    var staleCopy = FilterList(
                        name: name, url: oldURL, category: .foreign, isCustom: custom,
                        isSelected: false, description: "Old description",
                        sourceRuleCount: 27_228, hasUserProvidedName: custom
                    )
                    staleCopy.version = "old"
                    staleCopy.lastUpdated = Date(timeIntervalSince1970: 1_700_000_000)

                    let catalogEntries = defaults.map { list -> FilterList in
                        var list = list
                        if list.url == catalog.url {
                            list.isSelected = true
                            list.version = "current"
                            list.sourceRuleCount = 34_436
                            list.lastUpdated = Date(timeIntervalSince1970: 1_700_003_600)
                        } else {
                            list.isSelected = false
                        }
                        return list
                    }
                    let stored = copyFirst ? [staleCopy] + catalogEntries : catalogEntries + [staleCopy]
                    let result = FilterListSetup.hydrate(loader.migrateFilterURLs(in: stored), defaults: defaults)
                    let matches = result.filter { $0.url == catalog.url }
                    precondition(
                        matches.count == 1 && !matches[0].isCustom && matches[0].isSelected
                            && matches[0].name == name && matches[0].description == catalog.description
                            && matches[0].sourceRuleCount == 34_436 && matches[0].version == "current",
                        "\(oldURLString) custom=\(custom) copyFirst=\(copyFirst) failed to fold cleanly: \(matches)"
                    )
                    precondition(result.count == defaults.count && !result.contains { $0.url == oldURL || $0.isCustom })
                }
            }
        }
        // 3.2.3 Fanboy's Social migrated on this launch keeps its selection across swappingToAdGuardTopicAnnoyances.
        let fanboy = FilterList(name: "Fanboy's Social Blocking List", url: URL(string: "\(registry)/extension/safari/filters/123_optimized.txt")!,
                                category: .annoyances, isSelected: true)
        let fanboyMigrated = FilterListSetup.hydrate(loader.migrateFilterURLs(in: [fanboy] + defaults.map { var l = $0; l.isSelected = false; return l }), defaults: defaults)
        let fanboyKept = FilterListLoader.swappingToAdGuardTopicAnnoyances(fanboyMigrated, excludingIDs: [fanboy.id])
        precondition(fanboyKept.first { $0.name == "EasyList – Social Widgets" }?.isSelected == true, "3.2.3 Fanboy's Social must stay selected")
        // Custom uAssets mirror folds into catalog entry and preserves custom settings when catalog entry comes first.
        var mirrorCopy = FilterList(name: "My EasyList", url: URL(string: "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/thirdparties/easylist/easylist.txt")!,
                                    category: .custom, isCustom: true, isSelected: true, updatesAutomatically: false, excludedSites: ["keep.example"])
        let catalogOff = defaults.map { var l = $0; l.isSelected = false; return l }
        let mirrorHydrated = FilterListSetup.hydrate(catalogOff + [mirrorCopy], defaults: defaults)
        let foldedEasyList = mirrorHydrated.first { $0.name == "EasyList" }!
        precondition(!mirrorHydrated.contains(where: \.isCustom) && foldedEasyList.isSelected && !foldedEasyList.updatesAutomatically && foldedEasyList.excludedSites == ["keep.example"],
                     "uAssets mirror custom copy must fold and preserve settings")
        // Case-variant purged path and withdrawn 3.x replacement lookup.
        mirrorCopy.url = URL(string: "https://curbengh.github.io/Malware-Filter/urlhaus-filter-vivaldi-online.txt")!
        precondition(FilterListLoader.isPurgedBuiltIn(mirrorCopy), "case-variant purged path must match")
        precondition(FilterListLoader.withdrawnReplacementNames(forURL: "\(registry)/extension/safari/filters/3_optimized.txt") == ["uBlock filters – Privacy", "EasyPrivacy"])
        precondition(FilterListLoader.withdrawnReplacementNames(forURL: "\(registry)/extension/safari/filters/1_optimized.txt") == ["RU AdList"])
        // AdGuard Safari filter 20 resolves to the built-in iOS build of AdGuard Mobile App Banners (#1226).
        let safari20 = "https://filters.adtidy.org/extension/safari/filters/20.txt"
        let migrated20 = FilterListLoader.migratedURL(for: safari20)
        precondition(migrated20?.absoluteString == "https://filters.adtidy.org/ios/filters/20.txt",
                     "AdGuard Safari 20.txt must resolve to built-in iOS 20.txt, got \(String(describing: migrated20))")
        precondition(defaults.contains { FilterListURLSupport.isSameList($0.url, migrated20!) && $0.name == "AdGuard Mobile App Banners" },
                     "built-in catalog must contain AdGuard Mobile App Banners at iOS 20.txt")
        // Log retention defaults to 7 days and includes 30 days (#1211).
        precondition(LogRetentionPeriod.defaultPeriod == .sevenDays, "default log retention must be 7 days")
        precondition(LogRetentionPeriod.thirtyDays.timeInterval == 30 * 24 * 3600, "30-day retention must equal 30 days")
        print("PASS: replacement migrations preserve selection and discard legacy content")
    }
}
