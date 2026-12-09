//
//  LocalizationHelpers.swift
//  wBlock
//
//  Created by Codex on 2/13/26.
//

import Foundation
import wBlockCoreService

extension Locale {
    /// Native names ICU lacks or gets wrong. It has no Montenegrin, Lule, South,
    /// or Skolt Sámi name (those follow Apple's language list), and calls
    /// Indonesian "Indonesia", the name of the country.
    private static let nativeNameOverrides = [
        "cnr": "crnogorski",
        "id": "Bahasa Indonesia",
        "sma": "åarjelsaemien gïele",
        "smj": "julevsámegiella",
        "sms": "nuõrttsääʹmǩiõll",
    ]

    private static let nativeNameCacheLock = NSLock()
    private static var nativeNameCache: [String: String?] = [:]

    /// A language in its own name ("Deutsch" for de).
    static func nativeLanguageName(for code: String) -> String? {
        if let override = nativeNameOverrides[code] {
            return override
        }
        nativeNameCacheLock.lock()
        if let cached = nativeNameCache[code] {
            nativeNameCacheLock.unlock()
            return cached
        }
        nativeNameCacheLock.unlock()

        let resolved = Locale(identifier: code).localizedString(forLanguageCode: code)
        nativeNameCacheLock.lock()
        nativeNameCache[code] = resolved
        nativeNameCacheLock.unlock()
        return resolved
    }

    static var appCurrent: Locale {
        guard let preferredLocalization = Bundle.main.preferredLocalizations.first else {
            return .autoupdatingCurrent
        }
        return Locale(identifier: preferredLocalization)
    }
}

/// One language the regional picker can offer. Shared by onboarding and the
/// Regional category Info sheet so both pick languages the same way (#687).
struct RegionalLanguageOption: Identifiable, Hashable {
    /// Names people search by that no locale gives (#951).
    private static let synonymsByCode: [String: [String]] = [
        "bn": ["Bengali"],
        "cnr": ["црногорски"],
        "fa": ["Farsi", "Dari", "پارسی", "دری", "فارسي", "پارسي"],
        "fil": ["Tagalog"],
        "ms": ["Bahasa Malaysia"],
        "zh": ["Cantonese", "Mandarin", "Shanghainese", "粵語", "粤语", "廣東話", "广东话", "普通话", "國語"],
    ]

    /// Each language's own name in every script the system writes it in, so
    /// "srpski" finds Serbian as well as "српски" (#951).
    private static let scriptNamesByCode: [String: Set<String>] = {
        var names: [String: Set<String>] = [:]
        for identifier in Locale.availableIdentifiers {
            let locale = Locale(identifier: identifier)
            guard let code = locale.languageCode, let script = locale.scriptCode,
                  let name = Locale(identifier: "\(code)_\(script)").localizedString(forLanguageCode: code)
            else { continue }
            names[code, default: []].insert(name)
        }
        return names
    }()

    private static let english = Locale(identifier: "en")

    let code: String
    /// The name in the app's display language, used for sorting.
    let name: String
    /// The language's own name, which is what the rows show.
    let nativeName: String
    private let searchTerms: [String]

    var id: String { code }

    init(code: String, name: String? = nil, locale: Locale = displayLocale) {
        self.code = code
        self.name = name ?? locale.localizedString(forLanguageCode: code) ?? code
        let nativeName: String = Locale.nativeLanguageName(for: code) ?? self.name
        self.nativeName = nativeName
        var terms: [String] = [nativeName, self.name, code, Self.english.localizedString(forLanguageCode: code) ?? code]
        terms += Self.synonymsByCode[code] ?? []
        searchTerms = terms
    }

