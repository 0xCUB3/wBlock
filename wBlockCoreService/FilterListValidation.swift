//
//  FilterListValidation.swift
//  wBlock
//

import Foundation

public struct FilterListURLParseResult: Equatable {
    public let urls: [URL]
    public let invalidLineNumbers: [Int]

    public init(urls: [URL], invalidLineNumbers: [Int]) {
        self.urls = urls
        self.invalidLineNumbers = invalidLineNumbers
    }
}

/// Built-in lists wBlock purges, and the copies an earlier release kept as custom lists.
/// Matched by identity, so the scheme, host case, escapes and fragment of an address don't hide one.
public enum PurgedFilterLists {
    /// Deleted even when selected.
    private static let builtInFragments = [
        "hagezi/dns-blocklists@latest/adblock/pro.mini.txt",  // HaGeZi Multi Pro Mini, a DNS list (docs/HAGEZI.md)
    ]

    /// Lists an earlier release left on as custom copies.
    private static let keptCopyFragments = [
        // Online Malicious URL Blocklist: 24k rules Safe Browsing covers (#864, #1088). 3.2.3 kept the registry copy.
        "malware-filter/urlhaus-filter-vivaldi-online.txt",
        "filters/208_optimized.txt",
        // AdGuard Allowlist and HaGeZi Referral Allowlist undo blocking on purpose: search ads, self-promotion,
        // and referral links. 4.0 builds kept a selected one as a custom list instead of turning it off.
        "platforms/extension/safari/filters/10_optimized.txt",
        "platforms/extension/safari/filters/10.txt",
        "adblock/whitelist-referral.txt",
    ]

    /// A custom list matches only the kept copies, so a user's own custom list at a purged built-in address stays.
    public static func contains(_ url: URL, isCustom: Bool) -> Bool {
        let key = FilterListURLSupport.identityKey(for: url).lowercased()
        return (isCustom ? keptCopyFragments : builtInFragments + keptCopyFragments).contains { key.contains($0) }
    }
}

public struct FilterListSubscriptionLink: Equatable, Hashable, Sendable {
    public static let webRedirectHost = "subscribe.adblockplus.org"
    private static let maximumTitleLength = 200

    public let location: URL
    public let title: String?

    public init(location: URL, title: String? = nil) {
        self.location = location
        self.title = Self.sanitizedTitle(title)
    }

    public static func parse(_ url: URL) -> FilterListSubscriptionLink? {
        parse(url.absoluteString)
    }

    public static func parse(_ rawValue: String) -> FilterListSubscriptionLink? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = normalizingHTMLEscapedSeparators(trimmed)
        guard let components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased() else {
            return nil
        }

        let trimmedPath = components.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()

        let acceptsURLAlias: Bool
        switch scheme {
        case "abp", "ubo", "adguard":
            guard isSubscribeAction(host: components.host, trimmedPath: trimmedPath) else {
                return nil
            }
            acceptsURLAlias = false
        case "wblockapp":
            guard isSubscribeAction(host: components.host, trimmedPath: trimmedPath) else {
                return nil
            }
            acceptsURLAlias = true
        case "http", "https":
            guard components.host?.lowercased() == webRedirectHost, trimmedPath.isEmpty else {
                return nil
            }
            acceptsURLAlias = false
        default:
            return nil
        }

        let queryItems = components.queryItems ?? []
        let rawLocation = queryItems.first(where: { $0.name.caseInsensitiveCompare("location") == .orderedSame })?.value
            ?? (acceptsURLAlias
                ? queryItems.first(where: { $0.name.caseInsensitiveCompare("url") == .orderedSame })?.value
                : nil)

        guard let rawLocation,
              let location = FilterListURLSupport.validatedRemoteURL(from: rawLocation) else {
            return nil
        }

