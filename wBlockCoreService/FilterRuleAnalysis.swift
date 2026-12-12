import Foundation
internal import WBEngine

/// Per-line classification of a filter list for the rules viewer (#675).
///
/// Every line gets one kind. Comments and headers are never rules. A rule is
/// a duplicate when the same rule identity appeared earlier, either in a list
/// that compiles before this one or earlier in the same list; the first copy
/// keeps its own kind. Remaining rules are parsed with the converter: a parse
/// failure is unsupported, an advanced rule needs wBlock Scripts, a
/// `$removeparam` rule the DNR generator can express is counted on its own
/// because Safari caps those separately, and the rest compile into Safari's
/// native content blocker format.
public enum FilterRuleKind: String, CaseIterable, Sendable {
    case comment
    /// Blocks and exceptions Safari applies to requests.
    case network
    /// Plain CSS hiding rules Safari applies.
    case elementHiding
    case advanced
    case removeParam
    case unsupported
    case duplicate
}

/// List text handled as UTF-8 bytes. Lists run to hundreds of thousands of
/// lines, and Character-based splitting, trimming and searching took most of
/// an update. Results match the Character-based calls they replace.
enum RuleText {
    enum EmptyLines {
        /// `split(whereSeparator: \.isNewline)`
        case omitted
        /// `split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)`
        case kept
        /// `components(separatedBy: .newlines)`, where CRLF holds an empty line.
        case keptPerScalar
        /// `enumerateLines`: keeps inner empty lines, omits a trailing empty line after a final newline.
        case enumerated
    }

    /// The lines of `text`, split exactly as the call named by `emptyLines`, up to `limit`.
    static func forEachLine(
        _ text: String, emptyLines: EmptyLines = .omitted, limit: Int = .max, _ body: (Substring) throws -> Void
    ) rethrows {
        guard limit > 0 else { return }
        let keepingEmpty = emptyLines != .omitted
        var emitted = 0
        var text = text
        text.makeContiguousUTF8()
        let utf8 = text.utf8
        func line(_ from: Int, _ to: Int) -> Substring {
            text[utf8.index(utf8.startIndex, offsetBy: from)..<utf8.index(utf8.startIndex, offsetBy: to)]
        }
        let scanned: Void? = try utf8.withContiguousStorageIfAvailable { bytes in
            var start = 0
            var index = 0
            while index < bytes.count {
                let byte = bytes[index]
                let width: Int
                if byte == 0x0D, emptyLines == .kept || emptyLines == .enumerated,
                   index + 1 < bytes.count, bytes[index + 1] == 0x0A {
                    width = 2
                } else if emptyLines == .enumerated ? (byte == 0x0A || byte == 0x0D) : (byte >= 0x0A && byte <= 0x0D) {
                    width = 1
                } else if byte == 0xC2, index + 1 < bytes.count, bytes[index + 1] == 0x85 {
                    width = 2
                } else if byte == 0xE2, index + 2 < bytes.count, bytes[index + 1] == 0x80,
                          bytes[index + 2] == 0xA8 || bytes[index + 2] == 0xA9 {
                    width = 3
                } else {
                    index += 1
                    continue
                }
                if keepingEmpty || index > start {
                    try body(line(start, index))
                    emitted += 1
                    if emitted == limit { return }
                }
                index += width
                start = index
            }
            if (keepingEmpty && emptyLines != .enumerated) || bytes.count > start {
                try body(line(start, bytes.count))
            }
        }
        guard scanned == nil else { return }
        let pieces: [Substring]
        switch emptyLines {
        case .omitted: pieces = text.split(whereSeparator: \.isNewline)
        case .kept: pieces = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        case .keptPerScalar: pieces = text.components(separatedBy: .newlines).map { $0[...] }
        case .enumerated:
            var enumerated: [Substring] = []
            text.enumerateLines { raw, _ in enumerated.append(raw[...]) }
            pieces = enumerated
        }
        for piece in pieces.prefix(limit) { try body(piece) }
    }

