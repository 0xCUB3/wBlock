//
//  SiteFix.swift
//  wBlockCoreService
//
//  "Fix This Site" in the Safari popover (#1289): puts one site back on the
//  default settings and keeps exactly what it took away, so Undo returns those
//  entries and nothing else.
//

import Foundation

/// The lists a site fix leaves on. Only the app knows the catalog and the chosen languages, so it
/// publishes them for the Safari popover.
public enum DefaultFilterLists {
    private static let storageKey = "wblock.defaultFilterListIDs"

    public static func publish(_ ids: Set<UUID>, defaults: UserDefaults? = GroupIdentifier.shared.sharedDefaults) {
        let ids = ids.map(\.uuidString).sorted()
        if defaults?.stringArray(forKey: storageKey) != ids { defaults?.set(ids, forKey: storageKey) }
    }

    /// Nil until the app has published, when no list can be called extra.
    static func published(defaults: UserDefaults? = GroupIdentifier.shared.sharedDefaults) -> Set<String>? {
        defaults?.stringArray(forKey: storageKey).map(Set.init)
    }
}

struct SiteFix: Codable, Equatable, Sendable {
    struct Scope: Codable, Equatable, Sendable {
        var excluded: [String] = []
        var selected: [String] = []
        var isEmpty: Bool { excluded.isEmpty && selected.isEmpty }
    }

    static let undoLifetime: TimeInterval = 60 * 60
    private static let storageKey = "wblock.siteFixes"

    var startedAt = Date()
    var finished = false
    /// Safari keeps the old compiled rules until the app applies again.
    var needsApply = false

    var whitelist: [String] = []
    var filtersOff: [String] = []
    var scriptsOff: [String] = []
    var autoplayAllowed: [String] = []
    var autoplayBlocked: [String] = []
    var lists: [String: Scope] = [:]
    var scripts: [String: Scope] = [:]
    var cosmetic = Scope()
    /// The Element Zapper switch before the fix, when the fix flips it. Zapper
    /// rules are turned off, never deleted.
    var zapperWasOff: Bool?
    /// Lists beyond the defaults that the fix turned off on this site.
    var listsTurnedOff: Set<String> = []

    var isEmpty: Bool {
        listsTurnedOff.isEmpty && whitelist.isEmpty && filtersOff.isEmpty && scriptsOff.isEmpty && autoplayAllowed.isEmpty
            && autoplayBlocked.isEmpty && lists.isEmpty && scripts.isEmpty && cosmetic.isEmpty && zapperWasOff == nil
    }

    /// Whether Safari's blockers can be brought up to date without the app.
    var changesDisabledSites: Bool { !whitelist.isEmpty || !filtersOff.isEmpty || !cosmetic.isEmpty }

    /// Every setting that keeps `host` off the defaults, including entries for a parent domain.
    init(capturing host: String, in data: Wblock_Data_AppData, cosmeticSites: CosmeticFilteringPreference.Sites) {
        func matching(_ entries: [String]) -> [String] {
            entries.filter { CosmeticFilteringPreference.matchesHost(host, entries: [$0]) }
        }
        whitelist = matching(data.whitelist.disabledSites)
        filtersOff = matching(data.whitelist.filterDisabledSites)
        scriptsOff = matching(data.whitelist.userScriptsDisabledSites)
        autoplayAllowed = matching(data.whitelist.noAutoplayAllowedSites)
        autoplayBlocked = matching(data.whitelist.noAutoplayBlockedSites)
        for list in data.filterLists {
            let scope = Scope(excluded: matching(list.excludedSites), selected: matching(list.selectedSites.hosts))
            if !scope.isEmpty { lists[list.id] = scope }
        }
        for id in Set(data.userScriptDisabledHosts.keys).union(data.userScriptAllowedHosts.keys) {
            let scope = Scope(
                excluded: matching(data.userScriptDisabledHosts[id]?.hosts ?? []),
                selected: matching(data.userScriptAllowedHosts[id]?.hosts ?? [])
            )
            if !scope.isEmpty { scripts[id] = scope }
        }
        cosmetic = Scope(excluded: matching(cosmeticSites.excludedSites), selected: matching(cosmeticSites.selectedSites ?? []))

        let zapperHost = ProtobufDataManager.normalizedZapperHost(host)
        let zapperIsOff = data.extensionData.zapperRulesByHost[zapperHost]?.disabled ?? false
        if zapperIsOff != Self.hasZapperRules(for: host, in: data) { zapperWasOff = zapperIsOff }
    }