        let title = decodedFormQueryValue(named: "title", in: components)
        return FilterListSubscriptionLink(location: location, title: title)
    }

    private static let formQueryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        return allowed
    }()

    public static func appURL(location: URL, title: String? = nil) -> URL? {
        guard let validated = FilterListURLSupport.validatedRemoteURL(from: location.absoluteString),
              let encodedLocation = validated.absoluteString.addingPercentEncoding(withAllowedCharacters: formQueryValueAllowed) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "wblockapp"
        components.host = "subscribe"
        var items = [URLQueryItem(name: "location", value: encodedLocation)]
        if let cleanTitle = sanitizedTitle(title),
           let encodedTitle = cleanTitle.addingPercentEncoding(withAllowedCharacters: formQueryValueAllowed) {
            items.append(URLQueryItem(name: "title", value: encodedTitle))
        }
        components.percentEncodedQueryItems = items
        return components.url
    }

    public static func sanitizedTitle(_ rawValue: String?) -> String? {
        guard let rawValue else { return nil }
        let singleLine = rawValue
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        if singleLine.count > maximumTitleLength {
            return String(singleLine.prefix(maximumTitleLength))
        }
        return singleLine
    }

    private static func isSubscribeAction(host: String?, trimmedPath: String) -> Bool {
        if let host = host?.lowercased(), !host.isEmpty {
            return host == "subscribe" && trimmedPath.isEmpty
        }
        return trimmedPath == "subscribe"
    }

    private static func normalizingHTMLEscapedSeparators(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: #"&amp;(?=(?:location|url|title|requiresLocation|requiresTitle)=)"#,
            with: "&",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func decodedFormQueryValue(named name: String, in components: URLComponents) -> String? {
        if let encodedValue = components.percentEncodedQueryItems?
            .first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value {
            let withSpaces = encodedValue.replacingOccurrences(of: "+", with: "%20")
            return withSpaces.removingPercentEncoding ?? encodedValue
        }
        return components.queryItems?
            .first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
    }
}