    static func lines(_ text: String, emptyLines: EmptyLines = .omitted, limit: Int = .max) -> [Substring] {
        var lines: [Substring] = []
        forEachLine(text, emptyLines: emptyLines, limit: limit) { lines.append($0) }
        return lines
    }

    /// `trimmingCharacters(in: .whitespaces)`, or `.whitespacesAndNewlines`.
    static func trimmed(_ text: String, newlines: Bool = false) -> Substring {
        trimmed(text[...], newlines: newlines)
    }

    static func trimmed(_ text: Substring, newlines: Bool = false) -> Substring {
        let utf8 = text.utf8
        func isSpace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x09 || (newlines && byte >= 0x0A && byte <= 0x0D)
        }
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end, isSpace(utf8[start]) { utf8.formIndex(after: &start) }
        while start < end, isSpace(utf8[utf8.index(before: end)]) { utf8.formIndex(before: &end) }
        // Other whitespace is never ASCII.
        if start < end, utf8[start] >= 0x80 || utf8[utf8.index(before: end)] >= 0x80 {
            return text[start..<end].trimmingCharacters(in: newlines ? .whitespacesAndNewlines : .whitespaces)[...]
        }
        return text[start..<end]
    }

    static func contains<S: StringProtocol>(_ text: S, _ needle: String) -> Bool where S.SubSequence == Substring {
        range(of: needle, in: text) != nil
    }

    /// The first byte-for-byte occurrence of `needle`.
    static func range<S: StringProtocol>(of needle: String, in text: S) -> Range<String.Index>? where S.SubSequence == Substring {
        let utf8 = text.utf8
        let offset: Int?? = utf8.withContiguousStorageIfAvailable { haystack in
            var needle = needle
            return needle.withUTF8 { needle -> Int? in
                guard needle.count > 0 else { return 0 }
                guard haystack.count >= needle.count, let base = haystack.baseAddress,
                      let found = memmem(base, haystack.count, needle.baseAddress, needle.count)
                else { return nil }
                return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
            }
        }
        let start: String.Index
        if let offset {
            guard let offset else { return nil }
            start = utf8.index(utf8.startIndex, offsetBy: offset)
        } else {
            guard let found = utf8.indices.first(where: { utf8[$0...].starts(with: needle.utf8) }) else { return nil }
            start = found
        }
        return start..<utf8.index(start, offsetBy: needle.utf8.count)
    }

    /// Whether `text` holds `needle`, ignoring ASCII case. `needle` is lowercase ASCII.
    static func containsIgnoringASCIICase<S: StringProtocol>(_ text: S, _ needle: StaticString) -> Bool {
        let target = UnsafeBufferPointer(start: needle.utf8Start, count: needle.utf8CodeUnitCount)
        func search(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            guard bytes.count >= target.count else { return target.isEmpty }
            var start = 0
            while start <= bytes.count - target.count {
                var matched = 0
                while matched < target.count {
                    let byte = bytes[start + matched]
                    guard (byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte) == target[matched] else { break }
                    matched += 1
                }
                if matched == target.count { return true }
                start += 1
            }
            return false
        }
        if let found = text.utf8.withContiguousStorageIfAvailable(search) { return found }
        return Array(text.utf8).withUnsafeBufferPointer(search)
    }

    /// `lowercased()`, without allocating when nothing changes case.
    static func lowercased(_ text: Substring) -> String {
        var hasUpper = false
        for byte in text.utf8 {
            if byte >= 0x80 { return text.lowercased() }
            if byte >= 0x41 && byte <= 0x5A { hasUpper = true }
        }
        guard hasUpper else { return String(text) }
        return String(decoding: text.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 | 0x20 : $0 }, as: UTF8.self)
    }

    /// Non-overlapping byte-for-byte occurrences of `needle` in `data`.
    static func count(of needle: String, in data: Data) -> Int {
        var needle = needle
        return needle.withUTF8 { needle in
            data.withUnsafeBytes { haystack in
                guard let base = haystack.baseAddress, needle.count > 0 else { return 0 }
                var count = 0
                var offset = 0
                while let found = memmem(base + offset, haystack.count - offset, needle.baseAddress, needle.count) {
                    count += 1
                    offset = base.distance(to: UnsafeRawPointer(found)) + needle.count
                }
                return count
            }
        }
    }

    /// Counts non-empty `\n`-delimited lines without allocating a `[Substring]` array.
    static func nonEmptyLineCount(in text: String) -> Int {
        var text = text
        return text.withUTF8 { bytes in
            var count = 0
            var hasContent = false
            for byte in bytes {
                if byte == 0x0A {
                    if hasContent { count += 1; hasContent = false }
                } else if byte != 0x20 && byte != 0x09 && !(byte >= 0x0B && byte <= 0x0D) {
                    hasContent = true
                }
            }
            return hasContent ? count + 1 : count
        }
    }
}

