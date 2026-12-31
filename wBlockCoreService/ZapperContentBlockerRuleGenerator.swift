import Foundation
internal import WBEngine

public enum ZapperContentBlockerRuleGenerator {
    public static let maxSelectorsPerHost = 200
    public static let maxSelectorLength = 512

    public static func scope(forHost host: String) -> String {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard normalized.hasPrefix("www.") else { return normalized }
        let parent = String(normalized.dropFirst(4))
        guard WBEngine.registrableDomain(of: parent) != nil else { return normalized }
        return parent
    }

    public static func applies(storedHost: String, toHost host: String) -> Bool {
        HostMatcher.isHostDisabled(host: scope(forHost: host), disabledSites: [scope(forHost: storedHost)])
    }

    public static func generatedRules(
        from rulesByHost: [String: [String]],
        excludingDisabledHosts disabledHosts: [String] = []
    ) -> [String] {
        rulesByHost
            .keys
            .sorted()
            .flatMap { host in
                generatedRules(forHost: host, selectors: rulesByHost[host] ?? [], excludingDisabledHosts: disabledHosts)
            }
    }

    public static func generatedRules(
        forHost host: String,
        selectors: [String],
        excludingDisabledHosts disabledHosts: [String] = []
    ) -> [String] {
        let trimmedHost = scope(forHost: host)
        guard isPlainHostname(trimmedHost) else { return [] }

        let excludedSubdomains = Array(Set(
            disabledHosts.map(scope(forHost:)).filter {
                $0 != trimmedHost && isPlainHostname($0) && applies(storedHost: trimmedHost, toHost: $0)
            }
        )).sorted()
        let domainList = ([trimmedHost] + excludedSubdomains.map { "~\($0)" }).joined(separator: ",")

        var seen = Set<String>()
        var validSelectors: [String] = []
        for raw in selectors {
            let selector = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selector.isEmpty, seen.insert(selector).inserted else { continue }
            if let parts = splitShadowSelector(selector), parts.count == 1,
               isPlainHideSelector(parts[0], forHost: trimmedHost) {
                validSelectors.append(parts[0])
            }
        }
        guard !validSelectors.isEmpty else { return [] }

        return validSelectors
            .sorted()
            .prefix(maxSelectorsPerHost)
            .map { "\(domainList)##\($0)" }
    }

    public static func generatedRulesText(
        from rulesByHost: [String: [String]],
        excludingDisabledHosts disabledHosts: [String] = []
    ) -> String? {
        let rules = generatedRules(from: rulesByHost, excludingDisabledHosts: disabledHosts)
        guard !rules.isEmpty else { return nil }
        return rules.joined(separator: "\n")
    }

    public static func splitShadowSelector(_ selector: String) -> [String]? {
        let scalars = Array(selector.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars)
        guard !scalars.isEmpty else { return nil }
        var parts: [String] = []
        var start = 0, paren = 0, bracket = 0, i = 0
        var quote: UnicodeScalar?
        while i < scalars.count {
            let ch = scalars[i]
            if ch == "\\" { guard i + 1 < scalars.count else { return nil }; i += 2; continue }
            if ch == "{" || ch == "}" || (ch == "/" && i + 1 < scalars.count && scalars[i + 1] == "*") { return nil }
            if let q = quote { if ch == q { quote = nil }; i += 1; continue }
            if ch == "'" || ch == "\"" { quote = ch }
            else if ch == "(" { paren += 1 }
            else if ch == ")" { guard paren > 0 else { return nil }; paren -= 1 }
            else if ch == "[" { bracket += 1 }
            else if ch == "]" { guard bracket > 0 else { return nil }; bracket -= 1 }
            else if ch == ">", paren == 0, bracket == 0,
                    i + 2 < scalars.count, scalars[i + 1] == ">", scalars[i + 2] == ">" {
                guard i + 3 >= scalars.count || scalars[i + 3] != ">" else { return nil }
                let seg = String(String.UnicodeScalarView(scalars[start..<i])).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !seg.isEmpty else { return nil }
                parts.append(seg)
                i += 3; start = i
                continue
            }
            i += 1
        }
        guard quote == nil, paren == 0, bracket == 0 else { return nil }
        let tail = String(String.UnicodeScalarView(scalars[start..<scalars.count])).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tail.isEmpty else { return nil }
        parts.append(tail)
        return parts
    }

    public static func normalizeSelectorInput(_ input: String) -> String {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        let selector: String
        if let open = raw.firstIndex(of: "{") {
            guard let close = raw.lastIndex(of: "}"), close > open,
                  raw[raw.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
            selector = raw[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        } else if raw.contains("}") {
            return ""
        } else {
            selector = raw
        }
        guard !selector.isEmpty, selector.unicodeScalars.count <= maxSelectorLength,
              !selector.utf8.contains(0), selector.rangeOfCharacter(from: .newlines) == nil,
              let parts = splitShadowSelector(selector) else { return "" }
        let normalized = parts.count > 1 ? parts.joined(separator: " >>> ") : parts[0]
        return normalized.unicodeScalars.count <= maxSelectorLength ? normalized : ""
    }

    /// True when the engine parses `host##selector` as a single non-exception plain CSS hide
    /// (rejects newlines, NULs, scriptlets, procedural/action operators, `:style()`, and braces).
    private static func isPlainHideSelector(_ selector: String, forHost host: String) -> Bool {
        guard selector.unicodeScalars.count <= maxSelectorLength,
              !selector.utf8.contains(0),
              selector.rangeOfCharacter(from: .newlines) == nil,
              let json = WBEngine.classify(line: "\(host)##\(selector)"),
              let parsed = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              parsed["status"] as? String == "rule",
              parsed["kind"] as? String == "cosmetic",
              parsed["exception"] as? Bool == false,
              parsed["matches_path"] is NSNull,
              (parsed["body"] as? [String: Any])?["type"] as? String == "hide"
        else { return false }
        return true
    }

    /// Single hostname accepted by the engine's cosmetic domain grammar (no `,`, `~`, `*`, `/`, `#`).
    private static func isPlainHostname(_ host: String) -> Bool {
        !host.isEmpty && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.allSatisfy { byte in
                (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
                    || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
                    || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
            }
        }
    }
}
