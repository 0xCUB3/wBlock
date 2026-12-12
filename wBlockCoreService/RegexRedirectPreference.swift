import Foundation

/// User-defined regex URL redirects compiled into Safari DNR `regexSubstitution` rules (#1176).
public enum RegexRedirectPreference {
    public static let storageKey = "regexRedirectRules"

    public struct Rule: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var pattern: String
        public var replacement: String
        /// Optional regex for URLs that should not be redirected (compiled to a higher-priority DNR `allow` rule).
        public var excludePattern: String?
        public var isEnabled: Bool
        /// True limits matching to top-level navigations (`main_frame`); false matches all request types.
        public var isDocumentOnly: Bool

        public init(
            id: UUID = UUID(),
            pattern: String,
            replacement: String,
            excludePattern: String? = nil,
            isEnabled: Bool = true,
            isDocumentOnly: Bool = true
        ) {
            self.id = id
            self.pattern = pattern
            self.replacement = replacement
            let trimmedExclude = excludePattern?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.excludePattern = trimmedExclude?.isEmpty == false ? trimmedExclude : nil
            self.isEnabled = isEnabled
            self.isDocumentOnly = isDocumentOnly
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
        }

        /// True for rules targeting Safari's default address-bar search URLs.
        /// Safari's DNR `main_frame` redirect breaks the address bar after the
        /// first search ("A problem repeatedly occurred"), so these run via
        /// `tabs.onUpdated` -> `tabs.update` in `background.js` instead.
        public var isSafariAddressBarSearchRedirect: Bool {
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            return isDocumentOnly && SafariSearchEngine.allCases.contains { $0.addressBarPattern == trimmed }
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
        Preset(
            id: "google-web-udm14",
            title: "Google Web Search",
            subtitle: "Opens Google searches in the Web tab without AI Overviews.",
            rule: Rule(
                pattern: googleSearchPattern,
                replacement: "$1&udm=14",
                excludePattern: googleSearchExcludePattern,
                isEnabled: true,
                isDocumentOnly: true
            )
        ),
        Preset(
            id: "google-forums-udm18",
            title: "Google Forums Search",
            subtitle: "Opens Google searches in the Forums tab.",
            rule: Rule(
                pattern: googleSearchPattern,
                replacement: "$1&udm=18",
                excludePattern: googleSearchExcludePattern,
                isEnabled: true,
                isDocumentOnly: true
            )
        ),
        Preset(
            id: "google-verbatim-tbs",
            title: "Google Verbatim Search",
            subtitle: "Opens Google searches in Verbatim mode for exact results.",
            rule: Rule(
                pattern: googleSearchPattern,
                replacement: "$1&tbs=li:1",
                excludePattern: googleVerbatimExcludePattern,
                isEnabled: true,
                isDocumentOnly: true
            )
        ),
        Preset(
            id: "google-ai-mode-udm50",
            title: "Google AI Mode",
            subtitle: "Opens Google searches in AI Mode.",
            rule: Rule(
                pattern: googleSearchPattern,
                replacement: "$1&udm=50",
                excludePattern: googleSearchExcludePattern,
                isEnabled: true,
                isDocumentOnly: true
            )
        ),
        Preset(
            id: "youtube-shorts-to-watch",
            title: "YouTube Shorts as Videos",
            subtitle: "Opens YouTube Shorts in the standard video player.",
            rule: Rule(
                pattern: #"^https?://(?:www\.|m\.)?youtube\.com/shorts/([A-Za-z0-9_-]+)(?:[?#](.*))?$"#,
                replacement: "https://www.youtube.com/watch?v=$1",
                excludePattern: nil,
                isEnabled: true,
                isDocumentOnly: true
            )
        ),
        Preset(
            id: "old-reddit",
            title: "Old Reddit",
            subtitle: "Redirects reddit.com links to old.reddit.com.",
            rule: Rule(
                pattern: #"^https?://(?:www\.)?reddit\.com/(.*)$"#,
                replacement: "https://old.reddit.com/$1",
                excludePattern: #"^https?://(?:www\.)?reddit\.com/(?:media|poll|gallery|accounts|login|register|verification|api|rpan)(?:[/?#].*)?$"#,
                isEnabled: true,
                isDocumentOnly: true
            )
        ),
        Preset(
            id: "desktop-wikipedia",
            title: "Desktop Wikipedia",
            subtitle: "Redirects mobile Wikipedia links to the desktop site.",
            rule: Rule(
                pattern: #"^https?://([a-z0-9-]+)\.m\.wikipedia\.org/(.*)$"#,
                replacement: "https://$1.wikipedia.org/$2",
                excludePattern: nil,
                isEnabled: true,
                isDocumentOnly: true
            )
        ),
    ]

