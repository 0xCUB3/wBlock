import CryptoKit
import Foundation
import os.log
internal import WBEngine

/// Compiles request-time query transforms and saves the source selectors for
/// top-frame cleanup in RemoveParamPageRules. DNR gets literal names and safe
/// prefix expansions; value-dependent selectors retain their full semantics in
/// the page evaluator instead of guessing which names and values will arrive.
public enum RemoveParamDNRRuleGenerator {
    public static let rulesFilename = "removeparam_dnr_rules.json"
    public static let ruleIDBase = 1_500_000
    public static let ruleIDLimit = 1_650_000
    public static let disabledSiteRulesFilename = "disabled_sites_dnr_rules.json"
    public static let disabledSiteRuleIDBase = 1_650_000
    public static let disabledSiteRuleIDLimit = 1_660_000
    public static let maxDisabledSiteRules = disabledSiteRuleIDLimit - disabledSiteRuleIDBase
    private static let emptyRulesData = Data("[]".utf8)
    private static let emptyRulesVersion = sha256Hex(data: emptyRulesData)

    // Current WebKit caps combined dynamic + session rules at 30,000. This is
    // the generated-file ceiling, not an assumption about every supported
    // Safari runtime: the WebExtension installer uses Safari's reported
    // MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES when available and a conservative
    // compatibility ceiling on older runtimes.
    public static let maxGeneratedRules = min(ruleIDLimit - ruleIDBase, 30_000)
    static let maxDomainLength = 253
    static let maxRegexPatternLength = 4_096
    static let regexMatchBudget: TimeInterval = 0.025
    static let pageRegexMatchBudget: TimeInterval = 0.05
    private static let nameVocabularyMatchBudget: TimeInterval = 0.25
    private static let maxRegexNameTests = 2_000_000
    private static let maxRegexNameCost = 100_000_000
    private static let maxSubtractedExcludedDomains = 5_000
    private static let defaultRemoveParamResourceTypes = ["main_frame", "sub_frame", "image", "xmlhttprequest"]
    private static let supportedHTTPMethods: Set<String> = [
        "get", "post", "put", "delete", "head", "options", "patch", "connect", "trace"
    ]
    private static let urlFilterSpecialCharacters = CharacterSet(charactersIn: "|*^")
    private static let skippedOptionNames: Set<String> = [
        "app", "cname", "content", "cookie", "csp", "header",
        "hls", "jsonprune", "permissions", "redirect", "referrerpolicy",
        "removeheader", "replace", "strict1p", "strict3p", "uritransform", "urlblock", "webrtc"
    ]

    /// Option names that the generator understands. Any option whose name is
    /// not in this set (and not a negated resource type handled elsewhere)
    /// causes the rule to be skipped rather than silently dropped, which
    /// could widen its scope. For example, `$removeparam=v,hinta.fi` uses a
    /// bare-domain syntax that this generator cannot interpret; skipping
    /// the rule avoids generating a global `v`-stripping rule.
    private static let recognizedOptionNames: Set<String> = [
        "removeparam", "domain", "to", "denyallow", "method", "third-party", "~third-party",
        "match-case", "important", "badfilter",
        "doc", "document", "main_frame", "subdocument", "sub_frame",
        "stylesheet", "script", "image", "font",
        "xmlhttprequest", "xhr", "ping", "media", "websocket", "other", "frame",
    ]

