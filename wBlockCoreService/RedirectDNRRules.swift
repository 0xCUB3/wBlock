import Foundation
internal import WBEngine

// `$redirect` support: a matching request is served a bundled stand-in from
// wBlock Scripts instead of failing. Safari content blockers cannot redirect,
// so these become DNR rules, and native blockers get matching exceptions
// (carve-outs) so their block cannot win the race against the redirect.
//
// Conservative by design. A rule is skipped, never widened, when its options,
// pattern, domains, or resource are not exactly representable. `$redirect-rule`
// (replace only if something else blocks) has no DNR form; it is used only when
// the same list blocks the request's whole host and excepts nothing there.
//
// A blocking exception (`@@||host/path$script`) from any list also stops a
// redirect of the requests it covers, as it stops the block they stand in for.
extension RemoveParamDNRRuleGenerator {
    /// Bump when `extractRedirectLines` changes, so cached lists rescan.
    static let redirectExtractionFormat = 5
    /// The built-in compatibility rules reach every content blocker, so their
    /// exceptions are weighed against every list's redirects too.
    static let compatibilityRedirectLines = extractRedirectLines(
        from: ContentBlockerService.embeddedCompatibilityRules
    )
    // Priority ladder across wBlock's DNR rules:
    //   1       blocked-request count (`block` / `allow`)
    //   2       Global Privacy Control (`modifyHeaders`)
    //   4       `$removeparam` (normal)
    //   10_000  `@@$removeparam` (`allow`)
    //   11_000  `$uritransform` (normal) — above `$removeparam` and its
    //           exceptions so unrelated query-stripping allows do not cancel
    //           URL transforms; Safari re-evaluates DNR on the redirected URL.
    //   12_000  `@@$uritransform` (`allow`) — cancels normal `$uritransform`
    //           without cancelling `$redirect` stand-ins.
    //   13_000  `$uritransform,important` — overrides normal `@@$uritransform`.
    //   13_002..14_999  user Regex Redirects (priority 1..999): each level `p`
    //           gets `13_002 + 2 * (p - 1)` for its redirect and `+ 1` for its
    //           own exclude `allow`, so higher-priority user rules beat lower
    //           ones (and their excludes) while staying below `$redirect`
    //           stand-ins (`15_000`) and disabled-site `allow` (`20_000`).
    //   15_000  `$redirect` stand-ins (and `$removeparam,important`) — match
    //           uBO's precedence where resource replacements outrank transforms.
    //   15_050  narrower `@@` blocking exceptions (`allow`) — stop a broader
    //           normal `$redirect` on excepted hosts/paths (e.g. `*$media,redirect=...`
    //           paired with `@@||media-imdb.com^$media,domain=imdb.com`).
    //   15_100  `$redirect,important`
    //   15_150  narrower `@@...,important` blocking exceptions (`allow`)
    //   20_000  disabled-site `allow` — stored in [1_650_000, 1_660_000) and
    //           cancels both base DNR rules and blocked-count rules on disabled sites.
    static let uriTransformPriority = 11_000
    static let uriTransformExceptionPriority = 12_000
    static let importantURITransformPriority = 13_000
    static let regexRedirectBasePriority = 13_002
    static let redirectPriority = 15_000
    static let redirectExceptionPriority = 15_050
    static let importantRedirectPriority = 15_100
    static let importantRedirectExceptionPriority = 15_150
    public static let redirectCarveOutsFilename = "redirect_carveouts.txt"
    public static let redirectStatusFilename = "redirect_dnr_status.json"
    /// Carve-outs are dropped when wBlock Scripts has not confirmed its
    /// redirects for this long, so a disabled extension cannot leave native
    /// blocks lifted indefinitely.
    static let redirectStatusMaxAge: TimeInterval = 3 * 24 * 60 * 60
    private static let maxRedirectExcludedDomains = 5_000
    private static let maxTotalRedirectExcludedDomains = 500_000
    private static let maxRedirectExceptionChecks = 5_000_000
    private static let redirectAllowComparisonBudget = 1_000_000

    private static let redirectTypeMap: [String: String] = [
        "script": "script", "xmlhttprequest": "xmlhttprequest", "xhr": "xmlhttprequest",
        "image": "image", "stylesheet": "stylesheet", "css": "stylesheet", "font": "font",
        "media": "media", "subdocument": "sub_frame", "frame": "sub_frame",
        "ping": "ping", "other": "other",
    ]
    private static let filterTypeNames: [String: String] = [
        "script": "script", "xmlhttprequest": "xmlhttprequest", "image": "image",
        "stylesheet": "stylesheet", "font": "font", "media": "media",
        "sub_frame": "subdocument", "ping": "ping", "other": "other",
    ]
    /// Types a typeless rule is narrowed to, by the stand-in's file type.
    private static let defaultTypesByExtension: [String: [String]] = [
        "js": ["script", "xmlhttprequest"], "txt": ["xmlhttprequest"], "json": ["xmlhttprequest"],
        "xml": ["xmlhttprequest"], "html": ["sub_frame"], "css": ["stylesheet"],
        "gif": ["image"], "png": ["image"], "mp3": ["media"], "mp4": ["media"],
    ]

    private static func isNetworkRuleLine(_ line: String) -> Bool {
        !line.isEmpty && !line.hasPrefix("!") && !line.hasPrefix("[")
            && (!line.utf8.contains(UInt8(ascii: "#"))
                || !["##", "#@#", "#%#", "#$#", "#?#"].contains(where: line.contains))
    }

    /// DNR type of a resource-type option, including types no stand-in serves.
    private static func requestType(_ option: String) -> String? {
        // Keep unsupported types for comparing exception scopes only.
        if option == "object" || option == "object-subrequest" { return option }
        return redirectTypeMap[option] ?? resourceTypeMap[option]?.first
    }

    private static func domainType(_ option: String) -> String? {
        switch option {
        case "third-party", "3p", "~first-party", "~1p": return "thirdParty"
        case "~third-party", "~3p", "first-party", "1p": return "firstParty"
        default: return nil
        }
    }

    struct RedirectLine {
        var isException: Bool
        var pattern: String
        /// Options other than the redirect option itself.
        var options: [(name: String, value: String?)]
        /// Lowercased resource token without a uBO `:priority`; nil when an
        /// exception names no resource.
        var token: String?
        var isConditional: Bool
        var isBadfilter: Bool
        /// A blocking exception with no redirect option, such as `@@||host^$script`.
        var isPlain: Bool

