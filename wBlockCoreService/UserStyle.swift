//
//  UserStyle.swift
//  wBlockCoreService
//
//  Parsing, matching, and CSS assembly for UserCSS (.user.css) userstyles.
//
//  A userstyle carries a `/* ==UserStyle== ... ==/UserStyle== */` metadata block
//  and zero or more `@-moz-document` sections whose conditions decide which pages
//  receive the CSS. wBlock stores userstyles inside the regular userscript
//  pipeline (UserScript with isUserStyle == true); this enum is the single place
//  that understands the UserCSS format.
//
//  Supported preprocessors: none/"default" (variables become CSS custom
//  properties), "uso" (textual /*[[name]]*/ substitution), and the bounded
//  offline Less and Stylus backends.
//

import CryptoKit
import Foundation

public enum UserStyleSupport {

    static let metadataStartMarker = "==UserStyle=="
    static let metadataEndMarker = "==/UserStyle=="

    /// Serialized-condition token meaning "CSS outside any @-moz-document block exists,
    /// so the style applies to every page".
    public static let globalConditionToken = "global"

    // MARK: - Detection

    /// True when the content carries a `==UserStyle== ... ==/UserStyle==` metadata block.
    public static func isUserStyleContent(_ content: String) -> Bool {
        guard let startRange = content.range(of: metadataStartMarker),
              let endRange = content.range(of: metadataEndMarker, range: startRange.upperBound..<content.endIndex)
        else { return false }
        // A marker pair alone is not a UserCSS document. Requiring @name prevents
        // extension-based imports from being injected as styles.
        let metadata = String(content[startRange.upperBound..<endRange.lowerBound])
        return metadata.split(whereSeparator: \.isNewline).contains { line in
            var value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("*") { value = String(value.dropFirst()).trimmingCharacters(in: .whitespaces) }
            return value.hasPrefix("@name ") && value.dropFirst(6).trimmingCharacters(in: .whitespaces).isEmpty == false
        }
    }