/// Applied rules by kind, counted from the files Safari and wBlock Scripts
/// load (#978). Network rules are the Safari total less element hiding.
public struct AppliedRuleCounts: Sendable, Equatable {
    /// `css-display-none` rules across the content blockers.
    public var elementHiding: Int { elementHidingByTarget.values.reduce(0, +) }
    /// `css-display-none` rules per content blocker bundle identifier.
    public let elementHidingByTarget: [String: Int]
    /// Compiled blocker JSON size in bytes per content blocker bundle identifier.
    public let jsonBytesByTarget: [String: Int]
    /// Scriptlets, scripts, and extended CSS that wBlock Scripts applies.
    public let scripts: Int
    /// URL parameter and redirect rules, capped at `RemoveParamDNRRuleGenerator.maxGeneratedRules`.
    public let urlParameters: Int

    public init(
        elementHidingByTarget: [String: Int],
        jsonBytesByTarget: [String: Int] = [:],
        scripts: Int,
        urlParameters: Int
    ) {
        self.elementHidingByTarget = elementHidingByTarget
        self.jsonBytesByTarget = jsonBytesByTarget
        self.scripts = scripts
        self.urlParameters = urlParameters
    }

    public static func load(
        targets: [ContentBlockerTargetInfo],
        groupIdentifier: String,
        containerURL: URL? = nil
    ) -> AppliedRuleCounts {
        let container = containerURL ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
        var elementHidingByTarget: [String: Int] = [:]
        var jsonBytesByTarget: [String: Int] = [:]
        var scripts = 0
        for target in targets {
            if let container,
               let cached = ContentBlockerService.cachedAppliedMetrics(
                   targetRulesFilename: target.rulesFilename,
                   containerURL: container
               ) {
                elementHidingByTarget[target.bundleIdentifier] = cached.elementHidingCount
                jsonBytesByTarget[target.bundleIdentifier] = cached.jsonBytes
                scripts += cached.runtimeRuleCount
                continue
            }
            if let url = container?.appendingPathComponent(target.rulesFilename),
               let data = try? Data(contentsOf: url, options: .alwaysMapped) {
                // A quote inside a selector is escaped, so this only matches action types.
                elementHidingByTarget[target.bundleIdentifier] = RuleText.count(of: "\"css-display-none\"", in: data)
                jsonBytesByTarget[target.bundleIdentifier] = data.count
            }
            if let advanced = ContentBlockerIncrementalCache.loadCachedAdvancedRules(
                targetRulesFilename: target.rulesFilename, groupIdentifier: groupIdentifier, containerURL: container
            ) {
                // Only \n ends a rule here; scriptlet arguments may hold other line breaks.
                scripts += RuleText.nonEmptyLineCount(in: advanced)
            }
        }
        let urlParameters = RemoveParamDNRRuleGenerator.savedRulesCount(containerURL: container)
        return AppliedRuleCounts(
            elementHidingByTarget: elementHidingByTarget,
            jsonBytesByTarget: jsonBytesByTarget,
            scripts: scripts,
            urlParameters: urlParameters
        )
    }
}

