//
//  Utils.swift
//  safari-blocker
//
//  Created by Andrey Meshkov on 29/01/2025.
//

import Darwin
import Dispatch
import Foundation
import CryptoKit
import os.log

struct FileStamp: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int

    static func capture(atPath path: String) -> FileStamp? {
        var info = stat()
        return stat(path, &info) == 0 ? Self(info: info) : nil
    }

    static func capture(at url: URL) -> FileStamp? {
        var info = stat()
        let ok = url.withUnsafeFileSystemRepresentation { path in
            path.map { fstatat(AT_FDCWD, $0, &info, 0) } ?? -1
        }
        return ok == 0 ? Self(info: info) : nil
    }

    init(info: stat) {
        device = info.st_dev; inode = UInt64(info.st_ino); size = Int64(info.st_size)
        mtimeSec = info.st_mtimespec.tv_sec; mtimeNsec = info.st_mtimespec.tv_nsec
        ctimeSec = info.st_ctimespec.tv_sec; ctimeNsec = info.st_ctimespec.tv_nsec
    }

    func matchesContent(of other: FileStamp) -> Bool {
        device == other.device && inode == other.inode && size == other.size
            && mtimeSec == other.mtimeSec && mtimeNsec == other.mtimeNsec
    }
}

public enum DigestSupport {
    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
    public static func sha256Hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
    public static func sha256Hex(_ string: String) -> String { sha256Hex(Data(string.utf8)) }
}

public enum FilterListMetadataParser {
    private static let titleRegex = headerRegex("Title")
    private static let descriptionRegex = headerRegex("Description")
    private static let versionRegex = headerRegex("(?:version|last modified|updated)")
    static let maxLineScalars = 1024

    private static func headerRegex(_ key: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: "^(?:!\\s*\(key)\\s*:?|#\\s*\(key)\\s*:)\\s*(.*)$", options: [.caseInsensitive])
    }

    public static func parse(from content: String, maxLines: Int? = nil) -> (title: String?, description: String?, version: String?) {
        var title: String?, description: String?, version: String?
        var scannedLines = 0
        for line in RuleText.lines(content, limit: maxLines ?? .max) {
            let trimmedLine = String(line.unicodeScalars.prefix(maxLineScalars)).trimmingCharacters(in: .whitespaces)
            if title == nil {
                title = firstCapturedGroup(in: trimmedLine, regex: titleRegex).map(\.removingEmoji).flatMap { $0.isEmpty ? nil : $0 }
            }
            if description == nil { description = firstCapturedGroup(in: trimmedLine, regex: descriptionRegex) }
            if version == nil { version = firstCapturedGroup(in: trimmedLine, regex: versionRegex) }
            if title != nil, description != nil, version != nil { break }
            scannedLines += 1
            if let maxLines, scannedLines >= maxLines { break }
        }
        return (title, description, version)
    }

    private static func firstCapturedGroup(in line: String, regex: NSRegularExpression) -> String? {
        let range = NSRange(location: 0, length: line.utf16.count)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: line) else { return nil }
        let value = String(line[valueRange]).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}

public enum NetworkRequestFactory {
    public static func makeConditionalRequest(
        url: URL, etag: String? = nil, lastModified: String? = nil,
        cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData, timeout: TimeInterval = 30
    ) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: cachePolicy, timeoutInterval: timeout)
        if let etag, !etag.isEmpty { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified, !lastModified.isEmpty { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        return request
    }
}

public enum FilterDirectivePolicy {
    private static let preservedDirectiveNames: Set<Substring> = ["include", "if", "else", "endif", "safari_cb_affinity"]

    public static func shouldStripUnsupportedDirective(_ trimmedLine: String) -> Bool {
        shouldStripUnsupportedDirective(trimmedLine[...])
    }

    static func shouldStripUnsupportedDirective(_ trimmedLine: Substring) -> Bool {
        guard let name = preprocessorDirectiveName(in: trimmedLine) else { return false }
        return !preservedDirectiveNames.contains(name)
    }

