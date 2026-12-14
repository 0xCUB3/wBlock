import Foundation
internal import WBEngine

extension RemoveParamDNRRuleGenerator {
    public static let pageRulesFilename = "removeparam_page_rules.json"

    /// Safari cannot redirect top-level loads on every supported release. Keep
    /// the original selectors for history.replaceState, including value regexes.
    struct PageRule: Codable {
        var rule: ParsedRule
        var excludedSites: [String] = []
        var includedSites: [String]? = nil
    }

    static func pageRule(_ rule: ParsedRule) -> PageRule? {
        let options = rule.options.map(optionNameAndValue)
        guard !rule.options.contains("badfilter"), !options.contains(where: { $0.name == "method" }),
              !containsUnsupportedCriticalOptions(options),
              urlPatternRegex(rule.pattern, caseSensitive: rule.options.contains("match-case")) != nil
        else { return nil }
        for option in options where ["domain", "to", "denyallow"].contains(option.name) {
            guard let value = option.value, !value.isEmpty else { return nil }
            for part in value.split(separator: "|", omittingEmptySubsequences: false) {
                let negated = part.hasPrefix("~")
                let domain = negated ? String(part.dropFirst()) : String(part)
                guard asciiDomainOrEntity(domain) != nil, !(option.name == "denyallow" && negated) else { return nil }
            }
        }
        var value = rule.removeParamValue ?? ""
        if value.hasPrefix("~") { value.removeFirst() }
        if isRegexRemoveValue(value) || value.hasPrefix("|") {
            guard selectorRegex(value) != nil else { return nil }
        } else if value.contains("|") || (value.isEmpty && rule.removeParamValue == "~") { return nil }
        return PageRule(rule: rule)
    }

    static func generatePageRules(from text: String) -> [PageRule] {
        activeRules(text).compactMap(pageRule)
    }

    private static let expressionCache = NSCache<NSString, NSRegularExpression>()

    private static func selectorRegex(_ value: String) -> NSRegularExpression? {
        let key = "selector:" + value
        if let cached = expressionCache.object(forKey: key as NSString) { return cached }
        let regex = value.hasPrefix("|")
            ? compileRegex("^" + value.dropFirst(), options: [.caseInsensitive])
            : compiledRemoveParamRegex(value.replacingOccurrences(of: "\\,", with: ","))
        if let regex { expressionCache.setObject(regex, forKey: key as NSString) }
        return regex
    }

    private static func urlPatternRegex(_ pattern: String, caseSensitive: Bool) -> NSRegularExpression? {
        let key = "url:\(caseSensitive):" + pattern
        if let cached = expressionCache.object(forKey: key as NSString) { return cached }
        guard pattern.utf8.count <= maxRegexPatternLength else { return nil }
        var source: String
        if pattern.hasPrefix("/"), pattern.hasSuffix("/"), pattern.count > 1 {
            source = String(pattern.dropFirst().dropLast())
        } else {
            var text = pattern
            let hostAnchor = text.hasPrefix("||")
            if hostAnchor {
                text.removeFirst(2)
                let endIdx = text.firstIndex { "^/$|?*:".contains($0) } ?? text.endIndex
                let hostPart = String(text[..<endIdx])
                if !hostPart.isEmpty, !hostPart.utf8.allSatisfy({ $0 < 0x80 }), let ascii = asciiDomain(hostPart) {
                    text = ascii + text[endIdx...]
                }
            }
            let start = !hostAnchor && text.hasPrefix("|")
            if start { text.removeFirst() }
            let end = text.hasSuffix("|")
            if end { text.removeLast() }
            // Atomic groups take each `*`-delimited segment at its earliest match so plain patterns stay linear.
            source = hostAnchor ? "^(?>https?://(?:[^/?#@]*?\\.)??" : (start ? "^(?>" : "^(?>.*?")
            for char in text {
                switch char {
                case "*": source += ")(?>.*?"
                case "^": source += "(?:[^A-Za-z0-9_.%-]|$)"
                default: source += NSRegularExpression.escapedPattern(for: String(char))
                }
                if source.utf8.count > maxRegexPatternLength { return nil }
            }
            source += end ? "$)" : ")"
        }
        let regex = compileRegex(source.isEmpty ? ".*" : source, options: caseSensitive ? [] : [.caseInsensitive])
        if let regex { expressionCache.setObject(regex, forKey: key as NSString) }
        return regex
    }

    /// The host a page rule is matched against, with its entity form (the
    /// host without its public suffix) derived once.
    private struct PageHost {
        let name: String
        private(set) lazy var entity: String? = WBEngine.registrableDomain(of: name)
            .flatMap { root in root.firstIndex(of: ".").map { String(name.dropLast(root[$0...].count)) } }

        init(_ name: String) { self.name = name }