/// 128 bits standing for a rule identity in sets that span whole lists, which
/// would otherwise keep a string per rule. Seeded per process; never persist it.
struct RuleFingerprint: Hashable {
    private let first: Int
    private let second: Int

    init(utf8 bytes: UnsafeBufferPointer<UInt8>) {
        let raw = UnsafeRawBufferPointer(bytes)
        var hasher = Hasher()
        hasher.combine(bytes: raw)
        first = hasher.finalize()
        hasher = Hasher()
        hasher.combine(bytes.count)
        hasher.combine(bytes: raw)
        second = hasher.finalize()
    }

    init(trimmedRule trimmed: Substring) {
        self = FilterRuleAnalysis.withRuleIdentityUTF8(trimmed) { RuleFingerprint(utf8: $0) }
    }
}

public struct FilterRuleAnalysis: Sendable {
    public struct Line: Sendable {
        public let text: String
        public let kind: FilterRuleKind
    }

    public let lines: [Line]
    public let counts: [FilterRuleKind: Int]

    public init(lines: [Line]) {
        self.lines = lines
        var counts: [FilterRuleKind: Int] = [:]
        for line in lines { counts[line.kind, default: 0] += 1 }
        self.counts = counts
    }

    init(lines: [Line], counts: [FilterRuleKind: Int]) {
        self.lines = lines
        self.counts = counts
    }

    public func count(of kind: FilterRuleKind) -> Int { counts[kind] ?? 0 }

    /// Trimmed rule lines from `earlier`, matching the rule-identity
    /// normalisation used by conversion-time deduplication.
    public static func ruleSet(
        from earlier: String,
        isCancelled: @escaping () -> Bool = { false }
    ) -> Set<String> {
        var seen = Set<String>()
        do {
            try RuleText.forEachLine(earlier) { line in
                if isCancelled() { throw CancellationError() }
                let trimmed = RuleText.trimmed(line, newlines: true)
                if isRuleLine(trimmed) { seen.insert(ruleIdentity(trimmed)) }
            }
        } catch {
            return []
        }
        return seen
    }

    /// Fold only case-insensitive syntax. Selector bodies, option values,
    /// regular expressions and match-case URL patterns keep their spelling.
    public static func ruleIdentity(_ raw: String) -> String {
        ruleIdentity(raw[...])
    }