    private static func preprocessorDirectiveName(in trimmedLine: Substring) -> Substring? {
        guard trimmedLine.utf8.starts(with: "!#".utf8) else { return nil }
        var index = trimmedLine.utf8.index(trimmedLine.utf8.startIndex, offsetBy: 2)
        guard index < trimmedLine.endIndex, trimmedLine[index].isLetter else { return nil }
        let nameStart = index
        while index < trimmedLine.endIndex {
            let c = trimmedLine[index]
            guard c.isLetter || c.isNumber || c == "_" || c == "-" else { break }
            index = trimmedLine.index(after: index)
        }
        return trimmedLine[nameStart..<index]
    }
}

public enum FilterListContentProcessing {
    public static func parseMetadata(
        from content: String, maxLines: Int = 120, sanitize: Bool = false
    ) -> (title: String?, description: String?, version: String?) {
        let raw = FilterListMetadataParser.parse(from: content, maxLines: maxLines)
        func clean(_ value: String?) -> String? {
            value.map {
                let rewritten = $0.replacingOccurrences(of: "/", with: " & ")
                return sanitize ? Self.sanitizeMetadata(rewritten) : rewritten
            }
        }
        let normalizedVersion = sanitize ? raw.version.map(Self.sanitizeMetadata) : raw.version
        let isTemplate = normalizedVersion.map {
            $0.contains("%") && ($0.lowercased().contains("timestamp") || $0.lowercased().contains("date"))
        } ?? false
        return (clean(raw.title), clean(raw.description), isTemplate ? nil : normalizedVersion)
    }

    public static func normalizedContent(from content: String, onStrip: ((String) -> Void)? = nil) -> String {
        normalize(from: content, onStrip: onStrip).content
    }

    /// The rewrite check already visits every rule. Count it there, or
    /// while emitting the replacement when hosts or directives change it.
    static func normalize(
        from content: String, onStrip: ((String) -> Void)?
    ) -> (content: String, ruleCount: Int) {
        var ruleCount = 0

        // Converted as-is, a bare hostname is a substring match anywhere in the URL.
        // Only anchor it when every rule is a domain, since ABP lists use
        // hostname-shaped substrings such as `_werbung.php` on purpose. Rules
        // already anchored count as domains, so domains added while editing a
        // converted list are anchored too (#1107).
        var sawBareHostname = false
        var allDomainCompatible = true
        var needsRewrite = false

        RuleText.forEachLine(content, emptyLines: .kept) { line in
            if !needsRewrite, line.endIndex < line.base.endIndex {
                needsRewrite = line.base.utf8[line.endIndex] != 0x0A
            }
            if !allDomainCompatible && needsRewrite { return }
            let trimmed = RuleText.trimmed(line, newlines: true)
            let utf8 = trimmed.utf8
            if FilterRuleAnalysis.isRuleLine(trimmed) { ruleCount += 1 }

            if allDomainCompatible, let firstByte = utf8.first {
                let isCommentOrHeader = firstByte == UInt8(ascii: "!")
                    || firstByte == UInt8(ascii: "#")
                    || firstByte == UInt8(ascii: "[")
                if !isCommentOrHeader {
                    if isHostsHostname(utf8) {
                        sawBareHostname = true
                    } else if !(utf8.starts(with: "||".utf8)
                        && utf8.last == UInt8(ascii: "^")
                        && isHostsHostname(utf8.dropFirst(2).dropLast())) {
                        allDomainCompatible = false
                    }
                }
            }

            if !needsRewrite {
                if hostsEntryHosts(trimmed) != nil || FilterDirectivePolicy.shouldStripUnsupportedDirective(trimmed) {
                    needsRewrite = true
                }
            }
        }

        let isDomainList = sawBareHostname && allDomainCompatible
        if !isDomainList && !needsRewrite {
            return (content, ruleCount)
        }

        ruleCount = 0
        var output = ""
        output.reserveCapacity(content.utf8.count)
        var wroteAny = false
        func appendLine<S: StringProtocol>(_ item: S) {
            if wroteAny { output.append("\n") }
            output.append(contentsOf: item)
            wroteAny = true
        }

        RuleText.forEachLine(content, emptyLines: .kept) { line in
            let trimmed = RuleText.trimmed(line, newlines: true)
            if isDomainList, isHostsHostname(trimmed.utf8) {
                ruleCount += 1
                appendLine("||\(RuleText.lowercased(trimmed))^")
            } else if let hosts = hostsEntryHosts(trimmed) {
                for host in hosts {
                    ruleCount += 1
                    appendLine("||\(host)^")
                }
            } else if FilterDirectivePolicy.shouldStripUnsupportedDirective(trimmed) {
                onStrip?(String(trimmed.prefix(60)))
            } else {
                if FilterRuleAnalysis.isRuleLine(trimmed) { ruleCount += 1 }
                appendLine(line)
            }
        }
        return (output, ruleCount)
    }

