import Foundation

/// User-defined regex URL redirects compiled into Safari DNR `regexSubstitution` rules (#1176).
public enum RegexRedirectPreference {
    public static let storageKey = "regexRedirectRules"
    public static let defaultPriority = 1
    public static let minPriority = 1
    public static let maxPriority = 999
    public static let keywordSearchDefaultPriority = 10
    private static let maxKeywordLength = 64

    public static func normalizedPriority(_ value: Int) -> Int {
        min(max(value, minPriority), maxPriority)
    }

    public static func priorityValidationError(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Int(trimmed), (minPriority...maxPriority).contains(value) else {
            return String(localized: "Priority must be a whole number from \(minPriority) to \(maxPriority).")
        }
        return nil
    }

    public static func parsedPriority(_ raw: String, fallback: Int? = nil) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback.map(normalizedPriority) }
        guard let value = Int(trimmed), (minPriority...maxPriority).contains(value) else { return nil }
        return value == defaultPriority && fallback == nil ? nil : value
    }

    public struct Rule: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var pattern: String
        public var replacement: String
        /// Optional regex for URLs that should not be redirected (compiled to a higher-priority DNR `allow` rule).
        public var excludePattern: String?
        public var isEnabled: Bool
        /// True limits matching to top-level navigations (`main_frame`); false matches all request types.
        public var isDocumentOnly: Bool
        /// Optional user priority (`1...999`; defaults to `1`). Higher values win when multiple rules match.
        public var priority: Int?

        public init(
            id: UUID = UUID(),
            pattern: String,
            replacement: String,
            excludePattern: String? = nil,
            isEnabled: Bool = true,
            isDocumentOnly: Bool = true,
            priority: Int? = nil
        ) {
            self.id = id
            self.pattern = pattern
            self.replacement = replacement
            let trimmedExclude = excludePattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.excludePattern = trimmedExclude?.isEmpty == false ? trimmedExclude : nil
            self.isEnabled = isEnabled
            self.isDocumentOnly = isDocumentOnly
            self.priority = priority.map(RegexRedirectPreference.normalizedPriority)
        }

        public var effectivePriority: Int {
            priority.map(RegexRedirectPreference.normalizedPriority) ?? RegexRedirectPreference.defaultPriority
        }

        public var normalizedExcludePattern: String? {
            let trimmed = excludePattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }

        public func matchesDefinition(of other: Rule) -> Bool {
            pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                == other.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                && replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                    == other.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                && normalizedExcludePattern == other.normalizedExcludePattern
                && isDocumentOnly == other.isDocumentOnly
                && effectivePriority == other.effectivePriority
        }

        /// True for rules targeting Safari's default address-bar search URLs.
        /// Safari's DNR `main_frame` redirect breaks the address bar after the
        /// first search ("A problem repeatedly occurred"), so these run via
        /// `tabs.onUpdated` -> `tabs.update` in `background.js` instead.
        public var isSafariAddressBarSearchRedirect: Bool {
            isDocumentOnly && RegexRedirectPreference.isSafariAddressBarSearchPattern(pattern)
        }

        /// True for rules `background.js` runs with `tabs.update`. DNR's
        /// `regexSubstitution` can only copy a capture, so `${decode:1}` needs it too.
        public var runsInBackground: Bool {
            isSafariAddressBarSearchRedirect || RegexRedirectPreference.usesDecodedCapture(replacement)
        }
    }

    /// Check only newly active matches, including presets submitted together.
    public static func hasMatchConflict(_ incoming: [Rule], existing: [Rule]) -> Bool {
        var previous: [UUID: String] = [:]
        for rule in existing where rule.isEnabled {
            previous[rule.id] = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var active = Set(previous.values)
        for rule in incoming where rule.isEnabled {
            let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            if previous[rule.id] != pattern && !active.insert(pattern).inserted { return true }
        }
        return false
    }

    public struct Preset: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let subtitle: String
        public let rule: Rule

        public init(id: String, title: String, subtitle: String, rule: Rule) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.rule = rule
        }
    }

    private static let googleSearchPattern = #"^(https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?q=[^&]+.*)$"#
    private static let googleSearchExcludePattern = #"^https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?(?:udm=|tbm=|source=lnms)"#
    private static let googleVerbatimExcludePattern = #"^https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?(?:udm=|tbm=|tbs=|source=lnms)"#
    private static let legacyGoogleSearchExcludePattern = #"^https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?(?:udm|tbm)="#

    public static let presets: [Preset] = [
        Preset(id: "google-web-udm14", title: "Google Web Search",
               subtitle: "Opens Google searches in the Web tab without AI Overviews.",
               rule: Rule(pattern: googleSearchPattern, replacement: "$1&udm=14", excludePattern: googleSearchExcludePattern)),
        Preset(id: "google-forums-udm18", title: "Google Forums Search",
               subtitle: "Opens Google searches in the Forums tab.",
               rule: Rule(pattern: googleSearchPattern, replacement: "$1&udm=18", excludePattern: googleSearchExcludePattern)),
        Preset(id: "google-verbatim-tbs", title: "Google Verbatim Search",
               subtitle: "Opens Google searches in Verbatim mode for exact results.",
               rule: Rule(pattern: googleSearchPattern, replacement: "$1&tbs=li:1", excludePattern: googleVerbatimExcludePattern)),
        Preset(id: "google-ai-mode-udm50", title: "Google AI Mode",
               subtitle: "Opens Google searches in AI Mode.",
               rule: Rule(pattern: googleSearchPattern, replacement: "$1&udm=50", excludePattern: googleSearchExcludePattern)),
        Preset(id: "youtube-shorts-to-watch", title: "YouTube Shorts as Videos",
               subtitle: "Opens YouTube Shorts in the standard video player.",
               rule: Rule(pattern: #"^https?://(?:www\.|m\.)?youtube\.com/shorts/([A-Za-z0-9_-]+)(?:[?#](.*))?$"#,
                          replacement: "https://www.youtube.com/watch?v=$1")),
        Preset(id: "old-reddit", title: "Old Reddit",
               subtitle: "Redirects reddit.com links to old.reddit.com.",
               rule: Rule(pattern: #"^https?://(?:www\.)?reddit\.com/(.*)$"#, replacement: "https://old.reddit.com/$1",
                          excludePattern: #"^https?://(?:www\.)?reddit\.com/(?:media|poll|gallery|accounts|login|register|verification|api|rpan)(?:[/?#].*)?$"#)),
        Preset(id: "desktop-wikipedia", title: "Desktop Wikipedia",
               subtitle: "Redirects mobile Wikipedia links to the desktop site.",
               rule: Rule(pattern: #"^https?://([a-z0-9-]+)\.m\.wikipedia\.org/(.*)$"#, replacement: "https://$1.wikipedia.org/$2")),
    ]

    /// Built-in Safari default search engines that can be redirected from the
    /// address bar via Safari's engine-specific query parameters while leaving
    /// direct visits to the engine's website untouched.
    public enum SafariSearchEngine: String, CaseIterable, Identifiable, Sendable {
        case google, duckduckgo, bing, yahoo, ecosia
        public var id: String { rawValue }

        public var displayName: String {
            switch self {
            case .google: return "Google"
            case .duckduckgo: return "DuckDuckGo"
            case .bing: return "Bing"
            case .yahoo: return "Yahoo"
            case .ecosia: return "Ecosia"
            }
        }

        private var addressBarSpec: (prefix: String, queryParam: String, marker: String, hostToken: String, markerTokens: [String]) {
            switch self {
            case .google:
                return (
                    prefix: #"^https?://www\.google\.(?:com|cn|com\.hk)/search\?"#,
                    queryParam: "q",
                    marker: "client=safari",
                    hostToken: "google.",
                    markerTokens: ["client=safari"]
                )
            case .duckduckgo:
                return (
                    prefix: #"^https?://duckduckgo\.com/\?"#,
                    queryParam: "q",
                    marker: #"t=(?:iphone|ipad|osx)"#,
                    hostToken: "duckduckgo.com",
                    markerTokens: ["t=(?:iphone|ipad|osx)", "t=iphone", "t=ipad", "t=osx"]
                )
            case .bing:
                return (
                    prefix: #"^https?://www\.bing\.com/search\?"#,
                    queryParam: "q",
                    marker: #"form=(?:APIPH1|APIPA1|APMCS1)"#,
                    hostToken: "bing.com",
                    markerTokens: ["form=(?:apiph1|apipa1|apmcs1)", "form=apiph1", "form=apipa1", "form=apmcs1"]
                )
            case .yahoo:
                return (
                    prefix: #"^https?://(?:[a-z0-9-]+\.)?search\.yahoo\.(?:com|co\.jp)/search\?"#,
                    queryParam: "p",
                    marker: #"fr=(?:iphone|ipad|aaplw|applep1|applpd|appsfch2)"#,
                    hostToken: "search.yahoo.",
                    markerTokens: ["fr=(?:iphone|ipad|aaplw|applep1|applpd|appsfch2)", "fr=iphone", "fr=ipad", "fr=aaplw", "fr=applep1", "fr=applpd", "fr=appsfch2"]
                )
            case .ecosia:
                return (
                    prefix: #"^https?://www\.ecosia\.org/search\?"#,
                    queryParam: "q",
                    marker: #"tts=st_asaf_(?:iphone|ipad|macos)"#,
                    hostToken: "ecosia.org",
                    markerTokens: ["tts=st_asaf_"]
                )
            }
        }

        /// Regex matching Safari address-bar searches without matching direct visits.
        /// Capture group 1 (`$1`) holds the URL-encoded query.
        public var addressBarPattern: String {
            let spec = addressBarSpec
            return Self.addressBarQueryPattern(prefix: spec.prefix, queryParam: spec.queryParam, marker: spec.marker, valuePattern: "([^&]+)")
        }

        /// Regex matching Safari address-bar searches carrying a keyword prefix, suffix, or either.
        /// Capture group 1 (`$1`) holds the remaining URL-encoded search query.
        public func keywordAddressBarPattern(keyword: String, position: KeywordPosition) -> String? {
            guard let token = RegexRedirectPreference.keywordRegexToken(for: keyword) else { return nil }
            let spec = addressBarSpec
            let space = #"(?:\+|%20)"#
            let prefixPattern = Self.addressBarQueryPattern(
                prefix: spec.prefix,
                queryParam: spec.queryParam,
                marker: spec.marker,
                valuePattern: "\(token)\(space)([^&]+)"
            )
            let suffixPattern = Self.addressBarQueryPattern(
                prefix: spec.prefix,
                queryParam: spec.queryParam,
                marker: spec.marker,
                valuePattern: "([^&]+)\(space)\(token)"
            )
            switch position {
            case .prefix: return prefixPattern
            case .suffix: return suffixPattern
            case .both: return "\(prefixPattern)|\(suffixPattern)"
            }
        }

        fileprivate func matchesAddressBarPattern(normalizedLowercasedBody: String) -> Bool {
            let spec = addressBarSpec
            guard normalizedLowercasedBody.contains(spec.hostToken) else { return false }
            return spec.markerTokens.contains { normalizedLowercasedBody.contains($0) }
        }

        private static func addressBarQueryPattern(prefix: String, queryParam: String, marker: String, valuePattern: String) -> String {
            "\(prefix)(?:.*&)?\(marker)&(?:.*&)?\(queryParam)=\(valuePattern)(?:&.*)?$|\(prefix)(?:.*&)?\(queryParam)=\(valuePattern)&(?:.*&)?\(marker)(?:&.*)?$"
        }
    }

    public enum KeywordPosition: String, CaseIterable, Identifiable, Sendable {
        case prefix
        case suffix
        case both

        public var id: String { rawValue }
    }

    public struct SearchEngineTemplate: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let urlTemplate: String

        public init(id: String, title: String, urlTemplate: String) {
            self.id = id
            self.title = title
            self.urlTemplate = urlTemplate
        }
    }

    public struct KeywordSearchTemplate: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let keyword: String
        public let urlTemplate: String

        public init(id: String, title: String, keyword: String, urlTemplate: String) {
            self.id = id
            self.title = title
            self.keyword = keyword
            self.urlTemplate = urlTemplate
        }
    }

    public static let searchEngineTemplates: [SearchEngineTemplate] = [
        SearchEngineTemplate(id: "kagi", title: "Kagi", urlTemplate: "https://kagi.com/search?q=%s"),
        SearchEngineTemplate(id: "brave", title: "Brave Search", urlTemplate: "https://search.brave.com/search?q=%s"),
        SearchEngineTemplate(id: "startpage", title: "Startpage", urlTemplate: "https://www.startpage.com/sp/search?query=%s"),
        SearchEngineTemplate(id: "qwant", title: "Qwant", urlTemplate: "https://www.qwant.com/?q=%s"),
    ]

    public static let keywordSearchTemplates: [KeywordSearchTemplate] = [
        KeywordSearchTemplate(id: "wikipedia", title: "Wikipedia", keyword: "wiki", urlTemplate: "https://en.wikipedia.org/wiki/Special:Search?search=%s"),
        KeywordSearchTemplate(id: "youtube", title: "YouTube", keyword: "yt", urlTemplate: "https://www.youtube.com/results?search_query=%s"),
        KeywordSearchTemplate(id: "github", title: "GitHub", keyword: "gh", urlTemplate: "https://github.com/search?q=%s"),
        KeywordSearchTemplate(id: "reddit", title: "Reddit", keyword: "r", urlTemplate: "https://www.reddit.com/search/?q=%s"),
        KeywordSearchTemplate(id: "google", title: "Google", keyword: "g", urlTemplate: "https://www.google.com/search?q=%s"),
        KeywordSearchTemplate(id: "duckduckgo", title: "DuckDuckGo", keyword: "ddg", urlTemplate: "https://duckduckgo.com/?q=%s"),
    ]

    /// `${decode:1}` inserts capture group 1 percent-decoded (#1299).
    static func usesDecodedCapture(_ replacement: String) -> Bool {
        replacement.contains("${decode:")
    }

    public static func isSafariAddressBarSearchPattern(_ rawPattern: String) -> Bool {
        guard let unwrapped = unwrapRegexLiteral(from: rawPattern) else { return false }
        let normalized = unwrapped.body.lowercased().replacingOccurrences(of: "\\", with: "")
        return SafariSearchEngine.allCases.contains { $0.matchesAddressBarPattern(normalizedLowercasedBody: normalized) }
    }

    /// Encodes a keyword into an ASCII regex fragment matching Safari's URL-encoded query value.
    static func keywordRegexToken(for rawKeyword: String) -> String? {
        let trimmed = rawKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxKeywordLength,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }

        var token = ""
        for scalar in trimmed.unicodeScalars {
            let value = scalar.value
            if (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value) || (0x30...0x39).contains(value)
                || value == 0x2D || value == 0x5F || value == 0x7E {
                token.append(Character(scalar))
            } else if value == 0x2E {
                token.append(#"\."#)
            } else if value < 0x80 {
                let hex = String(format: "%%%02X", value)
                if value == 0x2B || value == 0x26 || value == 0x23 || value == 0x25 {
                    token.append(hex)
                } else {
                    let escaped = NSRegularExpression.escapedPattern(for: String(scalar))
                    token.append("(?:\(escaped)|\(hex))")
                }
            } else {
                for byte in String(scalar).utf8 {
                    token.append(String(format: "%%%02X", byte))
                }
            }
        }
        return token.isEmpty ? nil : token
    }

    /// Rewrites a custom search engine URL template containing `%s`, `{searchTerms}`,
    /// or `$1` into a `RegexRedirectPreference.Rule` replacement string.
    public static func searchEngineReplacement(from destinationTemplate: String) -> String? {
        let trimmed = destinationTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.contains("%s") || trimmed.contains("{searchTerms}") || trimmed.contains("$1")
        else { return nil }
        return trimmed
            .replacingOccurrences(of: "%s", with: "$1")
            .replacingOccurrences(of: "{searchTerms}", with: "$1")
    }

    /// Validates a custom search engine destination URL template for the chosen
    /// Safari default engine, returning a user-facing error message or nil when valid.
    public static func searchEngineValidationError(
        engine: SafariSearchEngine,
        destinationTemplate: String
    ) -> String? {
        searchDestinationValidationError(
            engine: engine,
            pattern: engine.addressBarPattern,
            destinationTemplate: destinationTemplate
        )
    }

    /// Validates a keyword search redirect configuration, returning a user-facing
    /// error message or nil when valid.
    public static func keywordSearchValidationError(
        engine: SafariSearchEngine,
        keyword: String,
        position: KeywordPosition,
        destinationTemplate: String
    ) -> String? {
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKeyword.isEmpty else { return String(localized: "Enter a keyword.") }
        guard trimmedKeyword.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmedKeyword.rangeOfCharacter(from: .controlCharacters) == nil
        else {
            return String(localized: "Keyword cannot contain spaces.")
        }
        guard trimmedKeyword.count <= maxKeywordLength else {
            return String(localized: "Keyword must be \(maxKeywordLength) characters or fewer.")
        }
        guard let pattern = engine.keywordAddressBarPattern(keyword: trimmedKeyword, position: position) else {
            return String(localized: "Enter a valid keyword.")
        }
        return searchDestinationValidationError(
            engine: engine,
            pattern: pattern,
            destinationTemplate: destinationTemplate
        )
    }

    private static func searchDestinationValidationError(
        engine: SafariSearchEngine,
        pattern: String,
        destinationTemplate: String
    ) -> String? {
        let trimmed = destinationTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return String(localized: "Enter a search URL.") }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return String(localized: "Enter a valid search URL.")
        }
        guard let replacement = searchEngineReplacement(from: trimmed) else {
            return String(localized: "Include %s where the search query goes (for example, https://example.com/search?q=%s).")
        }
        let sampleURL = replacement.replacingOccurrences(of: "$1", with: "test")
        guard sampleURL.allSatisfy(\.isASCII),
              let components = URLComponents(string: sampleURL),
              let scheme = components.scheme?.lowercased()
        else {
            return String(localized: "Enter a valid search URL.")
        }
        guard scheme == "http" || scheme == "https" else {
            return String(localized: "Enter an http:// or https:// search URL.")
        }
        guard let host = components.host, !host.isEmpty else {
            return String(localized: "Enter a valid search URL.")
        }
        let loopPatterns = pattern == engine.addressBarPattern ? [engine.addressBarPattern] : [engine.addressBarPattern, pattern]
        let range = NSRange(sampleURL.startIndex..., in: sampleURL)
        for checkPattern in loopPatterns {
            if let parsed = parsedSafariAddressBarRegexFilters(from: checkPattern) {
                let options: NSRegularExpression.Options = parsed.isCaseSensitive ? [] : [.caseInsensitive]
                let loops = parsed.filters.contains { filter in
                    guard let regex = try? NSRegularExpression(pattern: filter, options: options) else { return false }
                    return regex.firstMatch(in: sampleURL, range: range) != nil
                }
                if loops {
                    return String(localized: "Destination URL matches the same Safari search rule and would loop.")
                }
            }
        }
        return validationError(pattern: pattern, replacement: replacement, isDocumentOnly: true)
    }

    /// Builds a document-only `Rule` that redirects Safari address-bar searches
    /// for `engine` to `destinationTemplate` before the request leaves Safari.
    public static func makeSearchEngineRule(
        engine: SafariSearchEngine,
        destinationTemplate: String,
        priority: Int? = nil
    ) -> Rule? {
        guard searchEngineValidationError(engine: engine, destinationTemplate: destinationTemplate) == nil,
              let replacement = searchEngineReplacement(from: destinationTemplate)
        else { return nil }
        return Rule(
            pattern: engine.addressBarPattern,
            replacement: replacement,
            excludePattern: nil,
            isEnabled: true,
            isDocumentOnly: true,
            priority: priority
        )
    }

    /// Builds a document-only `Rule` that redirects Safari address-bar searches
    /// containing `keyword` at `position` to `destinationTemplate`, defaulting to
    /// a higher priority than general search-engine redirects.
    public static func makeKeywordSearchRule(
        engine: SafariSearchEngine,
        keyword: String,
        position: KeywordPosition,
        destinationTemplate: String,
        priority: Int? = keywordSearchDefaultPriority
    ) -> Rule? {
        guard keywordSearchValidationError(
                  engine: engine,
                  keyword: keyword,
                  position: position,
                  destinationTemplate: destinationTemplate
              ) == nil,
              let pattern = engine.keywordAddressBarPattern(keyword: keyword, position: position),
              let replacement = searchEngineReplacement(from: destinationTemplate)
        else { return nil }
        return Rule(
            pattern: pattern,
            replacement: replacement,
            excludePattern: nil,
            isEnabled: true,
            isDocumentOnly: true,
            priority: priority
        )
    }

    /// Serialized `${decode:1}` and Safari address-bar search redirect rules for `background.js`
    /// (`tabs.onUpdated` -> `tabs.update`). For searches this avoids Safari's DNR bug where
    /// redirecting Safari's default search engine via DNR breaks the address bar
    /// after the first search ("A problem repeatedly occurred").
    public static func safariAddressBarRedirectEntries(
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> [[String: Any]] {
        safariAddressBarRedirectEntries(from: rules(groupIdentifier: groupIdentifier))
    }

    public static func safariAddressBarRedirectEntries(from rules: [Rule]) -> [[String: Any]] {
        let ordered = rules.enumerated().sorted { lhs, rhs in
            let lp = lhs.element.effectivePriority
            let rp = rhs.element.effectivePriority
            return lp != rp ? lp > rp : lhs.offset < rhs.offset
        }.map(\.element)

        return ordered.compactMap { rule in
            // The DNR compiler rejects syntax JavaScript lacks, such as `(?i)`, that the address-bar one lets through.
            let parse = rule.isSafariAddressBarSearchRedirect ? parsedSafariAddressBarRegexFilters : parsedRegexFilters
            guard rule.isEnabled,
                  rule.runsInBackground,
                  let parsed = parse(rule.pattern),
                  !parsed.filters.isEmpty
            else { return nil }
            let replacement = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !replacement.isEmpty else { return nil }
            var excludePatterns: [String] = []
            if let rawExclude = rule.normalizedExcludePattern {
                guard let parsedExclude = parse(rawExclude) else { return nil }
                excludePatterns = parsedExclude.filters
            }
            return [
                "patterns": parsed.filters,
                "isCaseSensitive": parsed.isCaseSensitive,
                "replacement": replacement,
                "excludePatterns": excludePatterns,
                "priority": rule.effectivePriority,
            ]
        }
    }

    /// Parses a raw regex or slash-delimited `/pattern/flags` literal into one or more
    /// Safari WebKit `URLFilterParser`-compatible DNR `regexFilter` strings and a
    /// case-sensitivity flag. Expands shorthand classes (`\d`, `\w`, `\s`), bounded
    /// repetitions (`{m,n}`), trailing `\b`, and finite alternations (`|`) so rules
    /// compile cleanly in Safari's DNR engine.
    public static func parsedRegexFilters(from rawPattern: String) -> (filters: [String], isCaseSensitive: Bool)? {
        guard case let .success(result) = compileSafariDNRRegex(from: rawPattern) else { return nil }
        return result
    }

    /// Rewrites `$1`..`$N` capture references into DNR `regexSubstitution` `\1`..`\N` syntax.
    public static func normalizedSubstitution(from rawReplacement: String) -> String? {
        let trimmed = rawReplacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return rewriteDollarCaptureGroups(trimmed)
    }

    /// Returns a user-facing validation error message, or nil when valid.
    public static func validationError(
        pattern: String,
        replacement: String,
        excludePattern: String? = nil,
        isDocumentOnly: Bool = true
    ) -> String? {
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty else { return String(localized: "Enter a regular expression pattern.") }
        let useSafariSearchCompiler = isDocumentOnly && isSafariAddressBarSearchPattern(trimmedPattern)
        if useSafariSearchCompiler {
            if case let .failure(error) = compileSafariAddressBarRegex(from: trimmedPattern, isExclude: false) {
                return error.message
            }
        } else if case let .failure(error) = compileSafariDNRRegex(from: trimmedPattern, isExclude: false) {
            return error.message
        }
        guard !trimmedReplacement.isEmpty else { return String(localized: "Enter a destination URL.") }
        if usesDecodedCapture(trimmedReplacement) {
            let rest = trimmedReplacement.replacingOccurrences(of: #"\$\{decode:[1-9][0-9]?\}"#, with: "", options: .regularExpression)
            guard !usesDecodedCapture(rest) else { return String(localized: "Enter a destination URL.") }
            guard isDocumentOnly else { return String(localized: "Turn on Pages only to use ${decode:1}.") }
        }
        let trimmedExclude = excludePattern?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedExclude.isEmpty {
            let result = useSafariSearchCompiler
                ? compileSafariAddressBarRegex(from: trimmedExclude, isExclude: true)
                : compileSafariDNRRegex(from: trimmedExclude, isExclude: true)
            if case let .failure(error) = result {
                return error.message
            }
        }
        return nil
    }

    static func parsedSafariAddressBarRegexFilters(from rawPattern: String) -> (filters: [String], isCaseSensitive: Bool)? {
        guard case let .success(result) = compileSafariAddressBarRegex(from: rawPattern) else { return nil }
        return result
    }

    private static func compileSafariAddressBarRegex(
        from rawPattern: String,
        isExclude: Bool = false
    ) -> Result<(filters: [String], isCaseSensitive: Bool), CompileFailure> {
        let invalidMessage: String.LocalizationValue = isExclude ? "Invalid exclude regular expression." : "Invalid regular expression."
        guard rawPattern.utf8.count <= maxPatternLength else {
            return .failure(CompileFailure(message: "Safari redirects only support patterns up to \(maxPatternLength) characters."))
        }
        guard let unwrapped = unwrapRegexLiteral(from: rawPattern) else {
            return .failure(CompileFailure(message: invalidMessage))
        }
        if containsUnsupportedLookaround(unwrapped.body) {
            return .failure(CompileFailure(
                message: isExclude
                    ? "Safari redirects do not support lookaheads or lookbehinds."
                    : "Safari redirects do not support lookaheads or lookbehinds. Use the exclude pattern field instead."
            ))
        }
        guard unwrapped.body.allSatisfy(\.isASCII) else {
            return .failure(CompileFailure(message: "Safari redirects only support ASCII characters in patterns."))
        }
        guard let branches = splitTopLevelAlternations(unwrapped.body),
              !branches.isEmpty,
              branches.count <= maxExpandedBranches,
              branches.allSatisfy({ !$0.isEmpty && (try? NSRegularExpression(pattern: $0)) != nil })
        else {
            return .failure(CompileFailure(message: invalidMessage))
        }
        var seen = Set<String>()
        return .success((branches.filter { seen.insert($0).inserted }, unwrapped.isCaseSensitive))
    }

    /// Splits top-level `|` alternations so each branch keeps capture group `$1`
    /// independently when executed via JavaScript `RegExp` in `background.js`.
    private static func splitTopLevelAlternations(_ pattern: String) -> [String]? {
        var branches: [String] = []
        var current = ""
        var escaped = false
        var inCharClass = false
        var classStart = 0
        var parenDepth = 0
        let chars = Array(pattern)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                current.append(ch)
                escaped = true
            } else if inCharClass {
                current.append(ch)
                if ch == "]" && i > classStart {
                    inCharClass = false
                }
            } else if ch == "[" {
                inCharClass = true
                classStart = (i + 1 < chars.count && chars[i + 1] == "^") ? i + 2 : i + 1
                current.append(ch)
            } else if ch == "(" {
                parenDepth += 1
                current.append(ch)
            } else if ch == ")" {
                guard parenDepth > 0 else { return nil }
                parenDepth -= 1
                current.append(ch)
            } else if ch == "|" && parenDepth == 0 {
                branches.append(current)
                current = ""
            } else {
                current.append(ch)
            }
            i += 1
        }
        guard !escaped, !inCharClass, parenDepth == 0 else { return nil }
        branches.append(current)
        return branches
    }

    private struct CompileFailure: Error {
        let message: String

        init(message: String.LocalizationValue) {
            self.message = String(localized: message)
        }
    }

    private static let maxExpandedBranches = 32
    private static let maxBoundedRepetition = 16
    static let maxPatternLength = 4_096
    private static let maxLoweredFilterLength = 4_096

    private static func compileSafariDNRRegex(
        from rawPattern: String,
        isExclude: Bool = false
    ) -> Result<(filters: [String], isCaseSensitive: Bool), CompileFailure> {
        let invalidMessage: String.LocalizationValue = isExclude ? "Invalid exclude regular expression." : "Invalid regular expression."
        guard rawPattern.utf8.count <= maxPatternLength else {
            return .failure(CompileFailure(message: "Safari redirects only support patterns up to \(maxPatternLength) characters."))
        }
        guard let unwrapped = unwrapRegexLiteral(from: rawPattern) else {
            return .failure(CompileFailure(message: invalidMessage))
        }
        if containsUnsupportedLookaround(unwrapped.body) {
            return .failure(CompileFailure(
                message: isExclude
                    ? "Safari redirects do not support lookaheads or lookbehinds."
                    : "Safari redirects do not support lookaheads or lookbehinds. Use the exclude pattern field instead."
            ))
        }
        guard unwrapped.body.allSatisfy(\.isASCII) else {
            return .failure(CompileFailure(message: "Safari redirects only support ASCII characters in patterns."))
        }
        switch SafariDNRRegexLowerer.lower(
            unwrapped.body,
            maxBranches: maxExpandedBranches,
            maxRepetition: maxBoundedRepetition,
            maxLength: maxLoweredFilterLength
        ) {
        case let .success(filters):
            guard !filters.isEmpty,
                  filters.allSatisfy({ $0.utf8.count <= maxLoweredFilterLength && (try? NSRegularExpression(pattern: $0)) != nil })
            else {
                return .failure(CompileFailure(message: invalidMessage))
            }
            return .success((filters, unwrapped.isCaseSensitive))
        case let .failure(failure):
            return .failure(failure)
        }
    }

    private static func unwrapRegexLiteral(from rawPattern: String) -> (body: String, isCaseSensitive: Bool)? {
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var body = trimmed
        var isCaseSensitive = false
        if trimmed.hasPrefix("/"), trimmed.count > 2,
           let closing = lastUnescapedSlash(in: trimmed), closing > trimmed.startIndex {
            let flags = trimmed[trimmed.index(after: closing)...]
            if flags.allSatisfy({ "dgimsuvy".contains($0) }) {
                let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closing])
                body = unescapeSeparator(inner, separator: "/")
                isCaseSensitive = !flags.contains("i")
            }
        }
        guard !body.isEmpty else { return nil }
        return (body, isCaseSensitive)
    }

    /// Safari DNR uses a linear-time regex engine (RE2) that rejects lookahead and lookbehind assertions.
    static func containsUnsupportedLookaround(_ pattern: String) -> Bool {
        let chars = Array(pattern)
        var i = 0, inCharClass = false, classStart = 0, escaped = false
        while i < chars.count {
            let ch = chars[i]
            if escaped { escaped = false }
            else if ch == "\\" { escaped = true }
            else if inCharClass { if ch == "]" && i > classStart { inCharClass = false } }
            else if ch == "[" {
                inCharClass = true
                classStart = (i + 1 < chars.count && chars[i + 1] == "^") ? i + 2 : i + 1
            } else if ch == "(", i + 2 < chars.count, chars[i + 1] == "?" {
                let next = chars[i + 2]
                if next == "=" || next == "!" { return true }
                if next == "<", i + 3 < chars.count, chars[i + 3] == "=" || chars[i + 3] == "!" { return true }
            }
            i += 1
        }
        return false
    }

    public static func migratedRule(_ rule: Rule) -> Rule {
        var migrated = rule
        if rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines) == googleSearchPattern,
           rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines) == "$1&udm=14",
           rule.normalizedExcludePattern == legacyGoogleSearchExcludePattern {
            migrated.excludePattern = googleSearchExcludePattern
        }
        return migrated
    }

    public static func rules(groupIdentifier: String = GroupIdentifier.shared.value) -> [Rule] {
        guard let data = UserDefaults(suiteName: groupIdentifier)?.data(forKey: storageKey),
              let rules = try? JSONDecoder().decode([Rule].self, from: data)
        else { return [] }
        return rules.map(migratedRule)
    }

    public static func setRules(_ rules: [Rule], groupIdentifier: String = GroupIdentifier.shared.value) {
        guard let defaults = UserDefaults(suiteName: groupIdentifier) else { return }
        if rules.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: storageKey)
        }
        NotificationCenter.default.post(name: .regexRedirectRulesDidChange, object: groupIdentifier)
    }

    static func rewriteDollarCaptureGroups(_ text: String) -> String {
        var substitution = ""
        substitution.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "$" {
                let digitsStart = text.index(after: index)
                var digitsEnd = digitsStart
                while digitsEnd < text.endIndex, text[digitsEnd].isASCII, text[digitsEnd].isNumber {
                    digitsEnd = text.index(after: digitsEnd)
                }
                if digitsEnd > digitsStart {
                    substitution.append("\\")
                    substitution.append(contentsOf: text[digitsStart..<digitsEnd])
                    index = digitsEnd
                    continue
                }
            }
            substitution.append(text[index])
            index = text.index(after: index)
        }
        return substitution
    }

    private static func lastUnescapedSlash(in text: String) -> String.Index? {
        var candidate: String.Index? = nil
        var index = text.index(after: text.startIndex)
        var backslashes = 0
        while index < text.endIndex {
            let char = text[index]
            if char == "/" && backslashes % 2 == 0 {
                candidate = index
            }
            backslashes = char == "\\" ? backslashes + 1 : 0
            index = text.index(after: index)
        }
        return candidate
    }

    /// Drops one backslash before each backslash-escaped `separator`.
    static func unescapeSeparator(_ text: String, separator: Character) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var backslashes = 0
        for char in text {
            if char == separator {
                if backslashes % 2 == 1 { _ = out.popLast() }
                backslashes = 0
            } else {
                backslashes = char == "\\" ? backslashes + 1 : 0
            }
            out.append(char)
        }
        return out
    }

    /// Lowers user-authored regex patterns into one or more Safari WebKit
    /// `URLFilterParser`-compatible `regexFilter` strings by expanding shorthand
    /// character classes (`\d`, `\w`, `\s`), bounded repetitions (`{m,n}`),
    /// trailing `\b`, and finite alternations (`|`).
    private enum SafariDNRRegexLowerer {
        enum Quantifier {
            case simple(String)
            case bounded(min: Int, max: Int?, lazy: Bool)
        }

        indirect enum Node {
            case raw(String)
            case group(capturing: Bool, branches: [[Node]])
            case quantified(Node, Quantifier)
            case trailingWordBoundary

            var containsCaptureGroup: Bool {
                switch self {
                case .raw, .trailingWordBoundary: return false
                case let .group(capturing, branches): return capturing || branches.contains { $0.contains(where: \.containsCaptureGroup) }
                case let .quantified(inner, _): return inner.containsCaptureGroup
                }
            }
        }

        private static func tooManyBranches(_ maxBranches: Int) -> CompileFailure {
            CompileFailure(message: "Pattern expands into too many Safari redirect rules (maximum \(maxBranches) alternatives).")
        }

        private static func tooLong(_ maxLength: Int) -> CompileFailure {
            CompileFailure(message: "Pattern expands into a Safari redirect rule that is too long (maximum \(maxLength) characters).")
        }

        static func lower(
            _ pattern: String,
            maxBranches: Int,
            maxRepetition: Int,
            maxLength: Int
        ) -> Result<[String], CompileFailure> {
            var parser = Parser(chars: Array(pattern), maxRepetition: maxRepetition)
            do {
                let branches = try parser.parseBranches(isTopLevel: true)
                guard parser.index == parser.chars.count else {
                    return .failure(CompileFailure(message: "Invalid regular expression."))
                }
                let expanded = try expandBranches(branches, maxBranches: maxBranches, maxLength: maxLength)
                var seen = Set<String>()
                return .success(expanded.filter { !$0.isEmpty && seen.insert($0).inserted })
            } catch let failure as CompileFailure {
                return .failure(failure)
            } catch {
                return .failure(CompileFailure(message: "Invalid regular expression."))
            }
        }

        private static func expandBranches(_ branches: [[Node]], maxBranches: Int, maxLength: Int) throws -> [String] {
            var options: [String] = []
            for branch in branches {
                let expanded = try expandSequence(branch, maxBranches: maxBranches, maxLength: maxLength)
                guard options.count + expanded.count <= maxBranches else { throw tooManyBranches(maxBranches) }
                options.append(contentsOf: expanded)
            }
            return options
        }

        private static func expandSequence(_ nodes: [Node], maxBranches: Int, maxLength: Int) throws -> [String] {
            var results = [""]
            for node in nodes {
                let options = try expandNode(node, maxBranches: maxBranches, maxLength: maxLength)
                var next: [String] = []
                next.reserveCapacity(min(results.count * options.count, maxBranches))
                for prefix in results {
                    for suffix in options {
                        guard next.count < maxBranches else { throw tooManyBranches(maxBranches) }
                        guard prefix.utf8.count + suffix.utf8.count <= maxLength else { throw tooLong(maxLength) }
                        next.append(prefix + suffix)
                    }
                }
                results = next
            }
            return results
        }

        private static func expandNode(_ node: Node, maxBranches: Int, maxLength: Int) throws -> [String] {
            switch node {
            case let .raw(text):
                guard text.utf8.count <= maxLength else { throw tooLong(maxLength) }
                return [text]
            case .trailingWordBoundary:
                return ["(?:[^A-Za-z0-9_].*)?$"]
            case let .group(capturing, branches):
                let options = try expandBranches(branches, maxBranches: maxBranches, maxLength: maxLength)
                if capturing {
                    return try options.map {
                        guard $0.utf8.count + 2 <= maxLength else { throw tooLong(maxLength) }
                        return "(\($0))"
                    }
                }
                if options.count == 1 {
                    guard options[0].utf8.count + 4 <= maxLength else { throw tooLong(maxLength) }
                    return ["(?:\(options[0]))"]
                }
                return options
            case let .quantified(inner, quantifier):
                switch quantifier {
                case let .simple(q):
                    if case let .group(capturing, branches) = inner {
                        let options = try expandBranches(branches, maxBranches: maxBranches, maxLength: maxLength)
                        if options.count == 1 {
                            let wrapped = capturing ? "(\(options[0]))\(q)" : "(?:\(options[0]))\(q)"
                            guard wrapped.utf8.count <= maxLength else { throw tooLong(maxLength) }
                            return [wrapped]
                        }
                        if q == "?" || q == "??" {
                            guard options.count + 1 <= maxBranches else { throw tooManyBranches(maxBranches) }
                            if capturing {
                                return try ["()"] + options.map {
                                    guard $0.utf8.count + 2 <= maxLength else { throw tooLong(maxLength) }
                                    return "(\($0))"
                                }
                            }
                            return [""] + options
                        }
                        throw CompileFailure(message: "Safari redirects do not support repeating alternations (such as (a|b)+ or (a|b)*).")
                    }
                    let options = try expandNode(inner, maxBranches: maxBranches, maxLength: maxLength)
                    if options.count == 1 {
                        guard options[0].utf8.count + q.utf8.count <= maxLength else { throw tooLong(maxLength) }
                        return ["\(options[0])\(q)"]
                    }
                    if q == "?" || q == "??" {
                        guard options.count + 1 <= maxBranches else { throw tooManyBranches(maxBranches) }
                        return [""] + options
                    }
                    throw CompileFailure(message: "Safari redirects do not support repeating alternations (such as (a|b)+ or (a|b)*).")
                case let .bounded(minCount, maxCount, lazy):
                    guard !inner.containsCaptureGroup else {
                        throw CompileFailure(message: "Safari redirects do not support {m,n} repetition on capturing groups.")
                    }
                    var sequence = Array(repeating: inner, count: minCount)
                    if let maxCount {
                        if maxCount > minCount {
                            sequence.append(contentsOf: Array(repeating: .quantified(inner, .simple(lazy ? "??" : "?")), count: maxCount - minCount))
                        }
                    } else {
                        sequence.append(.quantified(inner, .simple(lazy ? "*?" : "*")))
                    }
                    return try expandSequence(sequence, maxBranches: maxBranches, maxLength: maxLength)
                }
            }
        }

        private struct Parser {
            private static let maxGroupDepth = 32
            let chars: [Character]
            let maxRepetition: Int
            var index = 0
            var groupDepth = 0

            mutating func parseBranches(isTopLevel: Bool) throws -> [[Node]] {
                var branches: [[Node]] = []
                while true {
                    branches.append(try parseSequence(isTopLevel: isTopLevel))
                    guard index < chars.count, chars[index] == "|" else { break }
                    index += 1
                }
                return branches
            }

            private mutating func parseSequence(isTopLevel: Bool) throws -> [Node] {
                var nodes: [Node] = []
                let branchStart = index
                while index < chars.count {
                    let ch = chars[index]
                    if ch == "|" || ch == ")" { break }
                    let atom: Node
                    switch ch {
                    case "^":
                        guard isTopLevel && index == branchStart else {
                            throw CompileFailure(message: "Safari redirects only allow ^ at the start of a pattern.")
                        }
                        index += 1; atom = .raw("^")
                    case "$":
                        guard isTopLevel && (index + 1 >= chars.count || chars[index + 1] == "|") else {
                            throw CompileFailure(message: "Safari redirects only allow $ at the end of a pattern.")
                        }
                        index += 1; atom = .raw("$")
                    case "(": atom = try parseGroup()
                    case "[": atom = try parseCharClass()
                    case "\\": atom = try parseEscape(isTopLevel: isTopLevel)
                    case "?", "*", "+": throw CompileFailure(message: "Invalid regular expression.")
                    default: index += 1; atom = .raw(String(ch))
                    }
                    if let quantifier = try parseOptionalQuantifier() {
                        if case .trailingWordBoundary = atom { throw CompileFailure(message: "Invalid regular expression.") }
                        nodes.append(.quantified(atom, quantifier))
                    } else {
                        nodes.append(atom)
                    }
                }
                return nodes
            }

            private mutating func parseGroup() throws -> Node {
                guard groupDepth < Self.maxGroupDepth else {
                    throw CompileFailure(message: "Safari redirects only support groups nested up to \(Self.maxGroupDepth) levels deep.")
                }
                groupDepth += 1
                defer { groupDepth -= 1 }
                index += 1
                var capturing = true
                if index < chars.count && chars[index] == "?" {
                    guard index + 1 < chars.count && chars[index + 1] == ":" else {
                        throw CompileFailure(message: "Safari redirects do not support inline regex flags or named groups.")
                    }
                    capturing = false; index += 2
                }
                let branches = try parseBranches(isTopLevel: false)
                guard index < chars.count && chars[index] == ")" else {
                    throw CompileFailure(message: "Invalid regular expression.")
                }
                index += 1
                return .group(capturing: capturing, branches: branches)
            }

            private mutating func parseCharClass() throws -> Node {
                var out = "["
                index += 1
                if index < chars.count && chars[index] == "^" { out.append("^"); index += 1 }
                let contentStart = index
                while index < chars.count {
                    let ch = chars[index]
                    if ch == "]" && index > contentStart { out.append("]"); index += 1; return .raw(out) }
                    if ch == "\\" {
                        guard index + 1 < chars.count else { throw CompileFailure(message: "Invalid regular expression.") }
                        let esc = chars[index + 1]; index += 2
                        switch esc {
                        case "d": out.append("0-9")
                        case "w": out.append("A-Za-z0-9_")
                        case "s": out.append(" \\t\\r\\n")
                        case "D", "W", "S": throw CompileFailure(message: "Safari redirects do not support \\\(String(esc)) inside character classes.")
                        default: out.append("\\"); out.append(esc)
                        }
                    } else { out.append(ch); index += 1 }
                }
                throw CompileFailure(message: "Invalid regular expression.")
            }

            private mutating func parseEscape(isTopLevel: Bool) throws -> Node {
                guard index + 1 < chars.count else { throw CompileFailure(message: "Invalid regular expression.") }
                let esc = chars[index + 1]; index += 2
                switch esc {
                case "d": return .raw("[0-9]")
                case "D": return .raw("[^0-9]")
                case "w": return .raw("[A-Za-z0-9_]")
                case "W": return .raw("[^A-Za-z0-9_]")
                case "s": return .raw("[ \\t\\r\\n]")
                case "S": return .raw("[^ \\t\\r\\n]")
                case "b":
                    if isTopLevel && (index >= chars.count || chars[index] == "|") { return .trailingWordBoundary }
                    throw CompileFailure(message: "Safari redirects do not support word boundary assertions (\\b). Use [/?#] or end-of-URL anchors instead.")
                case "B": throw CompileFailure(message: "Safari redirects do not support word boundary assertions (\\B).")
                default: return .raw("\\\(esc)")
                }
            }

            private mutating func readDigits() -> String {
                var digits = ""
                while index < chars.count && chars[index].isASCII && chars[index].isNumber {
                    digits.append(chars[index]); index += 1
                }
                return digits
            }

            private mutating func parseOptionalQuantifier() throws -> Quantifier? {
                guard index < chars.count else { return nil }
                let ch = chars[index]
                if ch == "?" || ch == "*" || ch == "+" {
                    index += 1
                    if index < chars.count && chars[index] == "?" { index += 1; return .simple("\(ch)?") }
                    return .simple(String(ch))
                }
                guard ch == "{" else { return nil }
                let saved = index; index += 1
                guard let minVal = Int(readDigits()) else { index = saved; return nil }
                var maxVal: Int? = minVal
                if index < chars.count && chars[index] == "," {
                    index += 1
                    let maxDigits = readDigits()
                    if maxDigits.isEmpty { maxVal = nil }
                    else if let parsed = Int(maxDigits) { maxVal = parsed }
                    else { index = saved; return nil }
                }
                guard index < chars.count && chars[index] == "}" else { index = saved; return nil }
                index += 1
                var lazy = false
                if index < chars.count && chars[index] == "?" { lazy = true; index += 1 }
                if let maxVal, maxVal < minVal { throw CompileFailure(message: "Invalid regular expression.") }
                if minVal > maxRepetition || (maxVal ?? minVal) > maxRepetition {
                    throw CompileFailure(message: "Safari redirects only support {m,n} counts up to \(maxRepetition).")
                }
                return .bounded(min: minVal, max: maxVal, lazy: lazy)
            }
        }
    }
}

public extension Notification.Name {
    static let regexRedirectRulesDidChange = Notification.Name("wBlock.regexRedirectRulesDidChange")
}
