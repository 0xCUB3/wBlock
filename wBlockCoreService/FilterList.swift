//
//  FilterList.swift
//  wBlock
//
//  Created by Alexander Skula on 5/25/25.
//

import Foundation

public enum FilterSelectionRebaser {
    /// Keeps downloaded metadata while taking live selection, update preferences,
    /// site exclusions, and explicit user name/description edits from persisted state.
    public static func rebaseSelection(
        snapshot: [FilterList],
        latestPersisted: [FilterList]
    ) -> [FilterList] {
        let latestByID = Dictionary(latestPersisted.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        var seenIDs = Set<UUID>()
        return snapshot.compactMap { filter in
            guard seenIDs.insert(filter.id).inserted else { return nil }
            guard let latest = latestByID[filter.id] else { return filter }
            var rebased = filter
            rebased.isSelected = latest.isSelected
            rebased.updatesAutomatically = latest.updatesAutomatically
            rebased.autoUpdateOptIn = latest.updatesAutomatically && latest.autoUpdateOptIn
            rebased.category = latest.category
            rebased.excludedSites = latest.excludedSites
            rebased.selectedSites = latest.selectedSites
            rebased.onlySelectedSites = latest.onlySelectedSites
            if latest.hasUserProvidedName || latest.hasUserProvidedName != filter.hasUserProvidedName {
                rebased.name = latest.name
            }
            rebased.hasUserProvidedName = latest.hasUserProvidedName
            if latest.hasUserProvidedDescription
                || latest.hasUserProvidedDescription != filter.hasUserProvidedDescription {
                rebased.description = latest.description
            }
            rebased.hasUserProvidedDescription = latest.hasUserProvidedDescription
            return rebased
        }
    }
}

public enum FilterListRemoteMetadataPolicy {
    private static let maxMetadataScalars = 3072
    private static let maxVersionScalars = 1024

    public static func applying(
        title: String?,
        description: String?,
        version: String?,
        to filter: FilterList
    ) -> FilterList {
        var updatedFilter = filter
        if filter.isCustom, !filter.hasUserProvidedName, let title = sanitized(title, maxScalars: maxMetadataScalars) {
            updatedFilter.name = title
        }
        updatedFilter.version = sanitized(version, maxScalars: maxVersionScalars) ?? "Unknown"
        // Built-in descriptions come from the localized catalog on every launch;
        // taking the file header here made them flip between the two texts.
        if filter.isCustom, !filter.hasUserProvidedDescription, let description = sanitized(description, maxScalars: maxMetadataScalars) {
            updatedFilter.description = description
        }
        return updatedFilter
    }