    /// The text a pasted or edited user list saves as. Saving the same text
    /// again yields the same content, so an unchanged edit is a no-op (#1107).
    public static func userListContent(from text: String) -> String {
        normalizedContent(from: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static let loopbackHostnames: Set<String> = ["localhost.localdomain", "ip6-localhost", "ip6-loopback"]

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }

    private static func isASCIIHexDigit(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9"))
            || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "F"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
    }

    private static func isASCIIAlpha(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z"))
    }

    private static func isHostLabelEdge(_ byte: UInt8) -> Bool {
        isASCIIAlpha(byte) || isASCIIDigit(byte) || byte == UInt8(ascii: "_")
    }

    private static func isHostTLDTail(_ byte: UInt8) -> Bool {
        isASCIIAlpha(byte) || isASCIIDigit(byte) || byte == UInt8(ascii: "-")
    }

    /// Matches `^(?:[A-Za-z0-9_](?:[A-Za-z0-9_-]*[A-Za-z0-9_])?\.)+[A-Za-z][A-Za-z0-9-]*$`.
    static func isHostsHostname<S: Sequence>(_ utf8: S) -> Bool where S.Element == UInt8 {
        var dotCount = 0
        var labelLen = 0
        var labelLastByte: UInt8 = 0
        var inLastLabelStart = false
        var lastLabelValid = false

        for byte in utf8 {
            if byte == UInt8(ascii: ".") {
                guard labelLen > 0, isHostLabelEdge(labelLastByte) else { return false }
                dotCount += 1
                labelLen = 0
                inLastLabelStart = true
                lastLabelValid = false
                continue
            }
            if labelLen == 0 {
                guard isHostLabelEdge(byte) else { return false }
                if inLastLabelStart { lastLabelValid = isASCIIAlpha(byte) }
            } else {
                guard isHostLabelEdge(byte) || byte == UInt8(ascii: "-") else { return false }
                if inLastLabelStart { lastLabelValid = lastLabelValid && isHostTLDTail(byte) }
            }
            labelLastByte = byte
            labelLen += 1
        }
        return dotCount >= 1 && labelLen > 0 && lastLabelValid
    }

    /// Matches `^(?:\d{1,3}(?:\.\d{1,3}){3}|[0-9A-Fa-f]*:[0-9A-Fa-f]*:[0-9A-Fa-f:.]*(?:%\w+)?)$`.
    static func isHostsAddress(_ value: Substring) -> Bool {
        let utf8 = value.utf8
        guard !utf8.isEmpty else { return false }

        if utf8.contains(UInt8(ascii: ":")) {
            var colonCount = 0
            var seeingZone = false
            var zoneLen = 0
            for byte in utf8 {
                if seeingZone {
                    guard isHostLabelEdge(byte) else { return false }
                    zoneLen += 1
                    continue
                }
                if byte == UInt8(ascii: "%") {
                    guard colonCount >= 2 else { return false }
                    seeingZone = true
                    continue
                }
                if byte == UInt8(ascii: ":") {
                    colonCount += 1
                } else if byte == UInt8(ascii: ".") {
                    guard colonCount >= 2 else { return false }
                } else if !isASCIIHexDigit(byte) {
                    return false
                }
            }
            return colonCount >= 2 && (!seeingZone || zoneLen > 0)
        }

        var dotCount = 0
        var digitCount = 0
        for byte in utf8 {
            if byte == UInt8(ascii: ".") {
                guard (1...3).contains(digitCount), dotCount < 3 else { return false }
                dotCount += 1
                digitCount = 0
            } else if isASCIIDigit(byte) {
                digitCount += 1
                guard digitCount <= 3 else { return false }
            } else {
                return false
            }
        }
        return dotCount == 3 && (1...3).contains(digitCount)
    }

    private static func nextField(of rest: inout Substring) -> Substring? {
        guard let start = rest.firstIndex(where: { !$0.isWhitespace }) else { return nil }
        let end = rest[start...].firstIndex(where: \.isWhitespace) ?? rest.endIndex
        let field = rest[start..<end]
        rest = rest[end...]
        return field
    }

    /// The hostnames of a hosts-file line, or nil when the line is not one.
    /// Loopback names such as `localhost` map to an empty sequence.
    /// Streamed lazily so one very long hosts line never allocates a Substring array per field.
    public static func hostsEntryHosts(_ trimmedLine: String) -> AnySequence<String>? {
        hostsEntryHosts(trimmedLine[...])
    }

    static func hostsEntryHosts(_ trimmedLine: Substring) -> AnySequence<String>? {
        // An address, then whitespace before the first name.
        let utf8 = trimmedLine.utf8
        guard let first = utf8.first,
              (first >= 0x30 && first <= 0x3A) || ((first | 0x20) >= 0x61 && (first | 0x20) <= 0x66),
              utf8.contains(where: { $0 == 0x20 || $0 == 0x09 || $0 >= 0x80 })
        else { return nil }
        let entry = utf8.firstIndex(of: UInt8(ascii: "#")).map { trimmedLine[..<$0] } ?? trimmedLine
        var names = entry
        guard let address = nextField(of: &names), isHostsAddress(address),
              names.contains(where: { !$0.isWhitespace }),
              !names.utf8.contains(UInt8(ascii: "/")), !names.utf8.contains(UInt8(ascii: "$"))
        else { return nil }
        return AnySequence(sequence(state: names) { (rest: inout Substring) -> String? in
            while let name = nextField(of: &rest) {
                guard isHostsHostname(name.utf8) else { continue }
                let lower = RuleText.lowercased(name)
                if !loopbackHostnames.contains(lower) { return lower }
            }
            return nil
        })
    }

    public static func localDataForComparison(filter: FilterList, containerURL: URL) -> Data? {
        ContentBlockerIncrementalCache.existingLocalFileURL(for: filter, containerURL: containerURL).flatMap { try? Data(contentsOf: $0) }
    }

    public static func sanitizeMetadata(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return sanitizationRegexes.reduce(text) { current, entry in
            entry.regex.stringByReplacingMatches(in: current, options: [], range: NSRange(current.startIndex..., in: current), withTemplate: entry.replacement)
        }
    }

    private static let sanitizationRegexes: [(regex: NSRegularExpression, replacement: String)] = [
        ("malicious", "suspicious"), ("malware", "unwanted software"),
        ("spyware", "tracking software"), ("harmful", "unwanted"), ("dangerous", "risky"),
    ].compactMap { pattern, replacement in
        (try? NSRegularExpression(pattern: "\\b\(pattern)\\b", options: [.caseInsensitive])).map { ($0, replacement) }
    }
}

public enum ContentBlockerIncrementalCache {
    private static let inputSignatureSchemaVersion = "13"
    private struct State: Codable { var inputSignature: String; var updatedAt: Int64 }

