//
//  FilterListLoader.swift
//  wBlock
//
//  Created by Alexander Skula on 5/24/25.
//

import Foundation
#if os(iOS)
import UIKit
#endif
import wBlockCoreService

class FilterListLoader {
    // Defaults mirror uBlock Origin's default-enabled lists, plus wBlock's own
    // hosts list. Peter Lowe's hosts list is left off: its domains are mostly
    // in EasyList and EasyPrivacy already, so it stays in the catalog only.
    /// uBlock Origin's own defaults, plus AdGuard – Mobile Ads, which uBO turns
    /// on for a mobile user agent (assets.json `ua`). Safari on iPad presents
    /// as a Mac, so that is iPhone only.
    static let recommendedFilterNames: Set<String> = isPhone ? baseRecommendedFilterNames.union([mobileAdsFilterName]) : baseRecommendedFilterNames
    static let mobileAdsFilterName = "AdGuard Mobile Filter"
    static var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }
    private static let baseRecommendedFilterNames: Set<String> = [
        "uBlock filters – Ads",
        "uBlock filters – Privacy",
        "uBlock filters – Badware risks",
        "uBlock filters – Quick fixes",
        "uBlock filters – Unbreak",
        "EasyList",
        "EasyPrivacy",
        "AdGuard URL Tracking Protection Filter",
        "Actually Legitimate URL Shortener Tool",
        "wBlock Ad and Tracking Hosts",
    ]

    /// Defaults wBlock 4.0 changed after its first builds, applied once to
    /// existing installs (AppFilterManager.applyOnce).
    static let defaultsTurnedOn: Set<String> = ["AdGuard URL Tracking Protection Filter"]

    static func applyingChangedDefaults(_ lists: [FilterList]) -> [FilterList] {
        lists.map { list in
            var list = list
            guard !list.isCustom else { return list }
            if defaultsTurnedOn.contains(list.name) { list.isSelected = true }
            return list
        }
    }

    /// EasyList annoyance lists whose choices now turn on AdGuard's (#1112).
    static let adGuardAnnoyanceSwaps = [
        "EasyList – Cookie Notices": "AdGuard Cookie Notices",
        "EasyList – Other Annoyances": "AdGuard Other Annoyances",
    ]

    /// Remaining EasyList annoyance lists whose choices now turn on AdGuard's (#1112).
    static let adGuardTopicAnnoyanceSwaps: [String: [String]] = [
        "EasyList – Newsletter Notices": AnnoyanceChoice.popups.filterNames,
        "EasyList – Notifications": AnnoyanceChoice.popups.filterNames,
        "EasyList – Social Widgets": AnnoyanceChoice.social.filterNames,
        "EasyList – Chat Widgets": AnnoyanceChoice.chat.filterNames,
    ]

    /// Each EasyList list that is on goes off, and its AdGuard list comes on
    /// with its settings unless the user already runs it.
    static func swappingToAdGuardAnnoyances(_ lists: [FilterList]) -> [FilterList] {
        swappingLists(lists, map: adGuardAnnoyanceSwaps.mapValues { [$0] })
    }

    /// Swaps selected EasyList pop-up, social, and chat lists to AdGuard's,
    /// combining settings when multiple predecessors map to the same list.
    /// `excludingIDs` lets a 3.2.3 upgrade keep a user's deliberate Fanboy's Social
    /// selection (which migrated to EasyList – Social Widgets on this launch).
    static func swappingToAdGuardTopicAnnoyances(
        _ lists: [FilterList],
        excludingIDs: Set<UUID> = []
    ) -> [FilterList] {
        swappingLists(lists, map: adGuardTopicAnnoyanceSwaps, excludingIDs: excludingIDs)
    }

    private static func swappingLists(
        _ lists: [FilterList],
        map: [String: [String]],
        excludingIDs: Set<UUID> = []
    ) -> [FilterList] {
        var predecessors: [String: [FilterList]] = [:]
        var swappedIDs: Set<UUID> = []
        for list in lists where !list.isCustom && list.isSelected && !excludingIDs.contains(list.id) {
            guard let targets = map[list.name] else { continue }
            let existingTargets = targets.filter { target in
                lists.contains { !$0.isCustom && $0.name == target }
            }
            guard !existingTargets.isEmpty else { continue }
            swappedIDs.insert(list.id)
            for target in existingTargets {
                predecessors[target, default: []].append(list)
            }
        }
        guard !swappedIDs.isEmpty else { return lists }
        return lists.map { list in
            var list = list
            if swappedIDs.contains(list.id) {
                list.isSelected = false
                return list
            }
            guard !list.isCustom, let from = predecessors[list.name] else { return list }
            if !list.isSelected {
                list.isSelected = true
                list.updatesAutomatically = from.allSatisfy(\.updatesAutomatically)
                list.autoUpdateOptIn = list.updatesAutomatically && from.contains(where: \.autoUpdateOptIn)
                list.excludedSites = Array(Set(from.flatMap(\.excludedSites))).sorted()
                list.onlySelectedSites = from.allSatisfy(\.onlySelectedSites)
                list.selectedSites = list.onlySelectedSites ? Array(Set(from.flatMap(\.selectedSites))).sorted() : []
            }
            return list
        }
    }

    // Lists that prompt an "essential protection" warning before they are disabled.
    // Compatibility fixes and the hosts list are convenience, not protection.
    static let essentialFilterNames: Set<String> = recommendedFilterNames.subtracting([
        "uBlock filters – Quick fixes", "uBlock filters – Unbreak", "wBlock Ad and Tracking Hosts",
    ])

    /// Lists wBlock 4 replaced: AdGuard lists uBlock Origin covers, and
    /// regional lists another list for the same language contains. Each hands
    /// its selection to the lists it maps to.
    static let listReplacements: [String: [String]] = {
        let ads = ["uBlock filters – Ads", "uBlock filters – Badware risks", "uBlock filters – Quick fixes",
                   "uBlock filters – Unbreak", "EasyList"]
        var replacements = [
            "AdGuard Base Filter": ads,
            "AdGuard Mobile Filter": ads,
            "AdGuard Tracking Protection Filter": ["uBlock filters – Privacy", "EasyPrivacy"],
            "AdGuard Russian filter": ["RU AdList"],
            "AdGuard Ukrainian filter": ["RU AdList"],
            "EasyList Germany": ["AdGuard German filter"],
            "EasyList Italy": ["AdGuard Italian filter"],
            "Official Polish filters for AdBlock, uBlock Origin & AdGuard": ["AdGuard Polish filter"],
            "EasyList Spanish": ["AdGuard Spanish/Portuguese filter"],
            "EasyDutch": ["AdGuard Dutch filter"],
        ]
        // A uBO default on iPhone, so it stays.
        if isPhone { replacements[mobileAdsFilterName] = nil }
        return replacements
    }()

    static func isReplacedList(_ list: FilterList) -> Bool {
        !list.isCustom && listReplacements[list.name] != nil
    }

    /// Replacement catalog names for a withdrawn 3.x list URL (one no longer in
    /// the 4.0 catalog on this platform), used when restoring a 3.2.3 backup or
    /// adopting a 3.2.3 iCloud setup on a new 4.0 device.
    static func withdrawnReplacementNames(forURL urlString: String) -> [String]? {
        guard let url = URL(string: urlString),
              let id = FilterListURLMirror.adGuardFilterID(for: url)
        else { return nil }
        switch id {
        case 1: return listReplacements["AdGuard Russian filter"]
        case 3: return listReplacements["AdGuard Tracking Protection Filter"]
        case 11: return isPhone ? nil : listReplacements[mobileAdsFilterName]
        case 23: return listReplacements["AdGuard Ukrainian filter"]
        default: return nil
        }
    }

    /// AdGuard lists due to hand over: on, and either withdrawn from the
    /// catalog or `pending` (on when this device first ran the handover). An
    /// AdGuard list uBO also offers stays in the catalog, so turning one on
    /// later keeps it on.
    static func adGuardHandoverCandidates(
        _ lists: [FilterList], pending: Set<UUID>, catalogURLs: Set<URL>
    ) -> [FilterList] {
        lists.filter { $0.isSelected && isReplacedList($0) && (pending.contains($0.id) || !catalogURLs.contains($0.url)) }
    }

    /// Moves each candidate (adGuardHandoverCandidates) to its uBO
    /// replacements once every replacement `hasContent`, so it keeps protecting
    /// (offline, say) until then. Its replacements are turned on and, unless the
    /// user had already turned one on, inherit its settings: automatic updates
    /// stay off if any predecessor had them off, excluded sites are combined,
    /// and site-only scoping is kept only when every predecessor used it. A
    /// handed-over list that uBO also offers is turned off; one withdrawn from
    /// the catalog is removed, and so is a withdrawn one that is off.
    /// `settled` leaves `pending`: lists handed over or turned off.
    static func handingOverReplacedAdGuardLists(
        _ lists: [FilterList], pending: Set<UUID>, catalogURLs: Set<URL>, hasContent: (FilterList) -> Bool
    ) -> (lists: [FilterList], handedOver: [FilterList], removed: [FilterList], settled: Set<UUID>) {
        let byName = Dictionary(lists.filter { !$0.isCustom }.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let candidates = adGuardHandoverCandidates(lists, pending: pending, catalogURLs: catalogURLs)
        var ready = candidates.filter { list in
            (listReplacements[list.name] ?? []).allSatisfy { byName[$0].map(hasContent) == true }
        }
        while true {
            let readyIDs = Set(ready.map(\.id))
            let blockedNames = Set(candidates.filter { !readyIDs.contains($0.id) }
                .flatMap { listReplacements[$0.name] ?? [] })
            let next = ready.filter { blockedNames.isDisjoint(with: listReplacements[$0.name] ?? []) }
            if next.count == ready.count { break }
            ready = next
        }
        var predecessors: [String: [FilterList]] = [:]
        for list in ready {
            for name in listReplacements[list.name] ?? [] { predecessors[name, default: []].append(list) }
        }
        let readyIDs = Set(ready.map(\.id))
        let removed = lists.filter {
            isReplacedList($0) && !catalogURLs.contains($0.url) && (!$0.isSelected || readyIDs.contains($0.id))
        }
        let removedIDs = Set(removed.map(\.id))
        let updated = lists.filter { !removedIDs.contains($0.id) }.map { list -> FilterList in
            var list = list
            if readyIDs.contains(list.id) {
                list.isSelected = false
                return list
            }
            guard !list.isCustom, let from = predecessors[list.name] else { return list }
            if !list.isSelected {
                list.updatesAutomatically = from.allSatisfy(\.updatesAutomatically)
                list.autoUpdateOptIn = list.updatesAutomatically && from.contains(where: \.autoUpdateOptIn)
                list.excludedSites = Array(Set(from.flatMap(\.excludedSites))).sorted()
                list.onlySelectedSites = from.allSatisfy(\.onlySelectedSites)
                list.selectedSites = list.onlySelectedSites ? Array(Set(from.flatMap(\.selectedSites))).sorted() : []
            }
            list.isSelected = true
            return list
        }
        let stillOn = Set(updated.filter(\.isSelected).map(\.id))
        return (updated, ready, removed, pending.subtracting(stillOn))
    }

    /// Was built into wBlock 5 while any list was on, so upgrades turn it on
    /// whenever another list is on (#994).
    static let adTrackingHostsURL = URL(
        string: "https://raw.githubusercontent.com/0xCUB3/wBlock/main/filters/ad-tracking-hosts.txt"
    )!

    private static let stevoAIBlocklistURL = URL(
        string: "https://raw.githubusercontent.com/Stevoisiak/Stevos-AI-Blocklist/main/GenAI-Blocklist.txt"
    )!

    private static func registryURL(_ id: Int) -> String {
        "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/\(id)_optimized.txt"
    }

    private static let easyListSocialURL = URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-social.txt")!
    private static let lanBlockURL = URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/lan-block.txt")!

    /// AdGuard-authored lists wBlock keeps. Each loads AdGuard's full trusted
    /// build at filters.adtidy.org instead of the registry or uBO build, and
    /// any registry/platform address of one migrates there (migratedURL). Not
    /// Tracking Protection (3): its uBO copy carries ~300,000 CNAME tracker
    /// hosts, over 50 MB compiled, so a 3.x copy waiting to hand over keeps its
    /// Safari build.
    private static let adGuardUBlockIDs: Set<Int> = [
        1, 2, 4, 5, 6, 7, 8, 9, 11, 13, 16, 17, 18, 19, 20, 21, 22, 23, 26, 27, 224,
    ]

    /// Built-in lists shipped only on another platform's catalog (AdGuard Mobile
    /// Filter is iOS-only). iCloud Sync preserves their remote state from the
    /// last sync base without importing them into this platform's list.
    static let otherPlatformBuiltInURLs: Set<String> = {
        #if os(iOS)
        []
        #else
        [adGuardUBlockURL(11).absoluteString]
        #endif
    }()

    /// Canonical source for an AdGuard-authored filter (#1226).
    /// - URL Tracking Protection (17) stays on uBO's own fork (`to=` scoping).
    /// - Mobile App Banners (20) uses AdGuard's iOS build (`ios/filters/20.txt`)
    ///   because desktop Chromium/Safari builds strip ~1,370 `env_mobile` banner
    ///   rules and 65 mobile-only `trusted-*` scriptlets (list 20 has 0 redirects).
    /// - All other AdGuard-authored lists use AdGuard's Chromium build
    ///   (`extension/chromium/filters/{id}.txt`), which keeps both `trusted-*`
    ///   scriptlets and `#%#` JS rules (stripped from AdGuard's uBO build) and
    ///   `$redirect` rules (dropped or replaced with `@@` allow rules in
    ///   AdGuard's Safari build).
    private static func adGuardUBlockURL(_ id: Int) -> URL {
        if id == 17 { return urlTrackingURL }
        if id == 20 { return adGuardMobileAppBannersURL }
        return URL(string: "https://filters.adtidy.org/extension/chromium/filters/\(id).txt")!
    }

    private static let adGuardMobileAppBannersURL = URL(string: "https://filters.adtidy.org/ios/filters/20.txt")!

    private static let ruAdListURL = URL(string: "https://cdn.jsdelivr.net/gh/dimisa-RUAdList/RUAdListCDN@main/lists/ruadlist.ubo.min.txt")!
    private static let ruAdListCountersURL = URL(string: "https://raw.githubusercontent.com/easylist/ruadlist/master/cntblock.txt")!
    private static let urlTrackingURL = URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/privacy-removeparam.txt")!

    private static let filterURLMigrations: [String: URL] = [
        "https://filters.adtidy.org/extension/ublock/filters/17.txt": urlTrackingURL,
        "https://filters.adtidy.org/extension/ublock/filters/3.txt": URL(string: registryURL(3))!,
        "https://raw.githubusercontent.com/Stevoisiak/Stevos-AI-Blocklist/refs/heads/main/GenAI-Blocklist.txt": stevoAIBlocklistURL,
        // EasyPrivacy and Peter Lowe's Blocklist now come from uBlock Origin's sources.
        registryURL(118):
            URL(string: "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easyprivacy.txt")!,
        registryURL(204):
            URL(string: "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext")!,
        // Fanboy's Social Blocking List and Block Outsider Intrusion into LAN now come from uBlock Origin's sources.
        registryURL(123): easyListSocialURL,
        "https://easylist.to/easylist/fanboy-social.txt": easyListSocialURL,
        registryURL(258): lanBlockURL,
        "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/filters/filter_17_TrackParam/filter.txt":
            adGuardUBlockURL(17),
        // Actually Legitimate URL Shortener Tool, Dandelion Sprout's Anti-Malware List, AdBlockID, KAD, and
        // Persian Blocker now come from their upstream sources. Persian Blocker's entry merges into PersianBlockerNG.
        registryURL(251):
            URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/LegitimateURLShortener.txt")!,
        registryURL(259):
            URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/Dandelion%20Sprout's%20Anti-Malware%20List.txt")!,
        registryURL(120): URL(string: "https://raw.githubusercontent.com/realodix/AdBlockID/main/dist/adblockid.adfl.txt")!,
        registryURL(232): URL(string: "https://raw.githubusercontent.com/FiltersHeroes/KAD/master/KAD.txt")!,
        registryURL(235):
            URL(string: "https://cdn.jsdelivr.net/gh/PersianBlocker/PersianBlocker@main/PersianBlocker.txt")!,
        // Registry copies of lists the catalog carries under another URL, each moving to the catalog's address.
        registryURL(101): URL(string: "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easylist.txt")!,
        registryURL(107): URL(string: "https://easylist.to/easylistgermany/easylistgermany.txt")!,
        registryURL(109): URL(string: "https://easylist-downloads.adblockplus.org/easylistitaly.txt")!,
        registryURL(212): ruAdListCountersURL,
        "https://easylist-downloads.adblockplus.org/advblock.txt": ruAdListURL,
        "https://easylist-downloads.adblockplus.org/cntblock.txt": ruAdListCountersURL,
        "https://cdn.jsdelivr.net/gh/easylist/ruadlist@master/cntblock.txt": ruAdListCountersURL,
        registryURL(216):
            URL(string: "https://raw.githubusercontent.com/MajkiIT/polish-ads-filter/master/polish-adblock-filters/adblock.txt")!,
        registryURL(225): URL(string: "https://secure.fanboy.co.nz/fanboy-antifacebook.txt")!,
        registryURL(231): URL(string: "https://easylist-downloads.adblockplus.org/easylistspanish.txt")!,
        registryURL(255): URL(string: "https://curbengh.github.io/phishing-filter/phishing-filter.txt")!,
        registryURL(257): URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/badware.min.txt")!,
        registryURL(102):
            URL(string: "https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt")!,
        registryURL(103): URL(string: "https://stanev.org/abp/adblock_bg.txt")!,
        registryURL(105):
            URL(string: "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt")!,
        registryURL(108):
            URL(string: "https://raw.githubusercontent.com/easylist/EasyListHebrew/master/EasyListHebrew.txt")!,
        registryURL(110):
            URL(string: "https://cdn.jsdelivr.net/gh/EasyList-Lithuania/easylist_lithuania@master/easylistlithuania.txt")!,
        registryURL(111):
            URL(string: "https://raw.githubusercontent.com/Latvian-List/adblock-latvian/master/lists/latvian-list.txt")!,
        registryURL(112): URL(string: "https://easylist-downloads.adblockplus.org/Liste_AR.txt")!,
        registryURL(119): URL(string: "https://raw.githubusercontent.com/brave/adblock-lists/master/custom/is.txt")!,
        registryURL(121): URL(string: "https://www.void.gr/kargig/void-gr-filters.txt")!,
        registryURL(202):
            URL(string: "https://raw.githubusercontent.com/easylist-thailand/easylist-thailand/master/subscription/easylist-thailand.txt")!,
        registryURL(203): URL(string: "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-ublock.txt")!,
        registryURL(214): URL(string: "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_ublock.txt")!,
        registryURL(218): URL(string: "https://ubo-et.lepik.io/list.txt")!,
        registryURL(227):
            URL(string: "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt")!,
        registryURL(233):
            URL(string: "https://raw.githubusercontent.com/finnish-easylist-addition/finnish-easylist-addition/gh-pages/Finland_adb.txt")!,
        registryURL(236):
            URL(string: "https://raw.githubusercontent.com/tcptomato/ROad-Block/master/road-block-filters-light.txt")!,
        registryURL(243):
            URL(string: "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/swefilter/swefilter.min.txt")!,
        registryURL(249): URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt")!,
        registryURL(252):
            URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/SerboCroatianList.txt")!,
        registryURL(253): URL(string: "https://easylist-downloads.adblockplus.org/indianlist.txt")!,
        registryURL(254):
            URL(string: "https://raw.githubusercontent.com/DeepSpaceHarbor/Macedonian-adBlock-Filters/master/Filters")!,
        "https://raw.githubusercontent.com/EasyList-Lithuania/easylist_lithuania/master/easylistlithuania.txt":
            URL(string: "https://cdn.jsdelivr.net/gh/EasyList-Lithuania/easylist_lithuania@master/easylistlithuania.txt")!,
        "https://adblock.ee/list.txt": URL(string: "https://ubo-et.lepik.io/list.txt")!,
        "https://adblock.gardar.net/is.abp.txt": URL(string: "https://raw.githubusercontent.com/brave/adblock-lists/master/custom/is.txt")!,
        "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-adguard.txt":
            URL(string: "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-ublock.txt")!,
        "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/master/Frellwits-Swedish-Filter.txt":
            URL(string: "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/swefilter/swefilter.min.txt")!,
        "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianExperimentalList%20alternate%20versions/NordicFiltersAdGuard.txt":
            URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt")!,
        "https://raw.githubusercontent.com/RandomAdversary/Macedonian-adBlock-Filters/master/Filters":
            URL(string: "https://raw.githubusercontent.com/DeepSpaceHarbor/Macedonian-adBlock-Filters/master/Filters")!,
        "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_adguard.txt":
            URL(string: "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_ublock.txt")!,
        "https://raw.githubusercontent.com/List-KR/List-KR/refs/heads/master/filter-AdGuard-forward.txt":
            URL(string: "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt")!,
        "https://raw.githubusercontent.com/List-KR/List-KR/master/filter-AdGuard-forward.txt": URL(
            string: "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt")!,
        "https://raw.githubusercontent.com/easylist/easylist/refs/heads/master/fanboy-addon/fanboy_ai_suggestions.txt": stevoAIBlocklistURL,
        registryURL(260): stevoAIBlocklistURL,
        // 2026-09: the worker now mirrors BPC into R2; reads go to the bucket so
        // update checks stop counting against the worker's daily quota.
        "https://bpc-filter-proxy.wmailrelayb8d890.workers.dev": URL(string: "https://pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev/bpc-paywall-filter.txt")!,
        "https://bpc-filter-proxy.wmailrelayb8d890.workers.dev/": URL(string: "https://pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev/bpc-paywall-filter.txt")!,
    ]

    /// Legacy names whose list came from a different source than the current
    /// entry, with the header title that identifies that old content. Their
    /// cache must not be carried over under the new name, and a cache already
    /// carried over by an earlier release is dropped so the new source is fetched.
    private static let replacedSourceLegacyTitles: [String: String] = [
        "Fanboy's Anti-AI Suggestions": "! Title: Fanboy's Anti-AI",
        "Fanboy's Social Blocking List": "! Title: Fanboy's Social Blocking List",
        "Persian Blocker": "! Title: Persian Blocker (Optimized)",
    ]

    /// Built-in lists removed from the catalog, matched by URL fragment.
    private static let retiredBuiltInURLFragments = [
        "d3ward/toolz",
        "platforms/extension/safari/filters/122_optimized.txt",  // Fanboy's Annoyances Filter (#877)
        "platforms/extension/safari/filters/207_optimized.txt",  // Adblock Warning Removal List
        "raw.githubusercontent.com/cjx82630/cjxlist/master/cjx-annoyance.txt",  // CJX's Annoyances List (#882)
        "raw.githubusercontent.com/easylist/easylistchina/master/easylistchina.txt",  // EasyList China (#882)
        "easylist-downloads.adblockplus.org/easylistdutch.txt",  // EasyList Dutch (#882)
        "easylist-downloads.adblockplus.org/easylistpolish.txt",  // EasyList Polish (#882)
        "easylist-downloads.adblockplus.org/easylistportuguese.txt",  // EasyList Portuguese (#882)
        "easylist-downloads.adblockplus.org/global-filters.txt",  // Global Filters (#882)
        "easylist-downloads.adblockplus.org/liste_fr.txt",  // Liste FR (#882)
        "raw.githubusercontent.com/PolishFiltersTeam/PolishAnnoyanceFilters/master/PPB.txt",  // Polish Annoyances Filters (#882)
        "raw.githubusercontent.com/olegwukr/polish-privacy-filters/master/anti-adblock.txt",  // Polish Anti Adblock Filters (#882)
        "raw.githubusercontent.com/FiltersHeroes/PolishAntiAnnoyingSpecialSupplement/master/polish_rss_filters.txt",  // Polish Anti-Annoying Special Supplement (#882)
        "raw.githubusercontent.com/MajkiIT/polish-ads-filter/master/cookies_filters/adblock_cookies.txt",  // Polish GDPR-Cookies Filters (#882)
        "raw.githubusercontent.com/MajkiIT/polish-ads-filter/master/adblock_social_filters/adblock_social_list.txt",  // Polish Social Filters (#882)
        "www.zoso.ro/pages/rolist.txt",  // ROList (#882)
        "www.zoso.ro/pages/rolist2.txt",  // ROLIST2 (#882)
        "raw.githubusercontent.com/gioxx/xfiles/master/filtri.txt",  // Xfiles (#882)
        "raw.githubusercontent.com/xinggsf/Adblock-Plus-Rule/master/rule.txt",  // xinggsf (#882)
        "raw.githubusercontent.com/yous/YousList/master/youslist.txt",  // YousList (#882)
        "raw.githubusercontent.com/MasterKia/PersianBlocker/main/PersianBlocker.txt",  // Persian Blocker, maintainer passed away (#921)
        "secure.fanboy.co.nz/fanboy-antifacebook.txt",  // Fanboy – Anti-Facebook, unchanged since 2021 and breaks sites (#1079)
        "hole.cert.pl/domains/",  // CERT.PL's Warning List, almost all in KAD - Anti-Scam
        "extension/ublock/filters/25.txt",  // AdGuard Mail Tracking Protection Filter, uBlock filters – Privacy covers it (#1088)
        "filters/25_optimized.txt",  // AdGuard Mail Tracking Protection Filter, registry copy
        "extension/safari/filters/25.txt",  // AdGuard Mail Tracking Protection Filter, older address
    ]

    static func isRetiredBuiltIn(_ filter: FilterList) -> Bool {
        isPurgedBuiltIn(filter)
            || !filter.isCustom && (filter.name == "d3Host List by d3ward" || isRetiredBuiltInURL(filter.url))
    }

    /// Retired built-ins deleted even when selected, instead of kept as custom lists.
    static func isPurgedBuiltIn(_ filter: FilterList) -> Bool {
        PurgedFilterLists.contains(filter.url, isCustom: filter.isCustom)
    }

    /// A list whose address migrates to a catalog URL is still in the catalog, so it is never retired.
    static func isRetiredBuiltInURL(_ url: URL) -> Bool {
        migratedURL(for: url.absoluteString) == nil
            && (retiredBuiltInURLFragments.contains { url.absoluteString.contains($0) }
                || PurgedFilterLists.contains(url, isCustom: false))
    }

    /// New built-in names and the names used by the previous catalog release.
    private static let filterNameMigrations: [String: [String]] = [
        "EasyList – Social Widgets": ["Fanboy's Social Blocking List"],
        "EasyList – Other Annoyances": ["EasyList – Annoyances"],
        "Stevo's AI Blocklist": ["Fanboy's Anti-AI Suggestions"],
        "PersianBlockerNG": ["Persian Blocker"],
        "filterslists-KO": ["List-KR"],
    ]

    func localFileURL(for filter: FilterList) -> URL? {
        guard let containerURL = getSharedContainerURL() else { return nil }
        return containerURL.appendingPathComponent(
            ContentBlockerIncrementalCache.localFilename(for: filter)
        )
    }

    /// Renames cached built-in content and delta baselines before catalog metadata is hydrated.
    func migrateBuiltInFilterFilesIfNeeded(_ filter: FilterList) {
        guard !filter.isCustom,
              let oldNames = Self.filterNameMigrations[filter.name],
              let containerURL = getSharedContainerURL()
        else { return }

        let localFilename = ContentBlockerIncrementalCache.localFilename(for: filter)
        let newLocalURL = containerURL.appendingPathComponent(localFilename)
        let newBaselineURL = containerURL.appendingPathComponent("diff-baseline-\(localFilename)")
        for oldName in oldNames {
            let replacedSource = Self.replacedSourceLegacyTitles[oldName] != nil
            if let legacyTitle = Self.replacedSourceLegacyTitles[oldName],
               let handle = try? FileHandle(forReadingFrom: newLocalURL) {
                let header = String(decoding: handle.readData(ofLength: 1024), as: UTF8.self)
                try? handle.close()
                if header.contains(legacyTitle) {
                    try? FileManager.default.removeItem(at: newLocalURL)
                    try? FileManager.default.removeItem(at: newBaselineURL)
                }
            }
            if let oldURL = ContentBlockerIncrementalCache.safeLegacyFileURL(
                name: oldName,
                containerURL: containerURL
            ) {
                Self.migrateFileIfNeeded(from: oldURL, to: replacedSource ? nil : newLocalURL)
            }
            if let oldBaselineURL = ContentBlockerIncrementalCache.safeLegacyFileURL(
                name: oldName,
                containerURL: containerURL,
                prefix: "diff-baseline-"
            ) {
                Self.migrateFileIfNeeded(from: oldBaselineURL, to: replacedSource ? nil : newBaselineURL)
            }
        }
    }

    /// Moves a legacy cache file into place, or deletes it when `newURL` is nil.
    static func migrateFileIfNeeded(from oldURL: URL, to newURL: URL?) {
        guard FileManager.default.fileExists(atPath: oldURL.path) else { return }
        guard let newURL else {
            try? FileManager.default.removeItem(at: oldURL)
            return
        }
        guard !FileManager.default.fileExists(atPath: newURL.path) else { return }
        try? FileManager.default.moveItem(at: oldURL, to: newURL)
    }

    /// The current address of a built-in list whose source moved, or nil when `urlString` is current.
    static func migratedURL(for urlString: String) -> URL? {
        // A list already at its catalog address has nothing to migrate.
        resolvedURL(for: urlString).flatMap { $0.absoluteString == urlString ? nil : $0 }
    }

    private static func resolvedURL(for urlString: String) -> URL? {
        // The ID is read from the normalized address, so any spelling of it counts.
        if let url = URL(string: urlString).flatMap({ URL(string: "https:" + FilterListURLSupport.identityKey(for: $0)) }),
           let id = FilterListURLMirror.adGuardFilterID(for: url) {
            if adGuardUBlockIDs.contains(id) { return adGuardUBlockURL(id) }
            // Any platform's address for an AdGuard list resolves through its ID to the safari entry.
            if let target = filterURLMigrations[registryURL(id)] { return target }
        }
        return URL(string: urlString).flatMap { migrationsByIdentity[FilterListURLSupport.identityKey(for: $0)] }
    }

    /// filterURLMigrations by list identity, so another spelling of an old
    /// address (a fragment, a trailing slash) migrates too.
    private static let migrationsByIdentity = Dictionary(
        filterURLMigrations.compactMap { old, new in URL(string: old).map { (FilterListURLSupport.identityKey(for: $0), new) } },
        uniquingKeysWith: { first, _ in first })

    /// The old address 3.x stores a list under, by current address, for the
    /// lists 3.x (3.2.3's filterURLMigrations) maps back from the current one.
    /// A 3.x device follows this device's choice for them, and its own entry for
    /// them syncs back. Sync payloads name them by the old address
    /// (syncAddress): 3.x merges raw addresses, so the current one would read as
    /// a different list. 3.x cannot match the other moved lists
    /// (CloudSyncCustomFilterReconciler.remoteBuiltInSelection).
    static let threeXAddresses: [String: String] = [
        "https://easylist-downloads.adblockplus.org/Liste_AR.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/112_optimized.txt",
        "https://easylist-downloads.adblockplus.org/indianlist.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/253_optimized.txt",
        "https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/102_optimized.txt",
        "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/LegitimateURLShortener.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/mac_v3/filters/251_optimized.txt",
        "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/SerboCroatianList.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/252_optimized.txt",
        "https://raw.githubusercontent.com/FiltersHeroes/KAD/master/KAD.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/232_optimized.txt",
        "https://raw.githubusercontent.com/Latvian-List/adblock-latvian/master/lists/latvian-list.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/111_optimized.txt",
        "https://raw.githubusercontent.com/easylist-thailand/easylist-thailand/master/subscription/easylist-thailand.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/202_optimized.txt",
        "https://raw.githubusercontent.com/easylist/EasyListHebrew/master/EasyListHebrew.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/108_optimized.txt",
        "https://raw.githubusercontent.com/finnish-easylist-addition/finnish-easylist-addition/gh-pages/Finland_adb.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/233_optimized.txt",
        "https://raw.githubusercontent.com/realodix/AdBlockID/main/dist/adblockid.adfl.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/120_optimized.txt",
        "https://raw.githubusercontent.com/tcptomato/ROad-Block/master/road-block-filters-light.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/236_optimized.txt",
        "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/105_optimized.txt",
        "https://stanev.org/abp/adblock_bg.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/103_optimized.txt",
        "https://www.void.gr/kargig/void-gr-filters.txt":
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/121_optimized.txt",
    ]

    /// The address a sync payload names a built-in list by: its current one, or
    /// for lists 3.x maps back, the old address 3.x stores (threeXAddresses).
    static func syncAddress(_ urlString: String) -> String {
        let current = canonicalFilterURLString(urlString)
        return threeXAddresses[current] ?? current
    }

    static func canonicalFilterURLString(_ urlString: String) -> String {
        migratedURL(for: urlString)?.absoluteString ?? urlString
    }

    /// Updates known legacy built-in filter URLs; custom lists keep the URL the user added.
    func migrateFilterURLs(in filters: [FilterList]) -> [FilterList] {
        filters.map { filter in
            guard !filter.isCustom, let newURL = Self.migratedURL(for: filter.url.absoluteString) else {
                return filter
            }

            var migratedFilter = filter
            migratedFilter.url = newURL
            migratedFilter.etag = nil
            migratedFilter.serverLastModified = nil
            return migratedFilter
        }
    }

    /// Returns the default filter lists without any user customizations
    func getDefaultFilterLists() -> [FilterList] {
        return createDefaultFilterLists()
    }

    /// Creates the default set of filter lists
    private func createDefaultFilterLists() -> [FilterList] {
        var filterLists = [
            FilterList(
                id: UUID(), name: "uBlock filters – Ads",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt")!,
                category: FilterListCategory.ads,
                description: "Blocks ads, from the uBlock Origin project. Works alongside EasyList.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "uBlock filters – Privacy",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/privacy.min.txt")!,
                category: FilterListCategory.privacy,
                description: "Blocks trackers and removes tracking parameters from URLs, from the uBlock Origin project.",
                trustLevel: "high"),
            // Privacy reads uBlock Privacy, EasyPrivacy, URL Tracking Protection, then the rest (#1088).
            FilterList(
                id: UUID(), name: "EasyPrivacy",
                url: URL(
                    string:
                        "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easyprivacy.txt"
                )!, category: FilterListCategory.privacy,
                description:
                    "Blocks trackers, from the EasyList project. Works alongside EasyList."),
            FilterList(
                id: UUID(), name: "AdGuard URL Tracking Protection Filter",
                url: Self.adGuardUBlockURL(17), category: FilterListCategory.privacy,
                description: "Removes tracking parameters from URLs, from the AdGuard and uBlock Origin projects.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "uBlock filters – Badware risks",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/badware.min.txt")!,
                category: FilterListCategory.security,
                description: "Blocks sites known to spread adware or malware or to steal logins, from the uBlock Origin project.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "uBlock filters – Quick fixes",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt")!,
                category: FilterListCategory.ads,
                description: "Short-term rules that fix sites broken by other lists, from the uBlock Origin project.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "uBlock filters – Unbreak",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/unbreak.min.txt")!,
                category: FilterListCategory.ads,
                description: "Keeps sites working when other lists break them, from the uBlock Origin project.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "EasyList",
                url: URL(string: "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easylist.txt")!,
                category: FilterListCategory.ads,
                description: "Blocks ads, from the EasyList project."),
            FilterList(
                id: UUID(), name: "Phishing URL Blocklist",
                url: URL(string: "https://curbengh.github.io/phishing-filter/phishing-filter.txt")!,
                category: FilterListCategory.security,
                description: "Blocks phishing pages, using data from OpenPhish, IPThreat, and PhishTank."),
            FilterList(
                id: UUID(), name: "uBlock filters – Annoyances",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/annoyances.min.txt")!,
                category: FilterListCategory.annoyances,
                description: "Hides overlays, promotional banners, and other annoyances, from the uBlock Origin project. Works alongside AdGuard or EasyList annoyance filters.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "uBlock filters – Cookie Notices",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/annoyances-cookies.txt")!,
                category: FilterListCategory.annoyances,
                description: "Hides cookie notices, from the uBlock Origin project. Works alongside AdGuard Cookie Notices or EasyList – Cookie Notices.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard Cookie Notices",
                url: Self.adGuardUBlockURL(18), category: FilterListCategory.annoyances,
                description: "Hides cookie notices, from the AdGuard project."),
            FilterList(
                id: UUID(), name: "EasyList – Cookie Notices",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-cookies.txt")!,
                category: FilterListCategory.annoyances,
                description: "Hides cookie notices, from the EasyList project."),
            FilterList(
                id: UUID(), name: "AdGuard Other Annoyances",
                url: Self.adGuardUBlockURL(21), category: FilterListCategory.annoyances,
                description:
                    "Hides Google AI Overviews, promotions, copy restrictions, and other annoyances, from the AdGuard project."),
            FilterList(
                id: UUID(), name: "EasyList – Other Annoyances",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-annoyances.txt")!,
                category: FilterListCategory.annoyances,
                description: "Hides newsletter prompts, in-page pop-ups, app banners, and other annoyances, from the EasyList project."),
            // Social & Chat reads AdGuard Social, AdGuard Widgets, EasyList Social, EasyList Chat (#1112).
            FilterList(
                id: UUID(), name: "AdGuard Social Media Filter",
                url: Self.adGuardUBlockURL(4), category: FilterListCategory.annoyances,
                description: "Hides social media buttons and widgets, such as Like and Share, from the AdGuard project."),
            FilterList(
                id: UUID(), name: "AdGuard Widgets",
                url: Self.adGuardUBlockURL(22), category: FilterListCategory.annoyances,
                description: "Hides third-party widgets such as assistants and support chats, from the AdGuard project."),
            FilterList(
                id: UUID(), name: "EasyList – Social Widgets",
                url: Self.easyListSocialURL, category: FilterListCategory.annoyances,
                description:
                    "Hides social media buttons and widgets, from the EasyList project."),
            FilterList(
                id: UUID(), name: "EasyList – Chat Widgets",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-chat.txt")!,
                category: FilterListCategory.annoyances,
                description: "Hides live chat and support widgets, from the EasyList project."),
            // Pop-ups & Banners reads AdGuard Popups, AdGuard Mobile App Banners, EasyList Newsletters, EasyList Notifications (#1112).
            FilterList(
                id: UUID(), name: "AdGuard Popups",
                url: Self.adGuardUBlockURL(19), category: FilterListCategory.annoyances,
                description:
                    "Hides pop-ups that sites don't need to work, from the AdGuard project."),
            FilterList(
                id: UUID(), name: "AdGuard Mobile App Banners",
                url: Self.adGuardUBlockURL(20), category: FilterListCategory.annoyances,
                description: "Hides banners that push a site's mobile app, from the AdGuard project."),
            FilterList(
                id: UUID(), name: "EasyList – Newsletter Notices",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-newsletters.txt")!,
                category: FilterListCategory.annoyances,
                description: "Hides newsletter sign-up prompts, from the EasyList project."),
            FilterList(
                id: UUID(), name: "EasyList – Notifications",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-notifications.txt")!,
                category: FilterListCategory.annoyances,
                description: "Hides prompts that ask to show notifications, from the EasyList project."),
            FilterList(
                id: UUID(), name: "Actually Legitimate URL Shortener Tool",
                url: URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/LegitimateURLShortener.txt")!,
                category: FilterListCategory.privacy,
                description: "Removes unneeded parameters from URLs, so links are cleaner to copy and share.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "wBlock Ad and Tracking Hosts",
                url: Self.adTrackingHostsURL, category: FilterListCategory.privacy,
                description: "Blocks ad and tracking hosts that other lists miss, from the wBlock project.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Stevo's AI Blocklist",
                url: Self.stevoAIBlocklistURL, category: FilterListCategory.annoyances,
                description:
                    "Hides AI features and AI-generated content."
            ),
            FilterList(
                id: UUID(), name: "Block Outsider Intrusion into LAN",
                url: Self.lanBlockURL, category: FilterListCategory.privacy,
                description:
                    "Stops public websites from reaching devices on your local network, from the uBlock Origin project.",
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Dandelion Sprout's Anti-Malware List",
                url: URL(
                    string:
                        "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/Dandelion%20Sprout's%20Anti-Malware%20List.txt"
                )!, category: FilterListCategory.security,
                description: "Blocks malware domains, malware redirects, unwanted-software nags, and some scams."),
            FilterList(
                id: UUID(), name: "Peter Lowe's Blocklist",
                url: URL(
                    string:
                        "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext"
                )!, category: FilterListCategory.multipurpose,
                description: "Blocks ads, trackers, and other unwanted hosts."),
            FilterList(
                id: UUID(), name: "Dan Pollock's hosts file",
                url: URL(string: "https://someonewhocares.org/hosts/hosts")!, category: FilterListCategory.multipurpose,
                description: "Blocks ads, trackers, and other unwanted hosts."),
            FilterList(
                id: UUID(), name: "Bypass Paywalls Clean Filter",
                url: URL(
                    string:
                        "https://pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev/bpc-paywall-filter.txt"
                )!, category: FilterListCategory.annoyances,
                description:
                    "Safari cannot apply this list's inline-script rules. Enable Bypass Paywalls Clean in Userscripts for supported English-language sites."
            ),
            FilterList(
                id: UUID(), name: "AdGuard Base Filter",
                url: Self.adGuardUBlockURL(2), category: FilterListCategory.ads,
                description: "Blocks ads on English-language websites, from the AdGuard project. Works alongside EasyList."),
        ]
        #if os(iOS)
        filterLists.append(
            FilterList(
                id: UUID(), name: "AdGuard Mobile Filter",
                url: Self.adGuardUBlockURL(11), category: FilterListCategory.ads,
                description: "Blocks ads from mobile ad networks, from the AdGuard project. Recommended for iPhone.")
        )
        #endif
        filterLists.append(contentsOf: [
            FilterList(
                id: UUID(), name: "AdGuard Experimental Filter",
                url: Self.adGuardUBlockURL(5), category: FilterListCategory.experimental,
                description: "Tests new rules before they reach the main lists, from the AdGuard project. It may break sites."),
            FilterList(
                id: UUID(), name: "uBlock filters – Experimental",
                url: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/experimental.min.txt")!,
                category: FilterListCategory.experimental,
                description: "Tests new rules before they reach the main lists, from the uBlock Origin project. It may break sites.",
                trustLevel: "high"),
        ])

        filterLists.append(contentsOf: [
            FilterList(
                id: UUID(), name: "Adblock List for Albania",
                url: URL(
                    string:
                        "https://raw.githubusercontent.com/AnXh3L0/blocklist/master/albanian-easylist-addition/Albania.txt"
                )!, category: .foreign,
                description: "Blocks ads on Albanian and Kosovar websites.",
                languages: ["sq"], trustLevel: "low"),
            FilterList(
                id: UUID(), name: "Liste AR",
                url: URL(string: "https://easylist-downloads.adblockplus.org/Liste_AR.txt")!,
                category: .foreign, description: "Blocks ads on Arabic websites, from the EasyList project.",
                languages: ["ar"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Bulgarian list",
                url: URL(string: "https://stanev.org/abp/adblock_bg.txt")!, category: .foreign,
                description: "Blocks ads on Bulgarian websites, from the EasyList project.", languages: ["bg"],
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard Chinese filter",
                url: Self.adGuardUBlockURL(224),
                category: .foreign,
                description:
                    "Blocks ads on Chinese websites, from the AdGuard project. Includes EasyList China.",
                languages: ["zh"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "EasyList Czech and Slovak",
                url: URL(string: "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt")!,
                category: .foreign,
                description: "Blocks ads on Czech and Slovak websites, from the EasyList project.",
                languages: ["cs", "sk"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Raajje AdList",
                url: URL(string: "https://raw.githubusercontent.com/lonum1rus/Raajje-AdList/master/filter.txt")!,
                category: .foreign,
                description: "Blocks ads on Dhivehi (Maldivian) websites.",
                languages: ["dv"], trustLevel: "low"),
            FilterList(
                id: UUID(), name: "AdGuard Dutch filter",
                url: Self.adGuardUBlockURL(8),
                category: .foreign,
                description:
                    "Blocks ads on Dutch websites, from the AdGuard project. Includes EasyList Dutch.",
                languages: ["nl"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "Estonian List", url: URL(string: "https://ubo-et.lepik.io/list.txt")!,
                category: .foreign, description: "Blocks ads on Estonian websites.",
                languages: ["et"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Adblock List for Finland",
                url: URL(
                    string:
                        "https://raw.githubusercontent.com/finnish-easylist-addition/finnish-easylist-addition/gh-pages/Finland_adb.txt"
                )!, category: .foreign, description: "Blocks ads on Finnish websites.",
                languages: ["fi"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard French filter",
                url: Self.adGuardUBlockURL(16),
                category: .foreign,
                description:
                    "Blocks ads on French websites, from the AdGuard project. Includes Liste FR.",
                languages: ["fr", "ar"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "AdGuard German filter",
                url: Self.adGuardUBlockURL(6), category: .foreign,
                description:
                    "Blocks ads on German websites, from the AdGuard project. Includes EasyList Germany.",
                languages: ["de"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "Greek AdBlock Filter",
                url: URL(string: "https://www.void.gr/kargig/void-gr-filters.txt")!,
                category: .foreign, description: "Blocks ads on Greek websites.",
                languages: ["el"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "EasyList Hebrew",
                url: URL(string: "https://raw.githubusercontent.com/easylist/EasyListHebrew/master/EasyListHebrew.txt")!,
                category: .foreign, description: "Blocks ads on Hebrew websites, from the EasyList project.",
                languages: ["he"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Hungarian filter",
                url: URL(string: "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-ublock.txt")!,
                category: .foreign,
                description:
                    "Blocks ads, trackers, and security threats on Hungarian websites.",
                languages: ["hu"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Icelandic ABP List",
                url: URL(string: "https://raw.githubusercontent.com/brave/adblock-lists/master/custom/is.txt")!,
                category: .foreign, description: "Blocks ads on Icelandic websites.",
                languages: ["is"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "IndianList",
                url: URL(string: "https://easylist-downloads.adblockplus.org/indianlist.txt")!,
                category: .foreign,
                description:
                    "Blocks ads on websites in Hindi, Tamil, and other Indic and Dravidian languages, from the EasyList project.",
                languages: ["hi", "bn", "gu", "pa", "as", "mai", "mr", "ta", "ml", "te", "kn", "or", "ne", "si"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "ABPindo",
                url: URL(
                    string:
                        "https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt"
                )!, category: .foreign,
                description: "Blocks ads on Indonesian and Malay websites, from the EasyList project.",
                languages: ["id", "ms"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdBlockID",
                url: URL(string: "https://raw.githubusercontent.com/realodix/AdBlockID/main/dist/adblockid.adfl.txt")!,
                category: .foreign,
                description: "Blocks ads on Indonesian and Malay websites.",
                languages: ["id", "ms"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard Italian filter",
                url: Self.adGuardUBlockURL(26),
                category: .foreign, description: "Blocks ads on Italian websites, from the AdGuard project. Includes EasyList Italy.",
                languages: ["it"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard Japanese filter",
                url: Self.adGuardUBlockURL(7),
                category: .foreign,
                description: "Blocks ads on Japanese websites, from the AdGuard project.",
                languages: ["ja"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "filterslists-KO",
                url: URL(
                    string:
                        "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt"
                )!, category: .foreign,
                description: "Blocks ads on Korean websites.",
                languages: ["ko"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Latvian List",
                url: URL(string: "https://raw.githubusercontent.com/Latvian-List/adblock-latvian/master/lists/latvian-list.txt")!,
                category: .foreign, description: "Blocks ads on Latvian websites, from the EasyList project.",
                languages: ["lv"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "EasyList Lithuania",
                url: URL(
                    string:
                        "https://cdn.jsdelivr.net/gh/EasyList-Lithuania/easylist_lithuania@master/easylistlithuania.txt"
                )!, category: .foreign,
                description: "Blocks ads on Lithuanian websites, from the EasyList project.",
                languages: ["lt"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Macedonian adBlock Filters",
                url: URL(string: "https://raw.githubusercontent.com/DeepSpaceHarbor/Macedonian-adBlock-Filters/master/Filters")!,
                category: .foreign, description: "Blocks ads and trackers on Macedonian websites.",
                languages: ["mk"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Dandelion Sprout's Nordic Filters",
                url: URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt")!,
                category: .foreign,
                description:
                    "Blocks ads on websites from Norway, Denmark, Iceland, the Danish territories, and Sámi communities, from the EasyList project.",
                languages: ["nb", "nn", "da", "is", "fo", "kl", "se", "sjd", "sje", "sju", "sma", "smj", "smn", "sms"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "PersianBlockerNG",
                url: URL(string: "https://cdn.jsdelivr.net/gh/PersianBlocker/PersianBlocker@main/PersianBlocker.txt")!,
                category: .foreign, description: "Blocks ads on Persian websites.",
                languages: ["fa", "ps", "tg"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard Polish filter",
                url: Self.adGuardUBlockURL(27), category: .foreign,
                description: "Blocks ads on Polish websites, from the AdGuard project. Includes the official Polish filters.", languages: ["pl"],
                trustLevel: "high"),
            FilterList(
                id: UUID(), name: "KAD - Anti-Scam",
                url: URL(string: "https://raw.githubusercontent.com/FiltersHeroes/KAD/master/KAD.txt")!,
                category: .foreign,
                description:
                    "Filter that protects against various types of scams in the Polish network, such as mass text messaging, fake online stores, etc.",
                languages: ["pl"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "road-block light",
                url: URL(
                    string:
                        "https://raw.githubusercontent.com/tcptomato/ROad-Block/master/road-block-filters-light.txt"
                )!, category: .foreign, description: "Blocks ads on Romanian websites.",
                languages: ["ro"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "RU AdList",
                url: Self.ruAdListURL,
                category: .foreign, description: "Blocks ads on Russian websites, from the EasyList project.",
                languages: ["ru", "uk", "kk", "uz"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "RU AdList: Counters",
                url: Self.ruAdListCountersURL,
                category: .foreign, description: "Blocks visitor counters on Russian-language websites.",
                languages: ["ru", "uk", "kk", "uz"], trustLevel: "low"),
            FilterList(
                id: UUID(), name: "Dandelion Sprout's Serbo-Croatian List",
                url: URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/SerboCroatianList.txt")!,
                category: .foreign,
                description: "Blocks ads on Serbian, Montenegrin, Croatian, and Bosnian websites.",
                languages: ["sr", "cnr", "hr", "bs"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "Slovenian List",
                url: URL(string: "https://raw.githubusercontent.com/betterwebleon/slovenian-list/master/filters.txt")!,
                category: .foreign, description: "Blocks ads on Slovenian websites.",
                languages: ["sl"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard Spanish/Portuguese filter",
                url: Self.adGuardUBlockURL(9),
                category: .foreign,
                description:
                    "Blocks ads on Spanish and Portuguese websites, including Brazilian Portuguese, from the AdGuard project.",
                languages: ["es", "pt"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "Frellwit's Swedish Filter",
                url: URL(string: "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/swefilter/swefilter.min.txt")!,
                category: .foreign,
                description:
                    "Blocks Swedish ads, trackers, social media widgets, annoyances, and sponsored articles.",
                languages: ["sv"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "EasyList Thailand",
                url: URL(
                    string:
                        "https://raw.githubusercontent.com/easylist-thailand/easylist-thailand/master/subscription/easylist-thailand.txt"
                )!, category: .foreign, description: "Blocks ads on Thai websites.",
                languages: ["th"], trustLevel: "high"),
            FilterList(
                id: UUID(), name: "AdGuard Turkish filter",
                url: Self.adGuardUBlockURL(13),
                category: .foreign,
                description:
                    "Blocks ads on Turkish websites, from the AdGuard project.",
                languages: ["tr"], trustLevel: "full"),
            FilterList(
                id: UUID(), name: "ABPVN List",
                url: URL(string: "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_ublock.txt")!,
                category: .foreign, description: "Blocks ads on Vietnamese websites, from the EasyList project.",
                languages: ["vi"], trustLevel: "high"),
            // Low trust keeps it out of onboarding's preselection; it stays opt-in.
        ])
        for index in filterLists.indices {
            filterLists[index].isSelected = Self.recommendedFilterNames.contains(filterLists[index].name)
        }

        return filterLists
    }

    /// Checks if a filter file exists locally
    func filterFileExists(_ filter: FilterList) -> Bool {
        guard let containerURL = getSharedContainerURL() else { return false }
        return ContentBlockerIncrementalCache.existingLocalFileURL(
            for: filter,
            containerURL: containerURL
        ) != nil
    }

    /// Size and leading header of the local copy, without reading the whole list.
    func localFilterHeader(_ filter: FilterList, length: Int = 8192) -> (size: Int, header: String)? {
        guard let containerURL = getSharedContainerURL(),
              let url = ContentBlockerIncrementalCache.existingLocalFileURL(for: filter, containerURL: containerURL),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (size, String(decoding: (try? handle.read(upToCount: length)) ?? Data(), as: UTF8.self))
    }

    /// Gets the URL for the shared container
    func getSharedContainerURL() -> URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value)
    }

    /// Reads the content of a filter list from the local file system
    func readLocalFilterContent(_ filter: FilterList) -> String? {
        guard let containerURL = getSharedContainerURL() else { return nil }
        guard let fileURL = ContentBlockerIncrementalCache.existingLocalFileURL(
            for: filter,
            containerURL: containerURL
        ) else { return nil }

        do {
            return try String(contentsOf: fileURL, encoding: .utf8)
        } catch {
            Task {
                await ConcurrentLogManager.shared.error(
                    .filterUpdate, LocalizedStrings.text("Failed to read filter content"),
                    metadata: ["filter": filter.name, "error": LogErrorDescriber.describe(error)])
            }
            return nil
        }
    }
}