    /// Reads only `@preprocessor` from the metadata block without parsing variables or sections.
    static func declaredPreprocessor(in content: String) -> String? {
        guard let start = content.range(of: metadataStartMarker),
              let end = content.range(of: metadataEndMarker, range: start.upperBound..<content.endIndex)
        else { return nil }
        for line in content[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("*") { trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) }
            guard trimmed.hasPrefix("@preprocessor") else { continue }
            let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            if parts.count == 2, parts[0] == "@preprocessor" {
                return String(parts[1]).trimmingCharacters(in: .whitespaces).lowercased()
            }
        }
        return nil
    }

    /// True for URL paths / filenames that look like a userstyle source.
    public static func isUserStylePath(_ path: String) -> Bool {
        let lowercased = path.lowercased()
        return lowercased.hasSuffix(".user.css") || lowercased.hasSuffix(".css")
            || lowercased.hasSuffix(".less") || lowercased.hasSuffix(".styl")
    }

    public static func isUserStyleURL(_ url: URL) -> Bool {
        if expectedPreprocessor(for: url) != nil || isUserStylePath(url.path) { return true }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.compactMap(\.value).contains(where: isUserStylePath) ?? false
    }

    /// Returns the compiler required by a specialized style extension. Plain
    /// CSS accepts any declared supported preprocessor.
    public static func expectedPreprocessor(for url: URL) -> String? {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let candidates = [components?.path ?? ""] + (components?.queryItems?.compactMap(\.value) ?? [])
        return candidates.compactMap(expectedPreprocessor(forPath:)).first
    }

    public static func expectedPreprocessor(forPath path: String) -> String? {
        let lowercased = path.lowercased()
        if lowercased.hasSuffix(".less") { return "less" }
        if lowercased.hasSuffix(".styl") { return "stylus" }
        return nil
    }

    /// Preprocessors wBlock can apply natively or compile in the bounded offline
    /// WebKit compiler host.
    public static func isPreprocessorSupported(_ preprocessor: String) -> Bool {
        let normalized = UserStylePreprocessorService.normalize(preprocessor)
        return normalized == "default" || normalized == "uso" || UserStylePreprocessorService.backend(for: normalized) != nil
    }

    // MARK: - Model

    public struct Variable: Hashable, Sendable {
        public let name: String
        /// Default value with units already folded in (e.g. "16px", "#0021FF").
        public let value: String
        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public enum Condition: Hashable, Sendable {
        case url(String)
        case urlPrefix(String)
        case domain(String)
        case regexp(String)
        /// `@match` / `@include` from the metadata block (Userscripts app convention).
        case match(String)
        case include(String)

        /// Compact `kind:value` form stored in `UserScript.matches` for persistence.
        public var serialized: String {
            switch self {
            case .url(let value): return "url:\(value)"
            case .urlPrefix(let value): return "url-prefix:\(value)"
            case .domain(let value): return "domain:\(value)"
            case .regexp(let value): return "regexp:\(value)"
            case .match(let value): return "match:\(value)"
            case .include(let value): return "include:\(value)"
            }
        }

        public init?(serialized: String) {
            if serialized.hasPrefix("url-prefix:") {
                self = .urlPrefix(String(serialized.dropFirst("url-prefix:".count)))
            } else if serialized.hasPrefix("url:") {
                self = .url(String(serialized.dropFirst("url:".count)))
            } else if serialized.hasPrefix("domain:") {
                self = .domain(String(serialized.dropFirst("domain:".count)))
            } else if serialized.hasPrefix("regexp:") {
                self = .regexp(String(serialized.dropFirst("regexp:".count)))
            } else if serialized.hasPrefix("match:") {
                self = .match(String(serialized.dropFirst("match:".count)))
            } else if serialized.hasPrefix("include:") {
                self = .include(String(serialized.dropFirst("include:".count)))
            } else {
                return nil
            }
        }

        public func matches(url: String) -> Bool {
            matches(url: url, regexBudget: UserScript.RegexMatchBudget())
        }

        func matches(url: String, regexBudget: UserScript.RegexMatchBudget) -> Bool {
            switch self {
            case .match(let pattern):
                return UserScript.matchesMatchPattern(pattern, url: url, regexBudget: regexBudget)
            case .include(let pattern):
                return UserScript.matchesIncludePattern(pattern, url: url, regexBudget: regexBudget)
            case .url(let value):
                return url == value
            case .urlPrefix(let value):
                return url.hasPrefix(value)
            case .domain(let value):
                guard let host = URLComponents(string: url)?.host?.lowercased() else { return false }
                let target = value.lowercased()
                return host == target || host.hasSuffix(".\(target)")
            case .regexp(let pattern):
                guard pattern.utf8.count <= 4_096, url.utf8.count <= 16_384, !regexBudget.isExhausted else {
                    return false
                }
                return regexBudget.run { deadline in
                    guard let regex = Self.cachedRegex(for: pattern) else { return false }
                    let range = NSRange(location: 0, length: url.utf16.count)
                    guard case .matched(let match) = UserScript.boundedFirstMatch(
                        regex, in: url, options: [.anchored], range: range, deadline: deadline
                    ) else {
                        return false
                    }
                    // @-moz-document regexp() must match the entire URL.
                    return match.range == range
                }
            }
        }

        private static let regexCache: NSCache<NSString, NSRegularExpression> = {
            let cache = NSCache<NSString, NSRegularExpression>()
            cache.countLimit = 256
            return cache
        }()

        private static func cachedRegex(for pattern: String) -> NSRegularExpression? {
            let key = pattern as NSString
            if let cached = regexCache.object(forKey: key) { return cached }
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            regexCache.setObject(regex, forKey: key)
            return regex
        }
    }

    public struct Section: Hashable, Sendable {
        public let conditions: [Condition]
        public let css: String

        public func matches(url: String) -> Bool {
            matches(url: url, regexBudget: UserScript.RegexMatchBudget())
        }

        func matches(url: String, regexBudget: UserScript.RegexMatchBudget) -> Bool {
            conditions.contains { $0.matches(url: url, regexBudget: regexBudget) }
        }
    }

    public struct ParsedStyle: Sendable {
        public let name: String?
        public let description: String?
        public let version: String?
        public let updateURL: String?
        public let preprocessor: String
        public let variables: [Variable]
        public let globalCSS: String
        public let sections: [Section]
        /// `@match` / `@include` metadata conditions. When present they gate the
        /// whole style, mirroring how the Userscripts app scopes `.css` files.
        public let urlConditions: [Condition]
        public let excludeMatches: [String]
        public let excludes: [String]
        /// False when preprocessing failed. Metadata remains available so callers
        /// can classify the source and surface the compiler diagnostic.
        public let isCompiled: Bool
        public let compilationError: String?
        public let compiledArtifact: UserStyleCompiledArtifact?

        public var isPreprocessorSupported: Bool {
            UserStyleSupport.isPreprocessorSupported(preprocessor)
        }

        var hasGlobalCSS: Bool {
            UserStyleSupport.containsGlobalApplicableCSS(globalCSS)
        }

        /// Conditions persisted into `UserScript.matches` so per-URL filtering works
        /// without re-reading style content from disk.
        public var serializedConditions: [String] {
            if !urlConditions.isEmpty {
                return urlConditions.map(\.serialized)
            }
            var seen = Set<String>()
            var result: [String] = []
            if hasGlobalCSS {
                result.append(UserStyleSupport.globalConditionToken)
            }
            for section in sections {
                for condition in section.conditions {
                    let serialized = condition.serialized
                    if seen.insert(serialized).inserted {
                        result.append(serialized)
                    }
                }
            }
            return result
        }
    }

    // MARK: - Matching

    /// Matches a URL against conditions previously persisted via `serializedConditions`.
    public static func matches(serializedConditions: [String], url: String) -> Bool {
        matches(serializedConditions: serializedConditions, url: url, regexBudget: UserScript.RegexMatchBudget())
    }

    static func matches(
        serializedConditions: [String], url: String, regexBudget: UserScript.RegexMatchBudget
    ) -> Bool {
        for raw in serializedConditions {
            if raw == globalConditionToken { return true }
            if let condition = Condition(serialized: raw), condition.matches(url: url, regexBudget: regexBudget) {
                return true
            }
        }
        return false
    }

    // MARK: - Parsing (cached)

    private final class ParsedStyleBox {
        let value: ParsedStyle
        init(_ value: ParsedStyle) { self.value = value }
    }

    private static let parseCache: NSCache<NSString, ParsedStyleBox> = {
        let cache = NSCache<NSString, ParsedStyleBox>()
        cache.countLimit = 64
        return cache
    }()

    /// Parses userstyle content, returning nil when no UserStyle metadata block exists.
    /// Results are cached by content identity; repeated per-page-load calls are cheap.
    public static func parsed(from content: String) -> ParsedStyle? {
        parsed(from: content, compiledBody: nil, compileSource: true)
    }

    /// Parses metadata and a precompiled body. The no-compile form is used by
    /// main-actor metadata parsing and by runtime injection; runtime must never
    /// turn a cache miss into a compiler-host compilation.
    static func parsed(from content: String, compiledBody: String?, compileSource: Bool) -> ParsedStyle? {
        guard isUserStyleContent(content) else { return nil }
        let mode: String
        if let compiledBody {
            mode = "precompiled:\(UserStylePreprocessorService.digest(compiledBody))"
        } else {
            mode = compileSource ? "compile" : "metadata-only"
        }
        let key = cacheKey(for: content + "\0" + mode)
        if let cached = parseCache.object(forKey: key) { return cached.value }
        let parsed = parse(content, compiledBody: compiledBody, compileSource: compileSource)
        parseCache.setObject(ParsedStyleBox(parsed), forKey: key)
        return parsed
    }

    /// Builds one offset-safe identity for compilation and sidecar validation.
    static func compilationRequest(
        for content: String,
        preprocessor: String,
        variables: [Variable],
        options: [String: String] = [:]
    ) -> UserStyleCompilationRequest {
        let sourceBody = parseSourceBodyInfo(content)
        return UserStylePreprocessorService.request(
            source: sourceBody.text,
            authoritativeContent: content,
            preprocessor: preprocessor,
            variables: variables,
            options: options
        )
    }

    private static func cacheKey(for content: String) -> NSString {
        UserStylePreprocessorService.digest(content) as NSString
    }

    // MARK: - Effective CSS

    /// Assembles the CSS a page at `url` should receive: global CSS plus every
    /// matching `@-moz-document` section, with variables applied per preprocessor.
    /// Returns nil when nothing applies or when `uso` variable substitution would
    /// exceed `UserStylePreprocessorService.maximumOutputBytes`.
    public static func effectiveCSS(forContent content: String, url: String) -> String? {
        guard let parsed = parsed(from: content) else { return nil }
        return effectiveCSS(forParsed: parsed, url: url)
    }

    /// Runtime-safe CSS assembly. A compiled body is mandatory for Less; this
    /// overload intentionally has no compiler fallback.
    public static func effectiveCSS(forContent content: String, compiledBody: String?, url: String) -> String? {
        guard let parsed = parsed(from: content, compiledBody: compiledBody, compileSource: false) else { return nil }
        guard !UserStylePreprocessorService.requiresCompilation(parsed.preprocessor) || compiledBody != nil else { return nil }
        return effectiveCSS(forParsed: parsed, url: url)
    }

    private static func effectiveCSS(forParsed parsed: ParsedStyle, url: String) -> String? {
        guard parsed.isPreprocessorSupported && parsed.isCompiled else { return nil }
        let regexBudget = UserScript.RegexMatchBudget()
        if !parsed.urlConditions.isEmpty,
           !parsed.urlConditions.contains(where: { $0.matches(url: url, regexBudget: regexBudget) }) {
            return nil
        }

        var sectionPieces: [String] = []
        for section in parsed.sections where section.matches(url: url, regexBudget: regexBudget) {
            let css = section.css.trimmingCharacters(in: .whitespacesAndNewlines)
            if !css.isEmpty {
                sectionPieces.append(css)
            }
        }

        var pieces: [String] = []
        let trimmedGlobal = parsed.globalCSS.trimmingCharacters(in: .whitespacesAndNewlines)
        // Global CSS rides along when the style is genuinely global, or when a
        // section matched and the preamble carries @namespace declarations the
        // section selectors may rely on.
        if containsGlobalApplicableCSS(trimmedGlobal)
            || (!sectionPieces.isEmpty && containsMeaningfulCSS(trimmedGlobal))
        {
            pieces.append(trimmedGlobal)
        }
        pieces.append(contentsOf: sectionPieces)
        guard !pieces.isEmpty else { return nil }

        let joined = pieces.joined(separator: "\n\n")
        return applyingVariables(parsed.variables, preprocessor: parsed.preprocessor, to: joined)
    }

    /// True when the text contains anything besides whitespace and block comments.
    /// USO styles routinely carry decorative comment headers outside their
    /// @-moz-document sections; those must not make a style apply globally.
    static func containsMeaningfulCSS(_ text: String) -> Bool {
        containsCSSContent(text, ignoringNamespaceRules: false)
    }

    /// Like `containsMeaningfulCSS`, but additionally ignores `@namespace …;`
    /// declarations. A namespace-only preamble (typical of USO conversions) must
    /// not make a style apply to every page, yet still ships with matching
    /// sections because their selectors may rely on it.
    static func containsGlobalApplicableCSS(_ text: String) -> Bool {
        containsCSSContent(text, ignoringNamespaceRules: true)
    }

    private static let namespaceKeyword = Array("@namespace".utf8)

    private static func containsCSSContent(_ text: String, ignoringNamespaceRules: Bool) -> Bool {
        let bytes = Array(text.utf8)
        let count = bytes.count
        var index = 0
        while index < count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "/"), index + 1 < count, bytes[index + 1] == UInt8(ascii: "*") {
                var closed = false
                index += 2
                while index + 1 < count {
                    if bytes[index] == UInt8(ascii: "*"), bytes[index + 1] == UInt8(ascii: "/") {
                        index += 2
                        closed = true
                        break
                    }
                    index += 1
                }
                if !closed { return false }  // Unterminated comment swallows the rest.
                continue
            }
            if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\n")
                || byte == UInt8(ascii: "\r") || byte == UInt8(ascii: "\t")
            {
                index += 1
                continue
            }
            if ignoringNamespaceRules,
               byte == UInt8(ascii: "@"),
               index + namespaceKeyword.count <= count,
               Array(bytes[index..<(index + namespaceKeyword.count)]) == namespaceKeyword
            {
                // Skip to the terminating semicolon, honoring quoted strings.
                index += namespaceKeyword.count
                scanDeclaration: while index < count {
                    let current = bytes[index]
                    if current == UInt8(ascii: "\"") || current == UInt8(ascii: "'") {
                        let quote = current
                        index += 1
                        while index < count {
                            if bytes[index] == UInt8(ascii: "\\") {
                                index += 2
                                continue
                            }
                            if bytes[index] == quote {
                                index += 1
                                continue scanDeclaration
                            }
                            index += 1
                        }
                        continue
                    }
                    if current == UInt8(ascii: ";") {
                        index += 1
                        break
                    }
                    index += 1
                }
                continue
            }
            return true
        }
        return false
    }

    private static func applyingVariables(
        _ variables: [Variable],
        preprocessor: String,
        to css: String
    ) -> String? {
        guard !variables.isEmpty else { return css }

        let normalized = preprocessor.trimmingCharacters(in: .whitespaces).lowercased()
        if let backend = UserStylePreprocessorService.backend(for: normalized), backend.consumesVariables {
            // Stylus and Less consumed metadata variables during compile.
            return css
        }
        if normalized == "uso" {
            // USO styles reference variables via /*[[name]]*/ placeholders. Pre-check
            // output growth before each round so nested variable chains cannot exhaust memory.
            let maxBytes = UserStylePreprocessorService.maximumOutputBytes
            let maxScannedBytes = maxBytes * 8
            var substituted = css
            var totalScanned = 0
            for variable in variables {
                let currentBytes = substituted.utf8.count
                totalScanned += currentBytes
                guard totalScanned <= maxScannedBytes else { return nil }

                let placeholder = "/*[[\(variable.name)]]*/"
                var uses = 0
                var cursor = substituted.startIndex
                while let match = substituted.range(of: placeholder, options: .literal, range: cursor..<substituted.endIndex) {
                    uses += 1
                    cursor = match.upperBound
                }
                guard uses > 0 else { continue }
                let delta = variable.value.utf8.count - placeholder.utf8.count
                if delta > 0 {
                    let headroom = maxBytes - currentBytes
                    guard headroom >= 0, uses <= headroom / delta else { return nil }
                }
                substituted = substituted.replacingOccurrences(of: placeholder, with: variable.value)
            }
            return substituted
        }

        // Default preprocessor: expose variables as CSS custom properties.
        var prelude = ":root {\n"
        for variable in variables {
            prelude += "  --\(variable.name): \(variable.value);\n"
        }
        prelude += "}\n\n"
        return prelude + css
    }

    // MARK: - Parser internals

    private static func parse(_ content: String, compiledBody: String? = nil, compileSource: Bool = true) -> ParsedStyle {
        let metadata = parseMetadata(from: content)
        let normalizedPreprocessor = UserStylePreprocessorService.normalize(metadata.preprocessor ?? "default")
        let sourceBody = parseSourceBodyInfo(content)
        var body = compiledBody ?? sourceBody.text
        var isCompiled = !UserStylePreprocessorService.requiresCompilation(normalizedPreprocessor) || compiledBody != nil
        var compilationError: String?
        var compiledArtifact: UserStyleCompiledArtifact?
        if compiledBody == nil && compileSource && UserStylePreprocessorService.requiresCompilation(normalizedPreprocessor) {
            do {
                let request = compilationRequest(
                    for: content,
                    preprocessor: normalizedPreprocessor,
                    variables: metadata.variables
                )
                let artifact = try UserStylePreprocessorService.compile(request)
                body = artifact.body
                isCompiled = true
                compiledArtifact = artifact
            } catch {
                isCompiled = false
                compilationError = error.localizedDescription
                body = ""
            }
        }

        let (globalCSS, sections) = parseSections(body)

        return ParsedStyle(
            name: metadata.name,
            description: metadata.description,
            version: metadata.version,
            updateURL: metadata.updateURL,
            preprocessor: normalizedPreprocessor,
            variables: metadata.variables,
            globalCSS: globalCSS,
            sections: sections,
            urlConditions: metadata.urlConditions,
            excludeMatches: metadata.excludeMatches,
            excludes: metadata.excludes,
            isCompiled: isCompiled,
            compilationError: compilationError,
            compiledArtifact: compiledArtifact
        )
    }

    // MARK: Metadata directives

    private struct SourceBody {
        let text: String
    }

    private static func parseSourceBodyInfo(_ content: String) -> SourceBody {
        guard let metaStart = content.range(of: metadataStartMarker),
              let metaEnd = content.range(of: metadataEndMarker, range: metaStart.upperBound..<content.endIndex)
        else { return SourceBody(text: content) }
        let commentStart = content.range(of: "/*", options: .backwards, range: content.startIndex..<metaStart.lowerBound)?.lowerBound ?? metaStart.lowerBound
        let commentEnd = content.range(of: "*/", range: metaEnd.upperBound..<content.endIndex)?.upperBound ?? metaEnd.upperBound
        let prefix = String(content[..<commentStart])
        let removed = String(content[commentStart..<commentEnd])
        let suffix = String(content[commentEnd...])
        let lineBreaks = removed.unicodeScalars.filter { scalar in
            scalar.value == 10 || scalar.value == 13
        }
        let maskedMetadata = String(String.UnicodeScalarView(lineBreaks))
        return SourceBody(text: prefix + maskedMetadata + suffix)
    }

    private static func parseMetadata(from content: String) -> MetadataAccumulator {
        guard let metaStart = content.range(of: metadataStartMarker),
              let metaEnd = content.range(of: metadataEndMarker, range: metaStart.upperBound..<content.endIndex)
        else { return MetadataAccumulator() }
        return parseMetadataDirectives(String(content[metaStart.upperBound..<metaEnd.lowerBound]))
    }

    // MARK: Metadata directives

    private struct MetadataAccumulator {
        var name: String?
        var description: String?
        var version: String?
        var updateURL: String?
        var preprocessor: String?
        var variables: [Variable] = []
        var urlConditions: [Condition] = []
        var excludeMatches: [String] = []
        var excludes: [String] = []
    }

    private static func parseMetadataDirectives(_ text: String) -> MetadataAccumulator {
        var accumulator = MetadataAccumulator()
        let lines = text.components(separatedBy: .newlines)
        var index = 0

        while index < lines.count {
            var line = lines[index].trimmingCharacters(in: .whitespaces)
            index += 1

            // Tolerate decorative comment continuation prefixes ("* @name ...").
            if line.hasPrefix("*") {
                line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            guard line.hasPrefix("@") else { continue }

            let split = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard let keyPart = split.first else { continue }
            let key = String(keyPart)
            let value = split.count > 1 ? String(split[1]).trimmingCharacters(in: .whitespaces) : ""

            switch key {
            case "@name":
                if !value.isEmpty { accumulator.name = value }
            case "@description":
                if !value.isEmpty { accumulator.description = value }
            case "@version":
                if !value.isEmpty { accumulator.version = value }
            case "@updateURL":
                if !value.isEmpty { accumulator.updateURL = value }
            case "@preprocessor":
                if !value.isEmpty { accumulator.preprocessor = value.lowercased() }
            case "@match":
                if !value.isEmpty { accumulator.urlConditions.append(.match(value)) }
            case "@include":
                if !value.isEmpty { accumulator.urlConditions.append(.include(value)) }
            case "@exclude-match":
                if !value.isEmpty { accumulator.excludeMatches.append(value) }
            case "@exclude":
                if !value.isEmpty { accumulator.excludes.append(value) }
            case "@var":
                if let variable = parseVariableDirective(value, isAdvanced: false, lines: lines, index: &index) {
                    accumulator.variables.append(variable)
                }
            case "@advanced":
                if let variable = parseVariableDirective(value, isAdvanced: true, lines: lines, index: &index) {
                    accumulator.variables.append(variable)
                }
            default:
                break
            }
        }

        return accumulator
    }

    /// Parses `@var` / `@advanced <type> <name> <label> <default-or-block>`.
    private static func parseVariableDirective(
        _ value: String, isAdvanced: Bool, lines: [String], index: inout Int
    ) -> Variable? {
        var scanner = TokenScanner(value)
        guard let type = scanner.scanBareToken()?.lowercased(),
              let name = scanner.scanBareToken(),
              scanner.scanLabel() != nil
        else { return nil }

        var remainder = scanner.remainder()
        if needsBlockContinuation(remainder) {
            remainder = consumeBalancedBlock(startingWith: remainder, lines: lines, index: &index)
        }
        guard !remainder.isEmpty else { return nil }

        switch type {
        case "color":
            return Variable(name: name, value: remainder)
        case "checkbox" where !isAdvanced:
            return Variable(name: name, value: remainder.hasPrefix("1") ? "1" : "0")
        case "text":
            return Variable(name: name, value: unquoted(remainder))
        case "number" where !isAdvanced, "range" where !isAdvanced:
            return resolvedNumericVariable(name: name, from: remainder)
        case "dropdown", "image":
            return resolvedOptionVariable(name: name, type: type, from: remainder)
        case "select" where !isAdvanced:
            return resolvedOptionVariable(name: name, type: type, from: remainder)
        default:
            return Variable(name: name, value: unquoted(remainder))
        }
    }

    /// A `{`/`[` default that does not balance on its own line spans multiple lines.
    private static func needsBlockContinuation(_ remainder: String) -> Bool {
        guard remainder.hasPrefix("{") || remainder.hasPrefix("[") else { return false }
        return !isBalancedBlock(remainder)
    }

    private static func isBalancedBlock(_ text: String) -> Bool {
        var scanner = BlockScanner()
        return scanner.scan(text)
    }

    /// Incremental bracket scanner so multi-line `@var`/`@advanced` blocks scan in O(n) total.
    private struct BlockScanner {
        private var depth = 0
        private var inString: Character? = nil
        private var inEOT = false
        private var escaped = false

        mutating func scan(_ text: String) -> Bool {
            var rest = Substring(text)
            while let char = rest.first {
                if escaped {
                    escaped = false
                    rest = rest.dropFirst()
                    continue
                }
                if inEOT {
                    if rest.hasPrefix("EOT;") {
                        inEOT = false
                        rest = rest.dropFirst(4)
                        continue
                    }
                    rest = rest.dropFirst()
                    continue
                }
                if let quote = inString {
                    if char == "\\" { escaped = true }
                    else if char == quote { inString = nil }
                    rest = rest.dropFirst()
                    continue
                }
                if rest.hasPrefix("<<<EOT") {
                    inEOT = true
                    rest = rest.dropFirst(6)
                    continue
                }
                switch char {
                case "\"", "'": inString = char
                case "{", "[": depth += 1
                case "}", "]": depth -= 1
                default: break
                }
                rest = rest.dropFirst()
                if depth == 0 { return true }
            }
            return depth <= 0
        }
    }

    private static func consumeBalancedBlock(startingWith first: String, lines: [String], index: inout Int) -> String {
        var block = first
        var scanner = BlockScanner()
        var balanced = scanner.scan(first)
        while !balanced, index < lines.count {
            let line = "\n" + lines[index]
            block += line
            balanced = scanner.scan(line)
            index += 1
        }
        return block
    }

    /// number/range defaults: bare `16` or array `[16, 0, 50, 1, "px"]`.
    private static func resolvedNumericVariable(name: String, from remainder: String) -> Variable? {
        let trimmed = remainder.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") else {
            return Variable(name: name, value: trimmed)
        }
        guard let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [Any]
        else { return Variable(name: name, value: trimmed) }

        var defaultNumber: String?
        var unit = ""
        for element in array {
            if defaultNumber == nil, let number = element as? NSNumber, !(element is NSNull) {
                defaultNumber = Self.compactNumberString(number)
            }
            if let text = element as? String {
                unit = text
            }
        }
        guard let resolved = defaultNumber else { return Variable(name: name, value: trimmed) }
        return Variable(name: name, value: resolved + unit)
    }

    private static func compactNumberString(_ number: NSNumber) -> String {
        let doubleValue = number.doubleValue
        if doubleValue.rounded() == doubleValue, abs(doubleValue) < 1e15 {
            return String(Int64(doubleValue))
        }
        return String(doubleValue)
    }

    /// select/dropdown/image defaults: ordered option lists where a label suffixed
    /// with `*` marks the default; otherwise the first option wins.
    private static func resolvedOptionVariable(name: String, type: String, from remainder: String) -> Variable? {
        var options: [(label: String, value: String)] = []

        if type == "dropdown" || remainder.contains("<<<EOT") {
            options = scanEOTOptions(remainder)
        }
        // A JSON array must not reach the pair scanner, which would pair its
        // consecutive strings as image-style "Label" "value" entries.
        if options.isEmpty, remainder.trimmingCharacters(in: .whitespaces).hasPrefix("[") {
            options = scanArrayOptions(remainder)
        }
        if options.isEmpty {
            options = scanPairOptions(remainder)
        }
        guard !options.isEmpty else { return nil }

        let chosen = options.first(where: { $0.label.hasSuffix("*") }) ?? options[0]
        return Variable(name: name, value: chosen.value)
    }

    /// `optName "Label" <<<EOT ... EOT;` blocks (USO @advanced dropdown).
    private static func scanEOTOptions(_ block: String) -> [(label: String, value: String)] {
        var options: [(String, String)] = []
        var rest = Substring(block)

        while let labelStart = rest.firstIndex(of: "\"") {
            let afterLabelStart = rest.index(after: labelStart)
            guard let labelEnd = rest[afterLabelStart...].firstIndex(of: "\"") else { break }
            let label = String(rest[afterLabelStart..<labelEnd])
            rest = rest[rest.index(after: labelEnd)...]

            // No marker in what is left means no later label can have a value either.
            guard let eotStart = rest.range(of: "<<<EOT") else { break }
            guard let eotEnd = rest.range(of: "EOT;", range: eotStart.upperBound..<rest.endIndex) else { break }
            let value = String(rest[eotStart.upperBound..<eotEnd.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            options.append((label, value))
            rest = rest[eotEnd.upperBound...]
        }
        return options
    }

    /// `"Label": "value"` pairs (JSON-style select map) or `optName "Label" "value"`
    /// lines (USO @advanced image), scanned in source order.
    private static func scanPairOptions(_ block: String) -> [(label: String, value: String)] {
        var options: [(String, String)] = []
        var strings: [String] = []
        var separators: [Character] = []

        var rest = Substring(block)
        while let quoteStart = rest.firstIndex(where: { $0 == "\"" || $0 == "'" }) {
            let quote = rest[quoteStart]
            var cursor = rest.index(after: quoteStart)
            var value = ""
            var closed = false
            while cursor < rest.endIndex {
                let char = rest[cursor]
                if char == "\\" {
                    let next = rest.index(after: cursor)
                    if next < rest.endIndex {
                        value.append(rest[next])
                        cursor = rest.index(after: next)
                        continue
                    }
                }
                if char == quote {
                    closed = true
                    cursor = rest.index(after: cursor)
                    break
                }
                value.append(char)
                cursor = rest.index(after: cursor)
            }
            guard closed else { break }

            strings.append(value)
            // Record whether this string is followed by ':' (a JSON map key).
            let tail = rest[cursor...]
            let nextMeaningful = tail.first(where: { !$0.isWhitespace })
            separators.append(nextMeaningful ?? " ")
            rest = tail
        }

        var index = 0
        while index < strings.count {
            if separators[index] == ":", index + 1 < strings.count {
                options.append((strings[index], strings[index + 1]))
                index += 2
            } else if index + 1 < strings.count, separators[index] != ":", separators[index + 1] != ":" {
                // `optName "Label" "value"` image form: pair consecutive plain strings.
                options.append((strings[index], strings[index + 1]))
                index += 2
            } else {
                index += 1
            }
        }
        return options
    }

    /// Plain JSON array form: `["a", "b*"]` — values double as labels. Stylus
    /// also accepts `"value:Label"` entries, where only the value is emitted.
    private static func scanArrayOptions(_ block: String) -> [(label: String, value: String)] {
        let trimmed = block.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [Any]
        else { return [] }

        return array.compactMap { element in
            guard let text = element as? String else { return nil }
            let entry = text.hasSuffix("*") ? String(text.dropLast()) : text
            let value = entry.split(separator: ":", maxSplits: 1).first.map(String.init) ?? entry
            return (label: text, value: value)
        }
    }

    private static func unquoted(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return trimmed }
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
            || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'"))
        {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    /// Minimal token scanner for `@var`/`@advanced` directive lines.
    private struct TokenScanner {
        private var rest: Substring

        init(_ text: String) {
            rest = Substring(text)
        }

        mutating func skipWhitespace() {
            rest = rest.drop(while: { $0.isWhitespace })
        }

        mutating func scanBareToken() -> String? {
            skipWhitespace()
            let token = rest.prefix(while: { !$0.isWhitespace })
            guard !token.isEmpty else { return nil }
            rest = rest.dropFirst(token.count)
            return String(token)
        }

        /// Scans a quoted label (single or double quotes) or a bare token.
        mutating func scanLabel() -> String? {
            skipWhitespace()
            guard let first = rest.first else { return nil }
            guard first == "\"" || first == "'" else { return scanBareToken() }

            var cursor = rest.index(after: rest.startIndex)
            var label = ""
            while cursor < rest.endIndex {
                let char = rest[cursor]
                if char == "\\" {
                    let next = rest.index(after: cursor)
                    if next < rest.endIndex {
                        label.append(rest[next])
                        cursor = rest.index(after: next)
                        continue
                    }
                }
                if char == first {
                    rest = rest[rest.index(after: cursor)...]
                    return label
                }
                label.append(char)
                cursor = rest.index(after: cursor)
            }
            return nil
        }

        func remainder() -> String {
            rest.trimmingCharacters(in: .whitespaces)
        }
    }

    // MARK: Section parsing

    private static let mozDocumentKeyword = Array("@-moz-document".utf8)

    private static func parseSections(_ body: String) -> (globalCSS: String, sections: [Section]) {
        let bytes = Array(body.utf8)
        let count = bytes.count
        var sections: [Section] = []
        var globalRanges: [Range<Int>] = []
        var globalStart = 0
        var index = 0

        func skipString(from start: Int) -> Int {
            let quote = bytes[start]
            var cursor = start + 1
            while cursor < count {
                if bytes[cursor] == UInt8(ascii: "\\") {
                    cursor += 2
                    continue
                }
                if bytes[cursor] == quote { return cursor + 1 }
                cursor += 1
            }
            return count
        }

        func skipComment(from start: Int) -> Int {
            var cursor = start + 2
            while cursor + 1 < count {
                if bytes[cursor] == UInt8(ascii: "*"), bytes[cursor + 1] == UInt8(ascii: "/") {
                    return cursor + 2
                }
                cursor += 1
            }
            return count
        }

        while index < count {
            let byte = bytes[index]

            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                index = skipString(from: index)
                continue
            }
            if byte == UInt8(ascii: "/"), index + 1 < count, bytes[index + 1] == UInt8(ascii: "*") {
                index = skipComment(from: index)
                continue
            }
            if byte == UInt8(ascii: "@"),
               index + mozDocumentKeyword.count <= count,
               Array(bytes[index..<(index + mozDocumentKeyword.count)]) == mozDocumentKeyword
            {
                let sectionStart = index
                var cursor = index + mozDocumentKeyword.count
                var conditions: [Condition] = []

                // Parse the comma-separated condition list up to the opening brace.
                parseConditions: while cursor < count {
                    let current = bytes[cursor]
                    if current == UInt8(ascii: "{") { break }
                    if current == UInt8(ascii: "/"), cursor + 1 < count, bytes[cursor + 1] == UInt8(ascii: "*") {
                        cursor = skipComment(from: cursor)
                        continue
                    }
                    if current == UInt8(ascii: ",") || current == UInt8(ascii: " ")
                        || current == UInt8(ascii: "\n") || current == UInt8(ascii: "\r")
                        || current == UInt8(ascii: "\t")
                    {
                        cursor += 1
                        continue
                    }
                    // Read a function identifier.
                    var identifierEnd = cursor
                    while identifierEnd < count {
                        let c = bytes[identifierEnd]
                        let isIdentifierByte = (c >= UInt8(ascii: "a") && c <= UInt8(ascii: "z"))
                            || (c >= UInt8(ascii: "A") && c <= UInt8(ascii: "Z"))
                            || c == UInt8(ascii: "-")
                        if !isIdentifierByte { break }
                        identifierEnd += 1
                    }
                    guard identifierEnd > cursor, identifierEnd < count,
                          bytes[identifierEnd] == UInt8(ascii: "(")
                    else {
                        // Malformed condition list; abandon this @-moz-document.
                        break parseConditions
                    }

                    let identifier = String(decoding: bytes[cursor..<identifierEnd], as: UTF8.self).lowercased()

                    // Read the argument up to the matching close paren, respecting quotes.
                    var argumentCursor = identifierEnd + 1
                    var argumentBytes: [UInt8] = []
                    var argumentClosed = false
                    while argumentCursor < count {
                        let argByte = bytes[argumentCursor]
                        if argByte == UInt8(ascii: "\"") || argByte == UInt8(ascii: "'") {
                            let stringEnd = skipString(from: argumentCursor)
                            argumentBytes.append(contentsOf: bytes[argumentCursor..<stringEnd])
                            argumentCursor = stringEnd
                            continue
                        }
                        if argByte == UInt8(ascii: ")") {
                            argumentClosed = true
                            argumentCursor += 1
                            break
                        }
                        argumentBytes.append(argByte)
                        argumentCursor += 1
                    }
                    guard argumentClosed else {
                        cursor = argumentCursor
                        break parseConditions
                    }

                    let rawArgument = String(decoding: argumentBytes, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let argument = unescapedConditionArgument(rawArgument)

                    switch identifier {
                    case "url": conditions.append(.url(argument))
                    case "url-prefix": conditions.append(.urlPrefix(argument))
                    case "domain": conditions.append(.domain(argument))
                    case "regexp": conditions.append(.regexp(argument))
                    default: break  // Unknown condition functions are ignored.
                    }
                    cursor = argumentCursor
                }

                guard cursor < count, bytes[cursor] == UInt8(ascii: "{") else {
                    // No block found; advance past scanned bytes so malformed input stays O(n).
                    index = cursor
                    continue
                }

                // Capture the block body with brace matching.
                let cssStart = cursor + 1
                var depth = 1
                var blockCursor = cssStart
                while blockCursor < count, depth > 0 {
                    let blockByte = bytes[blockCursor]
                    if blockByte == UInt8(ascii: "\"") || blockByte == UInt8(ascii: "'") {
                        blockCursor = skipString(from: blockCursor)
                        continue
                    }
                    if blockByte == UInt8(ascii: "/"), blockCursor + 1 < count,
                       bytes[blockCursor + 1] == UInt8(ascii: "*")
                    {
                        blockCursor = skipComment(from: blockCursor)
                        continue
                    }
                    if blockByte == UInt8(ascii: "{") { depth += 1 }
                    if blockByte == UInt8(ascii: "}") { depth -= 1 }
                    blockCursor += 1
                }

                let cssEnd = depth == 0 ? blockCursor - 1 : blockCursor
                let css = String(decoding: bytes[cssStart..<cssEnd], as: UTF8.self)
                if !conditions.isEmpty {
                    sections.append(Section(conditions: conditions, css: css))
                }

                globalRanges.append(globalStart..<sectionStart)
                index = blockCursor
                globalStart = index
                continue
            }

            index += 1
        }

        globalRanges.append(globalStart..<count)

        var globalCSS = String()
        for range in globalRanges where !range.isEmpty {
            globalCSS += String(decoding: bytes[range], as: UTF8.self)
        }
        return (globalCSS, sections)
    }

    /// Unwraps a possibly-quoted condition argument and resolves backslash escapes
    /// (CSS strings escape quotes and backslashes; regexp patterns arrive doubled).
    private static func unescapedConditionArgument(_ raw: String) -> String {
        guard raw.count >= 2, let first = raw.first, first == "\"" || first == "'",
              raw.hasSuffix(String(first))
        else { return raw }

        let inner = raw.dropFirst().dropLast()
        var result = ""
        result.reserveCapacity(inner.count)
        var pendingEscape = false
        for char in inner {
            if pendingEscape {
                result.append(char)
                pendingEscape = false
                continue
            }
            if char == "\\" {
                pendingEscape = true
                continue
            }
            result.append(char)
        }
        if pendingEscape { result.append("\\") }
        return result
    }
}