    /// Built-in Safari default search engines that can be redirected from the
    /// address bar via Safari's engine-specific query parameters while leaving
    /// direct visits to the engine's website untouched.
    public enum SafariSearchEngine: String, CaseIterable, Identifiable, Sendable {
        case google
        case duckduckgo
        case bing
        case yahoo
        case ecosia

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

        /// Regex matching Safari address-bar searches on macOS, iOS, and iPadOS
        /// without matching direct visits or on-site searches. Capture group 1
        /// (`$1`) holds the URL-encoded query.
        public var addressBarPattern: String {
            switch self {
            case .google:
                return Self.addressBarQueryPattern(
                    prefix: #"^https?://www\.google\.(?:com|cn|com\.hk)/search\?"#,
                    queryParam: "q",
                    marker: "client=safari"
                )
            case .duckduckgo:
                return Self.addressBarQueryPattern(
                    prefix: #"^https?://duckduckgo\.com/\?"#,
                    queryParam: "q",
                    marker: #"t=(?:iphone|ipad|osx)"#
                )
            case .bing:
                return Self.addressBarQueryPattern(
                    prefix: #"^https?://www\.bing\.com/search\?"#,
                    queryParam: "q",
                    marker: #"form=(?:APIPH1|APIPA1|APMCS1)"#
                )
            case .yahoo:
                return Self.addressBarQueryPattern(
                    prefix: #"^https?://(?:[a-z0-9-]+\.)?search\.yahoo\.(?:com|co\.jp)/search\?"#,
                    queryParam: "p",
                    marker: #"fr=(?:iphone|ipad|aaplw|applep1|applpd|appsfch2)"#
                )
            case .ecosia:
                return Self.addressBarQueryPattern(
                    prefix: #"^https?://www\.ecosia\.org/search\?"#,
                    queryParam: "q",
                    marker: #"tts=st_asaf_(?:iphone|ipad|macos)"#
                )
            }
        }

        private static func addressBarQueryPattern(prefix: String, queryParam: String, marker: String) -> String {
            "\(prefix)(?:.*&)?\(marker)&(?:.*&)?\(queryParam)=([^&]+)(?:&.*)?$|\(prefix)(?:.*&)?\(queryParam)=([^&]+)&(?:.*&)?\(marker)(?:&.*)?$"
        }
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