    private static func hasMatchingZapperRule(
        for host: String,
        in data: Wblock_Data_AppData,
        where predicate: (String) -> Bool
    ) -> Bool {
        let host = ProtobufDataManager.normalizedZapperHost(host)
        return data.extensionData.zapperRulesByHost.contains { stored, rules in
            let appliesToHost = stored == host
                || (!rules.disabled && ZapperContentBlockerRuleGenerator.applies(storedHost: stored, toHost: host))
            return appliesToHost && rules.selectors.contains(where: predicate)
        }
    }

    /// Whether Element Zapper rules, the site's own or a parent's, act on `host` while its switch is on.
    static func hasZapperRules(for host: String, in data: Wblock_Data_AppData) -> Bool {
        hasMatchingZapperRule(for: host, in: data) { _ in true }
    }

    /// Whether any Element Zapper rules acting on `host` are compiled into Safari's content blockers
    /// (shadow-piercing `>>>` rules are applied only by the content script).
    static func hasCompiledZapperRules(for host: String, in data: Wblock_Data_AppData) -> Bool {
        hasMatchingZapperRule(for: host, in: data) { selector in
            let trimmed = selector.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && ZapperContentBlockerRuleGenerator.splitShadowSelector(trimmed)?.count == 1
        }
    }

    /// The enabled lists beyond the defaults that still run on `host`.
    static func extraLists(for host: String, in data: Wblock_Data_AppData, defaultLists: Set<String>?) -> Set<String> {
        guard let defaultLists else { return [] }
        return Set(data.filterLists.filter {
            $0.isSelected && !$0.onlySelectedSites && !defaultLists.contains($0.id)
                && !CosmeticFilteringPreference.matchesHost(host, entries: $0.excludedSites)
        }.map(\.id))
    }

    /// Takes the captured entries out of `data` and turns the extra lists off.
    func clear(from data: inout Wblock_Data_AppData, host: String) {
        data.whitelist.disabledSites.removeAll(where: whitelist.contains)
        data.whitelist.filterDisabledSites.removeAll(where: filtersOff.contains)
        data.whitelist.userScriptsDisabledSites.removeAll(where: scriptsOff.contains)
        data.whitelist.noAutoplayAllowedSites.removeAll(where: autoplayAllowed.contains)
        data.whitelist.noAutoplayBlockedSites.removeAll(where: autoplayBlocked.contains)
        for index in data.filterLists.indices {
            guard let scope = lists[data.filterLists[index].id] else { continue }
            data.filterLists[index].excludedSites.removeAll(where: scope.excluded.contains)
            if !scope.selected.isEmpty { data.filterLists[index].selectedSites.hosts.removeAll(where: scope.selected.contains) }
        }
        for index in data.filterLists.indices where listsTurnedOff.contains(data.filterLists[index].id) {
            data.filterLists[index].excludedSites = Self.union(data.filterLists[index].excludedSites, [host])
        }
        for (id, scope) in scripts {
            if var hosts = data.userScriptDisabledHosts[id] {
                hosts.hosts.removeAll(where: scope.excluded.contains)
                data.userScriptDisabledHosts[id] = hosts.hosts.isEmpty ? nil : hosts
            }
            // An empty allow list still means "only on selected sites".
            data.userScriptAllowedHosts[id]?.hosts.removeAll(where: scope.selected.contains)
        }
        if let zapperWasOff { ProtobufDataManager.setZapperRulesDisabled(!zapperWasOff, forHost: host, in: &data) }
        data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
    }