    private static func resolvedContainerURL(groupIdentifier: String, override: URL?) -> URL? {
        override ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)
    }

    public static func canonicalFilterOrder(_ filters: [FilterList]) -> [FilterList] {
        filters.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public static func computeInputSignature(
        filters: [FilterList], affinityContributors: [FilterList] = [], groupIdentifier: String,
        extraRulesText: String? = nil, cosmeticSites: CosmeticFilteringPreference.Sites = .all,
        compileOrder: [FilterList] = [], containerURL explicitContainerURL: URL? = nil
    ) -> String? {
        guard let containerURL = resolvedContainerURL(groupIdentifier: groupIdentifier, override: explicitContainerURL) else { return nil }
        var canonical = "schema=\(inputSignatureSchemaVersion)\ncompiler=\(SafariVersionDetection.compilerIdentity)\ncount=\(filters.count)\njsonBudget=\(ContentBlockerService.safariContentBlockerJSONSizeLimit)\n"
        canonical.reserveCapacity((filters.count + affinityContributors.count) * 64)
        for filter in canonicalFilterOrder(filters) {
            canonical.append("\(filter.id.uuidString)|\(localFileFingerprint(for: filter, containerURL: containerURL))|\(filter.isTrustedSource)|\(siteScopeMarker(for: filter))\n")
        }
        if !affinityContributors.isEmpty {
            canonical.append("affinity=\(affinityContributors.count)\n")
            for filter in canonicalFilterOrder(affinityContributors) {
                canonical.append("a|\(filter.id.uuidString)|\(localFileFingerprint(for: filter, containerURL: containerURL))|\(filter.isTrustedSource)|\(siteScopeMarker(for: filter))\n")
            }
        }
        let extraFingerprint = extraRulesText.flatMap { $0.isEmpty ? nil : DigestSupport.sha256Hex($0) } ?? ""
        canonical.append("extra=\(extraFingerprint)\n")
        for filter in canonicalFilterOrder(filters + affinityContributors) {
            canonical.append("distribution=\(filter.id.uuidString)|\(filter.sourceRuleCount ?? 0)|\(filter.sourceSizeBytes ?? 0)\n")
        }
        if !compileOrder.isEmpty { canonical.append("compileOrder=\(compileOrder.map(\.id.uuidString).joined(separator: ","))\n") }
        if let marker = cosmeticSites.cacheMarker { canonical.append("cosmetic=\(marker)\n") }
        return DigestSupport.sha256Hex(canonical)
    }

    public static func loadInputSignature(targetRulesFilename: String, groupIdentifier: String, containerURL: URL? = nil) -> String? {
        guard let url = stateFileURL(targetRulesFilename: targetRulesFilename, groupIdentifier: groupIdentifier, containerURL: containerURL),
              let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return nil }
        return state.inputSignature
    }