public enum FilterListURLSupport {
    /// Key under which two list URLs count as the same list. Scheme, host
    /// case, a default port, a trailing slash, a fragment, dot segments and
    /// percent-encoded unreserved characters do not make a different list,
    /// so http and https variants of one address are duplicates (#681).
    public static func identityKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        // Unreserved escapes first, so an encoded dot segment (%2E%2E) is removed too.
        components.percentEncodedPath = removingDotSegments(decodingUnreserved(components.percentEncodedPath))
        components.percentEncodedQuery = components.percentEncodedQuery.map(decodingUnreserved)
        components.scheme = nil
        components.host = components.host?.lowercased()
        if components.port == 80 || components.port == 443 {
            components.port = nil
        }
        components.fragment = nil
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        components.percentEncodedPath = path
        return components.string ?? url.absoluteString.lowercased()
    }

    /// RFC 3986 section 5.2.4: `.` segments go, and `..` removes the one before
    /// it, never past the root.
    private static func removingDotSegments(_ path: String) -> String {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        var output: [Substring] = []
        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            if segment == "." || segment == ".." {
                if segment == "..", output.count > 1 { output.removeLast() }
                if isLast { output.append("") }
            } else {
                output.append(segment)
            }
        }
        return output.joined(separator: "/")
    }

    /// Decodes percent-encoded unreserved characters, which name the same
    /// resource either way (RFC 3986 section 6.2.2.2).
    private static func decodingUnreserved(_ encoded: String) -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var result = ""
        var rest = Substring(encoded)
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            let hex = rest[rest.index(after: percent)...].prefix(2)
            if hex.count == 2, let byte = UInt8(hex, radix: 16), let scalar = Unicode.Scalar(Int(byte)),
               byte < 0x80, unreserved.contains(scalar) {
                result.unicodeScalars.append(scalar)
            } else {
                result += rest[percent..<rest.index(percent, offsetBy: 1 + hex.count)]
            }
            rest = rest[rest.index(percent, offsetBy: 1 + hex.count)...]
        }
        return result + rest
    }

    public static func isSameList(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs == rhs || identityKey(for: lhs) == identityKey(for: rhs)
    }

    public static func validatedRemoteURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              ["https", "http"].contains(scheme),
              let host = components.host,
              !host.isEmpty,
              host.lowercased() != FilterListSubscriptionLink.webRedirectHost,
              !hasDisallowedScriptExtension(in: components.path),
              let url = components.url else {
            return nil
        }

        return url
    }

    /// Parses filter list URLs pasted one per line.
    /// Valid URLs are returned once, preserving their input order.
    public static func parseRemoteURLs(from rawValue: String) -> FilterListURLParseResult {
        var seenURLs = Set<URL>()
        var urls: [URL] = []
        var invalidLineNumbers: [Int] = []

        for (index, line) in rawValue.components(separatedBy: "\n").enumerated() {
            let candidate = unwrappedURLLine(line)
            guard !candidate.isEmpty else { continue }

            guard let url = FilterListSubscriptionLink.parse(candidate)?.location
                ?? validatedRemoteURL(from: candidate) else {
                invalidLineNumbers.append(index + 1)
                continue
            }

            guard seenURLs.insert(url).inserted else { continue }
            urls.append(url)
        }

        return FilterListURLParseResult(urls: urls, invalidLineNumbers: invalidLineNumbers)
    }

    /// Cleans URL-field text so a paste cannot hide the link behind extra blank
    /// lines. Bulk entry still works: a single trailing newline is kept while
    /// typing so the next URL can be added.
    public static func normalizeURLInput(from oldValue: String, to newValue: String) -> String {
        let pasted = looksLikePaste(from: oldValue, to: newValue)
        let normalized = normalizeURLInput(rejoiningPastedLines(from: oldValue, to: newValue), rejoinWrappedLines: false)
        // A typed Return keeps its newline so the next URL can follow; a
        // paste's trailing blank lines are noise.
        return pasted ? normalized.trimmingCharacters(in: .newlines) : normalized
    }

    public static func normalizeSingleURLInput(from oldValue: String, to newValue: String) -> String {
        normalizeSingleURLInput(rejoiningPastedLines(from: oldValue, to: newValue), rejoinWrappedLines: false)
    }

    /// Rejoins a wrapped URL only inside the text a paste inserted (#772).
    /// Typing, deleting, or fixing a line elsewhere leaves the other lines
    /// alone, and a line that is already a complete URL never absorbs the
    /// line below it.
    static func rejoiningPastedLines(from oldValue: String, to newValue: String) -> String {
        guard let insertion = insertedText(from: oldValue, to: newValue),
              looksLikePaste(insertion.text) else {
            return newValue
        }
        let leading = String(insertion.text.prefix(while: \.isNewline))
        let trailing = String(insertion.text.reversed().prefix(while: \.isNewline))
        let joined = leading + normalizeURLInput(insertion.text, rejoinWrappedLines: true) + trailing
        let characters = Array(newValue)
        let prefix = String(characters[..<insertion.start])
        let suffix = String(characters[(insertion.start + insertion.text.count)...])
        return prefix + joined + suffix
    }

    public static func looksLikePaste(from oldValue: String, to newValue: String) -> Bool {
        guard let insertion = insertedText(from: oldValue, to: newValue) else { return false }
        return looksLikePaste(insertion.text)
    }

    /// Key presses insert one character, or a couple when the system
    /// coalesces fast typing. A pasted URL is far longer, and a paste that
    /// needs rejoining carries text on both sides of a newline.
    private static func looksLikePaste(_ inserted: String) -> Bool {
        let trimmed = inserted.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains(where: \.isNewline) || trimmed.count >= 6
    }

    /// The characters a pure insertion added, or nil for a deletion or a
    /// replacement.
    private static func insertedText(from oldValue: String, to newValue: String) -> (start: Int, text: String)? {
        let old = Array(oldValue)
        let new = Array(newValue)
        guard new.count > old.count else { return nil }
        var prefix = 0
        while prefix < old.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        guard prefix + suffix == old.count else { return nil }
        return (prefix, String(new[prefix..<(new.count - suffix)]))
    }

    public static func normalizeSingleURLInput(_ rawValue: String, rejoinWrappedLines: Bool = true) -> String {
        let normalized = normalizeURLInput(rawValue, rejoinWrappedLines: rejoinWrappedLines)
        return normalized.components(separatedBy: .newlines).first ?? ""
    }

    public static func normalizeURLInput(_ rawValue: String, rejoinWrappedLines: Bool) -> String {
        let hadTrailingNewline = rawValue.last?.isNewline ?? false
        var lines: [String] = []

        for line in rawValue.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if rejoinWrappedLines,
               let last = lines.last,
               isURLLineStart(last),
               !isCompleteURLLine(last),
               !isURLLineStart(trimmed) {
                lines[lines.count - 1] = last + trimmed
            } else {
                lines.append(trimmed)
            }
        }

        var result = lines.joined(separator: "\n")
        if hadTrailingNewline && !rejoinWrappedLines && !result.isEmpty {
            result += "\n"
        }
        return result
    }

    private static func hasDisallowedScriptExtension(in path: String) -> Bool {
        let lowercased = path.lowercased()
        return lowercased.hasSuffix(".user.js")
            || lowercased.hasSuffix(".js")
            || lowercased.hasSuffix(".mjs")
            || lowercased.hasSuffix(".cjs")
    }

    private static func unwrappedURLLine(_ line: String) -> String {
        var candidate = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = candidate.first, let last = candidate.last,
           (first == "<" && last == ">")
            || (first == "\"" && last == "\"")
            || (first == "'" && last == "'") {
            candidate = String(candidate.dropFirst().dropLast())
        }
        return candidate
    }

    private static func isURLLineStart(_ line: String) -> Bool {
        let candidate = unwrappedURLLine(line).lowercased()
        return candidate.hasPrefix("http://")
            || candidate.hasPrefix("https://")
            || candidate.hasPrefix("www.")
            || candidate.hasPrefix("abp:")
            || candidate.hasPrefix("ubo:")
            || candidate.hasPrefix("adguard:")
            || candidate.hasPrefix("wblockapp:")
    }

    /// A URL whose last path component names a file is already whole, so the
    /// line under it is a new entry rather than a wrapped tail (#772).
    private static func isCompleteURLLine(_ line: String) -> Bool {
        guard let url = validatedRemoteURL(from: unwrappedURLLine(line)) else { return false }
        let leaf = url.lastPathComponent
        return leaf != "/" && leaf.contains(".")
    }
}