        init?(_ rawLine: Substring) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard RemoveParamDNRRuleGenerator.isNetworkRuleLine(line) else { return nil }
            isException = line.hasPrefix("@@")
            let dollar = line.lastIndex(of: "$")
            pattern = String(line[..<(dollar ?? line.endIndex)])
            if isException { pattern.removeFirst(2) }
            var token: String?
            var kind: String?
            var rest: [(name: String, value: String?)] = []
            for option in RemoveParamDNRRuleGenerator.splitOptions(
                dollar.map { String(line[line.index(after: $0)...]) } ?? ""
            ) {
                let pair = RemoveParamDNRRuleGenerator.optionNameAndValue(option)
                if pair.name == "redirect" || pair.name == "redirect-rule" {
                    guard kind == nil else { return nil }
                    kind = pair.name
                    token = pair.value.map { value in
                        let lowered = value.lowercased()
                        if let colon = lowered.lastIndex(of: ":"),
                           Int(lowered[lowered.index(after: colon)...]) != nil {
                            return String(lowered[..<colon])
                        }
                        return lowered
                    }
                } else {
                    rest.append(pair)
                }
            }
            isPlain = kind == nil
            isConditional = kind == "redirect-rule"
            isBadfilter = rest.contains { $0.name == "badfilter" }
            options = rest.filter { $0.name != "badfilter" }
            self.token = token.flatMap { $0.isEmpty ? nil : $0 }
            // Any other option makes it an exception from something other than
            // blocking (`$elemhide`, `$csp`), or narrows it in a way not modelled
            // here (`$to`). A regex pattern cannot be compared with a directive.
            if isPlain {
                guard isException, !(pattern.hasPrefix("/") && pattern.hasSuffix("/") && pattern.count > 1),
                      options.allSatisfy({ option in
                          switch option.name {
                          case "domain": return option.value != nil
                          case "important": return option.value == nil
                          default:
                              let name = option.name.hasPrefix("~") ? String(option.name.dropFirst()) : option.name
                              return option.value == nil && (RemoveParamDNRRuleGenerator.domainType(option.name) != nil
                                  || RemoveParamDNRRuleGenerator.requestType(name) != nil)
                          }
                      })
                else { return nil }
            }
        }