    /// Ignores case and accents, so "espanol" finds español (#951).
    /// Defers `scriptNamesByCode` (which scans `Locale.availableIdentifiers`)
    /// until an actual search query runs so building language lists never stalls
    /// the main thread.
    func matches(_ query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return false }
        if searchTerms.contains(where: { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }) {
            return true
        }
        if let scriptNames = Self.scriptNamesByCode[code] {
            return scriptNames.contains { $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        return false
    }

    /// The locale the app is actually displayed in, so names sort the way the
    /// user reads them rather than by the system locale.
    static var displayLocale: Locale {
        Locale(identifier: Bundle.main.preferredLocalizations.first ?? Locale.current.identifier)
    }

    private struct ForeignOptionsCacheKey: Hashable {
        let localeIdentifier: String
        let coveredCodes: [String]
    }

    private static let foreignOptionsCacheLock = NSLock()
    private static var foreignOptionsCache: [ForeignOptionsCacheKey: [RegionalLanguageOption]] = [:]

    /// Covered languages and the languages that can recommend them.
    static func fromForeignFilters(
        _ filters: [FilterList],
        locale: Locale = displayLocale
    ) -> [RegionalLanguageOption] {
        let covered = Set(filters.filter { $0.category == .foreign }.flatMap(\.languages).map(canonicalCode))
        let cacheKey = ForeignOptionsCacheKey(
            localeIdentifier: locale.identifier,
            coveredCodes: covered.sorted()
        )
        foreignOptionsCacheLock.lock()
        if let cached = foreignOptionsCache[cacheKey] {
            foreignOptionsCacheLock.unlock()
            return cached
        }
        foreignOptionsCacheLock.unlock()

        let fallbacks = regionalFallbacks.filter { !covered.isDisjoint(with: $0.value) }.map(\.key)
        let built = options(for: Array(covered) + fallbacks, locale: locale)

        foreignOptionsCacheLock.lock()
        foreignOptionsCache[cacheKey] = built
        foreignOptionsCacheLock.unlock()
        return built
    }

    /// Chinese varieties share Chinese regional lists, so they pick Chinese
    /// rather than listing separately (#951). Distinct languages such as the
    /// Sámi ones stay separate.
    private static let chineseVarieties: Set<String> = ["cdo", "cjy", "cmn", "cpx", "czh", "gan", "hak", "hsn", "lzh", "mnp", "nan", "wuu", "yue"]

    /// Recommendation fallbacks, not claims that a list covers these languages.
    /// uBO's regional defaults and languages local to the target lists' countries.
    static let regionalFallbacks: [String: Set<String>] = {
        let groups: [String: [String]] = [
            "de": ["gsw", "ksh", "nds", "wae", "dsb", "hsb", "rm", "lb"],
            "fr": ["lb", "br", "oc", "co", "gcf", "ff", "ses", "khq", "dje"],
            "ar": ["kab", "zgh", "tzm", "shi"],
            "zh": ["ug", "bo", "ii", "za"],
            "it": ["fur", "lij", "sc", "scn", "vec", "lmo", "pms"],
            "nl": ["fy"],
            "pl": ["szl"],
            "ru": ["be", "tt", "ba", "cv", "ce", "inh", "os", "sah", "tyv", "bua"],
            "es": ["ast", "ca", "eu", "gl", "gn", "qu", "arn"],
            "pt": ["yrl"],
            "hi": ["sat", "brx", "bho", "doi", "bgc", "xnr", "ks", "kok", "mni", "raj"],
            "id": ["jv"],
            "fa": ["mzn", "lrc"],
        ]
        var result: [String: Set<String>] = [:]
        for (target, languages) in groups {
            for language in languages { result[language, default: []].insert(target) }
        }
        return result
    }()

    static func expanding(_ selected: Set<String>) -> Set<String> {
        let selected = Set(selected.map(canonicalCode))
        return selected.union(selected.flatMap { regionalFallbacks[$0] ?? [] })
    }

    static func canonicalCode(_ code: String) -> String {
        let code = code.lowercased()
        return chineseVarieties.contains(code) ? "zh" : code
    }

    static func options(for codes: [String], locale: Locale) -> [RegionalLanguageOption] {
        var seen = Set<String>()
        return codes.map(canonicalCode).filter { seen.insert($0).inserted }.map {
            RegionalLanguageOption(code: $0, locale: locale)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

enum LocalizedStrings {
    static func text(_ key: String, comment: String = "") -> String {
        NSLocalizedString(key, comment: comment)
    }

    static func format(_ key: String, comment: String = "", _ arguments: CVarArg...) -> String {
        String(format: NSLocalizedString(key, comment: comment), locale: .appCurrent, arguments: arguments)
    }
}

enum ForeignFilterOrganizer {

    private static let catalogOrder = Dictionary(uniqueKeysWithValues:
        FilterListLoader().getDefaultFilterLists().filter { $0.category == .foreign }
            .enumerated().map { ($0.element.url, $0.offset) })

    static func sortedFilters(_ filters: [FilterList]) -> [FilterList] {
        filters.sorted { lhs, rhs in
            let lhsRank = catalogOrder[lhs.url] ?? (catalogOrder.count + filterPriority(lhs))
            let rhsRank = catalogOrder[rhs.url] ?? (catalogOrder.count + filterPriority(rhs))
            if lhsRank != rhsRank { return lhsRank < rhsRank }

            let nameComparison = lhs.localizedDisplayName.localizedCaseInsensitiveCompare(rhs.localizedDisplayName)
            if nameComparison != .orderedSame { return nameComparison == .orderedAscending }

            return lhs.url.absoluteString < rhs.url.absoluteString
        }
    }

    static func isRecommended(_ filter: FilterList) -> Bool {
        trustRank(for: filter) < trustRank(forTrustLevel: "low") && !isSuperseded(filter)
    }

    static func recommendationBuckets(from filters: [FilterList]) -> (recommended: [FilterList], optional: [FilterList]) {
        (sortedFilters(filters.filter(isRecommended)), sortedFilters(filters.filter { !isRecommended($0) }))
    }

    static func isSuperseded(_ filter: FilterList) -> Bool {
        filter.description.range(of: "Already included in", options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private static func filterPriority(_ filter: FilterList) -> Int {
        trustRank(for: filter) + (isSuperseded(filter) ? 10 : 0)
    }

    private static func trustRank(for filter: FilterList) -> Int {
        trustRank(forTrustLevel: filter.trustLevel)
    }

    private static func trustRank(forTrustLevel trustLevel: String?) -> Int {
        switch trustLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "full": return 0
        case "high": return 1
        case "medium": return 2
        case "low": return 4
        default: return 3
        }
    }

}

enum LocalizedFormatting {
    private static func threadCached<T: AnyObject>(key: String, make: () -> T) -> T {
        let dict = Thread.current.threadDictionary
        if let existing = dict[key] as? T { return existing }
        let created = make()
        dict[key] = created
        return created
    }

    static func percent(_ value: Double) -> String {
        value.formatted(
            .percent
                .precision(.fractionLength(0))
                .locale(.appCurrent)
        )
    }

    static func relativeDateTimeFormatter(unitsStyle: RelativeDateTimeFormatter.UnitsStyle = .full)
        -> RelativeDateTimeFormatter
    {
        let locale = Locale.appCurrent
        let formatter = threadCached(key: "wBlock.relDT.\(unitsStyle.rawValue)") {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = unitsStyle
            f.locale = locale
            return f
        }
        if formatter.locale != locale { formatter.locale = locale }
        return formatter
    }

    static func dateComponentsFormatter(
        allowedUnits: NSCalendar.Unit,
        unitsStyle: DateComponentsFormatter.UnitsStyle,
        maximumUnitCount: Int
    ) -> DateComponentsFormatter {
        let locale = Locale.appCurrent
        return threadCached(
            key: "wBlock.dc.\(allowedUnits.rawValue).\(unitsStyle.rawValue).\(maximumUnitCount).\(locale.identifier)"
        ) {
            let f = DateComponentsFormatter()
            f.allowedUnits = allowedUnits
            f.unitsStyle = unitsStyle
            f.maximumUnitCount = maximumUnitCount
            f.zeroFormattingBehavior = .dropAll
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = locale
            f.calendar = calendar
            return f
        }
    }

    static func timeFormatter(timeStyle: DateFormatter.Style = .short) -> DateFormatter {
        dateTimeFormatter(dateStyle: .none, timeStyle: timeStyle)
    }

    static func dateTimeFormatter(
        dateStyle: DateFormatter.Style = .medium,
        timeStyle: DateFormatter.Style = .short
    ) -> DateFormatter {
        let locale = Locale.appCurrent
        let timeZone = TimeZone.autoupdatingCurrent
        let formatter = threadCached(key: "wBlock.dt.\(dateStyle.rawValue).\(timeStyle.rawValue)") {
            let f = DateFormatter()
            f.dateStyle = dateStyle
            f.timeStyle = timeStyle
            f.locale = locale
            f.timeZone = timeZone
            return f
        }
        if formatter.locale != locale { formatter.locale = locale }
        if formatter.timeZone != timeZone { formatter.timeZone = timeZone }
        return formatter
    }
}

extension FilterList {
    /// Each language in its own name, as the language picker shows it (#940).
    /// `among` limits the list to the languages the user selected.
    func nativeLanguageNames(among selected: Set<String>? = nil) -> [String] {
        Set(languages.map { $0.lowercased() })
            .filter { selected?.contains($0) ?? true }
            .map { Locale.nativeLanguageName(for: $0) ?? $0 }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func matchesLanguage(_ query: String, locale: Locale) -> Bool {
        languages.contains { RegionalLanguageOption(code: $0.lowercased(), locale: locale).matches(query) }
    }

    /// The filter search: name, description, a language it covers, or a custom
    /// list's URL. Catalog URLs stay out: most are uBlock-flavored builds or
    /// mirrors, so "ublock" matched nearly every list (Dalsu, Discord).
    func matchesSearch(_ query: String, locale: Locale) -> Bool {
        query.isEmpty
            || localizedDisplayName.localizedCaseInsensitiveContains(query)
            || localizedDisplayDescription.localizedCaseInsensitiveContains(query)
            || (isCustom && url.absoluteString.localizedCaseInsensitiveContains(query))
            || matchesLanguage(query, locale: locale)
    }

    var localizedDisplayName: String {
        LocalizedStrings.text(name, comment: "Filter list name")
    }

    var localizedDisplayDescription: String {
        guard !description.isEmpty else { return "" }
        return LocalizedStrings.text(description, comment: "Filter list description")
    }
}

extension UserScript {
    var localizedDisplayName: String {
        LocalizedStrings.text(name, comment: "Userscript name")
    }

    var localizedDisplayDescription: String {
        guard !description.isEmpty else { return "" }
        return LocalizedStrings.text(description, comment: "Userscript description")
    }
}

extension FilterListCategory {
    var localizedName: String {
        switch self {
        case .foreign:
            NSLocalizedString("Regional", comment: "Filter list category")
        case .custom:
            NSLocalizedString("Other", comment: "Filter list category display name")
        case .scriptExperimental:
            NSLocalizedString("Experimental", comment: "Userscript category")
        default:
            NSLocalizedString(rawValue, comment: "Filter list category")
        }
    }
}

extension LogLevel {
    var localizedName: String {
        switch self {
        case .trace:
            return NSLocalizedString("Trace", comment: "Log level")
        case .debug:
            return NSLocalizedString("Debug", comment: "Log level")
        case .info:
            return NSLocalizedString("Info", comment: "Log level")
        case .warning:
            return NSLocalizedString("Warning", comment: "Log level")
        case .error:
            return NSLocalizedString("Error", comment: "Log level")
        }
    }
}

extension LogCategory {
    var localizedName: String {
        switch self {
        case .system:
            return NSLocalizedString("System", comment: "Log category")
        case .filterUpdate:
            return NSLocalizedString("Filter Update", comment: "Log category")
        case .filterApply:
            return NSLocalizedString("Filter Apply", comment: "Log category")
        case .userScript:
            return NSLocalizedString("Userscript", comment: "Log category")
        case .network:
            return NSLocalizedString("Network", comment: "Log category")
        case .whitelist:
            return NSLocalizedString("Whitelist", comment: "Log category")
        case .autoUpdate:
            return NSLocalizedString("Auto Update", comment: "Log category")
        case .startup:
            return NSLocalizedString("Startup", comment: "Log category")
        }
    }
}