public enum FilterListContentValidator {
    public static let supportedLocalFileExtensions: Set<String> = ["txt", "list"]

    public static func isSupportedLocalFile(_ url: URL) -> Bool {
        supportedLocalFileExtensions.contains(url.pathExtension.lowercased())
    }

    public static func appearsToBeFilterList(_ content: String) -> Bool {
        // Fast-path: reject HTML challenge/protection pages.
        let prefix = String(content.prefix(2048))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html") {
            return false
        }

        // A metadata block is unambiguously a userscript, even when its body also
        // contains text that resembles an ad-block rule.
        if containsUserScriptMetadataBlock(content) {
            return false
        }

        // Validate line-by-line. Hostnames are deliberately not treated as JS
        // merely because they contain `window.` or `document.`: both are valid
        // filter hosts and may occur in network, option, or cosmetic rules.
        var scannedLines = 0
        var sawFilterSyntax = false
        for line in RuleText.lines(content, emptyLines: .keptPerScalar, limit: 100) {
            guard scannedLines < 100 else { break }
            scannedLines += 1

            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            // A valid ABP host/network rule wins before keyword checks. Hostnames such
            // as `return.example.com` and `class.example.com` are not JavaScript.
            if isFilterSyntaxLine(trimmed) {
                sawFilterSyntax = true
                continue
            }
            if isExplicitJavaScriptLine(trimmed) { return false }
        }