        /// Identity shared by a rule and its `$badfilter`.
        var identity: String {
            let opts = options.map { option in option.value.map { "\(option.name)=\($0)" } ?? option.name }
                + (isPlain ? [] : [(isConditional ? "redirect-rule" : "redirect") + (token.map { "=\($0)" } ?? "")])
            return (isException ? "@@" : "") + pattern.lowercased() + "$" + opts.sorted().joined(separator: ",")
        }
    }

    /// `host` of a `||host…` pattern, bounded to valid DNS host length.
    static func anchoredHost<S: StringProtocol>(_ pattern: S) -> String? where S.SubSequence == Substring {
        guard pattern.hasPrefix("||") else { return nil }
        let rest = pattern.dropFirst(2)
        let host: String
        if rest.utf8.allSatisfy({ $0 < 0x80 }) {
            let end = rest.utf8.firstIndex { "^/$|?*:".utf8.contains($0) } ?? rest.endIndex
            guard rest[..<end].utf8.count <= maxDomainLength else { return nil }
            host = RuleText.lowercased(rest[..<end])
        } else {
            let end = rest.firstIndex { "^/$|?*:".contains($0) } ?? rest.endIndex
            guard rest[..<end].utf8.count <= maxDomainLength else { return nil }
            host = rest[..<end].lowercased()
        }
        return host.contains(".") && host.utf8.count <= maxDomainLength ? host : nil
    }

    private static func isSameOrParent(_ parent: String, of host: String) -> Bool {
        host == parent || host.hasSuffix("." + parent)
    }

    /// Lines one list needs for redirect resolution: redirect directives,
    /// their exceptions and badfilters, `$uritransform` rules and exceptions,
    /// every blocking exception (another list's redirect may be the one it
    /// stops), and for hosts named by `$redirect-rule` the list's whole-host
    /// blocks and its exceptions touching those hosts.
    public static func extractRedirectLines(from contents: String) -> String {
        var result = ""
        var conditionalHosts = Set<String>()
        for rawLine in lines(containing: "redirect", in: contents) {
            guard let parsed = RedirectLine(rawLine) else { continue }
            result.append(contentsOf: rawLine)
            result.append("\n")
            if parsed.isConditional, !parsed.isException, let host = anchoredHost(parsed.pattern) {
                conditionalHosts.insert(host)
            }
        }
        for rawLine in lines(containing: "uritransform", in: contents) {
            guard !RuleText.contains(rawLine, "redirect"), URITransformLine(rawLine) != nil else { continue }
            result.append(contentsOf: rawLine)
            result.append("\n")
        }
        // Set lookups instead of comparing each line's host with every conditional host.
        let conditionalParents = Set(conditionalHosts.flatMap { selfAndParents(of: $0) })
        RuleText.forEachLine(contents) { rawLine in
            let line = RuleText.trimmed(rawLine)
            let isException = line.hasPrefix("@@")
            guard isException || !conditionalHosts.isEmpty && line.hasPrefix("||"),
                  !RuleText.contains(line, "redirect"),
                  !RuleText.contains(line, "uritransform")
            else { return }
            var needed = isException && RedirectLine(line) != nil
            if !needed, !conditionalHosts.isEmpty, let host = anchoredHost(isException ? line.dropFirst(2) : line) {
                needed = conditionalParents.contains(host[...])
                    || isException && selfAndParents(of: host).contains { conditionalHosts.contains(String($0)) }
            }
            if needed {
                result.append(contentsOf: line)
                result.append("\n")
            }
        }
        return result
    }

    /// Lines containing `needle`, found by substring search instead of
    /// splitting the whole list (most lists never mention it).
    private static func lines(containing needle: String, in contents: String) -> [Substring] {
        var result: [Substring] = []
        var searchStart = contents.startIndex
        while let match = RuleText.range(of: needle, in: contents[searchStart...]) {
            let line = contents.lineRange(for: match)
            result.append(contents[line].trimmingTrailingNewlines)
            searchStart = line.upperBound
        }
        return result
    }

    private struct RedirectKey: Hashable {
        let scope: String
        let path: String
    }

    /// Resolves redirect and `$uritransform` directives from each list's
    /// extracted lines. Badfilters apply across lists; scoped lists contribute
    /// only redirect badfilters; `$uritransform` is restricted to trusted sources.
    static func resourceRedirectRules(
        fromSources sources: [String],
        scopedSources: Set<Int> = [],
        untrustedSources: Set<Int> = []
    ) -> (rules: [DeclarativeRule], skipped: Int, exceptions: Int) {
        var parsedSources: [[RedirectLine]] = []
        var hostBlocks: [HostBlocks] = []
        var badfilters = Set<String>()
        var exceptions: [RedirectLine] = []
        var plainExceptions: [Substring] = []
        var uriTransformBadfilters = Set<String>()
        var uriTransformLines: [URITransformLine] = []
        for (sourceIndex, source) in sources.enumerated() {
            var parsed: [RedirectLine] = []
            var blocks = HostBlocks()
            for rawLine in source.split(whereSeparator: \.isNewline) {
                if RuleText.contains(rawLine, "uritransform"),
                   !RuleText.contains(rawLine, "redirect"),
                   let transform = URITransformLine(rawLine) {
                    if !scopedSources.contains(sourceIndex) && !untrustedSources.contains(sourceIndex) {
                        if transform.isBadfilter {
                            uriTransformBadfilters.insert(transform.identity)
                        } else {
                            uriTransformLines.append(transform)
                        }
                    }
                    continue
                }
                let candidate = RuleText.contains(rawLine, "redirect") ? RedirectLine(rawLine) : nil
                let line = candidate?.isPlain == false ? candidate : nil
                if line == nil {
                    let plain = RuleText.trimmed(rawLine)
                    blocks.add(plain)
                    if plain.hasPrefix("@@"), !scopedSources.contains(sourceIndex) {
                        plainExceptions.append(plain)
                    }
                }
                guard let line else { continue }
                if line.isBadfilter {
                    badfilters.insert(line.identity)
                } else if scopedSources.contains(sourceIndex) {
                    continue
                } else if line.isException || line.token == "none" {
                    exceptions.append(line)
                } else {
                    parsed.append(line)
                }
            }
            parsedSources.append(parsed)
            hostBlocks.append(blocks)
        }
        // A hostless directive can overlap a plain exception on any host,
        // including one with no domain option. Filter by host only when safe.
        let hosts = Set(parsedSources.joined().map { anchoredHost($0.pattern) })
        let parents = hosts.isEmpty ? Set<String>() : Set(hosts.compactMap { $0 }.flatMap { selfAndParents(of: $0).map(String.init) })
        for plain in plainExceptions {
            if !hosts.contains(nil), let host = anchoredHost(plain.dropFirst(2)),
               !parents.contains(host), !selfAndParents(of: host).contains(where: { hosts.contains(String($0)) }) { continue }
            guard let line = RedirectLine(plain) else { continue }
            if line.isBadfilter { badfilters.insert(line.identity) }
            else { exceptions.append(line) }
        }

        var redirectExceptions: [RedirectException] = []
        var redirectAt: [RedirectKey: [Int]] = [:]
        var redirectBelow: [RedirectKey: [Int]] = [:]
        var plainAt: [String: [RedirectException]] = [:]
        var narrowByHost: [String: [RedirectException]] = [:]
        var narrow: [RedirectException] = []
        for line in exceptions where !badfilters.contains(line.identity) {
            guard let exception = RedirectException(line) else { continue }
            guard exception.isPlain else {
                if exception.namesResource && exception.path == nil { continue }
                let pathKey = exception.namesResource ? (exception.path ?? "") : ""
                let idx = redirectExceptions.count
                redirectExceptions.append(exception)
                redirectAt[RedirectKey(scope: exception.pattern.host ?? exception.pattern.text, path: pathKey), default: []].append(idx)
                if let host = exception.pattern.host {
                    for parent in selfAndParents(of: host).dropFirst() {
                        redirectBelow[RedirectKey(scope: String(parent), path: pathKey), default: []].append(idx)
                    }
                }
                continue
            }
            plainAt[exception.pattern.host ?? exception.pattern.text, default: []].append(exception)
            guard !exception.pattern.text.isEmpty else { continue }
            if hosts.contains(nil) { narrow.append(exception) }
            if let host = exception.pattern.host {
                for parent in selfAndParents(of: host) where hosts.contains(String(parent)) {
                    narrowByHost[String(parent), default: []].append(exception)
                }
            }
        }

        var rules: [DeclarativeRule] = []
        var seen = Set<DeclarativeRule>()
        var skipped = 0
        var exceptionCount = 0
        var checkBudget = maxRedirectExceptionChecks
        var excludedDomainBudget = maxTotalRedirectExcludedDomains
        for (index, lines) in parsedSources.enumerated() {
            for line in lines where !badfilters.contains(line.identity) {
                guard rules.count < maxGeneratedRules,
                      !line.isConditional || hostBlocks[index].blocksWholeHost(line),
                      let token = line.token,
                      let path = RedirectResourceCatalog.paths[token],
                      var condition = redirectCondition(for: line, path: path)
                else {
                    skipped += 1
                    continue
                }
                let important = line.options.contains { $0.name == "important" }
                let pattern = HostPattern(line.pattern)
                let site = pattern.host.flatMap(WBEngine.registrableDomain)
                var keys = pattern.host.map { selfAndParents(of: $0).map(String.init) } ?? [pattern.text]
                if keys != [""] { keys.append("") }
                var relatedRedirects: [Int] = []
                for key in keys {
                    if let any = redirectAt[RedirectKey(scope: key, path: "")] { relatedRedirects.append(contentsOf: any) }
                    if let same = redirectAt[RedirectKey(scope: key, path: path)] { relatedRedirects.append(contentsOf: same) }
                }
                if let host = pattern.host {
                    if let any = redirectBelow[RedirectKey(scope: host, path: "")] { relatedRedirects.append(contentsOf: any) }
                    if let same = redirectBelow[RedirectKey(scope: host, path: path)] { relatedRedirects.append(contentsOf: same) }
                }
                if relatedRedirects.count > 1 { relatedRedirects.sort() }
                let excludedLimit = min(maxRedirectExcludedDomains, excludedDomainBudget)
                let applies = { (exception: RedirectException) -> Bool in
                    checkBudget -= max(1, condition.domains?.count ?? 1)
                    guard checkBudget >= 0 else { return false }
                    return apply(
                        exception, to: pattern, site: site, path: path, important: important,
                        excludedLimit: excludedLimit, condition: &condition
                    )
                }
                guard relatedRedirects.allSatisfy({ applies(redirectExceptions[$0]) }),
                      keys.allSatisfy({ plainAt[$0]?.allSatisfy(applies) ?? true })
                else {
                    skipped += 1
                    continue
                }
                condition.excludedDomains = condition.excludedDomains.map { Array(Set($0)).sorted() }
                let rule = DeclarativeRule(
                    id: 0,
                    priority: important ? importantRedirectPriority : redirectPriority,
                    action: RuleAction(type: "redirect", redirect: Redirect(extensionPath: path)),
                    condition: condition
                )
                // A single directive can need many allow rules. Skip the directive
                // as a unit if it would exceed capacity or comparison budgets.
                let candidates = pattern.host.map { narrowByHost[$0] ?? [] } ?? narrow
                let remainingRules = maxGeneratedRules - rules.count
                let limit = pattern.host == nil ? min(128, remainingRules - 1) : (remainingRules - 1)
                var allows: [DeclarativeRule] = []
                var allowBudgetExceeded = false
                let dirDomainIndex = rule.condition.domains.map(DomainIndex.init)
                let dirExcludedSet = rule.condition.excludedDomains.map(Set.init)
                for candidate in candidates {
                    checkBudget -= 1
                    if checkBudget < 0 { allowBudgetExceeded = true; break }
                    guard let allow = redirectAllowRule(
                        for: candidate, against: pattern, important: important, condition: rule.condition,
                        dirDomainIndex: dirDomainIndex, dirExcludedSet: dirExcludedSet
                    ) else { continue }
                    allows.append(allow)
                    if allows.count > limit { allowBudgetExceeded = true; break }
                }
                let excludedCost = (rule.condition.excludedDomains?.count ?? 0)
                    + allows.reduce(0) { $0 + ($1.condition.excludedDomains?.count ?? 0) }
                guard !allowBudgetExceeded, excludedCost <= excludedDomainBudget else { skipped += 1; continue }
                let batch = ([rule] + allows).filter { !seen.contains($0) }
                guard rules.count + batch.count <= maxGeneratedRules else { skipped += 1; continue }
                excludedDomainBudget -= excludedCost
                for item in batch where seen.insert(item).inserted {
                    rules.append(item)
                    if item.action.type == "allow" { exceptionCount += 1 }
                }
            }
        }
        for line in uriTransformLines where !uriTransformBadfilters.contains(line.identity) {
            if line.isException { exceptionCount += 1 }
            guard let rule = uriTransformRule(for: line) else {
                skipped += 1
                continue
            }
            if seen.insert(rule).inserted {
                rules.append(rule)
            }
        }
        return (rules, skipped, exceptionCount)
    }

    /// A lowercased pattern, its `||host`, and the bytes that follow that host.
    private struct HostPattern {
        let text: String
        let host: String?
        let tail: [UInt8]

        init(_ pattern: String) {
            let trimmed = pattern.trimmingCharacters(in: .whitespaces)
            text = trimmed == "*" ? "" : trimmed.lowercased()
            host = anchoredHost(trimmed)
            tail = Array(text.utf8.dropFirst(host.map { 2 + $0.utf8.count } ?? text.utf8.count))
        }
    }

    /// An exception, read once: its resource, pattern, and `domain=` scope,
    /// and for a plain exception the requests it lifts blocking for.
    private struct RedirectException {
        let namesResource: Bool
        let path: String?
        let rawPattern: String
        let pattern: HostPattern
        /// Nil unless the scope is one `domain=` list of supported domains.
        let excepted: [String]?
        let exceptedIndex: DomainIndex?
        let isPlain: Bool
        let isImportant: Bool
        let matchCase: Bool
        let party: String?
        /// The registrable domain of each excepted domain, when `party` is set.
        let exceptedSites: [String?]
        /// Empty when the exception names no resource type.
        private var types = Set<String>()
        private var excludedTypes = Set<String>()

        /// Nil for a plain exception scoped only to sites a condition cannot
        /// name (`site.*`). Dropping the directive everywhere for it would
        /// cost far more than the exception covers.
        init?(_ line: RedirectLine) {
            let token = line.token == "none" ? nil : line.token
            namesResource = token != nil
            path = token.flatMap { RedirectResourceCatalog.paths[$0] }
            rawPattern = line.pattern.trimmingCharacters(in: .whitespaces)
            pattern = HostPattern(line.pattern)
            let scopes = line.options.filter { $0.name == "domain" || $0.name == "from" }
            let domains = scopes.count == 1 ? scopes[0].value.map {
                $0.split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            } : nil
            isPlain = line.isPlain
            if isPlain, !scopes.isEmpty {
                // Exclusions cannot be represented by subtracting the included sites.
                guard scopes.count == 1, let scope = scopes[0].value.flatMap(redirectDomainScope),
                      scope.excluded == nil, scope.included != nil else { return nil }
                excepted = scope.included
            } else if let rawDomains = domains {
                let converted = rawDomains.compactMap(asciiDomain)
                excepted = converted.count == rawDomains.count ? converted : nil
            } else {
                excepted = nil
            }
            exceptedIndex = excepted.map(DomainIndex.init)
            isImportant = line.options.contains { $0.name == "important" }
            matchCase = line.options.contains { $0.name == "match-case" }
            party = line.options.lazy.compactMap { domainType($0.name) }.first
            exceptedSites = party == nil ? [] : (excepted ?? []).map(WBEngine.registrableDomain)
            for option in line.options {
                if option.name.hasPrefix("~") {
                    if let type = requestType(String(option.name.dropFirst())) { excludedTypes.insert(type) }
                } else if let type = requestType(option.name) {
                    types.insert(type)
                }
            }
        }

        func lifts(type: String) -> Bool {
            (types.isEmpty || types.contains(type)) && !excludedTypes.contains(type)
        }

        /// Whether a plain exception matches every URL the directive matches.
        func covers(_ directive: HostPattern) -> Bool {
            if pattern.text.isEmpty || pattern.text == directive.text { return true }
            guard let own = pattern.host, let host = directive.host, isSameOrParent(own, of: host) else { return false }
            return pathCovers(pattern.tail, directive.tail)
        }
    }

    /// Whether an exception's text after its host matches every URL a
    /// directive's does. False when that cannot be shown.
    private static func pathCovers(_ exception: [UInt8], _ directive: [UInt8]) -> Bool {
        let star = UInt8(ascii: "*"), separator = UInt8(ascii: "^")
        func separates(_ byte: UInt8) -> Bool {
            byte == separator || !(byte >= 0x80 || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39)
                || "_-.%*".utf8.contains(byte))
        }
        var e = 0, d = 0
        var resume: (e: Int, d: Int)?
        var backtrackBudget = 4_096
        while e < exception.count {
            let byte = exception[e]
            if byte == star {
                e += 1
                resume = (e, d)
            } else if d == directive.count {
                return exception[e...].allSatisfy { $0 == star }
            } else if byte == directive[d]
                        // An exception separator covers a literal separator, not vice versa.
                        || byte == separator && separates(directive[d]) {
                e += 1
                d += 1
            } else if let last = resume {
                backtrackBudget -= (e - last.e + 1)
                guard backtrackBudget >= 0 else { return false }
                // The wildcard takes one more byte of the directive's text.
                (e, d) = (last.e, last.d + 1)
                resume = (e, d)
            } else {
                return false
            }
        }
        return true
    }

    /// Applies an exception to a directive's condition. Returns false when
    /// the directive must be dropped.
    ///
    /// A redirect exception errs toward suppressing: it applies when it names
    /// the same or any resource and shares the pattern or anchored host, or
    /// has no pattern.
    ///
    /// A plain exception applies only when it covers every URL of the
    /// directive, for the resource types and party it lifts blocking for, and
    /// not against `$important` unless it is important itself. No condition
    /// can leave out part of a directive's URLs, and dropping a host-wide
    /// directive for one excepted file would cost every other request there.
    ///
    /// Plain exceptions are applied only when their type, party and site
    /// intersection can be represented without losing unrelated requests.
    private static func apply(
        _ exception: RedirectException, to pattern: HostPattern, site: String?, path: String, important: Bool,
        excludedLimit: Int, condition: inout RuleCondition
    ) -> Bool {
        var excepted = exception.excepted
        var index = exception.exceptedIndex
        if exception.isPlain {
            guard exception.isImportant || !important, exception.covers(pattern) else { return true }
            if let party = exception.party {
                if let own = condition.domainType {
                    guard own == party else { return true }
                } else if let domains = excepted {
                    guard let site, exception.exceptedSites.allSatisfy({ $0 != nil }) else { return true }
                    // Seen from one site, every request to the directive's host is the same party.
                    let narrowed = zip(domains, exception.exceptedSites)
                        .filter { ($0.1 == site) == (party == "firstParty") }.map(\.0)
                    guard !narrowed.isEmpty else { return true }
                    if narrowed.count != domains.count {
                        excepted = narrowed
                        index = DomainIndex(narrowed)
                    }
                }
            }
            let types = condition.resourceTypes ?? []
            let kept = types.filter { !exception.lifts(type: $0) }
            guard kept.count < types.count else { return true }
            if excepted != nil && !kept.isEmpty { return true }
            if excepted == nil {
                if !kept.isEmpty {
                    guard exception.party == nil || condition.domainType != nil else { return true }
                    condition.resourceTypes = kept
                    return true
                }
                if let party = exception.party, condition.domainType == nil {
                    condition.domainType = party == "firstParty" ? "thirdParty" : "firstParty"
                    return true
                }
            }
        } else {
            if exception.namesResource, exception.path != path { return true }
            var related = exception.pattern.text.isEmpty || exception.pattern.text == pattern.text
            if !related, let a = exception.pattern.host, let b = pattern.host {
                related = isSameOrParent(a, of: b) || isSameOrParent(b, of: a)
            }
            guard related else { return true }
        }
        guard let excepted, let index else { return false }
        if let included = condition.domains {
            var remaining: [String] = []
            remaining.reserveCapacity(included.count)
            for domain in included {
                let removedAt = index.removeAt(domain) ?? Int.max
                if let childAt = index.minChild[domain], childAt < removedAt {
                    return exception.isPlain
                }
                if removedAt == Int.max { remaining.append(domain) }
            }
            guard !remaining.isEmpty else { return false }
            condition.domains = remaining
        } else {
            let currentCount = condition.excludedDomains?.count ?? 0
            guard currentCount + excepted.count <= excludedLimit else { return false }
            if condition.excludedDomains == nil {
                condition.excludedDomains = excepted
            } else {
                condition.excludedDomains?.append(contentsOf: excepted)
            }
        }
        return true
    }

    private static func redirectAllowRule(
        for exception: RedirectException,
        against directive: HostPattern,
        important: Bool,
        condition: RuleCondition,
        dirDomainIndex: DomainIndex?,
        dirExcludedSet: Set<String>?
    ) -> DeclarativeRule? {
        guard exception.isPlain, exception.isImportant || !important, !exception.covers(directive) else {
            return nil
        }
        if let directiveHost = directive.host {
            guard let exceptionHost = exception.pattern.host,
                  isSameOrParent(directiveHost, of: exceptionHost),
                  pathCovers(directive.tail, exception.pattern.tail)
            else { return nil }
        } else if !directive.text.isEmpty {
            // A path-only redirect must not create allows for unrelated URLs.
            guard pathCovers(Array(("*" + directive.text).utf8), Array(exception.pattern.text.utf8)) else { return nil }
        }
        let raw = exception.rawPattern
        guard !(raw.hasPrefix("/") && raw.hasSuffix("/") && raw.count > 1),
              raw.allSatisfy(\.isASCII),
              let urlFilter = normalizeURLFilterPattern(raw)
        else { return nil }

        let sharedTypes = (condition.resourceTypes ?? []).filter { exception.lifts(type: $0) }
        guard !sharedTypes.isEmpty else { return nil }

        if let dirParty = condition.domainType, let excParty = exception.party, dirParty != excParty {
            return nil
        }
        let resolvedParty = condition.domainType ?? exception.party

        var allowCondition = RuleCondition()
        allowCondition.urlFilter = urlFilter
        allowCondition.isUrlFilterCaseSensitive = exception.matchCase
        allowCondition.resourceTypes = sharedTypes
        allowCondition.domainType = resolvedParty

        switch (condition.domains, exception.excepted) {
        case let (dirIncluded?, excIncluded?):
            let intersected = DomainIndex.intersect(dirIncluded, excIncluded, aIndex: dirDomainIndex, bIndex: exception.exceptedIndex)
            guard !intersected.isEmpty else { return nil }
            allowCondition.domains = intersected
        case let (dirIncluded?, nil):
            allowCondition.domains = dirIncluded
        case let (nil, excIncluded?):
            let kept = dirExcludedSet.map { excl in
                excIncluded.filter { !selfAndParents(of: $0).contains { excl.contains(String($0)) } }
            } ?? excIncluded
            guard !kept.isEmpty else { return nil }
            allowCondition.domains = Array(Set(kept)).sorted()
        case (nil, nil):
            allowCondition.excludedDomains = condition.excludedDomains
        }

        return DeclarativeRule(
            id: 0,
            priority: important ? importantRedirectExceptionPriority : redirectExceptionPriority,
            action: RuleAction(type: "allow"),
            condition: allowCondition
        )
    }

    /// One list's whole-host blocks and the hosts its exceptions name, which
    /// decide its `$redirect-rule` directives.
    private struct HostBlocks {
        /// Blocked host, and whether the block covers first-party requests too.
        private var blocks: [String: Bool] = [:]
        private var exceptionHosts = Set<String>()
        private var exceptionHostParents: Set<String>?

        mutating func add(_ line: Substring) {
            if line.hasPrefix("@@") {
                guard let host = anchoredHost(line.dropFirst(2)) else { return }
                exceptionHosts.insert(host)
                exceptionHostParents = nil
                return
            }
            let parts = line.split(separator: "$", maxSplits: 1, omittingEmptySubsequences: false)
            let options = parts.count > 1 ? parts[1].lowercased() : ""
            let thirdPartyOnly = options == "third-party" || options == "3p"
            guard options.isEmpty || thirdPartyOnly, let host = anchoredHost(parts[0]),
                  ["||\(host)", "||\(host)^", "||\(host)/", "||\(host)^|"].contains(parts[0].lowercased())
            else { return }
            blocks[host] = blocks[host] == true || !thirdPartyOnly
        }

        /// The list blocks the directive's whole host (or a parent) and has no
        /// exception touching it, so the directive's requests are always blocked.
        mutating func blocksWholeHost(_ line: RedirectLine) -> Bool {
            guard let host = anchoredHost(line.pattern) else { return false }
            if exceptionHostParents == nil {
                exceptionHostParents = Set(exceptionHosts.flatMap { selfAndParents(of: $0).map(String.init) })
            }
            guard exceptionHostParents?.contains(host) != true else { return false }
            let parents = selfAndParents(of: host).map(String.init)
            let isThirdParty = line.options.contains { $0.name == "third-party" || $0.name == "3p" }
            return !parents.contains(where: exceptionHosts.contains)
                && parents.contains { blocks[$0].map { $0 || isThirdParty } ?? false }
        }
    }

    private static func redirectCondition(for line: RedirectLine, path: String) -> RuleCondition? {
        var pattern = line.pattern.trimmingCharacters(in: .whitespaces)
        if pattern == "*" { pattern = "" }
        guard !(pattern.hasPrefix("/") && pattern.hasSuffix("/") && pattern.count > 1),
              pattern.allSatisfy(\.isASCII)
        else { return nil }

        var condition = RuleCondition()
        condition.urlFilter = normalizeURLFilterPattern(pattern)
        condition.isUrlFilterCaseSensitive = false
        var types: [String] = []
        for option in line.options {
            switch option.name {
            case "important":
                continue
            case "match-case":
                condition.isUrlFilterCaseSensitive = true
            case "domain", "from":
                guard condition.domains == nil, condition.excludedDomains == nil,
                      let value = option.value, let scope = redirectDomainScope(value)
                else { return nil }
                condition.domains = scope.included
                condition.excludedDomains = scope.excluded
            default:
                if let party = domainType(option.name) {
                    condition.domainType = party
                    continue
                }
                guard option.value == nil, let type = redirectTypeMap[option.name] else { return nil }
                if !types.contains(type) { types.append(type) }
            }
        }
        if types.isEmpty {
            guard let defaults = defaultTypesByExtension[(path as NSString).pathExtension] else { return nil }
            types = defaults
        }
        condition.resourceTypes = types
        // A pattern-less, unscoped directive would replace a whole resource
        // type everywhere. Older Safari ignores excludedDomains next to
        // domains, which would widen the rule.
        guard condition.urlFilter != nil || condition.domains != nil,
              condition.domains == nil || condition.excludedDomains == nil
        else { return nil }
        return condition
    }

    /// `domain=` scope. Wildcard-TLD inclusions (`site.*`) are dropped, which
    /// only narrows the rule; a wildcard exclusion cannot be narrowed safely.
    private static func redirectDomainScope(_ value: String) -> (included: [String]?, excluded: [String]?)? {
        var included = Set<String>(), excluded = Set<String>()
        var droppedInclusion = false
        for raw in value.split(separator: "|", omittingEmptySubsequences: false) {
            var domain = raw.trimmingCharacters(in: .whitespaces).lowercased()
            let isExcluded = domain.hasPrefix("~")
            if isExcluded { domain.removeFirst() }
            if domain.hasSuffix(".*"), !isExcluded {
                droppedInclusion = true
                continue
            }
            guard let ascii = asciiDomain(domain) else { return nil }
            if isExcluded { excluded.insert(ascii) } else { included.insert(ascii) }
        }
        if droppedInclusion && included.isEmpty { return nil }
        return (included.isEmpty ? nil : included.sorted(), excluded.isEmpty ? nil : excluded.sorted())
    }

    /// Native exception equivalent to a redirect rule's condition, or nil for
    /// other rules. Drops `$important` when `narrowed` by a priority-15,050 `allow`.
    public static func carveOutLine(for rule: DeclarativeRule, narrowed: Bool = false) -> String? {
        guard rule.action.redirect?.extensionPath != nil else { return nil }
        let condition = rule.condition
        var options = (condition.resourceTypes ?? []).compactMap { filterTypeNames[$0] }
        let domains = (condition.domains ?? []) + (condition.excludedDomains ?? []).map { "~" + $0 }
        if !domains.isEmpty { options.append("domain=" + domains.joined(separator: "|")) }
        if condition.domainType == "thirdParty" { options.append("third-party") }
        if condition.domainType == "firstParty" { options.append("~third-party") }
        // Native $match-case is only valid on regexes.
        guard condition.isUrlFilterCaseSensitive != true else { return nil }
        if !narrowed { options.append("important") }
        return "@@" + (condition.urlFilter ?? "*") + "$" + options.joined(separator: ",")
    }

    /// Native carve-outs for all redirect rules, omitting `$important` on normal
    /// redirects that any priority-15,050 `allow` may overlap so `$important` blocks hold.
    public static func redirectCarveOutLines(for rules: [DeclarativeRule]) -> [String] {
        let allows = rules.filter { $0.action.type == "allow" && $0.priority == redirectExceptionPriority }.map(\.condition)
        guard !allows.isEmpty else { return rules.compactMap { carveOutLine(for: $0) } }
        var allowsAt: [String: [Int]] = [:], allowsBelow: [String: [Int]] = [:], allowsAnywhere: [Int] = []
        let allowMeta = allows.map { (types: $0.resourceTypes.map(Set.init), domains: $0.domains.map(DomainIndex.init), excluded: $0.excludedDomains.map(Set.init)) }
        for (index, allow) in allows.enumerated() {
            guard let host = confinedHost(of: allow) else { allowsAnywhere.append(index); continue }
            allowsAt[host, default: []].append(index)
            for parent in selfAndParents(of: host).dropFirst() { allowsBelow[String(parent), default: []].append(index) }
        }
        let allAllowIndices = Array(allows.indices)
        var budget = redirectAllowComparisonBudget
        func sitesApart(_ inc: [String]?, _ otherDom: DomainIndex?, _ otherExcl: Set<String>?) -> Bool {
            guard let inc else { return false }
            if let excl = otherExcl, inc.allSatisfy({ selfAndParents(of: $0).contains { excl.contains(String($0)) } }) { return true }
            guard let otherDom else { return false }
            return !inc.contains { otherDom.containsSameOrParent(of: $0) || otherDom.minChild[$0] != nil }
        }
        return rules.compactMap { rule -> String? in
            guard rule.priority == redirectPriority, rule.action.redirect?.extensionPath != nil else {
                return carveOutLine(for: rule)
            }
            let cond = rule.condition
            let nearby: [[Int]]
            if let host = confinedHost(of: cond) {
                nearby = [allowsAnywhere, allowsBelow[host] ?? []] + selfAndParents(of: host).map { allowsAt[String($0)] ?? [] }
            } else {
                nearby = [allAllowIndices]
            }
            let rDom = cond.domains.map(DomainIndex.init), rExcl = cond.excludedDomains.map(Set.init)
            let narrowed = nearby.joined().contains { i in
                budget -= 1
                guard budget >= 0 else { return true }
                let allow = allows[i], meta = allowMeta[i]
                if let aTypes = meta.types, let rTypes = cond.resourceTypes, !rTypes.contains(where: aTypes.contains) { return false }
                if let aParty = allow.domainType, let rParty = cond.domainType, aParty != rParty { return false }
                return !sitesApart(allow.domains, rDom, rExcl) && !sitesApart(cond.domains, meta.domains, meta.excluded)
            }
            return carveOutLine(for: rule, narrowed: narrowed)
        }
    }

    private static func confinedHost(of condition: RuleCondition) -> String? {
        guard let urlFilter = condition.urlFilter, let host = anchoredHost(urlFilter),
              let next = urlFilter.dropFirst(2 + host.count).first, "^/:?|".contains(next)
        else { return nil }
        return host
    }

    // MARK: - Native carve-outs

    /// What wBlock Scripts last reported about its installed redirects.
    public struct RedirectStatus: Codable, Equatable {
        public var installedRedirects: Int
        public var hostAccess: Bool
        public var privateAccess: Bool?
        public var version: String?
        public var reportedAt: Date

        public init(installedRedirects: Int, hostAccess: Bool, privateAccess: Bool?, reportedAt: Date, version: String? = nil) {
            self.version = version
            self.installedRedirects = installedRedirects
            self.hostAccess = hostAccess
            self.privateAccess = privateAccess
            self.reportedAt = reportedAt
        }
    }

    public static func saveRedirectStatus(_ status: RedirectStatus, containerURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(status).write(
            to: containerURL.appendingPathComponent(redirectStatusFilename), options: .atomic
        )
        let url = containerURL.appendingPathComponent(redirectCarveOutsFilename)
        if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty,
           !carveOutsAllowed(status: status, version: String(text.prefix(while: { !$0.isNewline }).dropFirst(2)),
                             redirectCount: text.split(separator: "\n").count - 1) {
            try "".write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func loadRedirectStatus(containerURL: URL) -> RedirectStatus? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data = try? Data(contentsOf: containerURL.appendingPathComponent(redirectStatusFilename)) else {
            return nil
        }
        return try? decoder.decode(RedirectStatus.self, from: data)
    }

    /// Lifting a native block is only safe while wBlock Scripts serves the
    /// replacement: it must have reported recently, with access to every site
    /// and private windows, and at least as many redirects as are planned.
    public static func carveOutsAllowed(status: RedirectStatus?, version: String, redirectCount: Int, now: Date = Date()) -> Bool {
        guard let status, !version.isEmpty, status.version == version, redirectCount > 0 else { return false }
        return status.hostAccess
            && status.privateAccess == true
            && status.installedRedirects >= redirectCount
            && now.timeIntervalSince(status.reportedAt) < redirectStatusMaxAge
    }

    /// Writes the carve-outs the next content-blocker conversion appends, or
    /// an empty file when they are not safe. Returns the number written.
    static func saveRedirectCarveOutLines(_ lines: [String], version: String, containerURL: URL) -> Int {
        let allowed = carveOutsAllowed(
            status: loadRedirectStatus(containerURL: containerURL), version: version, redirectCount: lines.count
        )
        let text = allowed
            ? "! \(version)\n" + lines.joined(separator: "\n")
            : ""
        let url = containerURL.appendingPathComponent(redirectCarveOutsFilename)
        if (try? String(contentsOf: url, encoding: .utf8)) != text {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        return allowed ? lines.count : 0
    }

    public static func savedRedirectCarveOuts(containerURL: URL) -> String {
        (try? String(contentsOf: containerURL.appendingPathComponent(redirectCarveOutsFilename), encoding: .utf8)) ?? ""
    }

    // MARK: - `$uritransform` DNR rules

    private static let uriTransformTypeMap: [String: String] = [
        "doc": "main_frame", "document": "main_frame", "main_frame": "main_frame",
        "subdocument": "sub_frame", "sub_frame": "sub_frame", "frame": "sub_frame",
        "stylesheet": "stylesheet", "css": "stylesheet",
        "script": "script", "image": "image", "font": "font",
        "xmlhttprequest": "xmlhttprequest", "xhr": "xmlhttprequest",
        "media": "media", "other": "other",
    ]
    private static let uriTransformNegatableOnlyTypes: Set<String> = [
        "ping", "beacon", "websocket", "popup", "popunder", "object", "object-subrequest",
    ]
    private static let uriTransformDefaultResourceTypes: [String] = [
        "sub_frame", "stylesheet", "script", "image", "font",
        "xmlhttprequest", "media", "other",
    ]

    struct URITransformLine {
        var isException: Bool
        var pattern: String
        /// Raw value of `uritransform=...`, or nil when omitted (valid on exceptions).
        var value: String?
        /// Options other than `uritransform` and `badfilter`.
        var options: [(name: String, value: String?)]
        var isBadfilter: Bool
        var isInvalid: Bool

        init?(_ rawLine: Substring) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard RemoveParamDNRRuleGenerator.isNetworkRuleLine(line) else { return nil }
            isException = line.hasPrefix("@@")
            let body = isException ? String(line.dropFirst(2)) : line
            guard let (dollar, parsedOptions) = RemoveParamDNRRuleGenerator.uriTransformOptionsSeparator(in: body) else {
                return nil
            }
            pattern = String(body[..<dollar]).trimmingCharacters(in: .whitespaces)
            var foundValue: String?
            var seenTransform = false
            var invalid = false
            var rest: [(name: String, value: String?)] = []
            for pair in parsedOptions {
                if pair.name == "uritransform" {
                    if seenTransform { invalid = true }
                    seenTransform = true
                    foundValue = pair.value
                } else if pair.name == "~uritransform" {
                    seenTransform = true
                    invalid = true
                } else {
                    rest.append(pair)
                }
            }
            guard seenTransform else { return nil }
            isBadfilter = rest.contains { $0.name == "badfilter" }
            options = rest.filter { $0.name != "badfilter" }
            value = foundValue
            isInvalid = invalid
        }

        /// Identity shared by a rule and its `$badfilter`. Preserves regex and
        /// replacement case since both are case-sensitive.
        var identity: String {
            let opts = options.map { option in option.value.map { "\(option.name)=\($0)" } ?? option.name }
                + ["uritransform" + (value.map { "=\($0)" } ?? "")]
            return (isException ? "@@" : "") + pattern + "$" + opts.sorted().joined(separator: ",")
        }
    }

    /// Locates the `$` starting an option list that contains `uritransform`
    /// in O(n) by splitting each candidate `$` only up to the previously rejected `$`.
    private static func uriTransformOptionsSeparator(
        in body: String
    ) -> (String.Index, [(name: String, value: String?)])? {
        var searchEnd = body.endIndex
        var splitEnd = body.endIndex
        while let dollar = body[..<searchEnd].lastIndex(of: "$") {
            let tailStart = body.index(after: dollar)
            let parsed = splitURITransformOptions(String(body[tailStart..<splitEnd]))
            if parsed.contains(where: { $0.name == "uritransform" || $0.name == "~uritransform" }) {
                return (dollar, splitEnd == body.endIndex ? parsed : splitURITransformOptions(String(body[tailStart...])))
            }
            searchEnd = dollar
            splitEnd = tailStart
        }
        return nil
    }

    /// Splits a network option list that may contain `uritransform=/pat/rep/flags`
    /// (unquoted or quoted with `"`, `'`, or `` ` ``) with commas or escaped
    /// delimiters inside the value.
    private static func splitURITransformOptions(_ text: String) -> [(name: String, value: String?)] {
        var rawTokens: [String] = []
        var token = ""
        var tokenHasDelimiter = false
        var quote: Character? = nil
        var slashesRemaining = 0
        var escaped = false
        for char in text {
            if quote == nil && slashesRemaining == 0 {
                if char == "," && !escaped {
                    rawTokens.append(token)
                    token = ""
                    tokenHasDelimiter = false
                    escaped = false
                    continue
                }
                let isDelimiter = char == "\"" || char == "'" || char == "`" || char == "/"
                if isDelimiter, !tokenHasDelimiter,
                   token.lowercased().trimmingCharacters(in: .whitespaces) == "uritransform=" {
                    if char == "/" { slashesRemaining = 2 } else { quote = char }
                }
                tokenHasDelimiter = tokenHasDelimiter || isDelimiter
            } else if let activeQuote = quote {
                if char == activeQuote && !escaped { quote = nil }
            } else if slashesRemaining > 0 {
                if char == "/" && !escaped { slashesRemaining -= 1 }
            }
            token.append(char)
            escaped = (char == "\\" && !escaped)
        }
        rawTokens.append(token)
        return rawTokens
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { option in
                let pair = optionNameAndValue(option)
                let name = [
                    "from": "domain",
                    "3p": "third-party", "~1p": "third-party", "~first-party": "third-party",
                    "1p": "~third-party", "~3p": "~third-party", "first-party": "~third-party",
                ][pair.name] ?? pair.name
                return (name, pair.value)
            }
    }

    private static func unescapedIndex(
        of target: Character,
        in text: String,
        from start: String.Index
    ) -> String.Index? {
        var index = start
        var backslashes = 0
        while index < text.endIndex {
            let char = text[index]
            if char == target && backslashes % 2 == 0 { return index }
            backslashes = char == "\\" ? backslashes + 1 : 0
            index = text.index(after: index)
        }
        return nil
    }

    /// Parses a uBO `$uritransform` value for DNR conversion (`//replacement/flags`).
    static func parseURITransformReplacement(_ rawValue: String) -> String? {
        var value = rawValue.trimmingCharacters(in: .whitespaces)
        if value.count >= 2, let first = value.first,
           first == "\"" || first == "'" || first == "`",
           value.last == first {
            let innerStart = value.index(after: value.startIndex)
            if let close = unescapedIndex(of: first, in: value, from: innerStart),
               close == value.index(before: value.endIndex) {
                value = RegexRedirectPreference.unescapeSeparator(String(value[innerStart..<close]), separator: first)
            }
        }
        guard value.hasPrefix("/") else { return nil }
        let afterOpen = value.index(after: value.startIndex)
        guard let patternEnd = unescapedIndex(of: "/", in: value, from: afterOpen),
              patternEnd == afterOpen else { return nil }
        let afterPattern = value.index(after: patternEnd)
        guard let replacementEnd = unescapedIndex(of: "/", in: value, from: afterPattern) else { return nil }
        guard value[value.index(after: replacementEnd)...].allSatisfy({ "dgimsuvy".contains($0) }) else { return nil }

        var replacement = String(value[afterPattern..<replacementEnd])
        for sep: Character in ["/", "$", ","] {
            replacement = RegexRedirectPreference.unescapeSeparator(replacement, separator: sep)
        }
        return RegexRedirectPreference.rewriteDollarCaptureGroups(replacement)
    }

    /// Compiles a user-defined `RegexRedirectPreference.Rule` into Safari DNR rules.
    static func regexRedirectDeclarativeRules(for rule: RegexRedirectPreference.Rule) -> [DeclarativeRule] {
        guard rule.isEnabled,
              !rule.isSafariAddressBarSearchRedirect,
              let parsed = RegexRedirectPreference.parsedRegexFilters(from: rule.pattern),
              let substitution = RegexRedirectPreference.normalizedSubstitution(from: rule.replacement)
        else { return [] }

        let ruleRedirectPriority = regexRedirectBasePriority + 2 * (rule.effectivePriority - RegexRedirectPreference.minPriority)
        let ruleExcludePriority = ruleRedirectPriority + 1

        func makeRule(filter: String, caseSensitive: Bool, priority: Int, action: RuleAction) -> DeclarativeRule {
            var cond = RuleCondition()
            cond.regexFilter = filter
            if caseSensitive { cond.isUrlFilterCaseSensitive = true }
            if rule.isDocumentOnly { cond.resourceTypes = ["main_frame"] }
            return DeclarativeRule(id: 0, priority: priority, action: action, condition: cond)
        }

        var allowRules: [DeclarativeRule] = []
        if let rawExclude = rule.normalizedExcludePattern {
            guard let parsedExclude = RegexRedirectPreference.parsedRegexFilters(from: rawExclude) else { return [] }
            allowRules = parsedExclude.filters.map {
                makeRule(filter: $0, caseSensitive: parsedExclude.isCaseSensitive, priority: ruleExcludePriority, action: RuleAction(type: "allow", redirect: nil))
            }
        }
        let redirectAction = RuleAction(type: "redirect", redirect: Redirect(regexSubstitution: substitution))
        let redirectRules = parsed.filters.map {
            makeRule(filter: $0, caseSensitive: parsed.isCaseSensitive, priority: ruleRedirectPriority, action: redirectAction)
        }
        return redirectRules + allowRules
    }

    static func uriTransformRule(for line: URITransformLine) -> DeclarativeRule? {
        guard !line.isInvalid else { return nil }
        let pattern = line.pattern.trimmingCharacters(in: .whitespaces)
        let isRegexPattern = pattern.hasPrefix("/") && pattern.hasSuffix("/") && pattern.count > 2

        let action: RuleAction
        let priority: Int
        var condition = RuleCondition()

        if line.isException {
            if let value = line.value, !value.isEmpty {
                guard parseURITransformReplacement(value) != nil else { return nil }
            }
            if isRegexPattern {
                let regexBody = String(pattern.dropFirst().dropLast())
                guard compileRegex(regexBody) != nil else { return nil }
                condition.regexFilter = regexBody
            } else {
                let normalized = pattern == "*" ? "" : pattern
                guard normalized.allSatisfy(\.isASCII) else { return nil }
                condition.urlFilter = normalizeURLFilterPattern(normalized)
            }
            action = RuleAction(type: "allow", redirect: nil)
            priority = uriTransformExceptionPriority
        } else {
            guard isRegexPattern,
                  let value = line.value, !value.isEmpty,
                  let substitution = parseURITransformReplacement(value)
            else { return nil }
            let regexBody = String(pattern.dropFirst().dropLast())
            guard compileRegex(regexBody) != nil else { return nil }
            condition.regexFilter = regexBody
            let isImportant = line.options.contains { $0.name == "important" }
            action = RuleAction(type: "redirect", redirect: Redirect(regexSubstitution: substitution))
            priority = isImportant ? importantURITransformPriority : uriTransformPriority
        }

        var includedTypes: [String] = [], excludedTypes = Set<String>(), excludedRequestDomains: [String] = []
        var hasFrom = false, hasTo = false, hasDenyAllow = false, hasMethod = false

        for option in line.options {
            switch option.name {
            case "important": guard option.value == nil else { return nil }
            case "match-case": guard option.value == nil else { return nil }; condition.isUrlFilterCaseSensitive = true
            case "third-party": guard option.value == nil, condition.domainType == nil else { return nil }; condition.domainType = "thirdParty"
            case "~third-party": guard option.value == nil, condition.domainType == nil else { return nil }; condition.domainType = "firstParty"
            case "domain":
                guard !hasFrom, let value = option.value, let parsed = parseDomainOptionValue(value) else { return nil }
                hasFrom = true
                if !parsed.included.isEmpty { condition.domains = parsed.included }
                if !parsed.excluded.isEmpty { condition.excludedDomains = parsed.excluded }
            case "to":
                guard !hasTo, let value = option.value, let parsed = parseDomainOptionValue(value) else { return nil }
                hasTo = true
                if !parsed.included.isEmpty { condition.requestDomains = parsed.included }
                excludedRequestDomains.append(contentsOf: parsed.excluded)
            case "denyallow":
                guard !hasDenyAllow, let value = option.value, let parsed = parseDomainOptionValue(value),
                      parsed.excluded.isEmpty, !parsed.included.isEmpty else { return nil }
                hasDenyAllow = true
                excludedRequestDomains.append(contentsOf: parsed.included)
            case "method":
                guard !hasMethod, let value = option.value, let methods = parseMethodsOption(value) else { return nil }
                hasMethod = true; condition.requestMethods = methods
            default:
                guard option.value == nil else { return nil }
                if option.name.hasPrefix("~") {
                    let base = String(option.name.dropFirst())
                    if let mapped = uriTransformTypeMap[base] { excludedTypes.insert(mapped) }
                    else if !uriTransformNegatableOnlyTypes.contains(base) { return nil }
                } else if let mapped = uriTransformTypeMap[option.name] {
                    if !includedTypes.contains(mapped) { includedTypes.append(mapped) }
                } else { return nil }
            }
        }
        guard !(hasDenyAllow && !hasFrom), condition.domains == nil || condition.excludedDomains == nil else { return nil }
        if !excludedRequestDomains.isEmpty { condition.excludedRequestDomains = Array(Set(excludedRequestDomains)).sorted() }
        if !includedTypes.isEmpty || !excludedTypes.isEmpty {
            let resolved = (includedTypes.isEmpty ? uriTransformDefaultResourceTypes : includedTypes).filter { !excludedTypes.contains($0) }
            guard !resolved.isEmpty else { return nil }
            condition.resourceTypes = resolved
        }
        return DeclarativeRule(id: 0, priority: priority, action: action, condition: condition)
    }

    /// For the rules viewer: nil when `rawLine` is not a `$uritransform` rule;
    /// true when it compiles to a DNR rule (or is a `$badfilter`); false when skipped.
    static func supportsURITransformRule(_ rawLine: String) -> Bool? {
        guard RuleText.contains(rawLine, "uritransform"),
              !RuleText.contains(rawLine, "redirect"),
              let parsed = URITransformLine(rawLine[...])
        else { return nil }
        if parsed.isBadfilter { return !parsed.isInvalid }
        return uriTransformRule(for: parsed) != nil
    }
}

private extension Substring {
    var trimmingTrailingNewlines: Substring {
        var line = self
        while let last = line.last, last.isNewline { line = line.dropLast() }
        return line
    }
}