    /// Common UTM and click-ID names that regex `$removeparam` rules can expand
    /// into even when no list writes them as literals.
    static let commonTrackingParameterNames = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "utm_id",
        "utm_name", "utm_cid", "utm_reader", "utm_referrer", "utm_social", "utm_brand",
        "utm_place", "utm_pubreferrer", "utm_swu", "utm_viz_id", "utm_creative_format",
        "utm_marketing_tactic", "utm_source_platform"
    ]

    // WebKit rejects the entire DNR batch for unsupported types such as object.
    static let resourceTypeMap: [String: [String]] = [
        "doc": ["main_frame"], "document": ["main_frame"], "main_frame": ["main_frame"],
        "subdocument": ["sub_frame"], "sub_frame": ["sub_frame"], "frame": ["sub_frame"],
        "stylesheet": ["stylesheet"], "script": ["script"], "image": ["image"], "font": ["font"],
        "xmlhttprequest": ["xmlhttprequest"], "xhr": ["xmlhttprequest"],
        "ping": ["ping"], "media": ["media"], "websocket": ["websocket"], "other": ["other"]
    ]

    public struct Summary: Equatable, Codable {
        func with(disabledSiteAllowRules: Int? = nil, redirectCarveOuts: Int) -> Summary {
            Summary(
                generatedRules: generatedRules, removeParamRules: removeParamRules,
                exceptionRules: exceptionRules, skippedRules: skippedRules,
                truncatedRules: truncatedRules,
                disabledSiteAllowRules: disabledSiteAllowRules ?? self.disabledSiteAllowRules,
                resourceRedirectRules: resourceRedirectRules, redirectCarveOuts: redirectCarveOuts, version: version
            )
        }

        public let generatedRules: Int
        public let removeParamRules: Int
        public let exceptionRules: Int
        public let skippedRules: Int
        public let truncatedRules: Int
        public let disabledSiteAllowRules: Int
        public let resourceRedirectRules: Int
        public let redirectCarveOuts: Int
        public let version: String

        public init(
            generatedRules: Int, removeParamRules: Int, exceptionRules: Int, skippedRules: Int,
            truncatedRules: Int = 0, disabledSiteAllowRules: Int, resourceRedirectRules: Int = 0,
            redirectCarveOuts: Int = 0, version: String
        ) {
            self.generatedRules = generatedRules; self.removeParamRules = removeParamRules
            self.exceptionRules = exceptionRules; self.skippedRules = skippedRules
            self.truncatedRules = truncatedRules; self.disabledSiteAllowRules = disabledSiteAllowRules
            self.resourceRedirectRules = resourceRedirectRules; self.redirectCarveOuts = redirectCarveOuts
            self.version = version
        }
    }

    public struct DeclarativeRule: Codable, Hashable {
        public var id: Int
        public var priority: Int
        public var action: RuleAction
        public var condition: RuleCondition
    }

    public struct RuleAction: Codable, Hashable {
        public var type: String
        public var redirect: Redirect?
    }

    public struct Redirect: Codable, Hashable {
        public var transform: URLTransform? = nil
        /// Bundled replacement served by wBlock Scripts for `$redirect` rules.
        public var extensionPath: String? = nil
        /// Regex replacement for `$uritransform` rules (Safari 17.0+).
        public var regexSubstitution: String? = nil
    }

    public struct URLTransform: Codable, Hashable {
        public var query: String?
        public var queryTransform: QueryTransform?
    }

    public struct QueryTransform: Codable, Hashable {
        public var removeParams: [String]
    }

    public struct RuleCondition: Codable, Hashable {
        public var urlFilter: String? = nil
        /// Safari matches this regex against the request URL (macOS 12.3, iOS 15.4).
        public var regexFilter: String? = nil
        public var resourceTypes: [String]? = nil
        // Keep document and initiator scopes separate: WebKit's legacy domains
        // tests the top document. Actual initiating-frame scopes require 18.4.
        public var initiatorDomains: [String]? = nil
        public var excludedInitiatorDomains: [String]? = nil
        public var domains: [String]? = nil
        public var excludedDomains: [String]? = nil
        public var requestDomains: [String]? = nil
        public var excludedRequestDomains: [String]? = nil
        public var requestMethods: [String]? = nil
        public var domainType: String? = nil
        public var isUrlFilterCaseSensitive: Bool? = nil
    }

    struct ParsedRule: Codable {
        var isException: Bool
        var pattern: String
        var removeParamValue: String?
        var options: [String]
    }

    /// The literal `$removeparam` names a regex can expand into: every literal
    /// name in the rules text plus `commonTrackingParameterNames`. A regex is
    /// matched against each name's decoded form, honoring `/i`, so each
    /// regex is evaluated once here rather than once per rule.
    struct NameVocabulary {
        private var matchesByRegex: [String: [String]] = [:]

        init(rulesText: String) {
            var values: [String] = []
            RuleText.forEachLine(rulesText) { rawLine in
                if RuleText.containsIgnoringASCIICase(rawLine, "removeparam"),
                   let value = parseRule(String(rawLine))?.removeParamValue {
                    values.append(value)
                }
            }
            self.init(values: values)
        }

        init(values: some Sequence<String>) {
            var literals = Set(commonTrackingParameterNames)
            var seenRegex = Set<String>()
            var regexValues: [String] = []
            for value in values where !value.isEmpty {
                if isRegexRemoveValue(value) {
                    if seenRegex.insert(value).inserted { regexValues.append(value) }
                } else if isExpressibleLiteralRemoveValue(value) {
                    literals.insert(value)
                }
            }
            guard !regexValues.isEmpty else { return }
            let names = literals.sorted()
            let namesCost = names.reduce(0) { $0 + $1.utf8.count + 1 }
            var remainingTests = maxRegexNameTests
            var remainingCost = maxRegexNameCost
            let vocabDeadline = ProcessInfo.processInfo.systemUptime + nameVocabularyMatchBudget
            for value in regexValues {
                let now = ProcessInfo.processInfo.systemUptime
                guard now < vocabDeadline else { break }
                guard isNamePrefixRegex(value) else { continue }
                guard names.count <= remainingTests else { continue }
                let branches = value.utf8.reduce(1) { $0 + ($1 == UInt8(ascii: "|") ? 1 : 0) }
                let (cost, overflow) = namesCost.multipliedReportingOverflow(by: branches)
                guard !overflow, cost <= remainingCost else { continue }
                guard let regex = compiledRemoveParamRegex(value) else { continue }
                remainingTests -= names.count
                remainingCost -= cost
                let deadline = min(vocabDeadline, now + regexMatchBudget)
                var matched: [String]? = []
                for name in names {
                    let input = name + "="
                    guard let isMatch = boundedRegexMatch(
                        regex, in: input, range: NSRange(location: 0, length: input.utf16.count), deadline: deadline
                    ) else {
                        matched = nil
                        break
                    }
                    if isMatch { matched?.append(name) }
                }
                matchesByRegex[value] = matched
            }
        }

        /// Nil when `value` is not a regex this vocabulary could evaluate; empty when it matches nothing.
        func literalNames(matching value: String) -> [String]? {
            matchesByRegex[value]
        }
    }

    public static func generateDisabledSiteRules(_ disabledSites: [String]) -> [DeclarativeRule] {
        makeDisabledSiteAllowRules(disabledSites, startingID: disabledSiteRuleIDBase, remainingCapacity: maxDisabledSiteRules)
    }

    public static func generateRules(
        from rulesText: String,
        redirectSources: [String] = [],
        scopedRedirectSources: Set<Int> = [],
        untrustedRedirectSources: Set<Int> = [],
        regexRedirects: [RegexRedirectPreference.Rule] = [],
        disabledSites: [String] = []
    ) -> (rules: [DeclarativeRule], summary: Summary) {
        let generated = generateRulesEncoded(
            from: rulesText, redirectSources: redirectSources, scopedRedirectSources: scopedRedirectSources,
            untrustedRedirectSources: untrustedRedirectSources, regexRedirects: regexRedirects, disabledSites: disabledSites
        ) { (try? encodeRules($0)) ?? emptyRulesData }
        return (generated.rules, generated.summary)
    }

    struct ScopedRemoveParamException {
        var rule: ParsedRule
        var excludedSites: [String]
        var includedSites: [String]?
    }

    private static func generateRulesEncoded(
        from rulesText: String,
        redirectSources: [String],
        scopedRedirectSources: Set<Int>,
        untrustedRedirectSources: Set<Int>,
        regexRedirects: [RegexRedirectPreference.Rule],
        disabledSites: [String],
        scopedRemoveParamExceptions: [ScopedRemoveParamException] = [],
        encode: ([DeclarativeRule]) throws -> Data
    ) rethrows -> (rules: [DeclarativeRule], data: Data, summary: Summary) {
        let disabledRules = makeDisabledSiteAllowRules(
            disabledSites,
            startingID: ruleIDBase,
            remainingCapacity: maxGeneratedRules
        )
        let disabledAllowRulesCount = disabledRules.count
        let availableSourceCapacity = max(0, maxGeneratedRules - disabledRules.count)

        let resolvedRedirects = resourceRedirectRules(
            fromSources: redirectSources,
            scopedSources: scopedRedirectSources,
            untrustedSources: untrustedRedirectSources
        )
        var customRegexRedirectRules: [DeclarativeRule] = []
        var customRegexTruncated = 0
        if !regexRedirects.isEmpty {
            var seen = Set(resolvedRedirects.rules)
            for entry in regexRedirects {
                if customRegexRedirectRules.count >= availableSourceCapacity {
                    if entry.isEnabled, !entry.isSafariAddressBarSearchRedirect { customRegexTruncated += 1 }
                    continue
                }
                let fresh = regexRedirectDeclarativeRules(for: entry).filter { seen.insert($0).inserted }
                if customRegexRedirectRules.count + fresh.count > availableSourceCapacity {
                    customRegexTruncated += fresh.count
                    break
                }
                customRegexRedirectRules.append(contentsOf: fresh)
            }
        }

        func rank(_ rule: DeclarativeRule) -> Int {
            if rule.action.redirect?.extensionPath != nil || rule.action.redirect?.regexSubstitution != nil { return 2 }
            return rule.condition.domains == nil && rule.condition.requestDomains == nil &&
                (rule.condition.urlFilter == nil || rule.condition.urlFilter?.hasPrefix("^") == true) ? 1 : 0
        }

        var sourceRulesInOrder: [DeclarativeRule] = []
        var protectiveRules: [DeclarativeRule] = []
        var redirectRulesByRank: [[DeclarativeRule]] = [[], [], []]
        sourceRulesInOrder.reserveCapacity(1024)
        protectiveRules.reserveCapacity(128)
        var generatedSourceRuleCount = customRegexTruncated

        var removeParamRules = 0
        var exceptionRules = resolvedRedirects.exceptions
            + customRegexRedirectRules.filter { $0.action.type == "allow" }.count
        var skippedRules = resolvedRedirects.skipped

        // Resource replacements and URL transforms stand in ahead of query
        // stripping when the budget is tight; their allow exceptions stay in
        // `protectiveRules` so truncation never widens redirects.
        func admit(_ rule: DeclarativeRule) {
            generatedSourceRuleCount += 1
            if sourceRulesInOrder.count < maxGeneratedRules { sourceRulesInOrder.append(rule) }
            if rule.action.type == "allow" {
                if protectiveRules.count < maxGeneratedRules { protectiveRules.append(rule) }
            } else {
                let r = rank(rule)
                if redirectRulesByRank[r].count < maxGeneratedRules { redirectRulesByRank[r].append(rule) }
            }
        }
        customRegexRedirectRules.forEach(admit)
        resolvedRedirects.rules.forEach(admit)

        let active = activeRules(rulesText)
        let vocabulary = NameVocabulary(values: active.lazy.compactMap(\.removeParamValue))

        // Index active non-important directives that produce DNR rules so value-specific
        // exceptions can be dropped when unused or subtracted without blocking other params.
        var nonImportantByValue: [String: [Int]] = [:]
        var directiveAdjustments: [Int: DirectiveAdjustment] = [:]
        var droppedDirectives = Set<Int>()
        for (index, rule) in active.enumerated() where !rule.isException && !rule.options.contains("important") {
            let val = normalizedRemoveParamValue(rule.removeParamValue)
            guard !val.isEmpty, buildRules(from: rule, vocabulary: vocabulary, nameLimit: 1)?.rules.isEmpty == false else { continue }
            nonImportantByValue[val, default: []].append(index)
        }
        var absorbedExceptions = Set<Int>()
        for (index, rule) in active.enumerated() where rule.isException {
            let val = normalizedRemoveParamValue(rule.removeParamValue)
            guard !val.isEmpty else { continue }
            guard let targets = nonImportantByValue[val], !targets.isEmpty else {
                absorbedExceptions.insert(index)
                continue
            }
            if let subtraction = ValueExceptionSubtraction(rule),
               applySubtraction(subtraction, to: targets, in: active, adjustments: &directiveAdjustments, dropped: &droppedDirectives) {
                absorbedExceptions.insert(index)
            }
        }

        // Collect fallback exclusions from scoped lists with unexpressible excluded entities.
        var fallbackDropValues = Set<String>()
        var narrowedScopedAllows: [DeclarativeRule] = []
        for scoped in scopedRemoveParamExceptions {
            let val = normalizedRemoveParamValue(scoped.rule.removeParamValue)
            if !val.isEmpty && (nonImportantByValue[val]?.isEmpty ?? true) { continue }
            guard let built = buildRules(from: scoped.rule, vocabulary: vocabulary) else { continue }
            let narrowed = narrowScopedAllowRules(
                built.rules, rule: scoped.rule,
                excludedSites: scoped.excludedSites, includedSites: scoped.includedSites
            )
            if let rules = narrowed {
                narrowedScopedAllows.append(contentsOf: rules)
            } else {
                fallbackDropValues.insert(val)
            }
        }
        narrowedScopedAllows.forEach { rule in
            exceptionRules += 1
            admit(rule)
        }

        for (index, rule) in active.enumerated() {
            removeParamRules += 1
            if rule.isException {
                exceptionRules += 1
                if absorbedExceptions.contains(index) { continue }
                guard let built = buildRules(from: rule, vocabulary: vocabulary) else {
                    skippedRules += 1
                    continue
                }
                built.rules.forEach(admit)
                continue
            }
            if droppedDirectives.contains(index) { continue }
            let val = normalizedRemoveParamValue(rule.removeParamValue)
            if !rule.options.contains("important") && (fallbackDropValues.contains("") || fallbackDropValues.contains(val)) {
                continue
            }
            let adjustment = directiveAdjustments[index]
            guard let probe = buildRules(from: rule, vocabulary: vocabulary, nameLimit: 1, adjustment: adjustment) else {
                skippedRules += 1
                continue
            }
            if probe.unbuiltRules == 0 {
                probe.rules.forEach(admit)
            } else {
                let r = probe.rules.first.map(rank) ?? 0
                let perName = max(1, probe.rules.count)
                let room = max(maxGeneratedRules - sourceRulesInOrder.count, maxGeneratedRules - redirectRulesByRank[r].count)
                let namesNeeded = (room + perName - 1) / perName
                if namesNeeded <= 1 {
                    probe.rules.forEach(admit)
                    generatedSourceRuleCount += probe.unbuiltRules
                } else if let expanded = buildRules(from: rule, vocabulary: vocabulary, nameLimit: namesNeeded, adjustment: adjustment) {
                    expanded.rules.forEach(admit)
                    generatedSourceRuleCount += expanded.unbuiltRules
                }
            }
        }

        let admittedSourceRules: [DeclarativeRule]
        if generatedSourceRuleCount <= availableSourceCapacity {
            admittedSourceRules = sourceRulesInOrder
        } else if protectiveRules.count >= availableSourceCapacity {
            // Never keep stripping rules when protections alone consume the
            // budget. This avoids widening behavior by dropping exceptions.
            admittedSourceRules = Array(protectiveRules.prefix(availableSourceCapacity))
        } else {
            let redirectCapacity = availableSourceCapacity - protectiveRules.count
            admittedSourceRules = protectiveRules + Array(redirectRulesByRank.reversed().joined().prefix(redirectCapacity))
        }

        var rules = disabledRules + admittedSourceRules
        for index in rules.indices {
            rules[index].id = ruleIDBase + index
        }
        let truncatedRules = max(0, generatedSourceRuleCount - admittedSourceRules.count)
        let resourceRedirectRules = rules.reduce(into: 0) { count, rule in
            if rule.action.redirect?.extensionPath != nil || rule.action.redirect?.regexSubstitution != nil { count += 1 }
        }
        let data = try encode(rules)
        return (rules, data, Summary(
            generatedRules: rules.count, removeParamRules: removeParamRules, exceptionRules: exceptionRules,
            skippedRules: skippedRules, truncatedRules: truncatedRules, disabledSiteAllowRules: disabledAllowRulesCount,
            resourceRedirectRules: resourceRedirectRules, version: sha256Hex(data: data)
        ))
    }

    /// `blockedCount` writes the blocked-request count's rules; otherwise
    /// their file is emptied.
    private static let generationLock = NSLock()
    /// Serializes writers across processes. The app and the extension can both save.
    static let saveLockFilename = ".remove-param-dnr-rules.lock"
    private static let saveLockTimeoutSeconds: TimeInterval = 5

    public static func saveRules(
        for filters: [FilterList], disabledSites: [String], blockedCount: Bool,
        groupIdentifier: String, regexRedirects: [RegexRedirectPreference.Rule]? = nil,
        containerURL explicitContainerURL: URL? = nil
    ) throws -> Summary {
        try saveRules(
            for: filters, disabledSites: disabledSites, blockedCount: blockedCount,
            groupIdentifier: groupIdentifier, regexRedirects: regexRedirects,
            containerURL: explicitContainerURL, suspension: SuspensionGuard.shared, beforeCommit: nil
        )
    }

    static func saveRules(
        for filters: [FilterList], disabledSites: [String], blockedCount: Bool,
        groupIdentifier: String, regexRedirects: [RegexRedirectPreference.Rule]? = nil,
        containerURL explicitContainerURL: URL? = nil, suspension: SuspensionGuard?,
        beforeCommit: (() -> Void)? = nil
    ) throws -> Summary {
        generationLock.lock()
        defer { generationLock.unlock() }
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let resolvedRegexRedirects = regexRedirects ?? RegexRedirectPreference.rules(groupIdentifier: groupIdentifier)
        let lockURL = containerURL.appendingPathComponent(saveLockFilename, isDirectory: false)
        let disabledRules = generateDisabledSiteRules(disabledSites)
        let disabledRulesData = try encodeRules(disabledRules)

        // Extract filter lines, generate rules, and encode JSON outside the app
        // group flock so iOS cannot suspend while holding a file lock (0xDEAD10CC).
        let inputKey = generationInputKey(for: filters, blockedCount: blockedCount, regexRedirects: resolvedRegexRedirects, containerURL: containerURL)
        func reuseIfCurrent() throws -> Summary? {
            guard let current = savedGeneration(containerURL: containerURL), current.inputKey == inputKey,
                  rulesFilesExist(containerURL: containerURL) else { return nil }
            try writeDisabledSiteRulesIfChanged(disabledRulesData, count: disabledRules.count, containerURL: containerURL)
            let carveOuts = saveRedirectCarveOutLines(current.carveOutLines, version: current.summary.version, containerURL: containerURL)
            return current.summary.with(disabledSiteAllowRules: disabledRules.count, redirectCarveOuts: carveOuts)
        }
        if savedGeneration(containerURL: containerURL)?.inputKey == inputKey, rulesFilesExist(containerURL: containerURL),
           let reused = try FileLock.withLock(at: lockURL, timeout: saveLockTimeoutSeconds, suspension: suspension, reuseIfCurrent) {
            return reused
        }

        let extracted = extractedDNRSourceRules(for: filters, containerURL: containerURL, includeBlockedCount: blockedCount)
        let generated = try generateRulesEncoded(
            from: extracted.removeParam, redirectSources: extracted.redirectSources,
            scopedRedirectSources: extracted.scopedRedirectSources,
            untrustedRedirectSources: extracted.untrustedRedirectSources,
            regexRedirects: resolvedRegexRedirects, disabledSites: [],
            scopedRemoveParamExceptions: extracted.scopedRemoveParamExceptions, encode: encodeRules
        )
        let blockedCountRules = blockedCount ? generateBlockedCountRules(from: extracted.blockedCount) : []
        let carveOutLines = redirectCarveOutLines(for: generated.rules)
        let pageRulesData = try JSONEncoder().encode(extracted.pageRules)
        let blockedCountData = try encodeRules(blockedCountRules)
        beforeCommit?()

        let (summary, didWrite) = try FileLock.withLock(at: lockURL, timeout: saveLockTimeoutSeconds, suspension: suspension) { () -> (Summary, Bool) in
            try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(legacyExtractionCacheFilename))
            if let cacheData = extracted.cacheData {
                try? FilterArtifactStorage.write(cacheData, to: containerURL.appendingPathComponent(extractionCacheFilename))
            }
            if let reused = try reuseIfCurrent() { return (reused, false) }
            try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(generationStateFilename))
            try FilterArtifactStorage.write(pageRulesData, to: containerURL.appendingPathComponent(pageRulesFilename))
            try writeRuleFile(generated.data, count: generated.rules.count, version: generated.summary.version, to: containerURL.appendingPathComponent(rulesFilename))
            try writeRuleFile(blockedCountData, count: blockedCountRules.count, to: containerURL.appendingPathComponent(blockedCountRulesFilename))
            try writeDisabledSiteRulesIfChanged(disabledRulesData, count: disabledRules.count, containerURL: containerURL)
            let carveOuts = saveRedirectCarveOutLines(carveOutLines, version: generated.summary.version, containerURL: containerURL)
            let baseSummary = generated.summary.with(disabledSiteAllowRules: 0, redirectCarveOuts: carveOuts)
            saveGeneration(SavedGeneration(schema: generationSchema, inputKey: inputKey, summary: baseSummary, carveOutLines: carveOutLines), containerURL: containerURL)
            return (baseSummary.with(disabledSiteAllowRules: disabledRules.count, redirectCarveOuts: carveOuts), true)
        }
        if didWrite {
            os_log(.info, "Saved %d DNR rules (%d source removeparam, %d exceptions, %d skipped, %d truncated, %d disabled-site allow rules, %d resource redirects, %d native carve-outs, %d blocked-count rules)",
                   summary.generatedRules, summary.removeParamRules, summary.exceptionRules, summary.skippedRules,
                   summary.truncatedRules, summary.disabledSiteAllowRules, summary.resourceRedirectRules,
                   summary.redirectCarveOuts, blockedCountRules.count)
        }
        return summary
    }

    /// Writes only `disabled_sites_dnr_rules.json`, leaving the base DNR files untouched.
    @discardableResult
    public static func saveDisabledSiteRules(
        _ disabledSites: [String], groupIdentifier: String, containerURL explicitContainerURL: URL? = nil
    ) throws -> (ruleCount: Int, needsBaseMigration: Bool) {
        try saveDisabledSiteRules(disabledSites, groupIdentifier: groupIdentifier, containerURL: explicitContainerURL, suspension: SuspensionGuard.shared)
    }

    @discardableResult
    static func saveDisabledSiteRules(
        _ disabledSites: [String], groupIdentifier: String, containerURL explicitContainerURL: URL? = nil, suspension: SuspensionGuard?
    ) throws -> (ruleCount: Int, needsBaseMigration: Bool) {
        generationLock.lock()
        defer { generationLock.unlock() }
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let disabledRules = generateDisabledSiteRules(disabledSites)
        let disabledRulesData = try encodeRules(disabledRules)
        let lockURL = containerURL.appendingPathComponent(saveLockFilename, isDirectory: false)
        return try FileLock.withLock(
            at: lockURL,
            timeout: saveLockTimeoutSeconds,
            suspension: suspension
        ) {
            try writeDisabledSiteRulesIfChanged(disabledRulesData, count: disabledRules.count, containerURL: containerURL)
            let needsBaseMigration = savedGeneration(containerURL: containerURL) == nil
                && [rulesFilename, blockedCountRulesFilename].contains { hasNonEmptyRuleFile(at: containerURL.appendingPathComponent($0)) }
            return (disabledRules.count, needsBaseMigration)
        }
    }

    private static func writeDisabledSiteRulesIfChanged(_ data: Data, count: Int, containerURL: URL) throws {
        let url = containerURL.appendingPathComponent(disabledSiteRulesFilename)
        if (try? Data(contentsOf: url)) != data { try writeRuleFile(data, count: count, to: url) }
    }

    private static func hasNonEmptyRuleFile(at url: URL) -> Bool {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0) > Int64(emptyRulesData.count)
    }

    /// Snapshot of published DNR base files so a failed rebuild can restore the
    /// previously active rules without reverting concurrent disabled-site toggles.
    struct PublishedSnapshot: Sendable {
        let files: [String: Data?]
    }

    private static let publishedBaseFilenames = [
        rulesFilename, pageRulesFilename, blockedCountRulesFilename,
        redirectCarveOutsFilename, generationStateFilename
    ]

    static func capturePublishedSnapshot(
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil
    ) -> PublishedSnapshot? {
        guard let containerURL = explicitContainerURL
            ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
        else { return nil }
        var files: [String: Data?] = [:]
        for name in publishedBaseFilenames {
            files[name] = try? Data(contentsOf: containerURL.appendingPathComponent(name))
        }
        return PublishedSnapshot(files: files)
    }

    static func restorePublishedSnapshot(
        _ snapshot: PublishedSnapshot,
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil
    ) {
        generationLock.lock()
        defer { generationLock.unlock() }
        guard let containerURL = explicitContainerURL
            ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
        else { return }
        let lockURL = containerURL.appendingPathComponent(saveLockFilename, isDirectory: false)
        _ = try? FileLock.withLock(at: lockURL, timeout: saveLockTimeoutSeconds, suspension: SuspensionGuard.shared) {
            for name in publishedBaseFilenames {
                let url = containerURL.appendingPathComponent(name)
                if let data = snapshot.files[name] ?? nil {
                    if (try? Data(contentsOf: url)) != data {
                        try? FilterArtifactStorage.write(data, to: url)
                    }
                } else {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    // MARK: - Generation state

    /// What the saved rules were generated from. A match skips extraction,
    /// generation, and the rule writes; the carve-out check still runs.
    private struct SavedGeneration: Codable {
        let schema: Int
        let inputKey: String
        let summary: Summary
        let carveOutLines: [String]
    }

    /// Bump when the generator's output changes for the same inputs.
    private static let generationSchema = 17
    private static let generationStateFilename = "dnr-generation-state.json"

    private final class BuildMarker {}

    /// Source files count by name, size, and modification time, as in the extraction cache.
    private static func generationInputKey(
        for filters: [FilterList],
        blockedCount: Bool,
        regexRedirects: [RegexRedirectPreference.Rule],
        containerURL: URL
    ) -> String {
        let bundle = Bundle(for: BuildMarker.self)
        var canonical = "schema=\(generationSchema)\nbuild=\(bundle.infoDictionary?["CFBundleShortVersionString"] ?? "")"
        canonical += "|\(bundle.infoDictionary?["CFBundleVersion"] ?? "")\n"
        canonical += "blocked=\(blockedCount ? blockedCountExtractionFormat : 0)\n"
        canonical += "redirect=\(redirectExtractionFormat)|\(compatibilityRedirectLines)\n"
        if !regexRedirects.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(regexRedirects), let json = String(data: data, encoding: .utf8) {
                canonical += "regexRedirects=\(json)\n"
            }
        }
        for filter in filters {
            guard let sourceURL = ContentBlockerIncrementalCache.existingLocalFileURL(
                for: filter,
                containerURL: containerURL
            ) else { continue }
            canonical += "\(sourceURL.lastPathComponent)|\(fileFingerprint(at: sourceURL) ?? "missing")"
            canonical += "|\(filter.isSelected)|\(filter.isTrustedSource)|" + FilterListSiteExclusion.scopeMarker(
                excluding: filter.appliedExcludedSites, including: filter.appliedSelectedSites) + "\n"
        }
        return sha256Hex(data: Data(canonical.utf8))
    }

    private static func savedGeneration(containerURL: URL) -> SavedGeneration? {
        guard let data = try? Data(contentsOf: containerURL.appendingPathComponent(generationStateFilename)),
              let saved = try? JSONDecoder().decode(SavedGeneration.self, from: data),
              saved.schema == generationSchema
        else { return nil }
        return saved
    }

    private static func saveGeneration(_ saved: SavedGeneration, containerURL: URL) {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? FilterArtifactStorage.write(data, to: containerURL.appendingPathComponent(generationStateFilename))
    }

    private static func rulesFilesExist(containerURL: URL) -> Bool {
        [rulesFilename, pageRulesFilename, blockedCountRulesFilename].allSatisfy {
            FileManager.default.fileExists(atPath: containerURL.appendingPathComponent($0).path)
        }
    }

    // MARK: - Extraction cache

    /// Sidecar that remembers the removeparam and redirect lines extracted from
    /// each filter source, keyed by the source file's size and modification
    /// time. Site toggles regenerate DNR rules often, and re-scanning every
    /// filter list from disk each time was the dominant cost; with the sidecar
    /// only lists whose file actually changed are rescanned.
    private struct ExtractionEntry: Codable {
        var fingerprint: String
        var lines: String
        var redirectLines: String
        /// Missing in caches written before plain exceptions were kept.
        var redirectFormat: Int?
        /// Missing in caches written before the blocked-request count.
        var blockedCountLines: String?
        var blockedCountFormat: Int?
    }

    private static let extractionCacheFilename = "dnr-extraction-cache.json"
    private static let legacyExtractionCacheFilename = "removeparam-extraction-cache.json"

    static func extractedDNRSourceRules(
        for filters: [FilterList],
        containerURL: URL,
        includeBlockedCount: Bool
    ) -> (removeParam: String, scopedRemoveParamExceptions: [ScopedRemoveParamException], redirectSources: [String], scopedRedirectSources: Set<Int>, untrustedRedirectSources: Set<Int>, blockedCount: String, pageRules: [PageRule], cacheData: Data?) {
        let cacheURL = containerURL.appendingPathComponent(extractionCacheFilename)
        var cache: [String: ExtractionEntry] = [:]
        if let data = try? Data(contentsOf: cacheURL),
           let decoded = try? JSONDecoder().decode([String: ExtractionEntry].self, from: data) {
            cache = decoded
        }

        // Lists whose cached entry is stale are scanned together; the cache, the
        // result order, and the combined text stay in filter order.
        let selected = filters.filter(\.isSelected)
        let sources: [(key: String, url: URL, fingerprint: String, cached: ExtractionEntry?, filter: FilterList)] = selected.compactMap { filter in
            guard let sourceURL = ContentBlockerIncrementalCache.existingLocalFileURL(
                for: filter,
                containerURL: containerURL
            ) else { return nil }
            let key = sourceURL.lastPathComponent
            let fingerprint = fileFingerprint(at: sourceURL) ?? "missing"
            let cached = cache[key].flatMap { entry in
                entry.fingerprint == fingerprint && entry.redirectFormat == redirectExtractionFormat
                    && (!includeBlockedCount || entry.blockedCountFormat == blockedCountExtractionFormat)
                    ? entry : nil
            }
            return (key, sourceURL, fingerprint, cached, filter)
        }
        var scanned = [ExtractionEntry?](repeating: nil, count: sources.count)
        scanned.withUnsafeMutableBufferPointer { results in
            forEachSourceIndex(sources.indices.filter { sources[$0].cached == nil }) { index in
                guard let contents = try? String(contentsOf: sources[index].url, encoding: .utf8) else { return }
                results[index] = ExtractionEntry(
                    fingerprint: sources[index].fingerprint,
                    lines: extractRemoveParamLines(from: contents),
                    redirectLines: extractRedirectLines(from: contents),
                    redirectFormat: redirectExtractionFormat,
                    blockedCountLines: includeBlockedCount ? extractBlockedCountLines(from: contents) : nil,
                    blockedCountFormat: includeBlockedCount ? blockedCountExtractionFormat : nil
                )
            }
        }

        var candidates: [(String, ParsedRule)] = []
        var scopedExceptionCandidates: [ScopedRemoveParamException] = []
        var disabled = Set<String>()
        var pageRules: [PageRule] = []
        var blockedCount = ""
        var redirectSources = [compatibilityRedirectLines].filter { !$0.isEmpty }
        var scopedRedirectSources = Set<Int>()
        var untrustedRedirectSources = Set<Int>()
        var updated: [String: ExtractionEntry] = [:]
        var cacheChanged = false
        for (index, source) in sources.enumerated() {
            guard let entry = source.cached ?? scanned[index] else { continue }
            if source.cached == nil { cacheChanged = true }
            updated[source.key] = entry
            let excludedSites = source.filter.appliedExcludedSites
            let includedSites = source.filter.appliedSelectedSites
            let scoped = !excludedSites.isEmpty || includedSites != nil
            let scopedOff = includedSites?.isEmpty == true
            RuleText.forEachLine(entry.lines) { raw in
                let line = String(raw)
                guard let rule = parseRule(line) else { return }
                if rule.options.contains("badfilter") {
                    disabled.insert(ruleKey(rule))
                    return
                }
                if !scoped {
                    candidates.append((line, rule))
                } else if !scopedOff && rule.isException {
                    scopedExceptionCandidates.append(ScopedRemoveParamException(
                        rule: rule, excludedSites: excludedSites, includedSites: includedSites
                    ))
                }
                guard var page = pageRule(rule) else { return }
                page.excludedSites = excludedSites
                page.includedSites = includedSites
                pageRules.append(page)
            }
            if includeBlockedCount, let lines = entry.blockedCountLines {
                // Counting copies are real blocks. Retain exceptions from scoped
                // sources (unless list is off) but never apply blocks outside selected sites.
                if scoped {
                    if !scopedOff {
                        RuleText.forEachLine(lines) { line in
                            if !line.isEmpty && line.first != "H" && line.first != "P" {
                                blockedCount.append(contentsOf: line)
                                blockedCount.append("\n")
                            }
                        }
                    }
                } else {
                    blockedCount.append(lines)
                }
            }
            if !entry.redirectLines.isEmpty {
                if scoped { scopedRedirectSources.insert(redirectSources.count) }
                if !source.filter.isTrustedSource { untrustedRedirectSources.insert(redirectSources.count) }
                redirectSources.append(entry.redirectLines)
            }
        }

        let cacheData: Data? = (cacheChanged || updated.count != cache.count)
            ? (try? JSONEncoder().encode(updated))
            : nil
        if !disabled.isEmpty {
            pageRules.removeAll { disabled.contains(ruleKey($0.rule)) }
            scopedExceptionCandidates.removeAll { disabled.contains(ruleKey($0.rule)) }
        }
        let combined = candidates.compactMap { line, rule -> String? in
            (!disabled.isEmpty && disabled.contains(ruleKey(rule))) ? nil : line
        }.joined(separator: "\n")
        return (combined, scopedExceptionCandidates, redirectSources, scopedRedirectSources, untrustedRedirectSources, blockedCount, pageRules, cacheData)
    }

    /// Scans lists in parallel on macOS. Phones scan one at a time, since each
    /// scan holds a whole list's text.
    private static func forEachSourceIndex(_ indices: [Int], _ body: (Int) -> Void) {
        #if os(macOS)
        DispatchQueue.concurrentPerform(iterations: indices.count) { body(indices[$0]) }
        #else
        indices.forEach(body)
        #endif
    }

    static func extractRemoveParamLines(from contents: String) -> String {
        var result = ""
        RuleText.forEachLine(contents) { rawLine in
            guard RuleText.containsIgnoringASCIICase(rawLine, "removeparam") else { return }
            result.append(contentsOf: rawLine)
            result.append("\n")
        }
        return result
    }

    private static func fileFingerprint(at url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modDate = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(attrs[.systemFileNumber] ?? 0)|\(size)|\(Int64(modDate * 1_000_000))"
    }

    public static func clearSavedRules(groupIdentifier: String) throws -> Summary {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try clearSavedRules(containerURL: containerURL)
    }

    static func clearSavedRules(containerURL: URL) throws -> Summary {
        generationLock.lock()
        defer { generationLock.unlock() }
        let rules: [DeclarativeRule] = []
        let lockURL = containerURL.appendingPathComponent(saveLockFilename, isDirectory: false)
        try FileLock.withLock(at: lockURL, timeout: saveLockTimeoutSeconds) {
            try saveRules(rules, containerURL: containerURL)
            try writeRuleFile(emptyRulesData, count: 0, version: emptyRulesVersion, to: containerURL.appendingPathComponent(disabledSiteRulesFilename))
            try FilterArtifactStorage.write(emptyRulesData, to: containerURL.appendingPathComponent(pageRulesFilename))
            _ = saveRedirectCarveOutLines([], version: "", containerURL: containerURL)
            try saveBlockedCountRules([], containerURL: containerURL)
            try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(generationStateFilename))
        }
        return Summary(
            generatedRules: 0,
            removeParamRules: 0,
            exceptionRules: 0,
            skippedRules: 0,
            disabledSiteAllowRules: 0,
            version: emptyRulesVersion
        )
    }

    public static func emptyRulesPayload(offset: Int, limit: Int, knownVersion: String? = nil) -> [String: Any] {
        emptyPagedRulesPayload(offset: offset, limit: limit, ruleIDBase: ruleIDBase, ruleIDLimit: ruleIDLimit, knownVersion: knownVersion)
    }

    public static func emptyDisabledSiteRulesPayload(offset: Int, limit: Int, knownVersion: String? = nil) -> [String: Any] {
        emptyPagedRulesPayload(offset: offset, limit: limit, ruleIDBase: disabledSiteRuleIDBase, ruleIDLimit: disabledSiteRuleIDLimit, knownVersion: knownVersion)
    }

    static func emptyPagedRulesPayload(
        offset: Int, limit: Int, ruleIDBase: Int, ruleIDLimit: Int, knownVersion: String?,
        version: String = emptyRulesVersion, enabled: Bool? = nil, maxLimit: Int = 500
    ) -> [String: Any] {
        let safeOffset = max(0, offset), safeLimit = max(1, min(limit, maxLimit))
        var payload: [String: Any] = [
            "ok": true, "version": version, "offset": safeOffset, "count": 0,
            "rules": [] as [[String: Any]], "ruleIdBase": ruleIDBase, "ruleIdLimit": ruleIDLimit
        ]
        if let enabled { payload["enabled"] = enabled } else { payload["limit"] = safeLimit }
        if safeOffset == 0, knownVersion == (enabled.map { "\($0):\(version)" } ?? version) { payload["unchanged"] = true }
        return payload
    }

    public static func loadRulesPayload(groupIdentifier: String, offset: Int, limit: Int, knownVersion: String? = nil) -> [String: Any] {
        loadRulesPayload(containerURL: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier), offset: offset, limit: limit, knownVersion: knownVersion)
    }

    static func loadRulesPayload(containerURL: URL?, offset: Int, limit: Int, knownVersion: String? = nil) -> [String: Any] {
        loadPagedRulesPayload(
            url: containerURL?.appendingPathComponent(rulesFilename), cache: rulesCache,
            ruleIDBase: ruleIDBase, ruleIDLimit: ruleIDLimit, label: "removeparam",
            offset: offset, limit: limit, knownVersion: knownVersion
        )
    }

    public static func loadDisabledSiteRulesPayload(groupIdentifier: String, offset: Int, limit: Int, knownVersion: String? = nil) -> [String: Any] {
        loadDisabledSiteRulesPayload(containerURL: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier), offset: offset, limit: limit, knownVersion: knownVersion)
    }

    static func loadDisabledSiteRulesPayload(containerURL: URL?, offset: Int, limit: Int, knownVersion: String? = nil) -> [String: Any] {
        guard let containerURL else { return ["ok": false, "error": "Failed to read saved disabled-site DNR rules"] }
        let url = containerURL.appendingPathComponent(disabledSiteRulesFilename)
        // Fresh launches and pre-migration containers have no slice file yet.
        guard FileManager.default.fileExists(atPath: url.path) else {
            return emptyDisabledSiteRulesPayload(offset: offset, limit: limit, knownVersion: knownVersion)
        }
        return loadPagedRulesPayload(
            url: url, cache: disabledSiteRulesCache, ruleIDBase: disabledSiteRuleIDBase, ruleIDLimit: disabledSiteRuleIDLimit,
            label: "disabled-site", failOnHeaderMiss: true, offset: offset, limit: limit, knownVersion: knownVersion
        )
    }

    static func loadPagedRulesPayload(
        url: URL?, cache: SavedRuleFileCache, ruleIDBase: Int, ruleIDLimit: Int, label: String,
        failOnHeaderMiss: Bool = false, enabled: Bool? = nil, maxLimit: Int = 500, domainBudget: Int? = nil,
        offset: Int, limit: Int, knownVersion: String?
    ) -> [String: Any] {
        let safeOffset = max(0, offset), safeLimit = max(1, min(limit, maxLimit))
        guard let url, let (header, rawData) = cache.loadHeader(at: url) else {
            if failOnHeaderMiss { return ["ok": false, "error": "Failed to read saved \(label) DNR rules"] }
            return emptyPagedRulesPayload(offset: safeOffset, limit: safeLimit, ruleIDBase: ruleIDBase, ruleIDLimit: ruleIDLimit, knownVersion: knownVersion, enabled: enabled, maxLimit: maxLimit)
        }
        var payload = emptyPagedRulesPayload(
            offset: safeOffset, limit: safeLimit, ruleIDBase: ruleIDBase, ruleIDLimit: ruleIDLimit,
            knownVersion: nil, version: header.version, enabled: enabled, maxLimit: maxLimit
        )
        if safeOffset == 0, let count = header.count, knownVersion == (enabled.map { "\($0):\(header.version)" } ?? header.version) {
            payload["count"] = count
            payload["unchanged"] = true
            return payload
        }
        if header.count == 0 { return payload }
        func decodeError(_ version: String) -> [String: Any] {
            if enabled != nil { return ["ok": false, "error": "Failed to decode saved \(label) DNR rules"] }
            return ["ok": false, "error": "Failed to decode saved \(label) DNR rules", "version": version,
                    "offset": safeOffset, "limit": safeLimit, "count": 0, "rules": [] as [[String: Any]]]
        }
        guard let (resolvedHeader, ranges, data) = cache.ruleIndex(at: url, header: header, rawData: rawData) else {
            return decodeError(header.version)
        }
        let maxEnd = min(ranges.count, safeOffset + safeLimit)
        var page: [[String: Any]] = []
        var cursor = safeOffset, domains = 0, stoppedEarly = false
        while cursor < maxEnd, !stoppedEarly {
            var batchEnd = domainBudget == nil ? maxEnd : cursor, batchBytes = 0
            while batchEnd < maxEnd && (batchEnd == cursor || batchBytes < 256 * 1024) {
                batchBytes += ranges[batchEnd].count
                batchEnd += 1
            }
            guard let batch = parseRuleSlice(in: data, ranges: ranges[cursor..<batchEnd]) else {
                cache.clearParsed(matching: resolvedHeader)
                return decodeError(resolvedHeader.version)
            }
            if let domainBudget {
                for rule in batch {
                    let ruleDomains = ((rule["condition"] as? [String: Any])?["requestDomains"] as? [Any])?.count ?? 1
                    if !page.isEmpty, domains + ruleDomains > domainBudget { stoppedEarly = true; break }
                    domains += ruleDomains
                    page.append(rule)
                }
            } else {
                page = batch
            }
            cursor = batchEnd
        }
        let end = safeOffset + page.count
        if end >= ranges.count { cache.clearParsed(matching: resolvedHeader) }
        payload["version"] = resolvedHeader.version
        payload["count"] = ranges.count
        payload["rules"] = page
        return payload
    }

    private static func parseRuleSlice(in data: Data, ranges: ArraySlice<Range<Int>>) -> [[String: Any]]? {
        guard let first = ranges.first, let last = ranges.last else { return [] }
        return autoreleasepool {
            var slice = Data(capacity: (last.upperBound - first.lowerBound) + 2)
            slice.append(0x5B)
            slice.append(data[first.lowerBound..<last.upperBound])
            slice.append(0x5D)
            guard let decoded = (try? JSONSerialization.jsonObject(with: slice)) as? [[String: Any]],
                  decoded.count == ranges.count else { return nil }
            return decoded
        }
    }

    static func savedRulesCount(containerURL: URL?) -> Int {
        guard let url = containerURL?.appendingPathComponent(rulesFilename) else { return 0 }
        return rulesCache.loadHeader(at: url)?.header.count ?? 0
    }

    static func writeRuleFile(_ data: Data, count: Int, version: String? = nil, to url: URL) throws {
        try FilterArtifactStorage.write(data, to: url)
        SavedRuleFileCache.writeSidecar(for: url, version: version ?? sha256Hex(data: data), count: count)
    }

    private static func saveRules(_ rules: [DeclarativeRule], containerURL: URL) throws {
        let data = try encodeRules(rules)
        let url = containerURL.appendingPathComponent(rulesFilename)
        try writeRuleFile(data, count: rules.count, to: url)
    }

    /// Caches lightweight file metadata (version + rule count) across checks and
    /// retains only rule byte ranges while paging through slices.
    final class SavedRuleFileCache: @unchecked Sendable {
        struct FileStamp: Equatable {
            /// Atomic writes replace the file, so its number tells rewrites apart
            /// even when the timestamp and size match.
            let fileNumber: Int
            let modified: Date
            let size: Int
        }

        struct Header: Equatable {
            let stamp: FileStamp
            let version: String
            let count: Int?
        }

        private struct RuleIndex {
            let header: Header
            let ranges: [Range<Int>]
        }

        private let lock = NSLock()
        private var header: Header?
        private var index: RuleIndex?

        var hasCachedParsedRules: Bool {
            lock.lock()
            defer { lock.unlock() }
            return index != nil
        }

        private static func sidecarURL(for url: URL) -> URL {
            url.appendingPathExtension("meta")
        }

        static func writeSidecar(for url: URL, version: String, count: Int) {
            guard let stamp = fileStamp(at: url) else { return }
            let payload = "\(stamp.fileNumber)\n\(stamp.modified.timeIntervalSinceReferenceDate.bitPattern)\n\(stamp.size)\n\(version)\n\(count)\n"
            try? FilterArtifactStorage.write(Data(payload.utf8), to: sidecarURL(for: url))
        }

        private static func readSidecar(for url: URL, matching stamp: FileStamp) -> Header? {
            guard let data = try? Data(contentsOf: sidecarURL(for: url)),
                  data.count <= 512,
                  let text = String(data: data, encoding: .utf8)
            else { return nil }
            let parts = text.split(separator: "\n", omittingEmptySubsequences: false)
            guard parts.count >= 5,
                  let fileNumber = Int(parts[0]), fileNumber == stamp.fileNumber,
                  let modBits = UInt64(parts[1]), modBits == stamp.modified.timeIntervalSinceReferenceDate.bitPattern,
                  let size = Int(parts[2]), size == stamp.size,
                  !parts[3].isEmpty,
                  let count = Int(parts[4]), count >= 0
            else { return nil }
            return Header(stamp: stamp, version: String(parts[3]), count: count)
        }

        private static func fileStamp(at url: URL) -> FileStamp? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.intValue,
                  let modified = attributes[.modificationDate] as? Date,
                  let size = (attributes[.size] as? NSNumber)?.intValue
            else { return nil }
            return FileStamp(fileNumber: fileNumber, modified: modified, size: size)
        }

        func loadHeader(at url: URL) -> (header: Header, rawData: Data?)? {
            guard let stamp = Self.fileStamp(at: url) else {
                lock.lock(); header = nil; index = nil; lock.unlock()
                return nil
            }
            lock.lock()
            if let cached = header, cached.stamp == stamp { lock.unlock(); return (cached, nil) }
            lock.unlock()

            if let sidecar = Self.readSidecar(for: url, matching: stamp) {
                lock.lock()
                header = sidecar
                if index?.header != sidecar { index = nil }
                lock.unlock()
                return (sidecar, nil)
            }

            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            let nextHeader = Header(
                stamp: stamp,
                version: RemoveParamDNRRuleGenerator.sha256Hex(data: data),
                count: ContentBlockerRuleArray.count(data)
            )
            lock.lock()
            header = nextHeader
            if index?.header != nextHeader { index = nil }
            lock.unlock()
            return (nextHeader, data)
        }

        func ruleIndex(at url: URL, header: Header, rawData: Data?) -> (header: Header, ranges: [Range<Int>], data: Data)? {
            lock.lock()
            let cachedRanges = (index?.header == header) ? index?.ranges : nil
            lock.unlock()

            let data: Data
            let stampMatches: Bool
            if let rawData {
                data = rawData
                stampMatches = true
            } else {
                let stampBefore = Self.fileStamp(at: url)
                guard let diskData = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    lock.lock()
                    if self.header == header { self.header = nil; self.index = nil }
                    lock.unlock()
                    return nil
                }
                let stampAfter = Self.fileStamp(at: url)
                data = diskData
                stampMatches = stampBefore == header.stamp && stampAfter == header.stamp
            }

            if let cachedRanges, stampMatches {
                return (header, cachedRanges, data)
            }

            guard let ranges = ContentBlockerRuleArray.objectRanges(in: data) else { return nil }
            let resolvedHeader: Header
            if stampMatches, header.count == ranges.count {
                resolvedHeader = header
            } else {
                let diskVersion = RemoveParamDNRRuleGenerator.sha256Hex(data: data)
                resolvedHeader = Header(
                    stamp: Self.fileStamp(at: url) ?? header.stamp,
                    version: diskVersion,
                    count: ranges.count
                )
            }

            lock.lock()
            if resolvedHeader.version != header.version {
                if resolvedHeader.stamp != header.stamp {
                    self.header = resolvedHeader
                    index = RuleIndex(header: resolvedHeader, ranges: ranges)
                } else if self.header == header {
                    self.header = nil; index = nil
                }
            } else if self.header == header {
                index = RuleIndex(header: header, ranges: ranges)
            }
            lock.unlock()
            return (resolvedHeader, ranges, data)
        }

        func clearParsed(matching header: Header) {
            lock.lock()
            if index?.header == header {
                index = nil
            }
            lock.unlock()
        }
    }

    private static let rulesCache = SavedRuleFileCache()
    private static let disabledSiteRulesCache = SavedRuleFileCache()

    static var hasCachedParsedRules: Bool {
        rulesCache.hasCachedParsedRules
    }

    static var hasCachedParsedDisabledSiteRules: Bool {
        disabledSiteRulesCache.hasCachedParsedRules
    }

    /// The rules viewer counts both network transforms and page-only selectors.
    static func supportsRule(_ line: String, vocabulary: NameVocabulary) -> Bool? {
        guard let parsed = parseRule(line) else { return supportsURITransformRule(line) }
        if buildRules(from: parsed, vocabulary: vocabulary, nameLimit: 1)?.rules.isEmpty == false { return true }
        guard let page = pageRule(parsed) else { return false }
        let types = resourceTypes(from: page.rule.options.map(optionNameAndValue))
        return (types?.contains("main_frame") ?? true) && !page.rule.options.contains("third-party")
    }

    private static func partyOption(from pairs: [(name: String, value: String?)]) -> String? {
        if pairs.contains(where: { $0.name == "third-party" }) { return "thirdParty" }
        return pairs.contains(where: { $0.name == "~third-party" }) ? "firstParty" : nil
    }

    private struct DirectiveAdjustment {
        var extraExcludedRequestDomains = Set<String>()
        var extraExcludedDomains = Set<String>()
        var narrowedDomains: [String]? = nil
    }

    private struct ValueExceptionSubtraction {
        enum Scope { case all, requestDomains([String]), domains([String]) }
        let scope: Scope, types: Set<String>, party: String?

        init?(_ rule: ParsedRule) {
            let pairs = rule.options.map(optionNameAndValue)
            guard !containsUnsupportedCriticalOptions(pairs),
                  !pairs.contains(where: { ["method", "denyallow", "match-case"].contains($0.name) }),
                  let dom = parseDomainOption(named: "domain", from: pairs),
                  let to = parseDomainOption(named: "to", from: pairs),
                  dom.excluded.isEmpty, to.excluded.isEmpty
            else { return nil }
            let resolvedTypes = resourceTypes(from: pairs) ?? defaultRemoveParamResourceTypes
            guard !resolvedTypes.isEmpty else { return nil }
            types = Set(resolvedTypes); party = partyOption(from: pairs)
            let pat = rule.pattern.trimmingCharacters(in: .whitespaces), emptyPat = pat.isEmpty || pat == "*"
            if emptyPat && dom.included.isEmpty && to.included.isEmpty { scope = .all }
            else if emptyPat && dom.included.isEmpty && !to.included.isEmpty { scope = .requestDomains(to.included) }
            else if emptyPat && !dom.included.isEmpty && to.included.isEmpty { scope = .domains(dom.included) }
            else if dom.included.isEmpty && to.included.isEmpty, let host = anchoredHost(pat),
                    ["||\(host)", "||\(host)^", "||\(host)/", "||\(host)^|"].contains(pat.lowercased()),
                    let ascii = asciiDomain(host) { scope = .requestDomains([ascii]) }
            else { return nil }
        }
    }

    private static func applySubtraction(
        _ sub: ValueExceptionSubtraction, to targets: [Int], in active: [ParsedRule],
        adjustments: inout [Int: DirectiveAdjustment], dropped: inout Set<Int>
    ) -> Bool {
        var pendingAdj = adjustments, pendingDrop = dropped
        for idx in targets where !pendingDrop.contains(idx) {
            let dir = active[idx], pairs = dir.options.map(optionNameAndValue)
            guard (resourceTypes(from: pairs) ?? defaultRemoveParamResourceTypes).allSatisfy(sub.types.contains),
                  sub.party == nil || sub.party == partyOption(from: pairs) else { return false }
            switch sub.scope {
            case .all: pendingDrop.insert(idx)
            case let .requestDomains(hosts):
                let hostIdx = DomainIndex(hosts)
                if let h = anchoredHost(dir.pattern).flatMap(asciiDomain), hostIdx.containsSameOrParent(of: h) { pendingDrop.insert(idx); continue }
                if let to = parseDomainOption(named: "to", from: pairs), !to.included.isEmpty,
                   to.included.allSatisfy({ hostIdx.containsSameOrParent(of: $0) }) { pendingDrop.insert(idx); continue }
                var adj = pendingAdj[idx] ?? DirectiveAdjustment()
                guard adj.extraExcludedRequestDomains.count + hosts.count <= maxSubtractedExcludedDomains else { return false }
                adj.extraExcludedRequestDomains.formUnion(hosts); pendingAdj[idx] = adj
            case let .domains(sites):
                guard let dom = parseDomainOption(named: "domain", from: pairs) else { return false }
                let siteIdx = DomainIndex(sites)
                var adj = pendingAdj[idx] ?? DirectiveAdjustment()
                if let inc = adj.narrowedDomains ?? (dom.included.isEmpty ? nil : dom.included) {
                    var kept: [String] = []
                    for d in inc {
                        let rm = siteIdx.removeAt(d) ?? Int.max
                        if let ch = siteIdx.minChild[d], ch < rm { return false }
                        if rm == Int.max { kept.append(d) }
                    }
                    if kept.isEmpty { pendingDrop.insert(idx); continue }
                    adj.narrowedDomains = kept
                } else {
                    guard adj.extraExcludedDomains.count + sites.count <= maxSubtractedExcludedDomains else { return false }
                    adj.extraExcludedDomains.formUnion(sites)
                }
                pendingAdj[idx] = adj
            }
        }
        adjustments = pendingAdj; dropped = pendingDrop
        return true
    }

    private static func narrowScopedAllowRules(
        _ rules: [DeclarativeRule], rule: ParsedRule, excludedSites: [String], includedSites: [String]?
    ) -> [DeclarativeRule]? {
        func narrowPair(_ inc: inout [String]?, _ excl: inout [String]?, by sites: [String], index: DomainIndex, isInclude: Bool) -> Bool {
            if isInclude {
                if let cur = inc {
                    let inter = DomainIndex.intersect(cur, sites, bIndex: index)
                    guard !inter.isEmpty else { return false }
                    inc = inter
                } else if let curEx = excl {
                    let exSet = Set(curEx)
                    let kept = sites.filter { !selfAndParents(of: $0).contains { exSet.contains(String($0)) } }
                    guard !kept.isEmpty else { return false }
                    inc = kept; excl = nil
                } else { inc = sites }
            } else if let cur = inc {
                let kept = cur.filter { !index.containsSameOrParent(of: $0) }
                guard !kept.isEmpty else { return false }
                inc = kept
            } else {
                excl = Array(Set((excl ?? []) + sites)).sorted()
            }
            return true
        }
        if let selected = includedSites {
            let clean = selected.compactMap { $0.hasSuffix(".*") ? nil : asciiDomain($0) }.uniqued().sorted()
            guard !clean.isEmpty else { return [] }
            let idx = DomainIndex(clean)
            return rules.compactMap { item -> DeclarativeRule? in
                var r = item
                let useInit = r.condition.initiatorDomains != nil || r.condition.excludedInitiatorDomains != nil
                let ok = useInit
                    ? narrowPair(&r.condition.initiatorDomains, &r.condition.excludedInitiatorDomains, by: clean, index: idx, isInclude: true)
                    : narrowPair(&r.condition.domains, &r.condition.excludedDomains, by: clean, index: idx, isInclude: true)
                return ok ? r : nil
            }
        }
        let cleanEx = excludedSites.compactMap { $0.hasSuffix(".*") ? nil : asciiDomain($0) }.uniqued().sorted()
        if excludedSites.contains(where: { $0.hasSuffix(".*") }) {
            let hasScope = !rule.pattern.trimmingCharacters(in: .whitespaces).isEmpty
                || rule.options.contains { $0.hasPrefix("domain=") || $0.hasPrefix("to=") }
            return hasScope ? rules : nil
        }
        guard !cleanEx.isEmpty else { return rules }
        let idx = DomainIndex(cleanEx)
        return rules.compactMap { item -> DeclarativeRule? in
            var r = item
            let useInit = r.condition.initiatorDomains != nil || r.condition.excludedInitiatorDomains != nil
            let ok = useInit
                ? narrowPair(&r.condition.initiatorDomains, &r.condition.excludedInitiatorDomains, by: cleanEx, index: idx, isInclude: false)
                : narrowPair(&r.condition.domains, &r.condition.excludedDomains, by: cleanEx, index: idx, isInclude: false)
            return ok ? r : nil
        }
    }

    private static func normalizedRemoveParamValue(_ value: String?) -> String {
        let v = value ?? ""
        return v == "|" ? "" : v
    }

    private static func buildRules(
        from parsed: ParsedRule,
        vocabulary: NameVocabulary,
        nameLimit: Int? = nil,
        adjustment: DirectiveAdjustment? = nil
    ) -> (rules: [DeclarativeRule], unbuiltRules: Int)? {
        let options = parsed.options.map { optionNameAndValue($0).name }
        if options.contains("badfilter") || parsed.options.contains(where: { $0.hasPrefix("~removeparam") }) {
            return nil
        }

        let value = normalizedRemoveParamValue(parsed.removeParamValue)
        let isRegex = isRegexRemoveValue(value)
        let values: [String]
        var unbuiltNames = 0
        if parsed.isException {
            values = [""]
        } else if isRegex {
            guard let matched = vocabulary.literalNames(matching: value), !matched.isEmpty else { return nil }
            if let nameLimit, matched.count > nameLimit {
                let take = max(1, nameLimit)
                values = Array(matched.prefix(take))
                unbuiltNames = matched.count - take
            } else {
                values = matched
            }
        } else {
            values = [value]
        }

        let priority = parsed.isException ? 10_000 : (options.contains("important") ? 15_000 : 4)
        var rules: [DeclarativeRule] = []
        var rulesPerName = 0
        for itemValue in values {
            guard let conditions = makeConditions(parsed: parsed, removeValue: itemValue, adjustment: adjustment),
                  !conditions.isEmpty else { return nil }
            let action: RuleAction
            if parsed.isException {
                action = RuleAction(type: "allow", redirect: nil)
            } else if itemValue.isEmpty {
                action = RuleAction(type: "redirect", redirect: Redirect(transform: URLTransform(query: "")))
            } else {
                guard isSupportedLiteralParameterName(itemValue) else { return nil }
                action = RuleAction(type: "redirect", redirect: Redirect(transform: URLTransform(
                    queryTransform: QueryTransform(removeParams: [itemValue]))))
            }
            let before = rules.count
            for baseCondition in conditions {
                var condition = baseCondition
                guard condition.resourceTypes != [] else { return nil }
                if condition.domains != nil || condition.excludedDomains != nil {
                    // Safari's legacy domains means top-document, not the initiating
                    // frame. A main-frame request is its own document in uBO.
                    if condition.resourceTypes?.contains("main_frame") == true {
                        var document = condition
                        document.resourceTypes = ["main_frame"]
                        rules.append(DeclarativeRule(id: 0, priority: priority, action: action, condition: document))
                    }
                    condition.resourceTypes?.removeAll { $0 == "main_frame" }
                    condition.initiatorDomains = condition.domains
                    condition.excludedInitiatorDomains = condition.excludedDomains
                    condition.domains = nil; condition.excludedDomains = nil
                }
                if condition.resourceTypes != [] {
                    rules.append(DeclarativeRule(id: 0, priority: priority, action: action, condition: condition))
                }
            }
            rulesPerName = rules.count - before
        }

        return (rules, unbuiltNames * max(1, rulesPerName))
    }

    /// The options start at the first `$` whose tail has a `removeparam` option,
    /// scanning in O(n) by probing subsequent `$` positions only up to the next `$`.
    private static func optionsAndPattern(in line: String) -> (String, [String], String)? {
        let hasRegexPattern = line.hasPrefix("/") && line.contains("/$")
        var search = line.startIndex
        var tailWasSplit = false
        while let dollar = line[search...].firstIndex(of: "$") {
            let tailStart = line.index(after: dollar)
            search = tailStart
            if hasRegexPattern, line[..<dollar].last != "/" { continue }
            var probe = line[tailStart...]
            var sliced = false
            if tailWasSplit, let nextDollar = probe.firstIndex(of: "$") {
                probe = probe[...nextDollar]
                sliced = true
            }
            let probedOptions = splitOptions(String(probe))
            if let match = probedOptions.lazy.map(optionNameAndValue).first(where: { $0.name == "removeparam" }) {
                let fullOptions = sliced ? splitOptions(String(line[tailStart...])) : probedOptions
                let fullValue = sliced
                    ? (fullOptions.lazy.map(optionNameAndValue).first(where: { $0.name == "removeparam" })?.value ?? "")
                    : (match.value ?? "")
                return (String(line[..<dollar]).trimmingCharacters(in: .whitespaces), fullOptions, fullValue)
            }
            tailWasSplit = true
        }
        return nil
    }

    static func parseRule(_ rawLine: String) -> ParsedRule? {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        guard !line.hasPrefix("!") && !line.hasPrefix("#") && !line.hasPrefix("[") else { return nil }

        let isException = line.hasPrefix("@@")
        if isException { line.removeFirst(2) }

        guard let (pattern, options, removeParamValue) = optionsAndPattern(in: line) else { return nil }
        return ParsedRule(
            isException: isException,
            pattern: pattern,
            removeParamValue: removeParamValue,
            options: options
        )
    }

    static func splitOptions(_ text: String) -> [String] {
        var result: [String] = [], token = ""
        var inRegex = false, escaped = false
        for char in text {
            if char == "," && !inRegex && !escaped {
                result.append(token); token = ""; continue
            }
            if char == "/" && !escaped {
                if inRegex { inRegex = false }
                else if token == "removeparam=" || token == "removeparam=~" { inRegex = true }
            }
            token.append(char)
            if char == "\\" && !escaped { escaped = true } else { escaped = false }
        }
        result.append(token)
        return result.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { option in
            let pair = optionNameAndValue(option)
            let name = ["from": "domain", "3p": "third-party", "1p": "~third-party",
                        "~3p": "~third-party", "~1p": "third-party"][pair.name] ?? pair.name
            return name + (pair.value.map { "=" + $0 } ?? "")
        }
    }

    static func ruleKey(_ rule: ParsedRule) -> String {
        (rule.isException ? "@@" : "") + rule.pattern + "$" + rule.options
            .filter { $0 != "badfilter" }.sorted().joined(separator: ",")
    }

    static func activeRules(_ text: String) -> [ParsedRule] {
        var rules: [ParsedRule] = []
        var disabled = Set<String>()
        RuleText.forEachLine(text) { line in
            guard let rule = parseRule(String(line)) else { return }
            if rule.options.contains("badfilter") { disabled.insert(ruleKey(rule)) }
            else { rules.append(rule) }
        }
        if !disabled.isEmpty { rules.removeAll { disabled.contains(ruleKey($0)) } }
        return rules
    }

    static func optionNameAndValue(_ option: String) -> (name: String, value: String?) {
        let parts = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = parts.count > 1 ? String(parts[1]) : nil
        return (name, value)
    }

    private static func hasSpecificURLPattern(_ rawPattern: String) -> Bool {
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !(trimmed.hasPrefix("/") && trimmed.hasSuffix("/") && trimmed.count > 1) else { return false }
        var rest = trimmed.lowercased()
        for token in ["https", "http", "wss", "ws"] { rest = rest.replacingOccurrences(of: token, with: "") }
        return !rest.allSatisfy { "*|^:/?.".contains($0) }
    }

    private static func makeConditions(
        parsed: ParsedRule,
        removeValue: String,
        adjustment: DirectiveAdjustment? = nil
    ) -> [RuleCondition]? {
        let optionPairs = parsed.options.map(optionNameAndValue)
        guard !containsUnsupportedCriticalOptions(optionPairs),
              isSupportedRemoveParamValue(removeValue)
        else { return nil }

        let isURLRegex = parsed.pattern.hasPrefix("/") && parsed.pattern.hasSuffix("/") && parsed.pattern.count > 1
        var urlFilter = normalizeURLFilterPattern(parsed.pattern)
        if !parsed.isException && !isURLRegex && !removeValue.isEmpty {
            guard let token = removeParamURLFilterToken(for: removeValue) else { return nil }
            urlFilter = urlFilter.map { $0 + "*" + token } ?? token
        }

        var base = RuleCondition()
        base.urlFilter = urlFilter
        if isURLRegex {
            let regexBody = String(parsed.pattern.dropFirst().dropLast())
            guard compileRegex(regexBody) != nil else { return nil }
            base.regexFilter = regexBody
        }
        base.resourceTypes = resourceTypes(from: optionPairs)
        if base.resourceTypes == [] { return nil }
        if base.resourceTypes == nil { base.resourceTypes = defaultRemoveParamResourceTypes }

        guard let domains = parseDomainOptionWithEntities(named: "domain", from: optionPairs),
              let toDomains = parseDomainOptionWithEntities(named: "to", from: optionPairs),
              let denyAllow = parseDomainOptionWithEntities(named: "denyallow", from: optionPairs),
              denyAllow.excluded.isEmpty, denyAllow.excludedEntities.isEmpty
        else { return nil }

        let hasAnyEntity = !domains.includedEntities.isEmpty || !domains.excludedEntities.isEmpty
            || !toDomains.includedEntities.isEmpty || !toDomains.excludedEntities.isEmpty
            || !denyAllow.includedEntities.isEmpty
        if !parsed.isException && hasAnyEntity { return nil }

        if let method = optionPairs.first(where: { $0.name == "method" }) {
            guard let value = method.value, let methods = parseMethodsOption(value) else { return nil }
            base.requestMethods = methods
        }
        base.domainType = partyOption(from: optionPairs)
        if optionPairs.contains(where: { $0.name == "match-case" }) { base.isUrlFilterCaseSensitive = true }

        let hasDomainEntity = !domains.includedEntities.isEmpty || !domains.excludedEntities.isEmpty
        let hasToEntity = !toDomains.includedEntities.isEmpty || !toDomains.excludedEntities.isEmpty
        let hasDenyEntity = !denyAllow.includedEntities.isEmpty
        if hasAnyEntity {
            if hasSpecificURLPattern(parsed.pattern) {
                var cond = base
                if !hasDomainEntity {
                    if !domains.included.isEmpty { cond.domains = domains.included }
                    if !domains.excluded.isEmpty { cond.excludedDomains = domains.excluded }
                }
                let exclReq = (hasToEntity ? [] : toDomains.excluded) + (hasDenyEntity ? [] : denyAllow.included)
                if !hasToEntity, !toDomains.included.isEmpty { cond.requestDomains = toDomains.included }
                if !exclReq.isEmpty { cond.excludedRequestDomains = Array(Set(exclReq)).sorted() }
                return [cond]
            }
            guard parsed.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  domains.excludedEntities.isEmpty, toDomains.excludedEntities.isEmpty, !hasDenyEntity,
                  !(hasDomainEntity && hasToEntity)
            else { return nil }
            var template = base
            let exclReq = (toDomains.excluded + denyAllow.included).sorted()
            if !exclReq.isEmpty { template.excludedRequestDomains = exclReq }
            if !hasDomainEntity {
                if !domains.included.isEmpty { template.domains = domains.included }
                if !domains.excluded.isEmpty { template.excludedDomains = domains.excluded }
            }
            if !hasToEntity, !toDomains.included.isEmpty { template.requestDomains = toDomains.included }
            var out: [RuleCondition] = []
            if hasToEntity {
                if !toDomains.included.isEmpty { var lit = template; lit.requestDomains = toDomains.included; out.append(lit) }
                out += toDomains.includedEntities.map { entity -> RuleCondition in
                    var e = template; e.urlFilter = "||\(entity)."; return e
                }
            } else {
                if !domains.included.isEmpty {
                    var lit = template; lit.domains = domains.included
                    if !domains.excluded.isEmpty { lit.excludedDomains = domains.excluded }
                    out.append(lit)
                }
                if template.resourceTypes?.contains("main_frame") == true {
                    out += domains.includedEntities.map { entity -> RuleCondition in
                        var e = template; e.urlFilter = "||\(entity)."; e.resourceTypes = ["main_frame"]; return e
                    }
                }
            }
            return out.isEmpty ? nil : out
        }

        var condition = base
        let finalDomains = adjustment?.narrowedDomains ?? domains.included
        let finalExcludedDomains = adjustment.map { Array(Set(domains.excluded + $0.extraExcludedDomains)).sorted() } ?? domains.excluded
        let finalExcludedReq = adjustment.map { Array(Set(toDomains.excluded + denyAllow.included + $0.extraExcludedRequestDomains)).sorted() }
            ?? (toDomains.excluded + denyAllow.included).sorted()
        if !finalDomains.isEmpty { condition.domains = finalDomains }
        if !finalExcludedDomains.isEmpty { condition.excludedDomains = finalExcludedDomains }
        if !toDomains.included.isEmpty { condition.requestDomains = toDomains.included }
        if !finalExcludedReq.isEmpty { condition.excludedRequestDomains = finalExcludedReq }
        return [condition]
    }

    static func containsUnsupportedCriticalOptions(_ options: [(name: String, value: String?)]) -> Bool {
        for option in options {
            if ["~object", "~object-subrequest"].contains(option.name) { continue }
            if ["object", "object-subrequest"].contains(option.name),
               options.contains(where: { resourceTypeMap[$0.name] != nil }) { continue }
            if option.name.hasPrefix("~"), resourceTypeMap[String(option.name.dropFirst())] != nil {
                continue
            }
            if skippedOptionNames.contains(option.name) { return true }
            // Skip rules with options we do not understand. Silently ignoring
            // an unrecognized option (e.g. a bare domain list like
            // `hinta.fi|carrefoursa.com` without a `domain=` prefix) would
            // drop the intended restriction and widen the rule to all sites.
            if !recognizedOptionNames.contains(option.name) { return true }
        }
        return false
    }

    static func normalizeURLFilterPattern(_ rawPattern: String) -> String? {
        var pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return nil }
        guard !(pattern.hasPrefix("/") && pattern.hasSuffix("/") && pattern.count > 1) else { return nil }
        if pattern.hasPrefix("||*") {
            pattern.removeFirst(2)
        }
        return pattern.isEmpty ? nil : pattern
    }

    static func resourceTypes(from options: [(name: String, value: String?)]) -> [String]? {
        let included = options.flatMap { resourceTypeMap[$0.name] ?? [] }
        let excluded = Set(options.filter { $0.name.hasPrefix("~") }
            .flatMap { resourceTypeMap[String($0.name.dropFirst())] ?? [] })
        guard !included.isEmpty || !excluded.isEmpty else { return nil }
        return (included.isEmpty ? ["main_frame", "sub_frame", "image", "xmlhttprequest"] : included)
            .uniqued().filter { !excluded.contains($0) }
    }

    static func parseMethodsOption(_ value: String) -> [String]? {
        let methods = value.lowercased().split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        return !methods.isEmpty && methods.allSatisfy(supportedHTTPMethods.contains) ? methods : nil
    }

    private struct ParsedDomainScope {
        var included: [String] = []
        var excluded: [String] = []
        var includedEntities: [String] = []
        var excludedEntities: [String] = []
    }

    private static func parseDomainOptionWithEntities(
        named optionName: String,
        from options: [(name: String, value: String?)]
    ) -> ParsedDomainScope? {
        let matching = options.filter { $0.name == optionName }
        guard let first = matching.first else { return ParsedDomainScope() }
        guard let firstValue = first.value, let parsed = parseDomainScopeValue(firstValue) else { return nil }
        for option in matching.dropFirst() {
            guard let value = option.value, parseDomainScopeValue(value) != nil else { return nil }
        }
        return parsed
    }

    private static func parseDomainScopeValue(_ value: String) -> ParsedDomainScope? {
        guard !value.isEmpty else { return nil }
        var out = ParsedDomainScope()
        for rawDomain in value.split(separator: "|", omittingEmptySubsequences: false) {
            var domain = String(rawDomain).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !domain.isEmpty, !domain.hasPrefix("/") else { return nil }
            let isExcluded = domain.hasPrefix("~")
            if isExcluded { domain.removeFirst() }
            if domain.hasSuffix(".*") {
                guard let prefix = asciiDomain(String(domain.dropLast(2))) else { return nil }
                if isExcluded { out.excludedEntities.append(prefix) } else { out.includedEntities.append(prefix) }
            } else {
                guard let ascii = asciiDomain(domain) else { return nil }
                if isExcluded { out.excluded.append(ascii) } else { out.included.append(ascii) }
            }
        }
        out.included = out.included.uniqued().sorted()
        out.excluded = out.excluded.uniqued().sorted()
        out.includedEntities = out.includedEntities.uniqued().sorted()
        out.excludedEntities = out.excludedEntities.uniqued().sorted()
        return out
    }

    private static func parseDomainOption(
        named optionName: String,
        from options: [(name: String, value: String?)]
    ) -> (included: [String], excluded: [String])? {
        guard let scope = parseDomainOptionWithEntities(named: optionName, from: options),
              scope.includedEntities.isEmpty, scope.excludedEntities.isEmpty
        else { return nil }
        return (scope.included, scope.excluded)
    }

    static func parseDomainOptionValue(_ value: String) -> (included: [String], excluded: [String])? {
        guard let scope = parseDomainScopeValue(value),
              scope.includedEntities.isEmpty, scope.excludedEntities.isEmpty
        else { return nil }
        return (scope.included, scope.excluded)
    }

    static func isSupportedDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty, domain.utf8.count <= maxDomainLength else { return false }
        return domain.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    /// Converts an ASCII or Unicode domain name to lowercased ASCII (UTS #46 punycode via WBEngine).
    static func asciiDomain(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxDomainLength * 4 else { return nil }
        if trimmed.utf8.allSatisfy({ $0 < 0x80 }) {
            let lowered = trimmed.lowercased()
            return isSupportedDomain(lowered) ? lowered : nil
        }
        guard trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }),
              let ascii = WBEngine.asciiDomain(of: trimmed), isSupportedDomain(ascii)
        else { return nil }
        return ascii
    }

    static func asciiDomainOrEntity(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix(".*") ? asciiDomain(String(trimmed.dropLast(2))).map { $0 + ".*" } : asciiDomain(trimmed)
    }

    static func selfAndParents(of host: String, requireDot: Bool = false) -> [Substring] {
        var result: [Substring] = [host[...]]
        var rest = Substring(host)
        while let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
            if !requireDot || rest.contains(".") { result.append(rest) }
        }
        return result
    }

    /// O(|domain|) hierarchy index replacing quadratic `isSameOrParent` scans.
    struct DomainIndex {
        let index: [String: Int]
        let minChild: [String: Int]

        init(_ domains: [String]) {
            var idx: [String: Int] = [:], child: [String: Int] = [:]
            idx.reserveCapacity(domains.count)
            for (i, d) in domains.enumerated() {
                if idx[d] == nil { idx[d] = i }
                for p in RemoveParamDNRRuleGenerator.selfAndParents(of: d).dropFirst() {
                    let key = String(p)
                    if child[key] == nil { child[key] = i }
                }
            }
            index = idx; minChild = child
        }

        func removeAt(_ domain: String) -> Int? {
            RemoveParamDNRRuleGenerator.selfAndParents(of: domain).compactMap { index[String($0)] }.min()
        }

        func containsSameOrParent(of domain: String) -> Bool {
            RemoveParamDNRRuleGenerator.selfAndParents(of: domain).contains { index[String($0)] != nil }
        }

        static func intersect(_ a: [String], _ b: [String], aIndex: DomainIndex? = nil, bIndex: DomainIndex? = nil) -> [String] {
            let ai = aIndex ?? DomainIndex(a), bi = bIndex ?? DomainIndex(b)
            var out = Set<String>()
            for d in a where bi.containsSameOrParent(of: d) { out.insert(d) }
            for d in b where ai.containsSameOrParent(of: d) { out.insert(d) }
            return out.sorted()
        }
    }

    private static func isSupportedRemoveParamValue(_ value: String) -> Bool {
        guard !value.hasPrefix("~") && !isRegexRemoveValue(value), !value.contains("|") else { return false }
        return value.isEmpty || isSupportedLiteralParameterName(value)
    }

    static func isRegexRemoveValue(_ value: String) -> Bool {
        value.hasPrefix("/") && value.count > 2 && (value.hasSuffix("/") || value.hasSuffix("/i"))
    }

    private static func isNamePrefixRegex(_ value: String) -> Bool {
        guard let end = value.lastIndex(of: "/"), value.hasPrefix("/^") else { return false }
        var body = String(value[value.index(value.startIndex, offsetBy: 2)..<end])
        if body.hasPrefix("\\??") { body.removeFirst(3) }
        if body.hasSuffix(".*$") { body.removeLast(3) }
        if body.hasSuffix("=") { body.removeLast() }
        // This deliberately excludes value-dependent expressions and lookarounds.
        return !body.isEmpty && body.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-|()".contains($0)) }
    }

    static func compileRegex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        guard !pattern.isEmpty, pattern.utf8.count <= maxRegexPatternLength else { return nil }
        return try? NSRegularExpression(pattern: pattern, options: options)
    }

    /// `/body/` or `/body/i`. Other flags, an empty body, overlong or invalid patterns yield nil.
    static func compiledRemoveParamRegex(_ value: String) -> NSRegularExpression? {
        guard value.hasPrefix("/"), let closing = value.lastIndex(of: "/"), closing > value.startIndex else {
            return nil
        }
        let body = value[value.index(after: value.startIndex)..<closing]
        let flags = value[value.index(after: closing)...]
        guard !body.isEmpty, flags.isEmpty || flags == "i" else { return nil }
        return compileRegex(String(body), options: flags.isEmpty ? [] : [.caseInsensitive])
    }

    /// True or false when `regex` decides `text` before `deadline`; nil on timeout or engine error.
    static func boundedRegexMatch(
        _ regex: NSRegularExpression,
        in text: String,
        range: NSRange,
        deadline: TimeInterval
    ) -> Bool? {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        var matched: Bool? = false
        regex.enumerateMatches(in: text, options: [.reportProgress, .reportCompletion], range: range) { result, flags, stop in
            if result != nil {
                matched = true
                stop.pointee = true
                return
            }
            if flags.contains(.internalError)
                || (flags.contains(.progress) && ProcessInfo.processInfo.systemUptime >= deadline) {
                matched = nil
                stop.pointee = true
            }
        }
        return matched
    }

    private static func isSupportedLiteralParameterName(_ value: String) -> Bool {
        !value.isEmpty && value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    /// A literal value a single rule can express; the same test a literal rule applies.
    private static func isExpressibleLiteralRemoveValue(_ value: String) -> Bool {
        isSupportedRemoveParamValue(value) && !value.isEmpty && removeParamURLFilterToken(for: value) != nil
    }

    private static func removeParamURLFilterToken(for value: String) -> String? {
        guard isSupportedLiteralParameterName(value),
              value.rangeOfCharacter(from: urlFilterSpecialCharacters) == nil
        else { return nil }
        return "^\(value)="
    }

    private static func makeDisabledSiteAllowRules(
        _ disabledSites: [String],
        startingID: Int,
        remainingCapacity: Int
    ) -> [DeclarativeRule] {
        var rules: [DeclarativeRule] = []
        let domains = Array(Set(disabledSites.compactMap(asciiDomain))).sorted()

        for domain in domains where rules.count + 2 <= remainingCapacity {
            // `requestDomains` matches where the request goes, not the top page, so limit to
            // `main_frame` (top navigation); frames on this site's pages are covered by `domains` below.
            rules.append(DeclarativeRule(
                id: startingID + rules.count, priority: 20_000, action: RuleAction(type: "allow", redirect: nil),
                condition: RuleCondition(resourceTypes: ["main_frame"], requestDomains: [domain])
            ))
            // No resource types: every subresource, so resource replacements also stay off on a disabled site.
            rules.append(DeclarativeRule(
                id: startingID + rules.count, priority: 20_000, action: RuleAction(type: "allow", redirect: nil),
                condition: RuleCondition(domains: [domain])
            ))
        }

        return rules
    }

    static func encodeRules(_ rules: [DeclarativeRule]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(rules)
    }

    static func sha256Hex(data: Data) -> String {
        DigestSupport.sha256Hex(data)
    }
}

private extension Sequence where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        var result: [Element] = []
        for element in self where !seen.contains(element) {
            seen.insert(element)
            result.append(element)
        }
        return result
    }
}