        return sawFilterSyntax
    }

    /// The first line a filter engine can't read as a rule. A rule's pattern
    /// never contains whitespace; only cosmetic bodies, regex patterns, and
    /// hosts entries may. One stray sentence used to pass as long as another
    /// line was a valid rule (#943).
    public static func firstInvalidRuleLine(in content: String) -> Int? {
        var lineNumber = 0
        enum Invalid: Error { case pattern }
        do {
            try RuleText.forEachLine(content, emptyLines: .enumerated) { line in
                lineNumber += 1
                // Only lines containing whitespace can fail. Keep Unicode on
                // the Character path for the exact whitespace semantics.
                guard line.utf8.contains(where: { $0 == 0x20 || (9...13).contains($0) || $0 >= 0x80 }) else { return }
                let trimmed = RuleText.trimmed(line)
                guard FilterRuleAnalysis.isRuleLine(trimmed),
                      FilterListContentProcessing.hostsEntryHosts(trimmed) == nil,
                      !trimmed.hasPrefix("/") else { return }
                let pattern: Substring
                if let marker = trimmed.firstIndex(of: "#"),
                   cosmeticMarkers.contains(where: { trimmed[marker...].hasPrefix($0) }) {
                    pattern = trimmed[..<marker]
                } else {
                    pattern = trimmed.prefix { $0 != "$" }
                }
                if pattern.contains(where: \.isWhitespace) { throw Invalid.pattern }
            }
        } catch {
            return lineNumber
        }
        return nil
    }

    private static let cosmeticMarkers = ["##", "#@#", "#?#", "#@?#", "#$#", "#@$#", "#$?#", "#@$?#", "#%#", "#@%#"]

    private static func isFilterSyntaxLine(_ line: String) -> Bool {
        if line.hasPrefix("!") { return true } // ABP comment/directive
        if FilterListContentProcessing.hostsEntryHosts(line) != nil { return true }
        if line.contains("##") || line.contains("#@#")
            || line.contains("#?#") || line.contains("#@?#")
            || line.contains("#$#") || line.contains("#@$#")
            || line.contains("#$?#") || line.contains("#@$?#")
            || line.contains("#%#") || line.contains("#@%#") {
            return true
        }
        if line.hasPrefix("@@") || line.hasPrefix("||") || line.hasPrefix("|") {
            return true
        }
        if line.range(of: #"\$[A-Za-z][A-Za-z0-9_-]*(?:=|,|$)"#, options: .regularExpression) != nil {
            return true
        }

        // ABP also accepts host-only rules. Keep this intentionally narrow so a
        // paragraph of prose does not become a valid filter list.
        return line.range(
            of: #"^(?:\*|localhost|(?:[A-Za-z0-9](?:[A-Za-z0-9_-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,})(?:[/:^*?].*)?$"#,
            options: .regularExpression
        ) != nil
    }

    private static func isExplicitJavaScriptLine(_ line: String) -> Bool {
        let patterns = [
            #"^\s*(?:const|let|var)\s+[A-Za-z_$][A-Za-z0-9_$]*\s*="#,
            #"^\s*(?:async\s+)?function\s+[A-Za-z_$][A-Za-z0-9_$]*\s*\("#,
            #"^\s*(?:if|for|while|switch|try|catch|return|throw|class|import|export)\b"#,
            #"^\s*(?:console|window|document)\s*\.\s*[A-Za-z_$][A-Za-z0-9_$]*\s*(?:\(|=|;|\+\+|--)"#,
            #"^\s*<script\b"#,
            #"=>\s*[\{(]"#,
            #"^\s*javascript:"#
        ]
        return patterns.contains { line.range(of: $0, options: .regularExpression) != nil }
    }

    private static func containsUserScriptMetadataBlock(_ content: String) -> Bool {
        var scannedLines = 0
        var sawStart = false

        content.enumerateLines { line, stop in
            if scannedLines >= 100 { stop = true; return }
            scannedLines += 1

            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "// ==UserScript==" {
                sawStart = true
                return
            }

            if sawStart && trimmed == "// ==/UserScript==" {
                stop = true
            }
        }

        return sawStart
    }
}
