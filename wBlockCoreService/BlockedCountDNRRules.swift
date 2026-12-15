import Foundation

/// Counting rules for the toolbar's blocked-request badge.
///
/// Safari only counts blocks made by an extension's own DNR rules, and never
/// reports what the content blockers block. Safari evaluates every rule list
/// for every load, so a DNR copy of a filter-list block still gets counted
/// when a content blocker blocked the same request.
///
/// Only host-anchored blocks without site conditions are copied (`||host^`,
/// `||host/path`, optionally limited to third-party requests or resource
/// types), so the copies stay a subset of what the content blockers already
/// block. Exceptions become `allow` rules at the same priority, which wins
/// over a block. Every other wBlock DNR rule sits at priority 2 or higher (and
/// disabled-site allows live at priority 20,000 in their dedicated slice so site
/// toggles never rebuild `blocked_count_dnr_rules.json`).
extension RemoveParamDNRRuleGenerator {
    public static let blockedCountRulesFilename = "blocked_count_dnr_rules.json"
    public static let blockedCountRuleIDBase = 1_660_000
    /// Global Privacy Control's rule starts at 1,700,000.
    public static let blockedCountRuleIDLimit = 1_700_000
    static let blockedCountMaxRules = blockedCountRuleIDLimit - blockedCountRuleIDBase
    static let blockedCountDomainsPerRule = 1_000
    /// Removeparam, redirects, GPC and the CSP rule must stay above this.
    public static let blockedCountPriority = 1
    /// Bump when `extractBlockedCountLines` changes, so cached lists rescan.
    static let blockedCountExtractionFormat = 5

    /// Exception options that lift every block on the page, not just one host.
    private static let pageWideExceptionOptions: Set<String> = ["document", "doc", "urlblock", "genericblock", "all"]
    /// Modifiers whose `$doc`/`$document` selects the request type rather than
    /// lifting all blocking on the page.
    private static let modifierExceptionOptions: Set<String> = [
        "popup", "csp", "redirect", "redirect-rule", "removeparam",
        "removeheader", "cookie", "replace", "header", "permissions",
        "jsonprune", "hls", "referrerpolicy", "uritransform", "urltransform", "webrtc"
    ]
    /// Exceptions that lift cosmetic, scripting or other non-blocking rules.
    private static let nonBlockingExceptionOptions: Set<String> = modifierExceptionOptions.union([
        "elemhide", "ehide", "generichide", "ghide", "specifichide", "shide",
        "jsinject", "content", "extension", "stealth"
    ])

    // MARK: - Extraction

    /// Compact per-list summary cached beside the removeparam lines, one
    /// tab-separated entry per line:
    /// `H host thirdParty` whole-host block, `P host urlFilter types thirdParty`
    /// path or typed block, `U pattern` badfilter, `S site` page-wide
    /// exception, `E host urlFilter sites` exception (host, filter and sites
    /// may each be empty), `X host` exception on a host it cannot express.
    static func extractBlockedCountLines(from contents: String) -> String {
        var result = ""
        RuleText.forEachLine(contents) { rawLine in
            let line = RuleText.trimmed(rawLine)
            guard line.hasPrefix("||") || line.hasPrefix("@@") else { return }
            for entry in blockedCountEntries(for: String(line)) {
                result.append(entry.joined(separator: "\t"))
                result.append("\n")
            }
        }
        return result
    }