    public static func saveInputSignature(_ signature: String, targetRulesFilename: String, groupIdentifier: String, containerURL: URL? = nil) {
        guard let url = stateFileURL(targetRulesFilename: targetRulesFilename, groupIdentifier: groupIdentifier, containerURL: containerURL),
              loadInputSignature(targetRulesFilename: targetRulesFilename, groupIdentifier: groupIdentifier, containerURL: containerURL) != signature,
              let data = try? JSONEncoder().encode(State(inputSignature: signature, updatedAt: Int64(Date().timeIntervalSince1970))) else { return }
        try? FilterArtifactStorage.write(data, to: url)
    }

    private static func isReadableRegularFile(at url: URL) -> Bool {
        FileManager.default.isReadableFile(atPath: url.path) && ((try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true)
    }

    public static func hasCoherentBaseRulesCache(targetRulesFilename: String, groupIdentifier: String, containerURL explicitContainerURL: URL? = nil) -> Bool {
        guard let containerURL = resolvedContainerURL(groupIdentifier: groupIdentifier, override: explicitContainerURL) else { return false }
        let baseURL = containerURL.appendingPathComponent(baseRulesFilename(for: targetRulesFilename))
        let countURL = containerURL.appendingPathComponent("\(baseURL.lastPathComponent).count")
        let advancedURL = containerURL.appendingPathComponent(baseAdvancedRulesFilename(for: targetRulesFilename))
        let compilerURL = containerURL.appendingPathComponent(baseCompilerFilename(for: targetRulesFilename))
        guard let countText = try? String(contentsOf: countURL, encoding: .utf8),
              let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)), count >= 0,
              looksLikeJSONArrayFile(at: baseURL),
              isReadableRegularFile(at: advancedURL),
              (try? String(contentsOf: compilerURL, encoding: .utf8)) == SafariVersionDetection.compilerIdentity else { return false }
        return true
    }

    private static func looksLikeJSONArrayFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return false }
        let window: UInt64 = 64
        try? handle.seek(toOffset: 0)
        guard let head = try? handle.read(upToCount: Int(min(window, size))),
              head.first(where: { !isJSONWhitespace($0) }) == UInt8(ascii: "[") else { return false }
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let tail = try? handle.readToEnd() else { return false }
        return tail.last(where: { !isJSONWhitespace($0) }) == UInt8(ascii: "]")
    }

    static func isJSONWhitespace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }

    public static func loadCachedAdvancedRules(targetRulesFilename: String, groupIdentifier: String, containerURL explicitContainerURL: URL? = nil) -> String? {
        guard let containerURL = resolvedContainerURL(groupIdentifier: groupIdentifier, override: explicitContainerURL),
              hasCoherentBaseRulesCache(targetRulesFilename: targetRulesFilename, groupIdentifier: groupIdentifier, containerURL: containerURL) else { return nil }
        return try? String(contentsOf: containerURL.appendingPathComponent(baseAdvancedRulesFilename(for: targetRulesFilename)), encoding: .utf8)
    }

    private static func siteScopeMarker(for filter: FilterList) -> String {
        FilterListSiteExclusion.scopeMarker(excluding: filter.appliedExcludedSites, including: filter.appliedSelectedSites)
    }

    static func localFileFingerprint(for filter: FilterList, containerURL: URL) -> String {
        let primaryURL = containerURL.appendingPathComponent(localFilename(for: filter))
        return CompilationScope.reading("list-file-signature|\(primaryURL.path)") { fileFingerprint(at: primaryURL).map { "p|\($0)" } ?? "missing" }
    }

    static func removeInputSignature(targetRulesFilename: String, groupIdentifier: String, containerURL explicitContainerURL: URL? = nil) {
        if let url = stateFileURL(targetRulesFilename: targetRulesFilename, groupIdentifier: groupIdentifier, containerURL: explicitContainerURL) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func fileFingerprint(at url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modMicros = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1_000_000)
        return "\(size)|\(modMicros)"
    }

    private static func stateFileURL(targetRulesFilename: String, groupIdentifier: String, containerURL explicitContainerURL: URL? = nil) -> URL? {
        resolvedContainerURL(groupIdentifier: groupIdentifier, override: explicitContainerURL)?
            .appendingPathComponent("\(targetRulesFilename).incremental-state.json")
    }

    public static func localFilename(for filter: FilterList) -> String {
        if filter.isCustom { return "custom-\(filter.id.uuidString).txt" }
        return isSafeFilenameComponent(filter.name) ? "\(filter.name).txt" : "filter-\(filter.id.uuidString).txt"
    }

    @discardableResult
    public static func removeFilterCacheFiles(for filter: FilterList, containerURL: URL, fileManager: FileManager = .default) throws -> [URL] {
        let filename = localFilename(for: filter)
        let urls = [containerURL.appendingPathComponent(filename), containerURL.appendingPathComponent("diff-baseline-\(filename)")]
        var firstError: Error?
        for url in urls {
            do { try fileManager.removeItem(at: url) }
            catch where (error as NSError).code != NSFileNoSuchFileError { if firstError == nil { firstError = error } }
            catch {}
        }
        if let firstError { throw firstError }
        return urls
    }

    private static func isSafeFilenameComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    public static func existingLocalFileURL(for filter: FilterList, containerURL: URL) -> URL? {
        let url = containerURL.appendingPathComponent(localFilename(for: filter))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public static func safeLegacyFileURL(name: String, containerURL: URL, prefix: String = "") -> URL? {
        guard isSafeFilenameComponent(name) else { return nil }
        let expectedDirectory = containerURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = containerURL.appendingPathComponent("\(prefix)\(name).txt", isDirectory: false).standardizedFileURL.resolvingSymlinksInPath()
        let expectedPath = expectedDirectory.path.hasSuffix("/") ? expectedDirectory.path : expectedDirectory.path + "/"
        return candidate.path.hasPrefix(expectedPath) ? candidate : nil
    }

    public static func baseRulesFilename(for targetRulesFilename: String) -> String {
        targetRulesFilename.lowercased().hasSuffix(".json") ? "\(targetRulesFilename.dropLast(5)).base.json" : "\(targetRulesFilename).base"
    }

    public static func baseCompilerFilename(for targetRulesFilename: String) -> String { "\(baseRulesFilename(for: targetRulesFilename)).compiler" }
    public static func baseAdvancedRulesFilename(for targetRulesFilename: String) -> String { "\(baseRulesFilename(for: targetRulesFilename)).advanced.txt" }
}

