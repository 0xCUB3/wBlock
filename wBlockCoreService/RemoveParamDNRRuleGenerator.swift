import CryptoKit
import Foundation
import os.log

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
        "doc": ["main_frame"],
        "document": ["main_frame"],
        "main_frame": ["main_frame"],
        "subdocument": ["sub_frame"],
        "sub_frame": ["sub_frame"],
        "frame": ["sub_frame"],
        "stylesheet": ["stylesheet"],
        "script": ["script"],
        "image": ["image"],
        "font": ["font"],
        "xmlhttprequest": ["xmlhttprequest"],
        "xhr": ["xmlhttprequest"],
        "ping": ["ping"],
        "media": ["media"],
        "websocket": ["websocket"],
        "other": ["other"]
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
        /// Rules the generator could not express safely in DNR.
        public let skippedRules: Int
        /// Supported rules dropped only because the dynamic-rule budget was full.
        public let truncatedRules: Int
        public let disabledSiteAllowRules: Int
        /// Admitted `$redirect` resource replacements.
        public let resourceRedirectRules: Int
        /// Native content-blocker exceptions that let those replacements win.
        public let redirectCarveOuts: Int
        public let version: String

        public init(
            generatedRules: Int,
            removeParamRules: Int,
            exceptionRules: Int,
            skippedRules: Int,
            truncatedRules: Int = 0,
            disabledSiteAllowRules: Int,
            resourceRedirectRules: Int = 0,
            redirectCarveOuts: Int = 0,
            version: String
        ) {
            self.resourceRedirectRules = resourceRedirectRules
            self.redirectCarveOuts = redirectCarveOuts
            self.generatedRules = generatedRules
            self.removeParamRules = removeParamRules
            self.exceptionRules = exceptionRules
            self.skippedRules = skippedRules
            self.truncatedRules = truncatedRules
            self.disabledSiteAllowRules = disabledSiteAllowRules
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
            var regexValues = Set<String>()
            for value in values where !value.isEmpty {
                if isRegexRemoveValue(value) {
                    regexValues.insert(value)
                } else if isExpressibleLiteralRemoveValue(value) {
                    literals.insert(value)
                }
            }
            guard !regexValues.isEmpty else { return }
            let names = literals.sorted()
            for value in regexValues {
                guard isNamePrefixRegex(value), let regex = compiledRemoveParamRegex(value) else { continue }
                matchesByRegex[value] = names.filter { name in
                    let input = name + "="
                    return regex.firstMatch(in: input, range: NSRange(location: 0, length: input.utf16.count)) != nil
                }
            }
        }

        /// Nil when `value` is not a regex this vocabulary could evaluate; empty when it matches nothing.
        func literalNames(matching value: String) -> [String]? {
            matchesByRegex[value]
        }
    }

    private struct BuiltRules {
        let rules: [DeclarativeRule]
        let removeParamRules: Int
        let exceptionRules: Int
        let skippedRules: Int
        let truncatedRules: Int
        let disabledSiteAllowRules: Int
        let resourceRedirectRules: Int

        func summary(
            version: String,
            disabledSiteAllowRules overrideDisabledCount: Int? = nil,
            redirectCarveOuts: Int = 0
        ) -> Summary {
            Summary(
                generatedRules: rules.count,
                removeParamRules: removeParamRules,
                exceptionRules: exceptionRules,
                skippedRules: skippedRules,
                truncatedRules: truncatedRules,
                disabledSiteAllowRules: overrideDisabledCount ?? disabledSiteAllowRules,
                resourceRedirectRules: resourceRedirectRules,
                redirectCarveOuts: redirectCarveOuts,
                version: version
            )
        }
    }

    public static func generateDisabledSiteRules(_ disabledSites: [String]) -> [DeclarativeRule] {
        makeDisabledSiteAllowRules(
            disabledSites,
            startingID: disabledSiteRuleIDBase,
            remainingCapacity: maxDisabledSiteRules
        )
    }

    public static func generateRules(
        from rulesText: String,
        redirectSources: [String] = [],
        scopedRedirectSources: Set<Int> = [],
        regexRedirects: [RegexRedirectPreference.Rule] = [],
        disabledSites: [String] = []
    ) -> (rules: [DeclarativeRule], summary: Summary) {
        let built = buildGeneratedRules(
            from: rulesText,
            redirectSources: redirectSources,
            scopedRedirectSources: scopedRedirectSources,
            regexRedirects: regexRedirects,
            disabledSites: disabledSites
        )
        let data = (try? encodeRules(built.rules)) ?? emptyRulesData
        return (built.rules, built.summary(version: sha256Hex(data: data)))
    }

    private static func buildGeneratedRules(
        from rulesText: String,
        redirectSources: [String],
        scopedRedirectSources: Set<Int>,
        regexRedirects: [RegexRedirectPreference.Rule],
        disabledSites: [String]
    ) -> BuiltRules {
        let resolvedRedirects = resourceRedirectRules(fromSources: redirectSources, scopedSources: scopedRedirectSources)
        let customRegexRedirectRules: [DeclarativeRule] = {
            guard !regexRedirects.isEmpty else { return [] }
            var rules: [DeclarativeRule] = []
            var seen = Set(resolvedRedirects.rules)
            for entry in regexRedirects {
                for rule in regexRedirectDeclarativeRules(for: entry) where seen.insert(rule).inserted {
                    rules.append(rule)
                }
            }
            return rules
        }()
        let disabledRules = makeDisabledSiteAllowRules(
            disabledSites,
            startingID: ruleIDBase,
            remainingCapacity: maxGeneratedRules
        )
        let disabledAllowRulesCount = disabledRules.count
        var sourceRulesInOrder: [DeclarativeRule] = []
        var protectiveRules: [DeclarativeRule] = []
        var redirectRules: [DeclarativeRule] = []
        sourceRulesInOrder.reserveCapacity(1024)
        protectiveRules.reserveCapacity(128)
        redirectRules.reserveCapacity(1024)
        var generatedSourceRuleCount = 0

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
                redirectRules.append(rule)
            }
        }
        customRegexRedirectRules.forEach(admit)
        resolvedRedirects.rules.forEach(admit)

        let active = activeRules(rulesText)
        let vocabulary = NameVocabulary(values: active.lazy.compactMap(\.removeParamValue))
        // Exceptions may precede their transform. Only regex selectors with
        // an exception need a lookahead to check network support.
        let exceptions = Set(active.compactMap { rule -> String? in
            guard rule.isException, let value = rule.removeParamValue, isRegexRemoveValue(value) else { return nil }
            return value
        })
        var supported = Set<String>()
        for rule in active where !rule.isException && !exceptions.isEmpty {
            if let value = rule.removeParamValue, exceptions.contains(value), !supported.contains(value),
               buildRules(from: rule, vocabulary: vocabulary)?.isEmpty == false { supported.insert(value) }
        }
        for rule in active {
            removeParamRules += 1
            if rule.isException {
                exceptionRules += 1
                if let value = rule.removeParamValue, exceptions.contains(value), !supported.contains(value) { continue }
            }
            guard let rules = buildRules(from: rule, vocabulary: vocabulary) else {
                skippedRules += 1
                continue
            }
            rules.forEach(admit)
        }

        let availableSourceCapacity = max(0, maxGeneratedRules - disabledRules.count)
        let admittedSourceRules: [DeclarativeRule]
        if generatedSourceRuleCount <= availableSourceCapacity {
            admittedSourceRules = sourceRulesInOrder
        } else {
            if protectiveRules.count >= availableSourceCapacity {
                // Never keep stripping rules when protections alone consume the
                // budget. This avoids widening behavior by dropping exceptions.
                admittedSourceRules = Array(protectiveRules.prefix(availableSourceCapacity))
            } else {
                let redirectCapacity = availableSourceCapacity - protectiveRules.count
                func rank(_ rule: DeclarativeRule) -> Int {
                    if rule.action.redirect?.extensionPath != nil || rule.action.redirect?.regexSubstitution != nil { return 2 }
                    return rule.condition.domains == nil && rule.condition.requestDomains == nil &&
                        (rule.condition.urlFilter == nil || rule.condition.urlFilter?.hasPrefix("^") == true) ? 1 : 0
                }
                admittedSourceRules = protectiveRules + Array(redirectRules.enumerated().sorted {
                    let a = rank($0.element), b = rank($1.element)
                    return a == b ? $0.offset < $1.offset : a > b
                }.prefix(redirectCapacity).map(\.element))
            }
        }

        var rules = disabledRules + admittedSourceRules
        for index in rules.indices {
            rules[index].id = ruleIDBase + index
        }
        let truncatedRules = max(0, generatedSourceRuleCount - admittedSourceRules.count)
        let resourceRedirectRules = rules.reduce(into: 0) { count, rule in
            if rule.action.redirect?.extensionPath != nil || rule.action.redirect?.regexSubstitution != nil {
                count += 1
            }
        }

        return BuiltRules(
            rules: rules,
            removeParamRules: removeParamRules,
            exceptionRules: exceptionRules,
            skippedRules: skippedRules,
            truncatedRules: truncatedRules,
            disabledSiteAllowRules: disabledAllowRulesCount,
            resourceRedirectRules: resourceRedirectRules
        )
    }

    /// `blockedCount` writes the blocked-request count's rules; otherwise
    /// their file is emptied.
    private static let generationLock = NSLock()
    /// Serializes writers across processes. The app and the extension can both save.
    static let saveLockFilename = ".remove-param-dnr-rules.lock"
    private static let saveLockTimeoutSeconds: TimeInterval = 5

    public static func saveRules(
        for filters: [FilterList],
        disabledSites: [String],
        blockedCount: Bool,
        groupIdentifier: String,
        regexRedirects: [RegexRedirectPreference.Rule]? = nil,
        containerURL explicitContainerURL: URL? = nil
    ) throws -> Summary {
        try saveRules(
            for: filters,
            disabledSites: disabledSites,
            blockedCount: blockedCount,
            groupIdentifier: groupIdentifier,
            regexRedirects: regexRedirects,
            containerURL: explicitContainerURL,
            suspension: SuspensionGuard.shared,
            beforeCommit: nil
        )
    }

    static func saveRules(
        for filters: [FilterList],
        disabledSites: [String],
        blockedCount: Bool,
        groupIdentifier: String,
        regexRedirects: [RegexRedirectPreference.Rule]? = nil,
        containerURL explicitContainerURL: URL? = nil,
        suspension: SuspensionGuard?,
        beforeCommit: (() -> Void)? = nil
    ) throws -> Summary {
        generationLock.lock()
        defer { generationLock.unlock() }
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let resolvedRegexRedirects = regexRedirects ?? RegexRedirectPreference.rules(groupIdentifier: groupIdentifier)
        let lockURL = containerURL.appendingPathComponent(saveLockFilename, isDirectory: false)
        let disabledRules = generateDisabledSiteRules(disabledSites)
        let disabledRulesData = try encodeRules(disabledRules)

        // Extract filter lines, generate rules, and encode JSON outside the app
        // group flock so iOS cannot suspend the process while a file lock is
        // held across multi-second CPU/IO work (0xDEAD10CC).
        let inputKey = generationInputKey(
            for: filters,
            blockedCount: blockedCount,
            regexRedirects: resolvedRegexRedirects,
            containerURL: containerURL
        )
        if let saved = savedGeneration(containerURL: containerURL), saved.inputKey == inputKey,
           rulesFilesExist(containerURL: containerURL) {
            if let reused = try FileLock.withLock(
                at: lockURL,
                timeout: saveLockTimeoutSeconds,
                suspension: suspension,
                { () -> Summary? in
                    guard let current = savedGeneration(containerURL: containerURL),
                          current.inputKey == inputKey,
                          rulesFilesExist(containerURL: containerURL)
                    else { return nil }
                    try writeDisabledSiteRulesIfChanged(disabledRulesData, containerURL: containerURL)
                    // The rules are unchanged. Carve-outs also depend on the redirect status
                    // file, which changes without any input here, so they are rechecked.
                    let carveOuts = saveRedirectCarveOutLines(current.carveOutLines, version: current.summary.version, containerURL: containerURL)
                    return current.summary.with(disabledSiteAllowRules: disabledRules.count, redirectCarveOuts: carveOuts)
                }
            ) {
                return reused
            }
        }

        let extracted = extractedDNRSourceRules(
            for: filters,
            containerURL: containerURL,
            includeBlockedCount: blockedCount
        )
        let built = buildGeneratedRules(
            from: extracted.removeParam,
            redirectSources: extracted.redirectSources,
            scopedRedirectSources: extracted.scopedRedirectSources,
            regexRedirects: resolvedRegexRedirects,
            disabledSites: []
        )
        let blockedCountRules = blockedCount
            ? generateBlockedCountRules(from: extracted.blockedCount)
            : []
        let carveOutLines = built.rules.compactMap(carveOutLine)

        let pageRulesData = try JSONEncoder().encode(extracted.pageRules)
        let rulesData = try encodeRules(built.rules)
        let rulesVersion = sha256Hex(data: rulesData)
        let blockedCountData = try encodeRules(blockedCountRules)

        beforeCommit?()

        let (summary, didWrite) = try FileLock.withLock(
            at: lockURL,
            timeout: saveLockTimeoutSeconds,
            suspension: suspension
        ) { () -> (Summary, Bool) in
            try? FileManager.default.removeItem(
                at: containerURL.appendingPathComponent(legacyExtractionCacheFilename)
            )
            if let cacheData = extracted.cacheData {
                try? FilterArtifactStorage.write(
                    cacheData,
                    to: containerURL.appendingPathComponent(extractionCacheFilename)
                )
            }
            if let current = savedGeneration(containerURL: containerURL),
               current.inputKey == inputKey,
               rulesFilesExist(containerURL: containerURL) {
                try writeDisabledSiteRulesIfChanged(disabledRulesData, containerURL: containerURL)
                let carveOuts = saveRedirectCarveOutLines(current.carveOutLines, version: current.summary.version, containerURL: containerURL)
                return (current.summary.with(disabledSiteAllowRules: disabledRules.count, redirectCarveOuts: carveOuts), false)
            }
            try? FileManager.default.removeItem(at: containerURL.appendingPathComponent(generationStateFilename))
            try FilterArtifactStorage.write(pageRulesData, to: containerURL.appendingPathComponent(pageRulesFilename))
            try FilterArtifactStorage.write(rulesData, to: containerURL.appendingPathComponent(rulesFilename))
            try FilterArtifactStorage.write(blockedCountData, to: containerURL.appendingPathComponent(blockedCountRulesFilename))
            try writeDisabledSiteRulesIfChanged(disabledRulesData, containerURL: containerURL)
            let carveOuts = saveRedirectCarveOutLines(carveOutLines, version: rulesVersion, containerURL: containerURL)
            let baseSummary = built.summary(
                version: rulesVersion,
                disabledSiteAllowRules: 0,
                redirectCarveOuts: carveOuts
            )
            // Written last: a generation that stopped midway has no state to match.
            saveGeneration(SavedGeneration(
                schema: generationSchema, inputKey: inputKey, summary: baseSummary, carveOutLines: carveOutLines
            ), containerURL: containerURL)
            return (baseSummary.with(disabledSiteAllowRules: disabledRules.count, redirectCarveOuts: carveOuts), true)
        }
        if didWrite {
            os_log(
                .info,
                "Saved %d DNR rules (%d source removeparam, %d exceptions, %d skipped, %d truncated, %d disabled-site allow rules, %d resource redirects, %d native carve-outs, %d blocked-count rules)",
                summary.generatedRules,
                summary.removeParamRules,
                summary.exceptionRules,
                summary.skippedRules,
                summary.truncatedRules,
                summary.disabledSiteAllowRules,
                summary.resourceRedirectRules,
                summary.redirectCarveOuts,
                blockedCountRules.count
            )
        }
        return summary
    }

    /// Writes only `disabled_sites_dnr_rules.json`, leaving the base DNR files untouched.
    @discardableResult
    public static func saveDisabledSiteRules(
        _ disabledSites: [String],
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil
    ) throws -> (ruleCount: Int, needsBaseMigration: Bool) {
        try saveDisabledSiteRules(
            disabledSites,
            groupIdentifier: groupIdentifier,
            containerURL: explicitContainerURL,
            suspension: SuspensionGuard.shared
        )
    }

    @discardableResult
    static func saveDisabledSiteRules(
        _ disabledSites: [String],
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil,
        suspension: SuspensionGuard?
    ) throws -> (ruleCount: Int, needsBaseMigration: Bool) {
        generationLock.lock()
        defer { generationLock.unlock() }
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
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
            try writeDisabledSiteRulesIfChanged(disabledRulesData, containerURL: containerURL)
            let needsBaseMigration = savedGeneration(containerURL: containerURL) == nil && (
                hasNonEmptyRuleFile(at: containerURL.appendingPathComponent(rulesFilename))
                    || hasNonEmptyRuleFile(at: containerURL.appendingPathComponent(blockedCountRulesFilename))
            )
            return (disabledRules.count, needsBaseMigration)
        }
    }

    private static func writeDisabledSiteRulesIfChanged(_ data: Data, containerURL: URL) throws {
        let url = containerURL.appendingPathComponent(disabledSiteRulesFilename)
        if (try? Data(contentsOf: url)) == data {
            return
        }
        try FilterArtifactStorage.write(data, to: url)
    }

    private static func hasNonEmptyRuleFile(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value
        else { return false }
        return size > Int64(emptyRulesData.count)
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
    private static let generationSchema = 15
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
            canonical += "|\(filter.isSelected)|" + FilterListSiteExclusion.scopeMarker(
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
    ) -> (removeParam: String, redirectSources: [String], scopedRedirectSources: Set<Int>, blockedCount: String, pageRules: [PageRule], cacheData: Data?) {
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
        var disabled = Set<String>()
        var pageRules: [PageRule] = []
        var scopedExceptions = Set<String>()
        var blockedCount = ""
        var redirectSources = [compatibilityRedirectLines].filter { !$0.isEmpty }
        var scopedRedirectSources = Set<Int>()
        var updated: [String: ExtractionEntry] = [:]
        var cacheChanged = false
        for (index, source) in sources.enumerated() {
            guard let entry = source.cached ?? scanned[index] else { continue }
            if source.cached == nil { cacheChanged = true }
            updated[source.key] = entry
            let scoped = !source.filter.appliedExcludedSites.isEmpty || source.filter.appliedSelectedSites != nil
            // DNR cannot intersect arbitrary list scopes with a rule's own scope.
            RuleText.forEachLine(entry.lines) { raw in
                let line = String(raw)
                guard let rule = parseRule(line) else { return }
                if rule.options.contains("badfilter") {
                    disabled.insert(ruleKey(rule))
                    return
                }
                if !scoped { candidates.append((line, rule)) }
                guard var page = pageRule(rule) else { return }
                if scoped && rule.isException { scopedExceptions.insert(rule.removeParamValue ?? "") }
                page.excludedSites = source.filter.appliedExcludedSites
                page.includedSites = source.filter.appliedSelectedSites
                pageRules.append(page)
            }
            if includeBlockedCount, let lines = entry.blockedCountLines {
                // Counting copies are real blocks. Retain exceptions from scoped
                // sources but never apply their blocks outside the selected sites.
                if scoped {
                    RuleText.forEachLine(lines) { line in
                        if !line.isEmpty && line.first != "H" && line.first != "P" {
                            blockedCount.append(contentsOf: line)
                            blockedCount.append("\n")
                        }
                    }
                } else {
                    blockedCount.append(lines)
                }
            }
            if !entry.redirectLines.isEmpty {
                if scoped { scopedRedirectSources.insert(redirectSources.count) }
                redirectSources.append(entry.redirectLines)
            }
        }

        let cacheData: Data? = (cacheChanged || updated.count != cache.count)
            ? (try? JSONEncoder().encode(updated))
            : nil
        if !disabled.isEmpty { pageRules.removeAll { disabled.contains(ruleKey($0.rule)) } }
        let combined = candidates.compactMap { line, rule -> String? in
            if !disabled.isEmpty && disabled.contains(ruleKey(rule)) { return nil }
            return rule.isException || rule.options.contains("important") ||
                (!scopedExceptions.contains("") && !scopedExceptions.contains(rule.removeParamValue ?? "")) ? line : nil
        }.joined(separator: "\n")
        return (combined, redirectSources, scopedRedirectSources, blockedCount, pageRules, cacheData)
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
            try FilterArtifactStorage.write(emptyRulesData, to: containerURL.appendingPathComponent(disabledSiteRulesFilename))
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

    public static func emptyRulesPayload(
        offset: Int,
        limit: Int,
        knownVersion: String? = nil
    ) -> [String: Any] {
        emptyPagedRulesPayload(
            offset: offset,
            limit: limit,
            ruleIDBase: ruleIDBase,
            ruleIDLimit: ruleIDLimit,
            knownVersion: knownVersion
        )
    }

    public static func emptyDisabledSiteRulesPayload(
        offset: Int,
        limit: Int,
        knownVersion: String? = nil
    ) -> [String: Any] {
        emptyPagedRulesPayload(
            offset: offset,
            limit: limit,
            ruleIDBase: disabledSiteRuleIDBase,
            ruleIDLimit: disabledSiteRuleIDLimit,
            knownVersion: knownVersion
        )
    }

    private static func emptyPagedRulesPayload(
        offset: Int,
        limit: Int,
        ruleIDBase: Int,
        ruleIDLimit: Int,
        knownVersion: String?
    ) -> [String: Any] {
        let safeOffset = max(0, offset)
        let safeLimit = max(1, min(limit, 500))
        var payload: [String: Any] = [
            "ok": true,
            "version": emptyRulesVersion,
            "offset": safeOffset,
            "limit": safeLimit,
            "count": 0,
            "rules": [] as [[String: Any]],
            "ruleIdBase": ruleIDBase,
            "ruleIdLimit": ruleIDLimit
        ]
        if safeOffset == 0, knownVersion == emptyRulesVersion {
            payload["unchanged"] = true
        }
        return payload
    }

    public static func loadRulesPayload(
        groupIdentifier: String,
        offset: Int,
        limit: Int,
        knownVersion: String? = nil
    ) -> [String: Any] {
        let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        )
        return loadRulesPayload(
            containerURL: containerURL,
            offset: offset,
            limit: limit,
            knownVersion: knownVersion
        )
    }

    static func loadRulesPayload(
        containerURL: URL?,
        offset: Int,
        limit: Int,
        knownVersion: String? = nil
    ) -> [String: Any] {
        loadPagedRulesPayload(
            url: containerURL?.appendingPathComponent(rulesFilename),
            cache: rulesCache,
            ruleIDBase: ruleIDBase,
            ruleIDLimit: ruleIDLimit,
            errorMessage: "Failed to decode saved removeparam DNR rules",
            offset: offset,
            limit: limit,
            knownVersion: knownVersion
        )
    }

    public static func loadDisabledSiteRulesPayload(
        groupIdentifier: String,
        offset: Int,
        limit: Int,
        knownVersion: String? = nil
    ) -> [String: Any] {
        let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        )
        return loadDisabledSiteRulesPayload(
            containerURL: containerURL,
            offset: offset,
            limit: limit,
            knownVersion: knownVersion
        )
    }

    static func loadDisabledSiteRulesPayload(
        containerURL: URL?,
        offset: Int,
        limit: Int,
        knownVersion: String? = nil
    ) -> [String: Any] {
        guard let containerURL else {
            return ["ok": false, "error": "Failed to read saved disabled-site DNR rules"]
        }
        let url = containerURL.appendingPathComponent(disabledSiteRulesFilename)
        // Fresh launches and pre-migration containers have no slice file yet.
        guard FileManager.default.fileExists(atPath: url.path) else {
            return emptyDisabledSiteRulesPayload(offset: offset, limit: limit, knownVersion: knownVersion)
        }
        return loadPagedRulesPayload(
            url: url,
            cache: disabledSiteRulesCache,
            ruleIDBase: disabledSiteRuleIDBase,
            ruleIDLimit: disabledSiteRuleIDLimit,
            errorMessage: "Failed to decode saved disabled-site DNR rules",
            failOnHeaderMiss: true,
            offset: offset,
            limit: limit,
            knownVersion: knownVersion
        )
    }

    private static func loadPagedRulesPayload(
        url: URL?,
        cache: SavedRuleFileCache,
        ruleIDBase: Int,
        ruleIDLimit: Int,
        errorMessage: String,
        failOnHeaderMiss: Bool = false,
        offset: Int,
        limit: Int,
        knownVersion: String?
    ) -> [String: Any] {
        let safeOffset = max(0, offset)
        let safeLimit = max(1, min(limit, 500))
        guard let url, let (header, rawData) = cache.loadHeader(at: url) else {
            if failOnHeaderMiss {
                return ["ok": false, "error": "Failed to read saved disabled-site DNR rules"]
            }
            return emptyPagedRulesPayload(
                offset: safeOffset,
                limit: safeLimit,
                ruleIDBase: ruleIDBase,
                ruleIDLimit: ruleIDLimit,
                knownVersion: knownVersion
            )
        }

        let version = header.version
        if safeOffset == 0, let count = header.count, knownVersion == version {
            return [
                "ok": true,
                "version": version,
                "offset": safeOffset,
                "limit": safeLimit,
                "count": count,
                "rules": [] as [[String: Any]],
                "unchanged": true,
                "ruleIdBase": ruleIDBase,
                "ruleIdLimit": ruleIDLimit
            ]
        }

        if header.count == 0 {
            return [
                "ok": true,
                "version": version,
                "offset": safeOffset,
                "limit": safeLimit,
                "count": 0,
                "rules": [] as [[String: Any]],
                "ruleIdBase": ruleIDBase,
                "ruleIdLimit": ruleIDLimit
            ]
        }

        guard let (resolvedHeader, json) = cache.parsedRules(at: url, header: header, rawData: rawData) else {
            return [
                "ok": false,
                "error": errorMessage,
                "version": version,
                "offset": safeOffset,
                "limit": safeLimit,
                "count": 0,
                "rules": [] as [[String: Any]]
            ]
        }

        let end = min(json.count, safeOffset + safeLimit)
        let slice: [[String: Any]] = safeOffset < json.count ? Array(json[safeOffset..<end]) : []
        if end >= json.count {
            cache.clearParsed(matching: resolvedHeader)
        }
        return [
            "ok": true,
            "version": resolvedHeader.version,
            "offset": safeOffset,
            "limit": safeLimit,
            "count": json.count,
            "rules": slice,
            "ruleIdBase": ruleIDBase,
            "ruleIdLimit": ruleIDLimit
        ]
    }

    static func savedRulesCount(containerURL: URL?) -> Int {
        guard let url = containerURL?.appendingPathComponent(rulesFilename) else { return 0 }
        return rulesCache.loadHeader(at: url)?.header.count ?? 0
    }

    private static func saveRules(_ rules: [DeclarativeRule], containerURL: URL) throws {
        let data = try encodeRules(rules)
        let url = containerURL.appendingPathComponent(rulesFilename)
        try FilterArtifactStorage.write(data, to: url)
    }

    /// Caches lightweight file metadata (version + rule count) across checks and
    /// retains parsed Foundation rule objects only while paging through chunks.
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

        private struct Parsed {
            let header: Header
            let rules: [[String: Any]]
        }

        private let lock = NSLock()
        private var header: Header?
        private var parsed: Parsed?

        var hasCachedParsedRules: Bool {
            lock.lock()
            defer { lock.unlock() }
            return parsed != nil
        }

        func loadHeader(at url: URL) -> (header: Header, rawData: Data?)? {
            guard
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.intValue,
                let modified = attributes[.modificationDate] as? Date,
                let size = (attributes[.size] as? NSNumber)?.intValue
            else {
                lock.lock()
                header = nil
                parsed = nil
                lock.unlock()
                return nil
            }
            let stamp = FileStamp(fileNumber: fileNumber, modified: modified, size: size)
            lock.lock()
            if let cached = header, cached.stamp == stamp {
                lock.unlock()
                return (cached, nil)
            }
            lock.unlock()

            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            let nextHeader = Header(
                stamp: stamp,
                version: RemoveParamDNRRuleGenerator.sha256Hex(data: data),
                count: ContentBlockerRuleArray.count(data)
            )
            lock.lock()
            header = nextHeader
            if parsed?.header != nextHeader {
                parsed = nil
            }
            lock.unlock()
            return (nextHeader, data)
        }

        func parsedRules(at url: URL, header: Header, rawData: Data?) -> (header: Header, rules: [[String: Any]])? {
            lock.lock()
            if let cached = parsed, cached.header == header {
                let rules = cached.rules
                lock.unlock()
                return (header, rules)
            }
            lock.unlock()

            let resolvedHeader: Header
            let data: Data
            if let rawData {
                resolvedHeader = header
                data = rawData
            } else {
                guard let diskData = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    lock.lock()
                    if self.header == header {
                        self.header = nil
                        self.parsed = nil
                    }
                    lock.unlock()
                    return nil
                }
                let diskVersion = RemoveParamDNRRuleGenerator.sha256Hex(data: diskData)
                if diskVersion == header.version {
                    resolvedHeader = header
                } else if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                          let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.intValue,
                          let modified = attributes[.modificationDate] as? Date,
                          let size = (attributes[.size] as? NSNumber)?.intValue {
                    resolvedHeader = Header(
                        stamp: FileStamp(fileNumber: fileNumber, modified: modified, size: size),
                        version: diskVersion,
                        count: ContentBlockerRuleArray.count(diskData)
                    )
                } else {
                    resolvedHeader = Header(
                        stamp: header.stamp,
                        version: diskVersion,
                        count: ContentBlockerRuleArray.count(diskData)
                    )
                }
                data = diskData
            }
            guard let rules = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
            else { return nil }
            lock.lock()
            if resolvedHeader.version != header.version {
                if resolvedHeader.stamp != header.stamp {
                    self.header = resolvedHeader
                    parsed = Parsed(header: resolvedHeader, rules: rules)
                } else if self.header == header {
                    self.header = nil
                    parsed = nil
                }
            } else if self.header == header {
                parsed = Parsed(header: header, rules: rules)
            }
            lock.unlock()
            return (resolvedHeader, rules)
        }

        func clearParsed(matching header: Header) {
            lock.lock()
            if parsed?.header == header {
                parsed = nil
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
        if buildRules(from: parsed, vocabulary: vocabulary)?.isEmpty == false { return true }
        guard let page = pageRule(parsed) else { return false }
        let types = resourceTypes(from: page.rule.options.map(optionNameAndValue))
        return (types?.contains("main_frame") ?? true) && !page.rule.options.contains("third-party")
    }

    private static func buildRules(from parsed: ParsedRule, vocabulary: NameVocabulary) -> [DeclarativeRule]? {
        let options = parsed.options.map { optionNameAndValue($0).name }
        if options.contains("badfilter") || parsed.options.contains(where: { $0.hasPrefix("~removeparam") }) {
            return nil
        }

        let value = parsed.removeParamValue == "|" ? "" : (parsed.removeParamValue ?? "")
        let isRegex = isRegexRemoveValue(value)
        let values: [String]
        if parsed.isException {
            values = [""]
        } else if isRegex {
            guard let matched = vocabulary.literalNames(matching: value), !matched.isEmpty else { return nil }
            values = matched
        } else {
            values = [value]
        }

        // One rule per name, each with the name's token, as a literal rule has. A
        // token-less rule listing many names is a no-op on most navigations, and
        // Safari applies the highest-priority match, so it would shadow the lower
        // priority rules that do strip.
        let groups = values.map { (value: $0, names: $0.isEmpty ? [] : [$0]) }

        var rules: [DeclarativeRule] = []
        for group in groups {
            guard let made = makeCondition(parsed: parsed, removeValue: group.value),
                  made.resourceTypes != [] else { return nil }
            let priority = parsed.isException ? 10_000 : (options.contains("important") ? 15_000 : 4)
            let action: RuleAction
            if parsed.isException {
                action = RuleAction(type: "allow", redirect: nil)
            } else if group.names.isEmpty {
                action = RuleAction(type: "redirect", redirect: Redirect(transform: URLTransform(query: "")))
            } else {
                let decoded = group.names.compactMap(decodeRemoveParamValue)
                guard decoded.count == group.names.count, decoded.allSatisfy(isSupportedLiteralParameterName) else { return nil }
                action = RuleAction(type: "redirect", redirect: Redirect(transform: URLTransform(
                    queryTransform: QueryTransform(removeParams: decoded))))
            }
            var condition = made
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

        return rules
    }

    /// The options start at the first `$` whose tail has a `removeparam` option.
    /// Regex values can contain `$`, so the last `$` is not always the separator.
    private static func optionsAndPattern(in line: String) -> (String, [String], String)? {
        var search = line.startIndex
        while let dollar = line[search...].firstIndex(of: "$") {
            let tail = String(line[line.index(after: dollar)...])
            if line.hasPrefix("/"), line.contains("/$"), line[..<dollar].last != "/" {
                search = line.index(after: dollar); continue
            }
            let options = splitOptions(tail)
            for option in options {
                let pair = optionNameAndValue(option)
                if pair.name == "removeparam" {
                    return (String(line[..<dollar]).trimmingCharacters(in: .whitespaces), options, pair.value ?? "")
                }
            }
            search = line.index(after: dollar)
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

    private static func makeCondition(
        parsed: ParsedRule,
        removeValue: String
    ) -> RuleCondition? {
        let allPairs = parsed.options.map(optionNameAndValue)
        guard !containsUnsupportedCriticalOptions(allPairs) else { return nil }
        guard isSupportedRemoveParamValue(removeValue) else { return nil }
        // A broader allow is safe; a broader redirect is not. Retain the URL and
        // resource scope when an exception's entity restriction needs the page
        // evaluator, rather than disabling every unrelated network transform.
        let optionPairs = allPairs.filter { option in
            !(parsed.isException && ["domain", "to", "denyallow"].contains(option.name)
              && option.value?.contains(".*") == true)
        }

        let isURLRegex = parsed.pattern.hasPrefix("/") && parsed.pattern.hasSuffix("/")
        var urlFilter = normalizeURLFilterPattern(parsed.pattern)
        if !parsed.isException && !isURLRegex && !removeValue.isEmpty, let decoded = decodeRemoveParamValue(removeValue) {
            guard let token = removeParamURLFilterToken(for: decoded) else { return nil }
            urlFilter = urlFilter.map { $0 + "*" + token } ?? token
        }

        var condition = RuleCondition()
        condition.urlFilter = urlFilter
        if isURLRegex { condition.regexFilter = String(parsed.pattern.dropFirst().dropLast()) }
        condition.resourceTypes = resourceTypes(from: optionPairs)
        if condition.resourceTypes == [] { return nil }
        if condition.resourceTypes == nil {
            condition.resourceTypes = ["main_frame", "sub_frame", "image", "xmlhttprequest"]
        }

        guard let domains = parseDomainOption(named: "domain", from: optionPairs),
              let toDomains = parseDomainOption(named: "to", from: optionPairs),
              // `denyallow=a.com` means the same as `to=~a.com` (#975).
              let denyAllow = parseDomainOption(named: "denyallow", from: optionPairs),
              denyAllow.excluded.isEmpty
        else {
            return nil
        }
        let excludedRequestDomains = (toDomains.excluded + denyAllow.included).sorted()
        if !domains.included.isEmpty { condition.domains = domains.included }
        if !domains.excluded.isEmpty { condition.excludedDomains = domains.excluded }

        if !toDomains.included.isEmpty { condition.requestDomains = toDomains.included }
        if !excludedRequestDomains.isEmpty { condition.excludedRequestDomains = excludedRequestDomains }

        if let method = optionPairs.first(where: { $0.name == "method" }) {
            let methods = (method.value ?? "").lowercased().split(separator: "|").map(String.init)
            guard !methods.isEmpty, methods.allSatisfy({ ["get", "post", "put", "delete", "head", "options", "patch", "connect", "trace"].contains($0) }) else { return nil }
            condition.requestMethods = methods
        }
        if optionPairs.contains(where: { $0.name == "third-party" }) {
            condition.domainType = "thirdParty"
        } else if optionPairs.contains(where: { $0.name == "~third-party" }) {
            condition.domainType = "firstParty"
        }

        if optionPairs.contains(where: { $0.name == "match-case" }) {
            condition.isUrlFilterCaseSensitive = true
        }

        return condition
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

    private static func parseDomainOption(
        named optionName: String,
        from options: [(name: String, value: String?)]
    ) -> (included: [String], excluded: [String])? {
        let matchingOptions = options.filter { $0.name == optionName }
        guard let firstOption = matchingOptions.first else {
            return ([], [])
        }

        guard let firstValue = firstOption.value,
              let parsed = parseDomainOptionValue(firstValue)
        else {
            return nil
        }

        // Preserve the existing first-option behavior while validating every
        // duplicate option so a later malformed scope cannot widen the rule.
        for option in matchingOptions.dropFirst() {
            guard let value = option.value, parseDomainOptionValue(value) != nil else {
                return nil
            }
        }
        return parsed
    }

    static func parseDomainOptionValue(
        _ value: String
    ) -> (included: [String], excluded: [String])? {
        guard !value.isEmpty else { return nil }

        let rawDomains = value.split(separator: "|", omittingEmptySubsequences: false)
        guard !rawDomains.isEmpty else { return nil }

        var included: [String] = []
        var excluded: [String] = []
        for rawDomain in rawDomains {
            var domain = String(rawDomain).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !domain.isEmpty else { return nil }
            let isExcluded = domain.hasPrefix("~")
            if isExcluded { domain.removeFirst() }
            guard isSupportedDomain(domain) else { return nil }
            if isExcluded {
                excluded.append(domain)
            } else {
                included.append(domain)
            }
        }
        return (included.sorted(), excluded.sorted())
    }

    static func isSupportedDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty else { return false }
        guard !domain.contains("*") && !domain.contains("/") && !domain.contains(":") else { return false }
        return domain.allSatisfy { character in
            character.isLetter || character.isNumber || character == "." || character == "-"
        }
    }

    private static func isSupportedRemoveParamValue(_ value: String) -> Bool {
        guard !value.hasPrefix("~") && !isRegexRemoveValue(value) else { return false }
        if value.contains("|") { return false }
        if value.isEmpty { return true }
        guard let decoded = decodeRemoveParamValue(value) else { return false }
        return isSupportedLiteralParameterName(decoded)
    }

    private static func decodeRemoveParamValue(_ value: String) -> String? {
        value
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

    /// `/body/` or `/body/i`. Other flags, an empty body, or an invalid pattern yield nil.
    static func compiledRemoveParamRegex(_ value: String) -> NSRegularExpression? {
        guard value.hasPrefix("/"), let closing = value.lastIndex(of: "/"), closing > value.startIndex else {
            return nil
        }
        let body = value[value.index(after: value.startIndex)..<closing]
        let flags = value[value.index(after: closing)...]
        guard !body.isEmpty, flags.isEmpty || flags == "i" else { return nil }
        return try? NSRegularExpression(
            pattern: String(body),
            options: flags.isEmpty ? [] : [.caseInsensitive]
        )
    }

    private static func isSupportedLiteralParameterName(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        guard value.trimmingCharacters(in: .whitespacesAndNewlines) == value else { return false }
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
        return true
    }

    /// A literal value a single rule can express; the same test a literal rule applies.
    private static func isExpressibleLiteralRemoveValue(_ value: String) -> Bool {
        guard isSupportedRemoveParamValue(value), !value.isEmpty else { return false }
        return decodeRemoveParamValue(value).flatMap(removeParamURLFilterToken(for:)) != nil
    }

    private static func removeParamURLFilterToken(for decodedValue: String) -> String? {
        guard isSupportedLiteralParameterName(decodedValue) else { return nil }
        guard decodedValue.rangeOfCharacter(from: urlFilterSpecialCharacters) == nil else { return nil }
        return "^\(decodedValue)="
    }

    private static func makeDisabledSiteAllowRules(
        _ disabledSites: [String],
        startingID: Int,
        remainingCapacity: Int
    ) -> [DeclarativeRule] {
        var rules: [DeclarativeRule] = []
        let domains = Array(Set(
            disabledSites
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter(isSupportedDomain)
        )).sorted()

        for domain in domains where rules.count + 2 <= remainingCapacity {
            rules.append(DeclarativeRule(
                id: startingID + rules.count,
                priority: 20_000,
                action: RuleAction(type: "allow", redirect: nil),
                condition: RuleCondition(
                    urlFilter: nil,
                    resourceTypes: ["main_frame", "sub_frame"],
                    domains: nil,
                    excludedDomains: nil,
                    requestDomains: [domain],
                    excludedRequestDomains: nil,
                    domainType: nil,
                    isUrlFilterCaseSensitive: nil
                )
            ))
            // No resource types: every subresource, so resource replacements
            // also stay off on a disabled site.
            rules.append(DeclarativeRule(
                id: startingID + rules.count,
                priority: 20_000,
                action: RuleAction(type: "allow", redirect: nil),
                condition: RuleCondition(
                    urlFilter: nil,
                    resourceTypes: nil,
                    domains: [domain],
                    excludedDomains: nil,
                    requestDomains: nil,
                    excludedRequestDomains: nil,
                    domainType: nil,
                    isUrlFilterCaseSensitive: nil
                )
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