    /// Puts the captured entries back without disturbing anything added since.
    func restore(to data: inout Wblock_Data_AppData, host: String) {
        data.whitelist.disabledSites = Self.union(data.whitelist.disabledSites, whitelist)
        data.whitelist.filterDisabledSites = Self.union(data.whitelist.filterDisabledSites, filtersOff)
        data.whitelist.userScriptsDisabledSites = Self.union(data.whitelist.userScriptsDisabledSites, scriptsOff)
        data.whitelist.noAutoplayAllowedSites = Self.union(data.whitelist.noAutoplayAllowedSites, autoplayAllowed)
        data.whitelist.noAutoplayBlockedSites = Self.union(data.whitelist.noAutoplayBlockedSites, autoplayBlocked)
        // Before the captured entries go back: one of these lists may have been off here all along.
        for index in data.filterLists.indices where listsTurnedOff.contains(data.filterLists[index].id) {
            data.filterLists[index].excludedSites.removeAll { $0 == host }
        }
        for index in data.filterLists.indices {
            guard let scope = lists[data.filterLists[index].id] else { continue }
            data.filterLists[index].excludedSites = Self.union(data.filterLists[index].excludedSites, scope.excluded)
            if !scope.selected.isEmpty {
                data.filterLists[index].selectedSites.hosts = Self.union(data.filterLists[index].selectedSites.hosts, scope.selected)
            }
        }
        let scriptIDs = Set(data.userScripts.map(\.id))
        for (id, scope) in scripts where scriptIDs.contains(id) {
            if !scope.excluded.isEmpty {
                var hosts = data.userScriptDisabledHosts[id] ?? Wblock_Data_HostList()
                hosts.hosts = Self.union(hosts.hosts, scope.excluded)
                data.userScriptDisabledHosts[id] = hosts
            }
            // Without an allow list the script now runs everywhere; adding one would limit it again.
            if let hosts = data.userScriptAllowedHosts[id]?.hosts {
                data.userScriptAllowedHosts[id]?.hosts = Self.union(hosts, scope.selected)
            }
        }
        if let zapperWasOff { ProtobufDataManager.setZapperRulesDisabled(zapperWasOff, forHost: host, in: &data) }
        data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
    }

    func restoredCosmeticSites(_ sites: CosmeticFilteringPreference.Sites) -> CosmeticFilteringPreference.Sites {
        var updated = sites
        updated.excludedSites = Self.union(sites.excludedSites, cosmetic.excluded)
        if !cosmetic.selected.isEmpty {
            updated.selectedSites = Self.union(sites.selectedSites ?? [], cosmetic.selected)
            updated.onlySelectedSites = sites.onlySelectedSites
        }
        return updated
    }

    /// Folds in an earlier fix that was cut off, so what it already removed can still be undone.
    mutating func absorb(_ interrupted: SiteFix) {
        whitelist = Self.union(whitelist, interrupted.whitelist)
        filtersOff = Self.union(filtersOff, interrupted.filtersOff)
        scriptsOff = Self.union(scriptsOff, interrupted.scriptsOff)
        autoplayAllowed = Self.union(autoplayAllowed, interrupted.autoplayAllowed)
        autoplayBlocked = Self.union(autoplayBlocked, interrupted.autoplayBlocked)
        lists.merge(interrupted.lists, uniquingKeysWith: Self.union)
        scripts.merge(interrupted.scripts, uniquingKeysWith: Self.union)
        cosmetic = Self.union(cosmetic, interrupted.cosmetic)
        zapperWasOff = interrupted.zapperWasOff ?? zapperWasOff
        listsTurnedOff.formUnion(interrupted.listsTurnedOff)
    }

    private static func union(_ lhs: [String], _ rhs: [String]) -> [String] {
        rhs.isEmpty ? lhs : Set(lhs).union(rhs).sorted()
    }

    private static func union(_ lhs: Scope, _ rhs: Scope) -> Scope {
        Scope(excluded: union(lhs.excluded, rhs.excluded), selected: union(lhs.selected, rhs.selected))
    }

    // MARK: - Steps

    /// The fix still being offered. It ends with its hour, or as soon as the site has custom settings again.
    static func active(_ saved: SiteFix?, for host: String, in data: Wblock_Data_AppData, cosmeticSites: CosmeticFilteringPreference.Sites) -> SiteFix? {
        guard let saved else { return nil }
        var custom = SiteFix(capturing: host, in: data, cosmeticSites: cosmeticSites)
        custom.ignoreLists(turnedOffBy: saved, for: host)
        return custom.isEmpty ? saved : nil
    }

