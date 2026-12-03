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

    public static let presets: [Preset] = [
        Preset(
            id: "google-web-udm14",
            title: "Google Web Search",
            subtitle: "Opens Google searches in the Web tab without AI Overviews.",
            rule: Rule(
                pattern: #"^(https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?q=[^&]+.*)$"#,
                replacement: "$1&udm=14",
                excludePattern: #"^https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?(?:udm|tbm)="#,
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
                excludePattern: #"^https?://(?:www\.)?reddit\.com/(?:media|poll|gallery|accounts|login|register|verification|api|rpan)\b"#,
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

    /// Parses a raw regex or slash-delimited `/pattern/flags` literal into a DNR `regexFilter`
    /// and case-sensitivity flag (`nil` when empty, invalid, or using RE2-unsupported lookarounds).
    public static func parsedRegexFilter(from rawPattern: String) -> (filter: String, isCaseSensitive: Bool)? {
        guard let unwrapped = unwrapRegexLiteral(from: rawPattern) else { return nil }
        guard !containsUnsupportedLookaround(unwrapped.body),
              (try? NSRegularExpression(pattern: unwrapped.body)) != nil
        else { return nil }
        return (unwrapped.body, unwrapped.isCaseSensitive)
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
        if let unwrapped = unwrapRegexLiteral(from: trimmedPattern),
           containsUnsupportedLookaround(unwrapped.body) {
            return "Safari redirects do not support lookaheads or lookbehinds. Use the exclude pattern field instead."
        }
        guard parsedRegexFilter(from: trimmedPattern) != nil else { return "Invalid regular expression." }
        guard !trimmedReplacement.isEmpty else { return "Enter a destination URL." }
        let trimmedExclude = excludePattern?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedExclude.isEmpty {
            if let unwrappedExclude = unwrapRegexLiteral(from: trimmedExclude),
               containsUnsupportedLookaround(unwrappedExclude.body) {
                return "Safari redirects do not support lookaheads or lookbehinds."
            }
            guard parsedRegexFilter(from: trimmedExclude) != nil else {
                return "Invalid exclude regular expression."
            }
        }
        return nil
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

    public static func rules(groupIdentifier: String = GroupIdentifier.shared.value) -> [Rule] {
        guard let data = UserDefaults(suiteName: groupIdentifier)?.data(forKey: storageKey),
              let rules = try? JSONDecoder().decode([Rule].self, from: data)
        else { return [] }
        return rules
    }

    public static func setRules(_ rules: [Rule], groupIdentifier: String = GroupIdentifier.shared.value) {
        guard let defaults = UserDefaults(suiteName: groupIdentifier) else { return }
        if rules.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: storageKey)
        }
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
}
