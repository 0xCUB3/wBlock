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

    private static func inheritSettings(from predecessors: [FilterList], into list: inout FilterList) {
        list.updatesAutomatically = predecessors.allSatisfy(\.updatesAutomatically)
        list.autoUpdateOptIn = list.updatesAutomatically && predecessors.contains(where: \.autoUpdateOptIn)
        list.excludedSites = Array(Set(predecessors.flatMap(\.excludedSites))).sorted()
        list.onlySelectedSites = predecessors.allSatisfy(\.onlySelectedSites)
        list.selectedSites = list.onlySelectedSites ? Array(Set(predecessors.flatMap(\.selectedSites))).sorted() : []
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
            let existingTargets = targets.filter { target in lists.contains { !$0.isCustom && $0.name == target } }
            guard !existingTargets.isEmpty else { continue }
            swappedIDs.insert(list.id)
            for target in existingTargets { predecessors[target, default: []].append(list) }
        }
        guard !swappedIDs.isEmpty else { return lists }
        return lists.map { list in
            var list = list
            if swappedIDs.contains(list.id) { list.isSelected = false; return list }
            guard !list.isCustom, let from = predecessors[list.name] else { return list }
            if !list.isSelected {
                list.isSelected = true
                inheritSettings(from: from, into: &list)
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
            if !list.isSelected { inheritSettings(from: from, into: &list) }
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
        registryURL(118): URL(string: "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easyprivacy.txt")!,
        registryURL(204): URL(string: "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext")!,
        registryURL(123): easyListSocialURL,
        "https://easylist.to/easylist/fanboy-social.txt": easyListSocialURL,
        registryURL(258): lanBlockURL,
        "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/filters/filter_17_TrackParam/filter.txt": adGuardUBlockURL(17),
        registryURL(251): URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/LegitimateURLShortener.txt")!,
        registryURL(259): URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/Dandelion%20Sprout's%20Anti-Malware%20List.txt")!,
        registryURL(120): URL(string: "https://raw.githubusercontent.com/realodix/AdBlockID/main/dist/adblockid.adfl.txt")!,
        registryURL(232): URL(string: "https://raw.githubusercontent.com/FiltersHeroes/KAD/master/KAD.txt")!,
        registryURL(235): URL(string: "https://cdn.jsdelivr.net/gh/PersianBlocker/PersianBlocker@main/PersianBlocker.txt")!,
        registryURL(101): URL(string: "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easylist.txt")!,
        registryURL(107): URL(string: "https://easylist.to/easylistgermany/easylistgermany.txt")!,
        registryURL(109): URL(string: "https://easylist-downloads.adblockplus.org/easylistitaly.txt")!,
        registryURL(212): ruAdListCountersURL,
        "https://easylist-downloads.adblockplus.org/advblock.txt": ruAdListURL,
        "https://easylist-downloads.adblockplus.org/cntblock.txt": ruAdListCountersURL,
        "https://cdn.jsdelivr.net/gh/easylist/ruadlist@master/cntblock.txt": ruAdListCountersURL,
        registryURL(216): URL(string: "https://raw.githubusercontent.com/MajkiIT/polish-ads-filter/master/polish-adblock-filters/adblock.txt")!,
        registryURL(225): URL(string: "https://secure.fanboy.co.nz/fanboy-antifacebook.txt")!,
        registryURL(231): URL(string: "https://easylist-downloads.adblockplus.org/easylistspanish.txt")!,
        registryURL(255): URL(string: "https://curbengh.github.io/phishing-filter/phishing-filter.txt")!,
        registryURL(257): URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/badware.min.txt")!,
        registryURL(102): URL(string: "https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt")!,
        registryURL(103): URL(string: "https://stanev.org/abp/adblock_bg.txt")!,
        registryURL(105): URL(string: "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt")!,
        registryURL(108): URL(string: "https://raw.githubusercontent.com/easylist/EasyListHebrew/master/EasyListHebrew.txt")!,
        registryURL(110): URL(string: "https://cdn.jsdelivr.net/gh/EasyList-Lithuania/easylist_lithuania@master/easylistlithuania.txt")!,
        registryURL(111): URL(string: "https://raw.githubusercontent.com/Latvian-List/adblock-latvian/master/lists/latvian-list.txt")!,
        registryURL(112): URL(string: "https://easylist-downloads.adblockplus.org/Liste_AR.txt")!,
        registryURL(119): URL(string: "https://raw.githubusercontent.com/brave/adblock-lists/master/custom/is.txt")!,
        registryURL(121): URL(string: "https://www.void.gr/kargig/void-gr-filters.txt")!,
        registryURL(202): URL(string: "https://raw.githubusercontent.com/easylist-thailand/easylist-thailand/master/subscription/easylist-thailand.txt")!,
        registryURL(203): URL(string: "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-ublock.txt")!,
        registryURL(214): URL(string: "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_ublock.txt")!,
        registryURL(218): URL(string: "https://ubo-et.lepik.io/list.txt")!,
        registryURL(227): URL(string: "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt")!,
        registryURL(233): URL(string: "https://raw.githubusercontent.com/finnish-easylist-addition/finnish-easylist-addition/gh-pages/Finland_adb.txt")!,
        registryURL(236): URL(string: "https://raw.githubusercontent.com/tcptomato/ROad-Block/master/road-block-filters-light.txt")!,
        registryURL(243): URL(string: "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/swefilter/swefilter.min.txt")!,
        registryURL(249): URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt")!,
        registryURL(252): URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/SerboCroatianList.txt")!,
        registryURL(253): URL(string: "https://easylist-downloads.adblockplus.org/indianlist.txt")!,
        registryURL(254): URL(string: "https://raw.githubusercontent.com/DeepSpaceHarbor/Macedonian-adBlock-Filters/master/Filters")!,
        "https://raw.githubusercontent.com/EasyList-Lithuania/easylist_lithuania/master/easylistlithuania.txt": URL(string: "https://cdn.jsdelivr.net/gh/EasyList-Lithuania/easylist_lithuania@master/easylistlithuania.txt")!,
        "https://adblock.ee/list.txt": URL(string: "https://ubo-et.lepik.io/list.txt")!,
        "https://adblock.gardar.net/is.abp.txt": URL(string: "https://raw.githubusercontent.com/brave/adblock-lists/master/custom/is.txt")!,
        "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-adguard.txt": URL(string: "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-ublock.txt")!,
        "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/master/Frellwits-Swedish-Filter.txt": URL(string: "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/swefilter/swefilter.min.txt")!,
        "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianExperimentalList%20alternate%20versions/NordicFiltersAdGuard.txt": URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt")!,
        "https://raw.githubusercontent.com/RandomAdversary/Macedonian-adBlock-Filters/master/Filters": URL(string: "https://raw.githubusercontent.com/DeepSpaceHarbor/Macedonian-adBlock-Filters/master/Filters")!,
        "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_adguard.txt": URL(string: "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_ublock.txt")!,
        "https://raw.githubusercontent.com/List-KR/List-KR/refs/heads/master/filter-AdGuard-forward.txt": URL(string: "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt")!,
        "https://raw.githubusercontent.com/List-KR/List-KR/master/filter-AdGuard-forward.txt": URL(string: "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt")!,
        "https://raw.githubusercontent.com/easylist/easylist/refs/heads/master/fanboy-addon/fanboy_ai_suggestions.txt": stevoAIBlocklistURL,
        registryURL(260): stevoAIBlocklistURL,
        // 2026-09: the worker now mirrors BPC into R2; reads go to the bucket so update checks stop counting against the worker's daily quota.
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

    /// The old address 3.x stores a list under, by current address, for the lists
    /// 3.x (3.2.3's filterURLMigrations) maps back from the current one.
    static let threeXAddresses: [String: String] = [
        "https://easylist-downloads.adblockplus.org/Liste_AR.txt": registryURL(112),
        "https://easylist-downloads.adblockplus.org/indianlist.txt": registryURL(253),
        "https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt": registryURL(102),
        "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/LegitimateURLShortener.txt": "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/mac_v3/filters/251_optimized.txt",
        "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/SerboCroatianList.txt": registryURL(252),
        "https://raw.githubusercontent.com/FiltersHeroes/KAD/master/KAD.txt": registryURL(232),
        "https://raw.githubusercontent.com/Latvian-List/adblock-latvian/master/lists/latvian-list.txt": registryURL(111),
        "https://raw.githubusercontent.com/easylist-thailand/easylist-thailand/master/subscription/easylist-thailand.txt": registryURL(202),
        "https://raw.githubusercontent.com/easylist/EasyListHebrew/master/EasyListHebrew.txt": registryURL(108),
        "https://raw.githubusercontent.com/finnish-easylist-addition/finnish-easylist-addition/gh-pages/Finland_adb.txt": registryURL(233),
        "https://raw.githubusercontent.com/realodix/AdBlockID/main/dist/adblockid.adfl.txt": registryURL(120),
        "https://raw.githubusercontent.com/tcptomato/ROad-Block/master/road-block-filters-light.txt": registryURL(236),
        "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt": registryURL(105),
        "https://stanev.org/abp/adblock_bg.txt": registryURL(103),
        "https://www.void.gr/kargig/void-gr-filters.txt": registryURL(121),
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

    private static func builtIn(
        _ name: String, _ url: URL, _ category: FilterListCategory, _ description: String,
        languages: [String] = [], trustLevel: String? = nil
    ) -> FilterList {
        FilterList(
            id: UUID(), name: name, url: url, category: category,
            isSelected: recommendedFilterNames.contains(name),
            description: description, languages: languages, trustLevel: trustLevel
        )
    }

    private static func builtIn(
        _ name: String, _ urlString: String, _ category: FilterListCategory, _ description: String,
        languages: [String] = [], trustLevel: String? = nil
    ) -> FilterList {
        builtIn(name, URL(string: urlString)!, category, description, languages: languages, trustLevel: trustLevel)
    }

    /// Returns the default filter lists without any user customizations
    func getDefaultFilterLists() -> [FilterList] {
        var filterLists = [
            Self.builtIn("uBlock filters – Ads", "https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt", .ads,
                         "Blocks ads, from the uBlock Origin project. Works alongside EasyList.", trustLevel: "high"),
            Self.builtIn("uBlock filters – Privacy", "https://ublockorigin.github.io/uAssetsCDN/filters/privacy.min.txt", .privacy,
                         "Blocks trackers and removes tracking parameters from URLs, from the uBlock Origin project.", trustLevel: "high"),
            // Privacy reads uBlock Privacy, EasyPrivacy, URL Tracking Protection, then the rest (#1088).
            Self.builtIn("EasyPrivacy", "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easyprivacy.txt", .privacy,
                         "Blocks trackers, from the EasyList project. Works alongside EasyList."),
            Self.builtIn("AdGuard URL Tracking Protection Filter", Self.adGuardUBlockURL(17), .privacy,
                         "Removes tracking parameters from URLs, from the AdGuard and uBlock Origin projects.", trustLevel: "high"),
            Self.builtIn("uBlock filters – Badware risks", "https://ublockorigin.github.io/uAssetsCDN/filters/badware.min.txt", .security,
                         "Blocks sites known to spread adware or malware or to steal logins, from the uBlock Origin project.", trustLevel: "high"),
            Self.builtIn("uBlock filters – Quick fixes", "https://ublockorigin.github.io/uAssetsCDN/filters/quick-fixes.min.txt", .ads,
                         "Short-term rules that fix sites broken by other lists, from the uBlock Origin project.", trustLevel: "high"),
            Self.builtIn("uBlock filters – Unbreak", "https://ublockorigin.github.io/uAssetsCDN/filters/unbreak.min.txt", .ads,
                         "Keeps sites working when other lists break them, from the uBlock Origin project.", trustLevel: "high"),
            Self.builtIn("EasyList", "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easylist.txt", .ads,
                         "Blocks ads, from the EasyList project."),
            Self.builtIn("Phishing URL Blocklist", "https://curbengh.github.io/phishing-filter/phishing-filter.txt", .security,
                         "Blocks phishing pages, using data from OpenPhish, IPThreat, and PhishTank."),
            Self.builtIn("uBlock filters – Annoyances", "https://ublockorigin.github.io/uAssetsCDN/filters/annoyances.min.txt", .annoyances,
                         "Hides overlays, promotional banners, and other annoyances, from the uBlock Origin project. Works alongside AdGuard or EasyList annoyance filters.", trustLevel: "high"),
            Self.builtIn("uBlock filters – Cookie Notices", "https://ublockorigin.github.io/uAssetsCDN/filters/annoyances-cookies.txt", .annoyances,
                         "Hides cookie notices, from the uBlock Origin project. Works alongside AdGuard Cookie Notices or EasyList – Cookie Notices.", trustLevel: "high"),
            Self.builtIn("AdGuard Cookie Notices", Self.adGuardUBlockURL(18), .annoyances,
                         "Hides cookie notices, from the AdGuard project."),
            Self.builtIn("EasyList – Cookie Notices", "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-cookies.txt", .annoyances,
                         "Hides cookie notices, from the EasyList project."),
            Self.builtIn("AdGuard Other Annoyances", Self.adGuardUBlockURL(21), .annoyances,
                         "Hides Google AI Overviews, promotions, copy restrictions, and other annoyances, from the AdGuard project."),
            Self.builtIn("EasyList – Other Annoyances", "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-annoyances.txt", .annoyances,
                         "Hides newsletter prompts, in-page pop-ups, app banners, and other annoyances, from the EasyList project."),
            // Social & Chat reads AdGuard Social, AdGuard Widgets, EasyList Social, EasyList Chat (#1112).
            Self.builtIn("AdGuard Social Media Filter", Self.adGuardUBlockURL(4), .annoyances,
                         "Hides social media buttons and widgets, such as Like and Share, from the AdGuard project."),
            Self.builtIn("AdGuard Widgets", Self.adGuardUBlockURL(22), .annoyances,
                         "Hides third-party widgets such as assistants and support chats, from the AdGuard project."),
            Self.builtIn("EasyList – Social Widgets", Self.easyListSocialURL, .annoyances,
                         "Hides social media buttons and widgets, from the EasyList project."),
            Self.builtIn("EasyList – Chat Widgets", "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-chat.txt", .annoyances,
                         "Hides live chat and support widgets, from the EasyList project."),
            // Pop-ups & Banners reads AdGuard Popups, AdGuard Mobile App Banners, EasyList Newsletters, EasyList Notifications (#1112).
            Self.builtIn("AdGuard Popups", Self.adGuardUBlockURL(19), .annoyances,
                         "Hides pop-ups that sites don't need to work, from the AdGuard project."),
            Self.builtIn("AdGuard Mobile App Banners", Self.adGuardUBlockURL(20), .annoyances,
                         "Hides banners that push a site's mobile app, from the AdGuard project."),
            Self.builtIn("EasyList – Newsletter Notices", "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-newsletters.txt", .annoyances,
                         "Hides newsletter sign-up prompts, from the EasyList project."),
            Self.builtIn("EasyList – Notifications", "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-notifications.txt", .annoyances,
                         "Hides prompts that ask to show notifications, from the EasyList project."),
            Self.builtIn("Actually Legitimate URL Shortener Tool", "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/LegitimateURLShortener.txt", .privacy,
                         "Removes unneeded parameters from URLs, so links are cleaner to copy and share.", trustLevel: "high"),
            Self.builtIn("wBlock Ad and Tracking Hosts", Self.adTrackingHostsURL, .privacy,
                         "Blocks ad and tracking hosts that other lists miss, from the wBlock project.", trustLevel: "high"),
            Self.builtIn("Stevo's AI Blocklist", Self.stevoAIBlocklistURL, .annoyances,
                         "Hides AI features and AI-generated content."),
            Self.builtIn("Block Outsider Intrusion into LAN", Self.lanBlockURL, .privacy,
                         "Stops public websites from reaching devices on your local network, from the uBlock Origin project.", trustLevel: "high"),
            Self.builtIn("Dandelion Sprout's Anti-Malware List", "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/Dandelion%20Sprout's%20Anti-Malware%20List.txt", .security,
                         "Blocks malware domains, malware redirects, unwanted-software nags, and some scams."),
            Self.builtIn("Peter Lowe's Blocklist", "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext", .multipurpose,
                         "Blocks ads, trackers, and other unwanted hosts."),
            Self.builtIn("Dan Pollock's hosts file", "https://someonewhocares.org/hosts/hosts", .multipurpose,
                         "Blocks ads, trackers, and other unwanted hosts."),
            Self.builtIn("Bypass Paywalls Clean Filter", "https://pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev/bpc-paywall-filter.txt", .annoyances,
                         "Safari cannot apply this list's inline-script rules. Enable Bypass Paywalls Clean in Userscripts for supported English-language sites."),
            Self.builtIn("AdGuard Base Filter", Self.adGuardUBlockURL(2), .ads,
                         "Blocks ads on English-language websites, from the AdGuard project. Works alongside EasyList."),
        ]
        #if os(iOS)
        filterLists.append(Self.builtIn("AdGuard Mobile Filter", Self.adGuardUBlockURL(11), .ads,
                                        "Blocks ads from mobile ad networks, from the AdGuard project. Recommended for iPhone."))
        #endif
        filterLists.append(contentsOf: [
            Self.builtIn("AdGuard Experimental Filter", Self.adGuardUBlockURL(5), .experimental,
                         "Tests new rules before they reach the main lists, from the AdGuard project. It may break sites."),
            Self.builtIn("uBlock filters – Experimental", "https://ublockorigin.github.io/uAssetsCDN/filters/experimental.min.txt", .experimental,
                         "Tests new rules before they reach the main lists, from the uBlock Origin project. It may break sites.", trustLevel: "high"),
            Self.builtIn("Adblock List for Albania", "https://raw.githubusercontent.com/AnXh3L0/blocklist/master/albanian-easylist-addition/Albania.txt", .foreign,
                         "Blocks ads on Albanian and Kosovar websites.", languages: ["sq"], trustLevel: "low"),
            Self.builtIn("Liste AR", "https://easylist-downloads.adblockplus.org/Liste_AR.txt", .foreign,
                         "Blocks ads on Arabic websites, from the EasyList project.", languages: ["ar"], trustLevel: "high"),
            Self.builtIn("Bulgarian list", "https://stanev.org/abp/adblock_bg.txt", .foreign,
                         "Blocks ads on Bulgarian websites, from the EasyList project.", languages: ["bg"], trustLevel: "high"),
            Self.builtIn("AdGuard Chinese filter", Self.adGuardUBlockURL(224), .foreign,
                         "Blocks ads on Chinese websites, from the AdGuard project. Includes EasyList China.", languages: ["zh"], trustLevel: "full"),
            Self.builtIn("EasyList Czech and Slovak", "https://raw.githubusercontent.com/tomasko126/easylistczechandslovak/master/filters.txt", .foreign,
                         "Blocks ads on Czech and Slovak websites, from the EasyList project.", languages: ["cs", "sk"], trustLevel: "high"),
            Self.builtIn("Raajje AdList", "https://raw.githubusercontent.com/lonum1rus/Raajje-AdList/master/filter.txt", .foreign,
                         "Blocks ads on Dhivehi (Maldivian) websites.", languages: ["dv"], trustLevel: "low"),
            Self.builtIn("AdGuard Dutch filter", Self.adGuardUBlockURL(8), .foreign,
                         "Blocks ads on Dutch websites, from the AdGuard project. Includes EasyList Dutch.", languages: ["nl"], trustLevel: "full"),
            Self.builtIn("Estonian List", "https://ubo-et.lepik.io/list.txt", .foreign,
                         "Blocks ads on Estonian websites.", languages: ["et"], trustLevel: "high"),
            Self.builtIn("Adblock List for Finland", "https://raw.githubusercontent.com/finnish-easylist-addition/finnish-easylist-addition/gh-pages/Finland_adb.txt", .foreign,
                         "Blocks ads on Finnish websites.", languages: ["fi"], trustLevel: "high"),
            Self.builtIn("AdGuard French filter", Self.adGuardUBlockURL(16), .foreign,
                         "Blocks ads on French websites, from the AdGuard project. Includes Liste FR.", languages: ["fr", "ar"], trustLevel: "full"),
            Self.builtIn("AdGuard German filter", Self.adGuardUBlockURL(6), .foreign,
                         "Blocks ads on German websites, from the AdGuard project. Includes EasyList Germany.", languages: ["de"], trustLevel: "full"),
            Self.builtIn("Greek AdBlock Filter", "https://www.void.gr/kargig/void-gr-filters.txt", .foreign,
                         "Blocks ads on Greek websites.", languages: ["el"], trustLevel: "high"),
            Self.builtIn("EasyList Hebrew", "https://raw.githubusercontent.com/easylist/EasyListHebrew/master/EasyListHebrew.txt", .foreign,
                         "Blocks ads on Hebrew websites, from the EasyList project.", languages: ["he"], trustLevel: "high"),
            Self.builtIn("Hungarian filter", "https://cdn.jsdelivr.net/gh/hufilter/hufilter@gh-pages/hufilter-ublock.txt", .foreign,
                         "Blocks ads, trackers, and security threats on Hungarian websites.", languages: ["hu"], trustLevel: "high"),
            Self.builtIn("Icelandic ABP List", "https://raw.githubusercontent.com/brave/adblock-lists/master/custom/is.txt", .foreign,
                         "Blocks ads on Icelandic websites.", languages: ["is"], trustLevel: "high"),
            Self.builtIn("IndianList", "https://easylist-downloads.adblockplus.org/indianlist.txt", .foreign,
                         "Blocks ads on websites in Hindi, Tamil, and other Indic and Dravidian languages, from the EasyList project.",
                         languages: ["hi", "bn", "gu", "pa", "as", "mai", "mr", "ta", "ml", "te", "kn", "or", "ne", "si"], trustLevel: "high"),
            Self.builtIn("ABPindo", "https://raw.githubusercontent.com/ABPindo/indonesianadblockrules/master/subscriptions/abpindo.txt", .foreign,
                         "Blocks ads on Indonesian and Malay websites, from the EasyList project.", languages: ["id", "ms"], trustLevel: "high"),
            Self.builtIn("AdBlockID", "https://raw.githubusercontent.com/realodix/AdBlockID/main/dist/adblockid.adfl.txt", .foreign,
                         "Blocks ads on Indonesian and Malay websites.", languages: ["id", "ms"], trustLevel: "high"),
            Self.builtIn("AdGuard Italian filter", Self.adGuardUBlockURL(26), .foreign,
                         "Blocks ads on Italian websites, from the AdGuard project. Includes EasyList Italy.", languages: ["it"], trustLevel: "high"),
            Self.builtIn("AdGuard Japanese filter", Self.adGuardUBlockURL(7), .foreign,
                         "Blocks ads on Japanese websites, from the AdGuard project.", languages: ["ja"], trustLevel: "full"),
            Self.builtIn("filterslists-KO", "https://cdn.jsdelivr.net/npm/@filteringdev/filterslists-ko@latest/dist/filterslist-uBlockOrigin-classic.txt", .foreign,
                         "Blocks ads on Korean websites.", languages: ["ko"], trustLevel: "high"),
            Self.builtIn("Latvian List", "https://raw.githubusercontent.com/Latvian-List/adblock-latvian/master/lists/latvian-list.txt", .foreign,
                         "Blocks ads on Latvian websites, from the EasyList project.", languages: ["lv"], trustLevel: "high"),
            Self.builtIn("EasyList Lithuania", "https://cdn.jsdelivr.net/gh/EasyList-Lithuania/easylist_lithuania@master/easylistlithuania.txt", .foreign,
                         "Blocks ads on Lithuanian websites, from the EasyList project.", languages: ["lt"], trustLevel: "high"),
            Self.builtIn("Macedonian adBlock Filters", "https://raw.githubusercontent.com/DeepSpaceHarbor/Macedonian-adBlock-Filters/master/Filters", .foreign,
                         "Blocks ads and trackers on Macedonian websites.", languages: ["mk"], trustLevel: "high"),
            Self.builtIn("Dandelion Sprout's Nordic Filters", "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianList.txt", .foreign,
                         "Blocks ads on websites from Norway, Denmark, Iceland, the Danish territories, and Sámi communities, from the EasyList project.",
                         languages: ["nb", "nn", "da", "is", "fo", "kl", "se", "sjd", "sje", "sju", "sma", "smj", "smn", "sms"], trustLevel: "high"),
            Self.builtIn("PersianBlockerNG", "https://cdn.jsdelivr.net/gh/PersianBlocker/PersianBlocker@main/PersianBlocker.txt", .foreign,
                         "Blocks ads on Persian websites.", languages: ["fa", "ps", "tg"], trustLevel: "high"),
            Self.builtIn("AdGuard Polish filter", Self.adGuardUBlockURL(27), .foreign,
                         "Blocks ads on Polish websites, from the AdGuard project. Includes the official Polish filters.", languages: ["pl"], trustLevel: "high"),
            Self.builtIn("KAD - Anti-Scam", "https://raw.githubusercontent.com/FiltersHeroes/KAD/master/KAD.txt", .foreign,
                         "Filter that protects against various types of scams in the Polish network, such as mass text messaging, fake online stores, etc.", languages: ["pl"], trustLevel: "high"),
            Self.builtIn("road-block light", "https://raw.githubusercontent.com/tcptomato/ROad-Block/master/road-block-filters-light.txt", .foreign,
                         "Blocks ads on Romanian websites.", languages: ["ro"], trustLevel: "high"),
            Self.builtIn("RU AdList", Self.ruAdListURL, .foreign,
                         "Blocks ads on Russian websites, from the EasyList project.", languages: ["ru", "uk", "kk", "uz"], trustLevel: "full"),
            Self.builtIn("RU AdList: Counters", Self.ruAdListCountersURL, .foreign,
                         "Blocks visitor counters on Russian-language websites.", languages: ["ru", "uk", "kk", "uz"], trustLevel: "low"),
            Self.builtIn("Dandelion Sprout's Serbo-Croatian List", "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/SerboCroatianList.txt", .foreign,
                         "Blocks ads on Serbian, Montenegrin, Croatian, and Bosnian websites.", languages: ["sr", "cnr", "hr", "bs"], trustLevel: "high"),
            Self.builtIn("Slovenian List", "https://raw.githubusercontent.com/betterwebleon/slovenian-list/master/filters.txt", .foreign,
                         "Blocks ads on Slovenian websites.", languages: ["sl"], trustLevel: "high"),
            Self.builtIn("AdGuard Spanish/Portuguese filter", Self.adGuardUBlockURL(9), .foreign,
                         "Blocks ads on Spanish and Portuguese websites, including Brazilian Portuguese, from the AdGuard project.", languages: ["es", "pt"], trustLevel: "full"),
            Self.builtIn("Frellwit's Swedish Filter", "https://raw.githubusercontent.com/lassekongo83/Frellwits-filter-lists/swefilter/swefilter.min.txt", .foreign,
                         "Blocks Swedish ads, trackers, social media widgets, annoyances, and sponsored articles.", languages: ["sv"], trustLevel: "high"),
            Self.builtIn("EasyList Thailand", "https://raw.githubusercontent.com/easylist-thailand/easylist-thailand/master/subscription/easylist-thailand.txt", .foreign,
                         "Blocks ads on Thai websites.", languages: ["th"], trustLevel: "high"),
            Self.builtIn("AdGuard Turkish filter", Self.adGuardUBlockURL(13), .foreign,
                         "Blocks ads on Turkish websites, from the AdGuard project.", languages: ["tr"], trustLevel: "full"),
            Self.builtIn("ABPVN List", "https://raw.githubusercontent.com/abpvn/abpvn/master/filter/abpvn_ublock.txt", .foreign,
                         "Blocks ads on Vietnamese websites, from the EasyList project.", languages: ["vi"], trustLevel: "high"),
        ])
        return filterLists
    }

    func filterFileExists(_ filter: FilterList) -> Bool {
        getSharedContainerURL().flatMap { ContentBlockerIncrementalCache.existingLocalFileURL(for: filter, containerURL: $0) } != nil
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

    func getSharedContainerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value)
    }

    func readLocalFilterContent(_ filter: FilterList) -> String? {
        guard let containerURL = getSharedContainerURL(),
              let fileURL = ContentBlockerIncrementalCache.existingLocalFileURL(for: filter, containerURL: containerURL) else {
            return nil
        }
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