/// User-selected scope is an additional restriction, never a replacement for script metadata.
public struct UserScriptSiteAccess: Codable, Equatable, Sendable {
    public var onlySelectedSites: Bool
    public var hosts: [String]

    public init(onlySelectedSites: Bool = false, hosts: [String] = []) {
        self.onlySelectedSites = onlySelectedSites
        self.hosts = DisabledSitesNormalizer.normalizedDomains(from: hosts).sorted()
    }

    public func allows(host: String, excludedHosts: [String] = []) -> Bool {
        if HostMatcher.isHostDisabled(host: host, disabledSites: excludedHosts) { return false }
        return !onlySelectedSites || HostMatcher.isHostDisabled(host: host, disabledSites: hosts)
    }

    /// Duplicate repair must never broaden either record's selected-site scope.
    public func intersecting(_ other: Self) -> Self {
        guard onlySelectedSites else { return other }
        guard other.onlySelectedSites else { return self }
        return Self(onlySelectedSites: true, hosts: (hosts + other.hosts).filter {
            allows(host: $0) && other.allows(host: $0)
        })
    }
}

public enum HostMatcher {
    /// Zero-allocation exact or dot-boundary subdomain match for already-normalized ASCII strings.
    static func matchesNormalizedASCII(host: String, domain: String) -> Bool {
        let hostUTF8 = host[...].utf8
        let domainUTF8 = domain[...].utf8
        return matchesASCIIDomain(hostUTF8, hostCount: hostUTF8.count, domain: domainUTF8, domainCount: domainUTF8.count)
    }