    public static let searchEngineTemplates: [SearchEngineTemplate] = [
        SearchEngineTemplate(id: "kagi", title: "Kagi", urlTemplate: "https://kagi.com/search?q=%s"),
        SearchEngineTemplate(id: "brave", title: "Brave Search", urlTemplate: "https://search.brave.com/search?q=%s"),
        SearchEngineTemplate(id: "startpage", title: "Startpage", urlTemplate: "https://www.startpage.com/sp/search?query=%s"),
        SearchEngineTemplate(id: "qwant", title: "Qwant", urlTemplate: "https://www.qwant.com/?q=%s"),
    ]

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
        let trimmed = destinationTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter a search URL." }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return "Enter a valid search URL."
        }
        guard let replacement = searchEngineReplacement(from: trimmed) else {
            return "Include %s where the search query goes (for example, https://example.com/search?q=%s)."
        }
        let sampleURL = replacement.replacingOccurrences(of: "$1", with: "test")
        guard sampleURL.allSatisfy(\.isASCII),
              let components = URLComponents(string: sampleURL),
              let scheme = components.scheme?.lowercased()
        else {
            return "Enter a valid search URL."
        }
        guard scheme == "http" || scheme == "https" else {
            return "Enter an http:// or https:// search URL."
        }
        guard let host = components.host, !host.isEmpty else {
            return "Enter a valid search URL."
        }
        if let parsed = parsedRegexFilters(from: engine.addressBarPattern) {
            let options: NSRegularExpression.Options = parsed.isCaseSensitive ? [] : [.caseInsensitive]
            let range = NSRange(sampleURL.startIndex..., in: sampleURL)
            let loops = parsed.filters.contains { filter in
                guard let regex = try? NSRegularExpression(pattern: filter, options: options) else { return false }
                return regex.firstMatch(in: sampleURL, range: range) != nil
            }
            if loops {
                return "Destination URL matches the same Safari search rule and would loop."
            }
        }
        return validationError(pattern: engine.addressBarPattern, replacement: replacement)
    }

    /// Builds a document-only `Rule` that redirects Safari address-bar searches
    /// for `engine` to `destinationTemplate` before the request leaves Safari.
    public static func makeSearchEngineRule(
        engine: SafariSearchEngine,
        destinationTemplate: String
    ) -> Rule? {
        guard searchEngineValidationError(engine: engine, destinationTemplate: destinationTemplate) == nil,
              let replacement = searchEngineReplacement(from: destinationTemplate)
        else { return nil }
        return Rule(
            pattern: engine.addressBarPattern,
            replacement: replacement,
            excludePattern: nil,
            isEnabled: true,
            isDocumentOnly: true
        )
    }

    /// Serialized Safari address-bar search redirect rules for `background.js`
    /// (`tabs.onUpdated` -> `tabs.update`), avoiding Safari's DNR bug where
    /// redirecting Safari's default search engine via DNR breaks the address bar
    /// after the first search ("A problem repeatedly occurred").
    public static func safariAddressBarRedirectEntries(
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> [[String: Any]] {
        safariAddressBarRedirectEntries(from: rules(groupIdentifier: groupIdentifier))
    }

    public static func safariAddressBarRedirectEntries(from rules: [Rule]) -> [[String: Any]] {
        rules.compactMap { rule in
            guard rule.isEnabled,
                  rule.isSafariAddressBarSearchRedirect,
                  let parsed = parsedRegexFilters(from: rule.pattern),
                  !parsed.filters.isEmpty
            else { return nil }
            let replacement = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !replacement.isEmpty else { return nil }
            var excludePatterns: [String] = []
            if let rawExclude = rule.normalizedExcludePattern,
               let parsedExclude = parsedRegexFilters(from: rawExclude) {
                excludePatterns = parsedExclude.filters
            }
            return [
                "patterns": parsed.filters,
                "isCaseSensitive": parsed.isCaseSensitive,
                "replacement": replacement,
                "excludePatterns": excludePatterns,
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
        excludePattern: String? = nil
    ) -> String? {
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty else { return "Enter a regular expression pattern." }
        if case let .failure(error) = compileSafariDNRRegex(from: trimmedPattern, isExclude: false) {
            return error.message
        }
        guard !trimmedReplacement.isEmpty else { return "Enter a destination URL." }
        let trimmedExclude = excludePattern?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedExclude.isEmpty,
           case let .failure(error) = compileSafariDNRRegex(from: trimmedExclude, isExclude: true) {
            return error.message
        }
        return nil
    }

    private struct CompileFailure: Error {
        let message: String
    }

    private static let maxExpandedBranches = 32
    private static let maxBoundedRepetition = 16

    private static func compileSafariDNRRegex(
        from rawPattern: String,
        isExclude: Bool = false
    ) -> Result<(filters: [String], isCaseSensitive: Bool), CompileFailure> {
        let invalidMessage = isExclude ? "Invalid exclude regular expression." : "Invalid regular expression."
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
        guard (try? NSRegularExpression(pattern: unwrapped.body)) != nil else {
            return .failure(CompileFailure(message: invalidMessage))
        }
        switch SafariDNRRegexLowerer.lower(
            unwrapped.body,
            maxBranches: maxExpandedBranches,
            maxRepetition: maxBoundedRepetition
        ) {
        case let .success(filters):
            guard !filters.isEmpty,
                  filters.allSatisfy({ (try? NSRegularExpression(pattern: $0)) != nil })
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
                body = unescapeSlashes(inner)
                isCaseSensitive = !flags.contains("i")
            }
        }
        guard !body.isEmpty else { return nil }
        return (body, isCaseSensitive)
    }

    /// Safari DNR uses a linear-time regex engine (RE2) that rejects lookahead and lookbehind assertions.
    static func containsUnsupportedLookaround(_ pattern: String) -> Bool {
        let chars = Array(pattern)
        var index = 0
        var inCharClass = false
        var charClassContentStart = 0
        var escaped = false
        while index < chars.count {
            let char = chars[index]
            if escaped {
                escaped = false
                index += 1
                continue
            }
            if char == "\\" {
                escaped = true
                index += 1
                continue
            }
            if inCharClass {
                if char == "]" && index > charClassContentStart {
                    inCharClass = false
                }
                index += 1
                continue
            }
            if char == "[" {
                inCharClass = true
                charClassContentStart = index + 1
                if index + 1 < chars.count && chars[index + 1] == "^" {
                    charClassContentStart = index + 2
                }
                index += 1
                continue
            }
            if char == "(", index + 2 < chars.count, chars[index + 1] == "?" {
                let next = chars[index + 2]
                if next == "=" || next == "!" {
                    return true
                }
                if next == "<", index + 3 < chars.count,
                   chars[index + 3] == "=" || chars[index + 3] == "!" {
                    return true
                }
            }
            index += 1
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

    private static func unescapeSlashes(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var backslashes = 0
        for char in text {
            if char == "/" {
                if backslashes % 2 == 1 { _ = out.popLast() }
                backslashes = 0
            } else if char == "\\" {
                backslashes += 1
            } else {
                backslashes = 0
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
            case simple(String) // "?", "*", "+", "??", "*?", "+?"
            case bounded(min: Int, max: Int?, lazy: Bool)
        }

        indirect enum Node {
            case raw(String)
            case group(capturing: Bool, branches: [[Node]])
            case quantified(Node, Quantifier)
            case trailingWordBoundary

            var containsCaptureGroup: Bool {
                switch self {
                case .raw, .trailingWordBoundary:
                    return false
                case let .group(capturing, branches):
                    return capturing || branches.contains { $0.contains(where: \.containsCaptureGroup) }
                case let .quantified(inner, _):
                    return inner.containsCaptureGroup
                }
            }
        }

        static func lower(
            _ pattern: String,
            maxBranches: Int,
            maxRepetition: Int
        ) -> Result<[String], CompileFailure> {
            var parser = Parser(chars: Array(pattern), maxRepetition: maxRepetition)
            let branches: [[Node]]
            do {
                branches = try parser.parseBranches(isTopLevel: true)
                guard parser.index == parser.chars.count else {
                    return .failure(CompileFailure(message: "Invalid regular expression."))
                }
            } catch let failure as CompileFailure {
                return .failure(failure)
            } catch {
                return .failure(CompileFailure(message: "Invalid regular expression."))
            }

            var expanded: [String] = []
            do {
                for branch in branches {
                    let branchStrings = try expandSequence(branch, maxBranches: maxBranches)
                    if expanded.count + branchStrings.count > maxBranches {
                        return .failure(CompileFailure(
                            message: "Pattern expands into too many Safari redirect rules (maximum \(maxBranches) alternatives)."
                        ))
                    }
                    expanded.append(contentsOf: branchStrings)
                }
            } catch let failure as CompileFailure {
                return .failure(failure)
            } catch {
                return .failure(CompileFailure(message: "Invalid regular expression."))
            }

            // Preserve order while removing duplicates.
            var seen = Set<String>()
            let unique = expanded.filter { !$0.isEmpty && seen.insert($0).inserted }
            return .success(unique)
        }

        private static func expandSequence(_ nodes: [Node], maxBranches: Int) throws -> [String] {
            var results = [""]
            for node in nodes {
                let options = try expandNode(node, maxBranches: maxBranches)
                var next: [String] = []
                next.reserveCapacity(min(results.count * options.count, maxBranches))
                for prefix in results {
                    for suffix in options {
                        if next.count >= maxBranches {
                            throw CompileFailure(
                                message: "Pattern expands into too many Safari redirect rules (maximum \(maxBranches) alternatives)."
                            )
                        }
                        next.append(prefix + suffix)
                    }
                }
                results = next
            }
            return results
        }

        private static func expandNode(_ node: Node, maxBranches: Int) throws -> [String] {
            switch node {
            case let .raw(text):
                return [text]
            case .trailingWordBoundary:
                return ["(?:[^A-Za-z0-9_].*)?$"]
            case let .group(capturing, branches):
                var options: [String] = []
                for branch in branches {
                    let expanded = try expandSequence(branch, maxBranches: maxBranches)
                    if options.count + expanded.count > maxBranches {
                        throw CompileFailure(
                            message: "Pattern expands into too many Safari redirect rules (maximum \(maxBranches) alternatives)."
                        )
                    }
                    options.append(contentsOf: expanded)
                }
                if capturing {
                    return options.map { "(\($0))" }
                }
                if options.count == 1 {
                    return ["(?:\(options[0]))"]
                }
                return options
            case let .quantified(inner, quantifier):
                switch quantifier {
                case let .simple(q):
                    if case let .group(capturing, branches) = inner {
                        var options: [String] = []
                        for branch in branches {
                            let expanded = try expandSequence(branch, maxBranches: maxBranches)
                            if options.count + expanded.count > maxBranches {
                                throw CompileFailure(
                                    message: "Pattern expands into too many Safari redirect rules (maximum \(maxBranches) alternatives)."
                                )
                            }
                            options.append(contentsOf: expanded)
                        }
                        if options.count == 1 {
                            let wrapped = capturing ? "(\(options[0]))" : "(?:\(options[0]))"
                            return ["\(wrapped)\(q)"]
                        }
                        if q == "?" || q == "??" {
                            if options.count + 1 > maxBranches {
                                throw CompileFailure(
                                    message: "Pattern expands into too many Safari redirect rules (maximum \(maxBranches) alternatives)."
                                )
                            }
                            if capturing {
                                return ["()"] + options.map { "(\($0))" }
                            }
                            return [""] + options
                        }
                        throw CompileFailure(
                            message: "Safari redirects do not support repeating alternations (such as (a|b)+ or (a|b)*)."
                        )
                    }
                    let options = try expandNode(inner, maxBranches: maxBranches)
                    if options.count == 1 {
                        return ["\(options[0])\(q)"]
                    }
                    if q == "?" || q == "??" {
                        return [""] + options
                    }
                    throw CompileFailure(
                        message: "Safari redirects do not support repeating alternations (such as (a|b)+ or (a|b)*)."
                    )
                case let .bounded(minCount, maxCount, lazy):
                    guard !inner.containsCaptureGroup else {
                        throw CompileFailure(
                            message: "Safari redirects do not support {m,n} repetition on capturing groups."
                        )
                    }
                    let qOptional = lazy ? "??" : "?"
                    let qStar = lazy ? "*?" : "*"
                    var sequence: [Node] = Array(repeating: inner, count: minCount)
                    if let maxCount {
                        if maxCount > minCount {
                            sequence.append(contentsOf: Array(repeating: .quantified(inner, .simple(qOptional)), count: maxCount - minCount))
                        }
                    } else {
                        sequence.append(.quantified(inner, .simple(qStar)))
                    }
                    return try expandSequence(sequence, maxBranches: maxBranches)
                }
            }
        }

        private struct Parser {
            let chars: [Character]
            let maxRepetition: Int
            var index = 0

            mutating func parseBranches(isTopLevel: Bool) throws -> [[Node]] {
                var branches: [[Node]] = []
                while true {
                    let seq = try parseSequence(isTopLevel: isTopLevel)
                    branches.append(seq)
                    if index < chars.count && chars[index] == "|" {
                        index += 1
                        continue
                    }
                    break
                }
                return branches
            }

            private mutating func parseSequence(isTopLevel: Bool) throws -> [Node] {
                var nodes: [Node] = []
                let branchStart = index
                while index < chars.count {
                    let ch = chars[index]
                    if ch == "|" || ch == ")" {
                        break
                    }
                    let atomStart = index
                    let atom: Node
                    switch ch {
                    case "^":
                        guard isTopLevel && atomStart == branchStart else {
                            throw CompileFailure(message: "Safari redirects only allow ^ at the start of a pattern.")
                        }
                        index += 1
                        atom = .raw("^")
                    case "$":
                        let nextIsBranchEnd = index + 1 >= chars.count || chars[index + 1] == "|"
                        guard isTopLevel && nextIsBranchEnd else {
                            throw CompileFailure(message: "Safari redirects only allow $ at the end of a pattern.")
                        }
                        index += 1
                        atom = .raw("$")
                    case "(":
                        atom = try parseGroup()
                    case "[":
                        atom = try parseCharClass()
                    case "\\":
                        atom = try parseEscape(isTopLevel: isTopLevel)
                    case "?", "*", "+":
                        throw CompileFailure(message: "Invalid regular expression.")
                    default:
                        index += 1
                        atom = .raw(String(ch))
                    }

                    if let quantifier = try parseOptionalQuantifier() {
                        if case .trailingWordBoundary = atom {
                            throw CompileFailure(message: "Invalid regular expression.")
                        }
                        nodes.append(.quantified(atom, quantifier))
                    } else {
                        nodes.append(atom)
                    }
                }
                return nodes
            }

            private mutating func parseGroup() throws -> Node {
                index += 1 // consume '('
                var capturing = true
                if index < chars.count && chars[index] == "?" {
                    if index + 1 < chars.count && chars[index + 1] == ":" {
                        capturing = false
                        index += 2
                    } else {
                        throw CompileFailure(
                            message: "Safari redirects do not support inline regex flags or named groups."
                        )
                    }
                }
                let branches = try parseBranches(isTopLevel: false)
                guard index < chars.count && chars[index] == ")" else {
                    throw CompileFailure(message: "Invalid regular expression.")
                }
                index += 1 // consume ')'
                return .group(capturing: capturing, branches: branches)
            }

            private mutating func parseCharClass() throws -> Node {
                var out = "["
                index += 1 // consume '['
                if index < chars.count && chars[index] == "^" {
                    out.append("^")
                    index += 1
                }
                let contentStart = index
                while index < chars.count {
                    let ch = chars[index]
                    if ch == "]" && index > contentStart {
                        out.append("]")
                        index += 1
                        return .raw(out)
                    }
                    if ch == "\\" {
                        guard index + 1 < chars.count else {
                            throw CompileFailure(message: "Invalid regular expression.")
                        }
                        let escaped = chars[index + 1]
                        index += 2
                        switch escaped {
                        case "d": out.append("0-9")
                        case "w": out.append("A-Za-z0-9_")
                        case "s": out.append(" \\t\\r\\n")
                        case "D", "W", "S":
                            throw CompileFailure(
                                message: "Safari redirects do not support \\\(escaped) inside character classes."
                            )
                        default:
                            out.append("\\")
                            out.append(escaped)
                        }
                    } else {
                        out.append(ch)
                        index += 1
                    }
                }
                throw CompileFailure(message: "Invalid regular expression.")
            }

            private mutating func parseEscape(isTopLevel: Bool) throws -> Node {
                guard index + 1 < chars.count else {
                    throw CompileFailure(message: "Invalid regular expression.")
                }
                let escaped = chars[index + 1]
                index += 2
                switch escaped {
                case "d": return .raw("[0-9]")
                case "D": return .raw("[^0-9]")
                case "w": return .raw("[A-Za-z0-9_]")
                case "W": return .raw("[^A-Za-z0-9_]")
                case "s": return .raw("[ \\t\\r\\n]")
                case "S": return .raw("[^ \\t\\r\\n]")
                case "b":
                    let atBranchEnd = index >= chars.count || chars[index] == "|"
                    if isTopLevel && atBranchEnd {
                        return .trailingWordBoundary
                    }
                    throw CompileFailure(
                        message: "Safari redirects do not support word boundary assertions (\\b). Use [/?#] or end-of-URL anchors instead."
                    )
                case "B":
                    throw CompileFailure(message: "Safari redirects do not support word boundary assertions (\\B).")
                default:
                    return .raw("\\\(escaped)")
                }
            }

            private mutating func parseOptionalQuantifier() throws -> Quantifier? {
                guard index < chars.count else { return nil }
                let ch = chars[index]
                if ch == "?" || ch == "*" || ch == "+" {
                    index += 1
                    if index < chars.count && chars[index] == "?" {
                        index += 1
                        return .simple("\(ch)?")
                    }
                    return .simple(String(ch))
                }
                if ch == "{" {
                    let saved = index
                    index += 1
                    var minDigits = ""
                    while index < chars.count && chars[index].isASCII && chars[index].isNumber {
                        minDigits.append(chars[index])
                        index += 1
                    }
                    guard !minDigits.isEmpty, let minVal = Int(minDigits) else {
                        index = saved
                        return nil
                    }
                    var maxVal: Int? = minVal
                    if index < chars.count && chars[index] == "," {
                        index += 1
                        var maxDigits = ""
                        while index < chars.count && chars[index].isASCII && chars[index].isNumber {
                            maxDigits.append(chars[index])
                            index += 1
                        }
                        if maxDigits.isEmpty {
                            maxVal = nil
                        } else if let parsedMax = Int(maxDigits) {
                            maxVal = parsedMax
                        } else {
                            index = saved
                            return nil
                        }
                    }
                    guard index < chars.count && chars[index] == "}" else {
                        index = saved
                        return nil
                    }
                    index += 1
                    var lazy = false
                    if index < chars.count && chars[index] == "?" {
                        lazy = true
                        index += 1
                    }
                    if let maxVal, maxVal < minVal {
                        throw CompileFailure(message: "Invalid regular expression.")
                    }
                    if minVal > maxRepetition || (maxVal ?? minVal) > maxRepetition {
                        throw CompileFailure(
                            message: "Safari redirects only support {m,n} counts up to \(maxRepetition)."
                        )
                    }
                    return .bounded(min: minVal, max: maxVal, lazy: lazy)
                }
                return nil
            }
        }
    }
}

public extension Notification.Name {
    static let regexRedirectRulesDidChange = Notification.Name("wBlock.regexRedirectRulesDidChange")
}