        /// `domain` is lowercased.
        mutating func matches(_ domain: String) -> Bool {
            if domain.hasSuffix(".*") {
                // Entity boundaries use the same PSL as the network engine. In
                // particular, transfernow.co.uk matches but transfernow.evil.com does not.
                guard let entityHost = entity else { return false }
                let entity = String(domain.dropLast(2))
                return entityHost == entity || entityHost.hasSuffix("." + entity)
            }
            return name == domain || name.hasSuffix("." + domain)
        }

        mutating func inScope(_ domains: [String]) -> Bool {
            if domains.contains(where: { $0.hasPrefix("~") && matches(String($0.dropFirst())) }) { return false }
            let included = domains.filter { !$0.hasPrefix("~") }
            return included.isEmpty || included.contains { matches($0) }
        }
    }

    /// A page rule that can apply to a top-level page, with its options
    /// parsed and its domains lowercased once rather than on every page.
    struct PreparedPageRule {
        let rule: ParsedRule
        let excludedSites: [String]
        let includedSites: [String]?
        /// Each `domain` and `to` list.
        let scopes: [[String]]
        /// Each `denyallow` list.
        let denyallow: [[String]]
        let caseSensitive: Bool
        /// Bytes every URL the pattern matches contains, lowercased unless
        /// `caseSensitive`; empty when there are none to test.
        let literal: [UInt8]
    }

    static func prepare(_ rules: [PageRule]) -> [PreparedPageRule] {
        func normalizeOptionList(_ value: String) -> [String]? {
            let parts = value.split(separator: "|", omittingEmptySubsequences: false)
            var out: [String] = []
            out.reserveCapacity(parts.count)
            for part in parts {
                let negated = part.hasPrefix("~")
                let body = negated ? String(part.dropFirst()) : String(part)
                guard let ascii = asciiDomainOrEntity(body) else { return nil }
                out.append(negated ? "~" + ascii : ascii)
            }
            return out
        }
        return rules.compactMap { page in
            let pairs = page.rule.options.map(optionNameAndValue)
            if let types = resourceTypes(from: pairs), !types.contains("main_frame") { return nil }
            if pairs.contains(where: { $0.name == "third-party" }) { return nil }
            let caseSensitive = page.rule.options.contains("match-case")
            var scopes: [[String]] = [], denyallow: [[String]] = []
            for pair in pairs where pair.name == "domain" || pair.name == "to" || pair.name == "denyallow" {
                guard let value = pair.value, !value.isEmpty, let list = normalizeOptionList(value) else { return nil }
                if pair.name == "denyallow" { denyallow.append(list) } else { scopes.append(list) }
            }
            return PreparedPageRule(
                rule: page.rule,
                excludedSites: page.excludedSites.compactMap { asciiDomainOrEntity($0) },
                includedSites: page.includedSites?.compactMap { asciiDomainOrEntity($0) },
                scopes: scopes,
                denyallow: denyallow,
                caseSensitive: caseSensitive,
                literal: requiredLiteral(page.rule.pattern, caseSensitive: caseSensitive)
            )
        }
    }

    /// The longest run of a pattern that `urlPatternRegex` escapes as literal
    /// text, lowercased unless `caseSensitive`; empty for a regex pattern or a
    /// run that is not ASCII.
    private static func requiredLiteral(_ pattern: String, caseSensitive: Bool) -> [UInt8] {
        if pattern.hasPrefix("/"), pattern.hasSuffix("/"), pattern.count > 1 { return [] }
        var text = Substring(pattern)
        if text.hasPrefix("||") { text.removeFirst(2) } else if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|") { text.removeLast() }
        let longest = text.utf8.split { $0 == UInt8(ascii: "*") || $0 == UInt8(ascii: "^") }.max { $0.count < $1.count } ?? []
        guard longest.allSatisfy({ $0 < 0x80 }) else { return [] }
        return longest.map { !caseSensitive && (65...90).contains($0) ? $0 + 32 : $0 }
    }

    static func cleanPageURL(_ original: String, rules: [PageRule]) -> String {
        cleanPageURL(original, prepared: prepare(rules))
    }

    private static let maxPageURLLength = 16_384