    /// Trims whitespace and trailing DNS root dots ("example.com." == "example.com").
    private static func trimHost(_ host: String) -> Substring {
        var trimmed = RuleText.trimmed(host, newlines: true)
        while trimmed.utf8.last == UInt8(ascii: ".") { trimmed.removeLast() }
        return trimmed
    }

    /// Zero-allocation exact or dot-boundary subdomain match against a single domain.
    public static func matches(host: String, domain: String) -> Bool {
        let trimmedHost = trimHost(host)
        let trimmedDomain = trimHost(domain)
        let hostUTF8 = trimmedHost.utf8
        let domainUTF8 = trimmedDomain.utf8
        guard !hostUTF8.isEmpty, !domainUTF8.isEmpty else { return false }
        if hostUTF8.allSatisfy({ $0 < 0x80 }) && domainUTF8.allSatisfy({ $0 < 0x80 }) {
            return matchesASCIIDomain(hostUTF8, hostCount: hostUTF8.count, domain: domainUTF8, domainCount: domainUTF8.count)
        }
        return matchesUnicodeDomain(String(trimmedHost).lowercased(), domain: String(trimmedDomain).lowercased())
    }

    public static func isHostDisabled(host: String, disabledSites: [String]) -> Bool {
        guard !disabledSites.isEmpty else { return false }
        let trimmedHost = trimHost(host)
        guard !trimmedHost.isEmpty else { return false }

        let hostUTF8 = trimmedHost.utf8
        if hostUTF8.allSatisfy({ $0 < 0x80 }) {
            let hostCount = hostUTF8.count
            var lowercasedHost: String?
            for site in disabledSites {
                let trimmedSite = RuleText.trimmed(site, newlines: true)
                let siteUTF8 = trimmedSite.utf8
                guard !siteUTF8.isEmpty else { continue }
                if siteUTF8.allSatisfy({ $0 < 0x80 }) {
                    if matchesASCIIDomain(hostUTF8, hostCount: hostCount, domain: siteUTF8, domainCount: siteUTF8.count) {
                        return true
                    }
                } else {
                    let normalizedHost = lowercasedHost ?? {
                        let value = RuleText.lowercased(trimmedHost)
                        lowercasedHost = value
                        return value
                    }()
                    let normalizedDomain = String(trimmedSite).lowercased()
                    if matchesUnicodeDomain(normalizedHost, domain: normalizedDomain) {
                        return true
                    }
                }
            }
            return false
        }

        let normalizedHost = String(trimmedHost).lowercased()
        for site in disabledSites {
            let trimmedSite = RuleText.trimmed(site, newlines: true)
            guard !trimmedSite.isEmpty else { continue }
            if matchesUnicodeDomain(normalizedHost, domain: String(trimmedSite).lowercased()) {
                return true
            }
        }
        return false
    }