    /// Matches `##`, `#@#`, `#?#`, `#@?#`, `#$#`, `#@$#`, `#%#`, `#@%#`, `#$?#`, `#@$?#`.
    private static func isCosmeticMarker(in bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Bool {
        var i = index + 1
        guard index >= 0, i < bytes.count, bytes[index] == UInt8(ascii: "#") else { return false }
        if bytes[i] == UInt8(ascii: "@") { i += 1 }
        guard i < bytes.count else { return false }
        switch bytes[i] {
        case UInt8(ascii: "#"): return i == index + 1 || i == index + 2
        case UInt8(ascii: "?"), UInt8(ascii: "%"): i += 1
        case UInt8(ascii: "$"):
            i += 1
            if i < bytes.count, bytes[i] == UInt8(ascii: "?") { i += 1 }
        default: return false
        }
        return i < bytes.count && bytes[i] == UInt8(ascii: "#")
    }

    private static func identityLowercaseRange(in bytes: UnsafeBufferPointer<UInt8>) -> Range<Int> {
        guard !bytes.isEmpty else { return 0..<0 }
        if let marker = bytes.firstIndex(of: UInt8(ascii: "#")), isCosmeticMarker(in: bytes, at: marker) {
            return bytes[..<marker].contains(UInt8(ascii: "/")) ? 0..<0 : 0..<marker
        }
        let bodyStart = bytes.starts(with: "@@".utf8) ? 2 : 0
        let dollar = bytes[bodyStart...].firstIndex(of: UInt8(ascii: "$")) ?? bytes.endIndex
        guard bodyStart < dollar, bytes[bodyStart] != UInt8(ascii: "/"),
              !hasMatchCaseOption(in: bytes, afterDollar: dollar)
        else { return 0..<0 }
        return bodyStart..<dollar
    }

    private static func hasMatchCaseOption(in bytes: UnsafeBufferPointer<UInt8>, afterDollar dollar: Int) -> Bool {
        guard dollar < bytes.count else { return false }
        let target = "match-case".utf8
        var i = dollar + 1
        while i < bytes.count {
            var end = i
            while end < bytes.count, bytes[end] != UInt8(ascii: ",") { end += 1 }
            if end - i == target.count, bytes[i..<end].elementsEqual(target) { return true }
            i = end + 1
        }
        return false
    }

    /// Passes the UTF-8 bytes of `trimmed`'s normalized rule identity to `body`,
    /// folding ASCII syntax in a stack buffer without heap allocation.
    static func withRuleIdentityUTF8<T>(
        _ trimmed: Substring,
        _ body: (UnsafeBufferPointer<UInt8>) -> T
    ) -> T {
        func run(_ bytes: UnsafeBufferPointer<UInt8>) -> T {
            let lowerRange = identityLowercaseRange(in: bytes)
            var hasUpperASCII = false
            for idx in lowerRange {
                let byte = bytes[idx]
                if byte >= 0x80 {
                    let start = trimmed.utf8.index(trimmed.startIndex, offsetBy: lowerRange.lowerBound)
                    let end = trimmed.utf8.index(trimmed.startIndex, offsetBy: lowerRange.upperBound)
                    var folded = String(trimmed[..<start]) + trimmed[start..<end].lowercased() + trimmed[end...]
                    return folded.withUTF8 { body($0) }
                }
                if byte >= 0x41 && byte <= 0x5A { hasUpperASCII = true }
            }
            guard hasUpperASCII else { return body(bytes) }
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: bytes.count) { buffer in
                buffer.initialize(fromContentsOf: bytes)
                for idx in lowerRange where buffer[idx] >= 0x41 && buffer[idx] <= 0x5A {
                    buffer[idx] |= 0x20
                }
                return body(UnsafeBufferPointer(buffer))
            }
        }
        if let result = trimmed.utf8.withContiguousStorageIfAvailable(run) { return result }
        var copy = String(trimmed)
        return copy.withUTF8 { run($0) }
    }

    static func ruleIdentity(_ raw: Substring) -> String {
        let rule = RuleText.trimmed(raw, newlines: true)
        return withRuleIdentityUTF8(rule) { String(decoding: $0, as: UTF8.self) }
    }

    /// Literal rules for comparing full and minified copies of a list.
    /// Ignore the same comments and headers as the source rule count.
    public static func literalRules(in text: String) -> Set<String> {
        var rules = Set<String>()
        RuleText.forEachLine(text, emptyLines: .enumerated) { line in
            let rule = RuleText.trimmed(line)
            if isRuleLine(rule) { rules.insert(String(rule)) }
        }
        return rules
    }

    public static func isRuleLine<S: StringProtocol>(_ trimmed: S) -> Bool {
        let utf8 = trimmed.utf8
        guard let first = utf8.first, first != UInt8(ascii: "!"), first != UInt8(ascii: "[") else { return false }
        // "# comment" lines in hosts-style lists, but not "##selector" rules.
        if first == UInt8(ascii: "#") {
            let second = utf8.dropFirst().first
            if second == nil || second == UInt8(ascii: " ") { return false }
        }
        return true
    }