    /// A page has itself as its document origin, as in uBO's main_frame context.
    /// This never guesses the initiator of an XHR or rewrites subresources after load.
    static func cleanPageURL(_ original: String, prepared rules: [PreparedPageRule]) -> String {
        guard original.utf8.count <= maxPageURLLength,
              let url = URL(string: original), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let rawHost = url.host?.lowercased(),
              let queryStart = original.firstIndex(of: "?") else { return original }
        let hostName = asciiDomain(rawHost) ?? rawHost
        let fragmentStart = original.firstIndex(of: "#") ?? original.endIndex
        guard queryStart < fragmentStart else { return original }
        let requestURL = String(original[..<fragmentStart])
        let range = NSRange(requestURL.startIndex..., in: requestURL)
        var host = PageHost(hostName)
        let ascii = requestURL.utf8.allSatisfy { $0 < 0x80 }
        let (exact, lowered) = (Array(requestURL.utf8), Array(requestURL.lowercased().utf8))
        func contains(_ text: [UInt8], _ literal: [UInt8]) -> Bool {
            text.withUnsafeBytes { t in literal.withUnsafeBytes { memmem(t.baseAddress, t.count, $0.baseAddress, $0.count) != nil } }
        }
        // One deadline covers every regex on this URL; an undecided match leaves the URL untouched.
        let deadline = ProcessInfo.processInfo.systemUptime + pageRegexMatchBudget
        var undecided = false
        func found(_ regex: NSRegularExpression, in text: String, range: NSRange) -> Bool {
            guard !undecided, let matched = boundedRegexMatch(regex, in: text, range: range, deadline: deadline) else {
                undecided = true
                return false
            }
            return matched
        }
        let matching = rules.filter { page in
            if undecided { return false }
            if page.excludedSites.contains(where: { host.matches($0) }) { return false }
            if let sites = page.includedSites, !sites.contains(where: { host.matches($0) }) { return false }
            if page.scopes.contains(where: { !host.inScope($0) }) { return false }
            if page.denyallow.contains(where: { $0.contains { host.matches($0) } }) { return false }
            if page.rule.pattern.isEmpty { return true }
            if ascii, !page.literal.isEmpty, !contains(page.caseSensitive ? exact : lowered, page.literal) { return false }
            guard let regex = urlPatternRegex(page.rule.pattern, caseSensitive: page.caseSensitive) else { return false }
            return found(regex, in: requestURL, range: range)
        }.map(\.rule)
        guard !undecided else { return original }
        let exceptions = Set(matching.filter(\.isException).map { $0.removeParamValue ?? "" })
        let directives = matching.filter { rule in
            !rule.isException && (rule.options.contains("important") ||
                (!exceptions.contains("") && !exceptions.contains(rule.removeParamValue ?? "")))
        }
        guard !directives.isEmpty else { return original }
        // Keep untouched query bytes, duplicate names, bare keys and fragments.
        let query = original[original.index(after: queryStart)..<fragmentStart]
        let parts = query.split(separator: "&", omittingEmptySubsequences: false)
        // Group distinct selectors once per page so literal names cost one set lookup per parameter.
        var names = Set<String>(), exempt = Set<String>(), everything = false
        var regexes: [(NSRegularExpression, Bool)] = []
        for selector in Set(directives.map { $0.removeParamValue ?? "" }) {
            var value = selector
            let inverted = value.hasPrefix("~")
            if inverted { value.removeFirst() }
            if isRegexRemoveValue(value) || value.hasPrefix("|"), let regex = selectorRegex(value) {
                regexes.append((regex, inverted))
            } else if !inverted {
                if value.isEmpty { everything = true } else { names.insert(value) }
            } else if !value.isEmpty {
                exempt.insert(value)
            }
        }
        if everything || exempt.count > 1 { return String(original[..<queryStart]) + original[fragmentStart...] }
        let kept = parts.filter { part in
            if undecided { return true }
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair.first ?? ""), raw = pair.count > 1 ? String(pair[1]) : ""
            if names.contains(key) || exempt.contains(where: { $0 != key }) { return false }
            guard !regexes.isEmpty else { return true }
            let input = key + "=" + (raw.removingPercentEncoding ?? raw)
            return !regexes.contains { regex, inverted in
                found(regex, in: input, range: NSRange(input.startIndex..., in: input)) != inverted
            }
        }
        guard !undecided, kept.count != parts.count else { return original }
        return String(original[..<queryStart]) + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&")) + original[fragmentStart...]
    }

    private static let pageCacheLock = NSLock()
    nonisolated(unsafe) private static var pageCache: (identity: [UInt64], rules: [PreparedPageRule])?

    static func cleanSavedPageURL(_ original: String, containerURL: URL) -> String {
        guard original.utf8.count <= maxPageURLLength, original.utf8.contains(UInt8(ascii: "?")) else { return original }
        let file = containerURL.appendingPathComponent(pageRulesFilename)
        var info = stat()
        guard stat(file.path, &info) == 0 else { return original }
        let identity = [UInt64(info.st_ino), UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec)),
                        UInt64(bitPattern: Int64(info.st_mtimespec.tv_nsec)), UInt64(bitPattern: Int64(info.st_size))]
        pageCacheLock.lock()
        if pageCache?.identity != identity {
            guard let data = try? Data(contentsOf: file),
                  let rules = try? JSONDecoder().decode([PageRule].self, from: data) else {
                pageCacheLock.unlock()
                return original
            }
            pageCache = (identity, prepare(rules))
        }
        let prepared = pageCache?.rules ?? []
        pageCacheLock.unlock()
        return cleanPageURL(original, prepared: prepared)
    }
}
