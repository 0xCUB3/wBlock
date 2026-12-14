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
            if isPlainHideSelector(selector, forHost: trimmedHost) {
                validSelectors.append(selector)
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