    private static func sanitized(_ value: String?, maxScalars: Int) -> String? {
        guard let value else { return nil }
        let trimmed = String(value.unicodeScalars.prefix(maxScalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public struct FilterList: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var url: URL
    public var category: FilterListCategory
    public var isCustom: Bool = false
    public var isSelected: Bool = false
    public var updatesAutomatically: Bool = true
    /// Explicit per-list opt-in to update automatically even when filter list
    /// automatic updates are off globally (#1212).
    public var autoUpdateOptIn: Bool = false
    public var description: String = ""
    public var version: String = ""
    public var sourceRuleCount: Int?
    /// Downloaded UTF-8 bytes, refreshed for compilation rather than persisted.
    public var sourceSizeBytes: Int?
    public var rawSourceRuleCount: Int?  // Pre-expansion count (NOT persisted; in-memory only)
    public var lastUpdated: Date?
    public var languages: [String] = []
    /// Subcategory a custom Annoyances list sits under (e.g. "cookies"); nil means Other.
    public var annoyanceTopic: String? = nil
    public var trustLevel: String? = nil
    public var etag: String? = nil
    public var serverLastModified: String? = nil
    public var limitExceededReason: String? = nil // Reason why filter was auto-disabled due to rule limits
    public var hasUserProvidedName: Bool = false
    public var hasUserProvidedDescription: Bool = false
    /// Hosts this list should not apply to (issue #653) while it applies on all sites.
    public var excludedSites: [String] = []
    /// The only hosts this list applies to while `onlySelectedSites` is on. Both
    /// lists are kept, so switching modes brings each one back (#1035).
    public var selectedSites: [String] = []
    public var onlySelectedSites = false
    /// Source rule lines admitted for this list by the last confirmed apply.
    /// Nil when no compile-time provenance is available.
    public var uniqueRuleCount: Int?

    private enum CodingKeys: String, CodingKey {
        case id, name, url, category, isCustom, isSelected, updatesAutomatically, autoUpdateOptIn, description,
             version, sourceRuleCount, lastUpdated, languages, annoyanceTopic, trustLevel,
             etag, serverLastModified, limitExceededReason, hasUserProvidedName,
             hasUserProvidedDescription, excludedSites, selectedSites, onlySelectedSites, admittedSourceRuleCount,
             uniqueRuleCount
        // uniqueRuleCount is decode-only legacy storage for pre-provenance estimates.
        // rawSourceRuleCount intentionally excluded — in-memory only, not persisted
    }

    public init(id: UUID = UUID(),
                name: String,
                url: URL,
                category: FilterListCategory,
                isCustom: Bool = false,
                isSelected: Bool = false,
                updatesAutomatically: Bool = true,
                autoUpdateOptIn: Bool = false,
                description: String = "",
                version: String = "",
                sourceRuleCount: Int? = nil,
                rawSourceRuleCount: Int? = nil,
                lastUpdated: Date? = nil,
                languages: [String] = [],
                annoyanceTopic: String? = nil,
                trustLevel: String? = nil,
                etag: String? = nil,
                serverLastModified: String? = nil,
                limitExceededReason: String? = nil,
                hasUserProvidedName: Bool = false,
                hasUserProvidedDescription: Bool = false,
                excludedSites: [String] = [],
                selectedSites: [String] = [],
                onlySelectedSites: Bool = false,
                uniqueRuleCount: Int? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.category = category
        self.isCustom = isCustom
        self.isSelected = isSelected
        self.updatesAutomatically = updatesAutomatically
        self.autoUpdateOptIn = updatesAutomatically && autoUpdateOptIn
        self.description = description
        self.version = version
        self.sourceRuleCount = sourceRuleCount
        self.rawSourceRuleCount = rawSourceRuleCount
        self.lastUpdated = lastUpdated
        self.languages = languages
        self.annoyanceTopic = annoyanceTopic
        self.trustLevel = trustLevel
        self.etag = etag
        self.serverLastModified = serverLastModified
        self.limitExceededReason = limitExceededReason
        self.hasUserProvidedName = hasUserProvidedName
        self.hasUserProvidedDescription = hasUserProvidedDescription
        self.excludedSites = FilterListSiteExclusion.normalizedDomains(from: excludedSites)
        self.selectedSites = FilterListSiteExclusion.normalizedDomains(from: selectedSites)
        self.onlySelectedSites = onlySelectedSites
        self.uniqueRuleCount = uniqueRuleCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        url = try container.decode(URL.self, forKey: .url)
        category = try container.decode(FilterListCategory.self, forKey: .category)
        isCustom = try container.decodeIfPresent(Bool.self, forKey: .isCustom) ?? false
        isSelected = try container.decodeIfPresent(Bool.self, forKey: .isSelected) ?? false
        updatesAutomatically = try container.decodeIfPresent(Bool.self, forKey: .updatesAutomatically) ?? true
        let decodedOptIn = try container.decodeIfPresent(Bool.self, forKey: .autoUpdateOptIn) ?? false
        autoUpdateOptIn = updatesAutomatically && decodedOptIn
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        version = try container.decodeIfPresent(String.self, forKey: .version) ?? ""
        sourceRuleCount = try container.decodeIfPresent(Int.self, forKey: .sourceRuleCount)
        lastUpdated = try container.decodeIfPresent(Date.self, forKey: .lastUpdated)
        languages = try container.decodeIfPresent([String].self, forKey: .languages) ?? []
        annoyanceTopic = try container.decodeIfPresent(String.self, forKey: .annoyanceTopic)
        trustLevel = try container.decodeIfPresent(String.self, forKey: .trustLevel)
        etag = try container.decodeIfPresent(String.self, forKey: .etag)
        serverLastModified = try container.decodeIfPresent(String.self, forKey: .serverLastModified)
        limitExceededReason = try container.decodeIfPresent(String.self, forKey: .limitExceededReason)
        hasUserProvidedName = try container.decodeIfPresent(Bool.self, forKey: .hasUserProvidedName) ?? false
        hasUserProvidedDescription = try container.decodeIfPresent(Bool.self, forKey: .hasUserProvidedDescription) ?? false
        excludedSites = FilterListSiteExclusion.normalizedDomains(
            from: try container.decodeIfPresent([String].self, forKey: .excludedSites) ?? []
        )
        selectedSites = FilterListSiteExclusion.normalizedDomains(
            from: try container.decodeIfPresent([String].self, forKey: .selectedSites) ?? []
        )
        // Older saves turned the mode on by storing a selection.
        onlySelectedSites = try container.decodeIfPresent(Bool.self, forKey: .onlySelectedSites)
            ?? container.contains(.selectedSites)
        uniqueRuleCount = try container.decodeIfPresent(Int.self, forKey: .admittedSourceRuleCount)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(url, forKey: .url)
        try container.encode(category, forKey: .category)
        try container.encode(isCustom, forKey: .isCustom)
        try container.encode(isSelected, forKey: .isSelected)
        try container.encode(updatesAutomatically, forKey: .updatesAutomatically)
        if updatesAutomatically && autoUpdateOptIn {
            try container.encode(true, forKey: .autoUpdateOptIn)
        }
        try container.encode(description, forKey: .description)
        try container.encode(version, forKey: .version)
        try container.encodeIfPresent(sourceRuleCount, forKey: .sourceRuleCount)
        try container.encodeIfPresent(lastUpdated, forKey: .lastUpdated)
        try container.encode(languages, forKey: .languages)
        try container.encodeIfPresent(annoyanceTopic, forKey: .annoyanceTopic)
        try container.encodeIfPresent(trustLevel, forKey: .trustLevel)
        try container.encodeIfPresent(etag, forKey: .etag)
        try container.encodeIfPresent(serverLastModified, forKey: .serverLastModified)
        try container.encodeIfPresent(limitExceededReason, forKey: .limitExceededReason)
        try container.encode(hasUserProvidedName, forKey: .hasUserProvidedName)
        try container.encode(hasUserProvidedDescription, forKey: .hasUserProvidedDescription)
        try container.encode(excludedSites, forKey: .excludedSites)
        try container.encode(selectedSites, forKey: .selectedSites)
        try container.encode(onlySelectedSites, forKey: .onlySelectedSites)
        try container.encodeIfPresent(uniqueRuleCount, forKey: .admittedSourceRuleCount)
    }

    /// The scope compilation honors: the mode picks which saved list counts.
    public var appliedExcludedSites: [String] { onlySelectedSites ? [] : excludedSites }
    public var appliedSelectedSites: [String]? { onlySelectedSites ? selectedSites : nil }

    /// Whether this is a built-in list pre-expanded by AdGuard's registry.
    /// These lists already have includes resolved and conditionals evaluated,
    /// so the preprocessor should be bypassed.
    public var isOptimizedBuiltin: Bool {
        !isCustom && url.path.hasSuffix("_optimized.txt")
    }

    /// Whether this is an inline user list (pasted rules stored locally).
    public var isInlineUserList: Bool {
        url.scheme?.lowercased() == "wblock" && url.host?.lowercased() == "userlist"
    }

    /// The file the engine reads for this list. A downloaded list had its
    /// `!#if` blocks resolved on download; pasted rules stay as typed, so a
    /// resolved copy is written beside them.
    public func engineInputURL(at url: URL) -> URL {
        guard isInlineUserList,
              let text = try? String(contentsOf: url, encoding: .utf8),
              text.contains("!#if") else { return url }
        let resolved = url.appendingPathExtension("resolved")
        let lines = ConditionalEvaluator.evaluate(lines: text.components(separatedBy: "\n"))
        let resolvedData = Data(lines.joined(separator: "\n").utf8)
        // A rewrite with identical bytes still changes the mtime, and CompilationScope
        // keys its plan on size and mtime, so every blocker target would rebuild.
        if (try? Data(contentsOf: resolved)) == resolvedData { return resolved }
        do {
            // mmap'd by wbe; replace only by atomic rename
            try resolvedData.write(to: resolved, options: .atomic)
            return resolved
        } catch {
            return url
        }
    }

    /// Whether this list may use trusted scriptlets and `$uritransform`. uBO trusts its own lists
    /// and the user's rules; AdGuard trusts its own filters, which its
    /// registry (filters.json) marks `"trustLevel": "full"`: IDs 1-27 (12 and
    /// 24 are unused) and 224. Third-party lists it redistributes stay untrusted.
    public var isTrustedSource: Bool {
        if isInlineUserList { return true }
        guard url.scheme?.lowercased() == "https",
              url.port == nil, url.user == nil, url.password == nil,
              let rawEncodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
        else { return false }
        let lowerEncoded = rawEncodedPath.lowercased()
        guard !lowerEncoded.contains("%2e"), !lowerEncoded.contains("%2f"), !lowerEncoded.contains("%5c"),
              !rawEncodedPath.contains("\\")
        else { return false }
        let components = url.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard !components.isEmpty, !components.contains(""), !components.contains("."), !components.contains("..") else {
            return false
        }
        let host = url.host?.lowercased() ?? ""
        let path = "/" + components.joined(separator: "/")
        if let filename = components.last {
            let suffix: String
            if host == "filters.adtidy.org",
               (components.count == 4 && components[0] == "extension" && components[2] == "filters")
               || (components.count == 3 && components[0] == "ios" && components[1] == "filters") {
                // AdGuard Base is published without EasyList as 2_without_easylist.txt on the uBO build.
                suffix = filename.hasSuffix("_without_easylist.txt") ? "_without_easylist.txt" : ".txt"
            } else if host == "raw.githubusercontent.com", components.count >= 7,
                      Array(components.prefix(4)) == ["AdguardTeam", "FiltersRegistry", "master", "platforms"],
                      components[components.count - 2] == "filters" {
                suffix = "_optimized.txt"
            } else {
                suffix = ""
            }
            if !suffix.isEmpty, filename.hasSuffix(suffix),
               let id = Int(filename.dropLast(suffix.count)), (1...27).contains(id) || id == 224 {
                return true
            }
        }
        // Only uBO's own filters/ directory (not redistributed thirdparties/ lists) and
        // official default branches (not fork SHAs or PR refs) are trusted.
        let trustedPrefixes: [(String, String)] = [
            ("ublockorigin.github.io", "/uAssets/filters/"),
            ("ublockorigin.github.io", "/uAssetsCDN/filters/"),
            ("ublockorigin.pages.dev", "/filters/"),
            ("raw.githubusercontent.com", "/uBlockOrigin/uAssets/master/filters/"),
            ("raw.githubusercontent.com", "/uBlockOrigin/uAssets/refs/heads/master/filters/"),
            ("raw.githubusercontent.com", "/uBlockOrigin/uAssetsCDN/main/filters/"),
            ("raw.githubusercontent.com", "/uBlockOrigin/uAssetsCDN/refs/heads/main/filters/"),
            ("cdn.jsdelivr.net", "/gh/uBlockOrigin/uAssets@master/filters/"),
            ("cdn.jsdelivr.net", "/gh/uBlockOrigin/uAssetsCDN@main/filters/"),
            ("raw.githubusercontent.com", "/AdguardTeam/AdguardFilters/master/"),
            ("raw.githubusercontent.com", "/AdguardTeam/AdguardFilters/refs/heads/master/"),
        ]
        return trustedPrefixes.contains { host == $0.0 && path.hasPrefix($0.1) }
    }

    /// Whether this list is fetched over HTTP(S).
    public var isRemoteURL: Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    public var canUpdateAutomatically: Bool {
        isRemoteURL && updatesAutomatically
    }

    /// Explicit per-list override over the Filter Lists automatic-update setting:
    /// `nil` follows the category default, `false` opts out, `true` opts in (#1212).
    public var autoUpdateOverride: Bool? {
        if !updatesAutomatically { return false }
        if autoUpdateOptIn { return true }
        return nil
    }

    public func effectivelyUpdatesAutomatically(categoryEnabled: Bool) -> Bool {
        guard isRemoteURL else { return false }
        return autoUpdateOverride ?? categoryEnabled
    }

    public mutating func applyAutoUpdateToggle(_ newValue: Bool, categoryEnabled: Bool) {
        if newValue == categoryEnabled {
            updatesAutomatically = true
            autoUpdateOptIn = false
        } else if newValue {
            updatesAutomatically = true
            autoUpdateOptIn = true
        } else {
            updatesAutomatically = false
            autoUpdateOptIn = false
        }
    }

    /// Counts effective (non-comment, non-header, non-empty) rules in filter content.
    public static func countRules(in content: String) -> Int {
        var count = 0
        RuleText.forEachLine(content) { line in
            if FilterRuleAnalysis.isRuleLine(RuleText.trimmed(line, newlines: true)) { count += 1 }
        }
        return count
    }

    /// Returns a formatted string for the last updated date
    public var lastUpdatedFormatted: String? {
        UserScript.formatLastUpdated(lastUpdated)
    }
}

public enum FilterRefreshPlanner {
    public static func isFresh(_ date: Date?, interval: TimeInterval, now: Date = Date()) -> Bool {
        guard let date else { return false }
        let age = now.timeIntervalSince(date)
        return age >= 0 && age < interval
    }

    /// Apply should not re-download lists that already exist when global automatic
    /// updates are off, a successful check happened inside the auto-update
    /// interval, or the list has opted out. Missing files still fetch regardless
    /// of the automatic update preferences.
    /// `lastChecked` is the per-list time of the last successful check, so a run
    /// that partly failed resumes with only the lists that were not verified.
    public static func filtersRequiringNetworkRefresh(
        _ filters: [FilterList],
        fileExists: (FilterList) -> Bool,
        autoUpdateEnabled: Bool = true,
        lastSuccessfulCheck: Date?,
        lastChecked: (FilterList) -> Date? = { _ in nil },
        interval: TimeInterval,
        now: Date = Date()
    ) -> [FilterList] {
        let skipExisting = isFresh(lastSuccessfulCheck, interval: interval, now: now)

        // Lists that have never been downloaded block the user entirely, so
        // they go first; refreshes of lists that already work follow (#622).
        var missing: [FilterList] = []
        var refreshes: [FilterList] = []
        for filter in filters {
            guard filter.isRemoteURL else { continue }
            if !fileExists(filter) {
                missing.append(filter)
            } else if filter.effectivelyUpdatesAutomatically(categoryEnabled: autoUpdateEnabled) && needsRefresh(filter) {
                refreshes.append(filter)
            }
        }
        return missing + refreshes

        func needsRefresh(_ filter: FilterList) -> Bool {
            if isFresh(filter.lastUpdated, interval: interval, now: now) { return false }
            if let checked = lastChecked(filter) { return !isFresh(checked, interval: interval, now: now) }
            // A URL-migrated or never-downloaded list has neither timestamp and must
            // refresh even when the global auto-update window is still fresh.
            if filter.lastUpdated == nil {
                return true
            }
            return !skipExisting
        }
    }
}