    private static func blockedCountEntries(for line: String) -> [[String]] {
        let isException = line.hasPrefix("@@")
        let body = isException ? String(line.dropFirst(2)) : line
        // A regex may contain `$`, and `$uritransform` replacements may contain `/$1/`.
        // Single forward UTF-8 pass finds the last unescaped `/$` in O(n) without Substring copies.
        let regexOptionsStart: String.Index? = body.hasPrefix("/") ? {
            let utf8 = body.utf8
            var found: String.Index?
            var escaped = false
            var afterSlash = false
            for index in utf8.indices {
                let byte = utf8[index]
                if afterSlash, byte == UInt8(ascii: "$") { found = index }
                afterSlash = byte == UInt8(ascii: "/") && !escaped
                escaped = byte == UInt8(ascii: "\\") && !escaped
            }
            return found
        }() : nil
        let isRegex = body.hasPrefix("/") && (regexOptionsStart != nil
            || body.hasSuffix("/") && body.count > 1)
        let optionsStart = isRegex ? regexOptionsStart : body.lastIndex(of: "$")
        let pattern = optionsStart.map { String(body[..<$0]) } ?? body
        let options = optionsStart.map {
            splitOptions(String(body[body.index(after: $0)...])).map(optionNameAndValue)
        } ?? []
        let names = Set(options.map(\.name))

        guard isException else {
            if names.contains("badfilter") { return [["U", pattern]] }
            return blockEntry(pattern: pattern, names: names).map { [$0] } ?? []
        }

        if names.contains("badfilter") { return [] }
        if !names.isDisjoint(with: modifierExceptionOptions) { return [] }
        let sites = options.first { $0.name == "domain" }.flatMap { $0.value }
            .map { $0.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } }
        let includedSites = sites?.compactMap { site -> String? in
            guard !site.hasPrefix("~"), let ascii = asciiDomain(site), isCountableHost(ascii) else { return nil }
            return ascii
        } ?? []
        // DNR cannot express negated or `name.*` sites. Widening such an
        // exception to everywhere only means fewer requests get counted.
        let scopedSites = sites != nil && includedSites.count == sites?.count ? includedSites : []

        if !names.isDisjoint(with: pageWideExceptionOptions) {
            if !includedSites.isEmpty { return includedSites.map { ["S", $0] } }
            return pageWideHost(from: pattern, isRegex: isRegex).map { [["S", $0]] } ?? []
        }
        if !names.isDisjoint(with: nonBlockingExceptionOptions) { return [] }