    /// A list the fix turned off isn't one of the site's own settings.
    private mutating func ignoreLists(turnedOffBy fix: SiteFix, for host: String) {
        for id in fix.listsTurnedOff {
            lists[id]?.excluded.removeAll { $0 == host }
            if lists[id]?.isEmpty == true { lists[id] = nil }
        }
    }

    /// What a tap should save and clear, or nil while a fix is active: capturing then would
    /// replace the saved settings with the ones that fix already cleared.
    ///
    /// Extra lists wait for `continuing` unless they are all there is to change, since turning them off takes a full apply.
    static func starting(
        for host: String, in data: Wblock_Data_AppData, cosmeticSites: CosmeticFilteringPreference.Sites, saved: SiteFix?, defaultLists: Set<String>?
    ) -> SiteFix? {
        guard active(saved, for: host, in: data, cosmeticSites: cosmeticSites) == nil else { return nil }
        var fix = SiteFix(capturing: host, in: data, cosmeticSites: cosmeticSites)
        if let saved, !saved.finished {
            fix.ignoreLists(turnedOffBy: saved, for: host)
            fix.absorb(saved)
        }
        if fix.isEmpty { fix.listsTurnedOff = extraLists(for: host, in: data, defaultLists: defaultLists) }
        return fix
    }

    /// The step after a fix that didn't help: turn off the extra lists too. Nil when none are left to try.
    static func continuing(
        for host: String, in data: Wblock_Data_AppData, cosmeticSites: CosmeticFilteringPreference.Sites, saved: SiteFix?, defaultLists: Set<String>?
    ) -> SiteFix? {
        guard var fix = active(saved, for: host, in: data, cosmeticSites: cosmeticSites) else { return nil }
        let extra = extraLists(for: host, in: data, defaultLists: defaultLists)
        guard !extra.isEmpty else { return nil }
        fix.listsTurnedOff.formUnion(extra)
        fix.startedAt = Date()
        fix.finished = false
        return fix
    }

    // MARK: - Storage

    private static func all(in defaults: UserDefaults?, now: Date) -> [String: SiteFix] {
        guard let data = defaults?.data(forKey: storageKey),
              let fixes = try? JSONDecoder().decode([String: SiteFix].self, from: data) else { return [:] }
        return fixes.filter { (0..<undoLifetime).contains(now.timeIntervalSince($0.value.startedAt)) }
    }

    static func saved(for host: String, defaults: UserDefaults? = GroupIdentifier.shared.sharedDefaults, now: Date = Date()) -> SiteFix? {
        all(in: defaults, now: now)[host]
    }

    /// Saves or, with nil, forgets the fix for `host`. Expired fixes are dropped on the way.
    static func save(_ fix: SiteFix?, for host: String, defaults: UserDefaults? = GroupIdentifier.shared.sharedDefaults, now: Date = Date()) {
        var fixes = all(in: defaults, now: now)
        fixes[host] = fix
        if fixes.isEmpty { defaults?.removeObject(forKey: storageKey) }
        else { defaults?.set(try? JSONEncoder().encode(fixes), forKey: storageKey) }
        defaults?.synchronize()
    }
}

/// The bug report the popover offers when a fix didn't help. The person reviews and sends it.
enum SiteReport {
    /// `host` is nil in private windows. User-added lists are counted, never named.
    static func url(host: String?, lists: [FilterList], extraListsOff: Bool = false, system: String, version: String) -> URL? {
        let site = host ?? "a site"
        let enabled = lists.filter(\.isSelected)
        var details = "Fix This Site didn't help.\n\nEnabled lists: "
            + enabled.filter { !$0.isCustom }.map(\.name).sorted().joined(separator: ", ")
        let customCount = enabled.filter(\.isCustom).count
        if customCount > 0 { details += "\nLists I added: \(customCount)" }
        if extraListsOff { details += "\nLists beyond the defaults were off on this site." }
        var components = URLComponents(string: "https://github.com/0xCUB3/wBlock/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "template", value: "bug-report.yml"),
            URLQueryItem(name: "title", value: "[BUG] \(site) isn't working"),
            URLQueryItem(name: "environment", value: "- OS: \(system)\n- wBlock Version: \(version)"),
            URLQueryItem(name: "additional-context", value: details),
        ]
        // GitHub reads a literal "+" as a space.
        let query = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = query
        return components?.url
    }
}