    /// Classifies `content`. `seen` carries rules from lists that compile
    /// earlier; it is extended with this list's rules as they are visited.
    public static func analyze(
        content: String,
        seenInEarlierLists: Set<String> = [],
        isCancelled: @escaping () -> Bool = { false }
    ) -> FilterRuleAnalysis {
        let estimatedLines = max(16, content.utf8.count / 40)
        var seen = Set<RuleFingerprint>(minimumCapacity: seenInEarlierLists.count + estimatedLines)
        for rule in seenInEarlierLists {
            seen.insert(RuleFingerprint(trimmedRule: RuleText.trimmed(rule, newlines: true)))
        }
        var lines: [Line] = []
        lines.reserveCapacity(estimatedLines)
        var counts: [FilterRuleKind: Int] = [:]
        var removeParamVocabulary: RemoveParamDNRRuleGenerator.NameVocabulary?
        var pendingIndices: [Int] = []
        pendingIndices.reserveCapacity(estimatedLines)
        var pendingBytes: [UInt8] = []
        pendingBytes.reserveCapacity(content.utf8.count)

        do {
            try RuleText.forEachLine(content, emptyLines: .enumerated) { raw in
                if isCancelled() { throw CancellationError() }
                let rawText = String(raw)
                let trimmed = RuleText.trimmed(raw, newlines: true)
                guard isRuleLine(trimmed) else {
                    lines.append(Line(text: rawText, kind: .comment))
                    counts[.comment, default: 0] += 1
                    return
                }
                guard seen.insert(RuleFingerprint(trimmedRule: trimmed)).inserted else {
                    lines.append(Line(text: rawText, kind: .duplicate))
                    counts[.duplicate, default: 0] += 1
                    return
                }
                if trimmed.utf8.contains(UInt8(ascii: "$")),
                   RuleText.containsIgnoringASCIICase(trimmed, "removeparam") || RuleText.contains(trimmed, "uritransform") {
                    let vocabulary = removeParamVocabulary ?? {
                        let built = RemoveParamDNRRuleGenerator.NameVocabulary(rulesText: content)
                        removeParamVocabulary = built
                        return built
                    }()
                    if let supported = RemoveParamDNRRuleGenerator.supportsRule(String(trimmed), vocabulary: vocabulary) {
                        let kind: FilterRuleKind = supported ? .removeParam : .unsupported
                        lines.append(Line(text: rawText, kind: kind))
                        counts[kind, default: 0] += 1
                        return
                    }
                }
                pendingIndices.append(lines.count)
                lines.append(Line(text: rawText, kind: .unsupported))
                pendingBytes.append(contentsOf: trimmed.utf8)
                pendingBytes.append(0x0A)
            }
        } catch {
            return FilterRuleAnalysis(lines: [])
        }

        if isCancelled() { return FilterRuleAnalysis(lines: []) }
        if !pendingIndices.isEmpty {
            let classified = pendingBytes.withUnsafeBufferPointer { WBEngine.classifyLines(utf8: $0) }
            if isCancelled() { return FilterRuleAnalysis(lines: []) }
            if let classified {
                let count = min(pendingIndices.count, classified.count)
                for offset in 0..<count {
                    let index = pendingIndices[offset]
                    let kind = ruleKind(from: classified[offset])
                    lines[index] = Line(text: lines[index].text, kind: kind)
                    counts[kind, default: 0] += 1
                }
                if count < pendingIndices.count {
                    counts[.unsupported, default: 0] += pendingIndices.count - count
                }
            } else {
                counts[.unsupported, default: 0] += pendingIndices.count
            }
        }
        return FilterRuleAnalysis(lines: lines, counts: counts)
    }

    private static func ruleKind(from kind: WBEngine.LineKind) -> FilterRuleKind {
        switch kind {
        case .ignored: return .comment
        case .network: return .network
        case .elementHiding: return .elementHiding
        case .advanced: return .advanced
        case .unsupported: return .unsupported
        }
    }
}
