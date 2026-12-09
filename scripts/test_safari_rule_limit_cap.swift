import Foundation
@testable import wBlockCoreService

@main
struct SafariRuleLimitCapTests {
    static func main() {
        expectEqual(
            ContentBlockerService.safariContentBlockerRuleLimit,
            150_000,
            "Safari per-extension limit must stay at 150,000"
        )

        for sites in [[], [" Example.com ", "EXAMPLE.com", "other.example", "not a host"]] {
            let reserved = ContentBlockerService.finalizeContentBlockerJSON(
                baseJSON: Data("[]".utf8), disabledSites: sites, knownBaseCount: 0, ruleLimit: .max)
            let limits = ContentBlockerService.nativePlanLimits(disabledSites: sites)
            expectEqual(limits.rules + reserved.ruleCount, ContentBlockerService.safariContentBlockerRuleLimit,
                        "planning reserves exactly the normalized site-exception rule count")
            if ContentBlockerService.safariContentBlockerJSONSizeLimit > 0 {
                expectEqual(limits.bytes + (reserved.ruleCount == 0 ? 0 : reserved.json.count - 1),
                            ContentBlockerService.safariContentBlockerJSONSizeLimit,
                            "planning reserves the serialized exceptions and join comma")
            } else {
                expectEqual(limits.bytes, 0, "macOS disables the per-blocker JSON byte cap")
            }
        }

        let threeRuleJSON = compactJSON([
            blockRule("a"),
            blockRule("b"),
            blockRule("c"),
        ])

        let unchanged = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: [],
            knownBaseCount: 3
        )
        expectEqual(unchanged.ruleCount, 3, "empty disabled sites should keep the base count")
        expectEqual(unchanged.truncatedRuleCount, 0, "under-limit base must not report truncation")
        expectEqual(unchanged.json, Data(threeRuleJSON.utf8), "empty disabled sites should keep the base JSON")