    private static func matchesASCIIDomain(
        _ host: Substring.UTF8View,
        hostCount: Int,
        domain: Substring.UTF8View,
        domainCount: Int
    ) -> Bool {
        guard domainCount > 0, hostCount >= domainCount else { return false }
        let offset = hostCount - domainCount
        var hostIndex = host.index(host.startIndex, offsetBy: offset)
        if offset > 0 {
            let dotIndex = host.index(before: hostIndex)
            guard host[dotIndex] == UInt8(ascii: ".") else { return false }
        }
        var domainIndex = domain.startIndex
        while domainIndex < domain.endIndex {
            let h = lowercaseASCII(host[hostIndex])
            let d = lowercaseASCII(domain[domainIndex])
            if h != d { return false }
            host.formIndex(after: &hostIndex)
            domain.formIndex(after: &domainIndex)
        }
        return true
    }

    private static func lowercaseASCII(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? byte &+ 0x20 : byte
    }

    private static func matchesUnicodeDomain(_ normalizedHost: String, domain normalizedDomain: String) -> Bool {
        normalizedHost == normalizedDomain || normalizedHost.hasSuffix("." + normalizedDomain)
    }

    /// The per-site override for `host` from the closest matching entry. An entry
    /// covers its subdomains (#870); a more specific entry wins, and blocked wins
    /// when the same entry is in both lists.
    public static func override(host: String, allowedSites: [String], blockedSites: [String]) -> Bool? {
        guard let host = DisabledSitesNormalizer.normalizedDomain(host) else { return nil }
        let closest: ([String]) -> Int? = { sites in
            DisabledSitesNormalizer.normalizedDomains(from: sites)
                .compactMap { matches(host: host, domain: $0) ? $0.count : nil }.max()
        }
        switch (closest(allowedSites), closest(blockedSites)) {
        case (nil, nil): return nil
        case (let allowed?, let blocked?): return allowed > blocked
        case (_?, nil): return true
        case (nil, _?): return false
        }
    }
}

public enum UserScriptMetadataParser {
    public static func extractValue(for directive: String, from userScriptContent: String) -> String? {
        let normalizedDirective = directive.hasPrefix("@") ? directive : "@\(directive)"
        var inMetadata = false

        var result: String?
        // Stop at the header boundary without splitting the executable body.
        userScriptContent.enumerateLines { line, stop in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "// ==UserScript==" { inMetadata = true; return }
            if trimmed == "// ==/UserScript==" { stop = true; return }
            guard inMetadata else { return }
            let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[0] == "//", parts[1] == normalizedDirective else { return }
            if parts.count >= 3 {
                let value = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                result = value.isEmpty ? nil : value
            }
            stop = true
        }
        return result
    }
}

/// Serializes use of the per-page engine (FilterEngineStore), which is not
/// safe for concurrent lookups.
public final class WebExtensionGate: @unchecked Sendable {
    public static let shared = WebExtensionGate()
    private let lock = NSLock()

    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

func measure<T>(label: String, block: () throws -> T) rethrows -> T {
    let start = DispatchTime.now()
    let result = try block()
    let end = DispatchTime.now()
    let elapsedNanoseconds = end.uptimeNanoseconds - start.uptimeNanoseconds
    let elapsedMilliseconds = Double(elapsedNanoseconds) / 1_000_000
    let formattedTime = String(format: "%.3f", elapsedMilliseconds)
    os_log(.debug, "[%{public}@] Elapsed Time: %{public}@ ms", label, formattedTime)

    return result
}