        let host = isRegex ? nil : anchoredHost(pattern).flatMap { asciiDomain($0) }.flatMap { isCountableHost($0) ? $0 : nil }
        let urlFilter = !isRegex && isCountableURLFilter(pattern) ? pattern : ""
        if host == nil, isCatchAll(pattern) || isRegex,
           let targets = options.first(where: { $0.name == "to" })?.value {
            let hosts = targets.split(separator: "|").compactMap { asciiDomain(String($0)) }.filter(isCountableHost)
            if !hosts.isEmpty { return hosts.map { ["E", $0, "", scopedSites.joined(separator: "|")] } }
        }
        // Widened to everywhere, a catch-all like `*` or `|http` would
        // cancel every count, so keep it to the sites DNR can express.
        if host == nil, isCatchAll(pattern), scopedSites.isEmpty {
            return includedSites.map { ["S", $0] }
        }
        if urlFilter.isEmpty {
            // A regex or odd pattern could lift any block, so the only safe
            // reading is that it lifts every block on its sites.
            if !scopedSites.isEmpty, host == nil { return scopedSites.map { ["S", $0] } }
            guard let host else { return [] }
            if scopedSites.isEmpty { return [["X", host]] }
        }
        return [["E", host ?? "", urlFilter, scopedSites.joined(separator: "|")]]
    }

    private static func blockEntry(pattern: String, names: Set<String>) -> [String]? {
        guard pattern.hasPrefix("||"), let host = anchoredHost(pattern), isCountableHost(host) else { return nil }
        var thirdParty = false
        var types: [String] = []
        for name in names {
            switch name {
            case "third-party", "3p": thirdParty = true
            case "important": break
            default:
                guard let mapped = resourceTypeMap[name], !mapped.contains("main_frame") else { return nil }
                types.append(contentsOf: mapped)
            }
        }
        let flag = thirdParty ? "1" : "0"
        if pattern == "||\(host)^", types.isEmpty { return ["H", host, flag] }
        guard isCountableURLFilter(pattern) else { return nil }
        return ["P", host, pattern, Set(types).sorted().joined(separator: ","), flag]
    }

    /// Extracts a countable ASCII host from `||host`, URL-form (`|https://host/`, `https://host/`, `://host/`),
    /// or simple anchored regex (`/^https?:\/\/host\//`) `$document` exceptions so counting copies never override them.
    private static func pageWideHost(from pattern: String, isRegex: Bool) -> String? {
        let rawHost: String
        if isRegex {
            var body = pattern.dropFirst().dropLast()
            if body.hasPrefix("^") { body = body.dropFirst() }
            for prefix in ["https?://", "https://", "http://", #"https?:\/\/"#, #"https:\/\/"#, #"http:\/\/"#] {
                if body.hasPrefix(prefix) { body = body.dropFirst(prefix.count); break }
            }
            if body.hasPrefix(#"(?:www\.)?"#) { body = body.dropFirst(10) }
            let end = body.firstIndex { "/?#:[($*+^|".contains($0) } ?? body.endIndex
            var hostSlice = body[..<end]
            if hostSlice.hasSuffix("\\") { hostSlice = hostSlice.dropLast() }
            rawHost = String(hostSlice).replacingOccurrences(of: "\\.", with: ".")
        } else if let anchored = anchoredHost(pattern) {
            let after = pattern.dropFirst(2 + anchored.count)
            guard after.first != "*" else { return nil }
            rawHost = anchored
        } else {
            var rest = Substring(pattern)
            if rest.hasPrefix("|") { rest = rest.dropFirst() }
            guard let sep = rest.range(of: "://") else { return nil }
            let scheme = rest[..<sep.lowerBound].lowercased()
            guard scheme.isEmpty || scheme == "http" || scheme == "https" else { return nil }
            let afterScheme = rest[sep.upperBound...]
            let end = afterScheme.firstIndex { "^/$|?*:#".contains($0) } ?? afterScheme.endIndex
            guard afterScheme[end...].first != "*" else { return nil }
            rawHost = String(afterScheme[..<end])
        }
        guard let ascii = asciiDomain(rawHost), isCountableHost(ascii) else { return nil }
        return ascii
    }

    private static func isCountableHost(_ host: String) -> Bool {
        host.contains(".") && isSupportedDomain(host)
            && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-"
            }
    }

    private static func isCatchAll(_ pattern: String) -> Bool {
        var rest = pattern.lowercased()
        for token in ["https", "http", "wss", "ws"] { rest = rest.replacingOccurrences(of: token, with: "") }
        return rest.allSatisfy { "*|^:/.".contains($0) }
    }

    /// Plain ASCII in filter syntax, which DNR's `urlFilter` shares.
    private static func isCountableURLFilter(_ pattern: String) -> Bool {
        !pattern.isEmpty && pattern != "|" && pattern != "||" && pattern.count <= 512 && !pattern.hasPrefix("||*")
            && pattern.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    // MARK: - Generation

    private struct PathBlock: Hashable {
        var host: String
        var urlFilter: String
        var types: [String]
        var thirdParty: Bool
    }

    private struct Exception: Hashable {
        var host: String
        var urlFilter: String
        var sites: [String]
    }

    public static func generateBlockedCountRules(
        from summary: String,
        disabledSites: [String] = []
    ) -> [DeclarativeRule] {
        var hostBlocks: [String: Bool] = [:]  // host -> third-party only
        var pathBlocks: [PathBlock] = []
        var listCount: [String: Int] = [:]  // how many entries name a host
        var badfilters = Set<String>()
        var exceptedHosts = Set<String>()
        var exceptions = Set<Exception>()
        var pageWideSites = Set(disabledSites.compactMap { asciiDomain($0) }.filter(isCountableHost))

        RuleText.forEachLine(summary) { line in
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 2 else { return }
            switch (parts[0], parts.count) {
            case ("H", 3):
                hostBlocks[parts[1]] = (hostBlocks[parts[1]] ?? true) && parts[2] == "1"
                listCount[parts[1], default: 0] += 1
            case ("P", 5):
                pathBlocks.append(PathBlock(
                    host: parts[1], urlFilter: parts[2],
                    types: parts[3].isEmpty ? [] : parts[3].split(separator: ",").map(String.init),
                    thirdParty: parts[4] == "1"
                ))
                listCount[parts[1], default: 0] += 1
            case ("U", _): badfilters.insert(parts[1])
            case ("X", _): exceptedHosts.insert(parts[1])
            case ("S", _): pageWideSites.insert(parts[1])
            case ("E", 4):
                exceptions.insert(Exception(
                    host: parts[1], urlFilter: parts[2],
                    sites: parts[3].isEmpty ? [] : parts[3].split(separator: "|").map(String.init)
                ))
            default: break
            }
        }
        for host in hostBlocks.keys where badfilters.contains("||\(host)^") { hostBlocks[host] = nil }
        pathBlocks.removeAll { badfilters.contains($0.urlFilter) }

        func parents(_ host: String) -> [String] {
            selfAndParents(of: host, requireDot: true).map(String.init)
        }
        // A block on a host also covers its subdomains, so an exception on
        // either side of it can let some of its requests through.
        let exceptedSelfOrParent = Set(exceptedHosts.flatMap(parents))
        func isExcepted(_ host: String) -> Bool {
            exceptedSelfOrParent.contains(host) || parents(host).contains(where: exceptedHosts.contains)
        }
        /// A host block with the same or wider scope already counts it.
        func coveringHostBlock(_ host: String, thirdParty: Bool, includingSelf: Bool) -> Bool {
            parents(host).dropFirst(includingSelf ? 0 : 1).contains {
                guard let blockThirdParty = hostBlocks[$0] else { return false }
                return !blockThirdParty || thirdParty
            }
        }
        func rank(_ a: String, _ b: String) -> Bool {
            let (ca, cb) = (listCount[a] ?? 0, listCount[b] ?? 0)
            return ca != cb ? ca > cb : a < b
        }

        var seenPaths = Set<PathBlock>()
        let paths = pathBlocks
            .filter { !isExcepted($0.host) && !coveringHostBlock($0.host, thirdParty: $0.thirdParty, includingSelf: true) }
            .filter { seenPaths.insert($0).inserted }
            .sorted { $0.host != $1.host ? rank($0.host, $1.host) : $0.urlFilter < $1.urlFilter }
        let hosts = hostBlocks
            .filter { !isExcepted($0.key) && !coveringHostBlock($0.key, thirdParty: $0.value, includingSelf: false) }
            .sorted { rank($0.key, $1.key) }
        let countedSelfOrParent = Set((paths.map(\.host) + hosts.map(\.key)).flatMap(parents))
        let countedHosts = Set(paths.map(\.host) + hosts.map(\.key))

        var rules: [DeclarativeRule] = []
        func append(_ type: String, _ condition: RuleCondition) {
            guard rules.count < blockedCountMaxRules else { return }
            rules.append(DeclarativeRule(
                id: blockedCountRuleIDBase + rules.count,
                priority: blockedCountPriority,
                action: RuleAction(type: type, redirect: nil),
                condition: condition
            ))
        }
        func chunks(_ items: [String]) -> [[String]] {
            stride(from: 0, to: items.count, by: blockedCountDomainsPerRule).map {
                Array(items[$0..<min($0 + blockedCountDomainsPerRule, items.count)])
            }
        }

        // Allows come first: the extension installs them all or no counting
        // rules at all.
        for sites in chunks(pageWideSites.sorted()) {
            var condition = RuleCondition()
            condition.domains = sites
            append("allow", condition)
        }
        let relevant = exceptions.filter {
            $0.host.isEmpty || countedSelfOrParent.contains($0.host)
                || parents($0.host).contains(where: countedHosts.contains)
        }
        let sortKey = { (e: Exception) in "\(e.host)\t\(e.urlFilter)\t\(e.sites.joined(separator: "|"))" }
        for exception in relevant.sorted(by: { sortKey($0) < sortKey($1) }) {
            var condition = RuleCondition()
            if exception.urlFilter.isEmpty {
                condition.requestDomains = [exception.host]
            } else {
                condition.urlFilter = exception.urlFilter
            }
            condition.domains = exception.sites.isEmpty ? nil : exception.sites
            append("allow", condition)
        }

        guard rules.count < blockedCountMaxRules else { return [] }
        // Path rules next: they cost one rule each and cover the busiest
        // trackers, which lists usually block by path rather than whole host.
        for path in paths {
            var condition = RuleCondition()
            condition.urlFilter = path.urlFilter
            condition.resourceTypes = path.types.isEmpty ? nil : path.types
            condition.domainType = path.thirdParty ? "thirdParty" : nil
            append("block", condition)
        }
        // Most-listed hosts first, so a tight budget drops the obscure ones.
        for thirdParty in [false, true] {
            for chunk in chunks(hosts.filter { $0.value == thirdParty }.map(\.key)) {
                var condition = RuleCondition()
                condition.requestDomains = chunk
                condition.domainType = thirdParty ? "thirdParty" : nil
                append("block", condition)
            }
        }
        return rules
    }

    // MARK: - Storage

    static func saveBlockedCountRules(_ rules: [DeclarativeRule], containerURL: URL) throws {
        try writeRuleFile(
            encodeRules(rules),
            count: rules.count,
            to: containerURL.appendingPathComponent(blockedCountRulesFilename)
        )
    }

    private static let blockedCountCache = SavedRuleFileCache()

    static var hasCachedParsedBlockedCountRules: Bool {
        blockedCountCache.hasCachedParsedRules
    }

    /// Pages hold up to `limit` rules but stop at about 20,000 domains, since
    /// one host rule can carry a thousand.
    public static func loadBlockedCountRulesPayload(
        groupIdentifier: String, enabled: Bool, offset: Int, limit: Int, knownVersion: String? = nil
    ) -> [String: Any] {
        loadBlockedCountRulesPayload(
            containerURL: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier),
            enabled: enabled, offset: offset, limit: limit, knownVersion: knownVersion
        )
    }

    static func loadBlockedCountRulesPayload(
        containerURL: URL?, enabled: Bool, offset: Int, limit: Int, knownVersion: String? = nil
    ) -> [String: Any] {
        let safeOffset = max(0, offset)
        // A first launch can precede the initial apply. Preserve installed
        // rules on a later read error or an unavailable app group.
        let firstLaunch = safeOffset == 0 && knownVersion == nil && containerURL.map {
            !FileManager.default.fileExists(atPath: $0.appendingPathComponent(blockedCountRulesFilename).path)
                && !FileManager.default.fileExists(atPath: $0.appendingPathComponent(rulesFilename).path)
        } == true
        if !enabled || firstLaunch {
            return emptyPagedRulesPayload(
                offset: safeOffset, limit: limit, ruleIDBase: blockedCountRuleIDBase, ruleIDLimit: blockedCountRuleIDLimit,
                knownVersion: knownVersion, version: "", enabled: enabled, maxLimit: 1_000
            )
        }
        // Only an explicit disable or a valid empty file should clear Safari's rules.
        return loadPagedRulesPayload(
            url: containerURL?.appendingPathComponent(blockedCountRulesFilename), cache: blockedCountCache,
            ruleIDBase: blockedCountRuleIDBase, ruleIDLimit: blockedCountRuleIDLimit, label: "blocked-count",
            failOnHeaderMiss: true, enabled: enabled, maxLimit: 1_000, domainBudget: 20_000,
            offset: safeOffset, limit: limit, knownVersion: knownVersion
        )
    }
}