        let underLimit = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: ["example.com"],
            knownBaseCount: 3
        )
        let underRules = rules(in: underLimit.json)
        expectEqual(underLimit.ruleCount, 4, "under-limit lists should gain one ignore rule")
        expectEqual(underRules.count, 4, "under-limit JSON should contain the extra ignore rule")
        expectEqual(filterOf(underRules[0]), "a", "existing rules should stay in front")
        expect(isIgnoreRule(underRules[3], for: "*example.com"), "ignore rule should be last")

        let atLimit = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: ["example.com"],
            knownBaseCount: 3,
            ruleLimit: 3
        )
        let atLimitRules = rules(in: atLimit.json)
        expectEqual(atLimit.ruleCount, 3, "150k + 1 disabled site must stay at the Safari limit")
        expectEqual(atLimit.truncatedRuleCount, 1, "reserved ignore slot must report one dropped base rule")
        expectEqual(atLimitRules.count, 3, "capped JSON must not exceed the limit")
        expectEqual(filterOf(atLimitRules[0]), "a", "the first converted rule should be kept")
        expectEqual(filterOf(atLimitRules[1]), "b", "the second converted rule should be kept")
        expect(isIgnoreRule(atLimitRules[2], for: "*example.com"), "the dropped rule must be a converted rule, not the ignore rule")

        let twoSites = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: ["one.example", "two.example"],
            knownBaseCount: 3,
            ruleLimit: 3
        )
        let twoSiteRules = rules(in: twoSites.json)
        expectEqual(twoSites.ruleCount, 3, "two ignore rules should reserve two slots")
        expectEqual(twoSites.truncatedRuleCount, 2, "two reserved ignore slots must report two dropped base rules")
        expectEqual(filterOf(twoSiteRules[0]), "a", "only the first converted rule should remain")
        expect(isIgnoreRule(twoSiteRules[1], for: "*one.example"), "first ignore rule should be preserved")
        expect(isIgnoreRule(twoSiteRules[2], for: "*two.example"), "second ignore rule should be preserved")

        let emptyBase = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data("[]".utf8),
            disabledSites: ["example.com"],
            knownBaseCount: 0
        )
        let emptyRules = rules(in: emptyBase.json)
        expectEqual(emptyBase.ruleCount, 1, "an empty list should still receive ignore rules")
        expect(isIgnoreRule(emptyRules[0], for: "*example.com"), "empty lists should inject the ignore rule")

        let normalized = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: [" Example.com ", "EXAMPLE.com", "not a host"],
            knownBaseCount: 3
        )
        expectEqual(normalized.ruleCount, 4, "duplicate and invalid sites should not add extra ignore rules")
        expect(isIgnoreRule(rules(in: normalized.json)[3], for: "*example.com"), "normalized domain should be injected once")

        let padded = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data("\n  [ ]  \n".utf8),
            disabledSites: ["example.com"],
            knownBaseCount: 0
        )
        expectEqual(String(decoding: padded.json, as: UTF8.self), "[" + String(decoding: padded.json.dropFirst().dropLast(), as: UTF8.self) + "]",
                    "padding around an empty array must not survive injection")
        expectEqual(padded.ruleCount, 1, "padded empty array should receive one ignore rule")
        expect(isIgnoreRule(rules(in: padded.json)[0], for: "*example.com"), "padded empty array should keep the ignore rule")

        let ignoreOnly = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: ["one.example", "two.example"],
            knownBaseCount: 3,
            ruleLimit: 1
        )
        let ignoreOnlyRules = rules(in: ignoreOnly.json)
        expectEqual(ignoreOnly.ruleCount, 1, "ignore rules themselves must not exceed the limit")
        expectEqual(ignoreOnly.truncatedRuleCount, 3, "ignore-only output must report all dropped base rules")
        expect(isIgnoreRule(ignoreOnlyRules[0], for: "*one.example"), "the first ignore rule should win when even ignore rules must be capped")

        let overLimitBase = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: [],
            knownBaseCount: 3,
            ruleLimit: 2
        )
        expectEqual(overLimitBase.ruleCount, 2, "an over-limit base list should be truncated")
        expectEqual(overLimitBase.truncatedRuleCount, 1, "over-limit base must report its dropped rule count")
        expectEqual(rules(in: overLimitBase.json).count, 2, "truncated JSON should match the reported count")

        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-rule-limit-preserve-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let targetFilename = "test-rules.json"
        let targetURL = container.appendingPathComponent(targetFilename)
        let prior = compactJSON([blockRule("prior")])
        try! prior.write(to: targetURL, atomically: true, encoding: .utf8)

        let rejectedFresh = try! ContentBlockerService.finalizeAndSaveContentBlockerIfWithinLimit(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: [],
            knownBaseCount: 3,
            ruleLimit: 2,
            groupIdentifier: "unused.test.group",
            targetRulesFilename: targetFilename,
            containerURL: container
        )
        expectEqual(rejectedFresh.truncatedRuleCount, 1, "fresh over-limit publish should report truncation")
        expect(!rejectedFresh.outputChanged, "fresh over-limit publish must not change target output")
        expectEqual(try! String(contentsOf: targetURL, encoding: .utf8), prior,
                    "fresh over-limit publish must preserve prior valid target")

        let rejectedCached = try! ContentBlockerService.finalizeAndSaveContentBlockerIfWithinLimit(
            baseJSON: Data(threeRuleJSON.utf8),
            disabledSites: ["example.com"],
            knownBaseCount: 3,
            ruleLimit: 3,
            groupIdentifier: "unused.test.group",
            targetRulesFilename: targetFilename,
            containerURL: container
        )
        expectEqual(rejectedCached.truncatedRuleCount, 1, "cache-path over-limit publish should report truncation")
        expect(!rejectedCached.outputChanged, "cache-path over-limit publish must not change target output")
        expectEqual(try! String(contentsOf: targetURL, encoding: .utf8), prior,
                    "cache-path over-limit publish must preserve prior valid target")

        print("ok")
    }

    private static func blockRule(_ filter: String) -> [String: Any] {
        [
            "trigger": ["url-filter": filter],
            "action": ["type": "block"],
        ]
    }

    private static func compactJSON(_ object: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }

    private static func rules(in json: Data) -> [[String: Any]] {
        guard let parsed = try? JSONSerialization.jsonObject(with: json) as? [[String: Any]] else {
            fputs("FAIL: could not parse content blocker JSON: \(String(decoding: json, as: UTF8.self))\n", stderr)
            exit(1)
        }
        return parsed
    }

    private static func filterOf(_ rule: [String: Any]) -> String? {
        let trigger = rule["trigger"] as? [String: Any]
        return trigger?["url-filter"] as? String
    }

    private static func isIgnoreRule(_ rule: [String: Any], for domain: String) -> Bool {
        let action = rule["action"] as? [String: Any]
        let trigger = rule["trigger"] as? [String: Any]
        let domains = trigger?["if-domain"] as? [String]
        return action?["type"] as? String == "ignore-previous-rules"
            && trigger?["url-filter"] as? String == ".*"
            && domains == [domain]
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
        guard actual == expected else {
            fputs("FAIL: \(message)\nactual: \(actual)\nexpected: \(expected)\n", stderr)
            exit(1)
        }
    }
}
