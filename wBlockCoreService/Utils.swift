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
        guard stat(path, &info) == 0 else { return nil }
        return Self(info: info)
    }

    static func capture(at url: URL) -> FileStamp? {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in
            guard let path else { return Int32(-1) }
            return fstatat(AT_FDCWD, path, &info, 0)
        }) == 0 else { return nil }
        return Self(info: info)
    }

    init(info: stat) {
        self.device = info.st_dev
        self.inode = UInt64(info.st_ino)
        self.size = Int64(info.st_size)
        self.mtimeSec = info.st_mtimespec.tv_sec
        self.mtimeNsec = info.st_mtimespec.tv_nsec
        self.ctimeSec = info.st_ctimespec.tv_sec
        self.ctimeNsec = info.st_ctimespec.tv_nsec
    }

    /// True when two stamps refer to the same file content (allowing metadata-only
    /// ctime bumps such as APFS's first `fclonefileat` marking extents copy-on-write).
    func matchesContent(of other: FileStamp) -> Bool {
        device == other.device && inode == other.inode && size == other.size
            && mtimeSec == other.mtimeSec && mtimeNsec == other.mtimeNsec
    }
}

/// SHA-256 digests as lowercase hex, the form every cache fingerprint is stored in.
public enum DigestSupport {
    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }
}

public enum FilterListMetadataParser {
    private static let titleRegex = headerRegex("Title")
    private static let descriptionRegex = headerRegex("Description")
    private static let versionRegex = headerRegex("(?:version|last modified|updated)")

    /// Adblock headers start with "!". Hosts-style lists use "#", where prose
    /// comments are common, so those need the colon to count as a field.
    private static func headerRegex(_ key: String) -> NSRegularExpression {
        try! NSRegularExpression(
            pattern: "^(?:!\\s*\(key)\\s*:?|#\\s*\(key)\\s*:)\\s*(.*)$",
            options: [.caseInsensitive]
        )
    }

    public static func parse(
        from content: String,
        maxLines: Int? = nil
    ) -> (title: String?, description: String?, version: String?) {
        var title: String?
        var description: String?
        var version: String?
        var scannedLines = 0

        for line in RuleText.lines(content, limit: maxLines ?? .max) {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)

            if title == nil {
                title = firstCapturedGroup(in: trimmedLine, regex: titleRegex)
                    .map(\.removingEmoji).flatMap { $0.isEmpty ? nil : $0 }
            }
            if description == nil {
                description = firstCapturedGroup(in: trimmedLine, regex: descriptionRegex)
            }
            if version == nil {
                version = firstCapturedGroup(in: trimmedLine, regex: versionRegex)
            }

            if title != nil, description != nil, version != nil {
                break
            }

            scannedLines += 1
            if let maxLines, scannedLines >= maxLines {
                break
            }
        }

        return (title: title, description: description, version: version)
    }

    private static func firstCapturedGroup(
        in line: String,
        regex: NSRegularExpression
    ) -> String? {
        let range = NSRange(location: 0, length: line.utf16.count)
        guard
            let match = regex.firstMatch(in: line, options: [], range: range),
            match.numberOfRanges > 1,
            let valueRange = Range(match.range(at: 1), in: line)
        else {
            return nil
        }
        let value = String(line[valueRange]).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}

public enum NetworkRequestFactory {
    public static func makeConditionalRequest(
        url: URL,
        etag: String? = nil,
        lastModified: String? = nil,
        cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData,
        timeout: TimeInterval = 30
    ) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: cachePolicy, timeoutInterval: timeout)
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified, !lastModified.isEmpty {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        return request
    }

}

public enum FilterDirectivePolicy {
    private static let preservedDirectiveNames: Set<Substring> = [
        "include",
        "if",
        "else",
        "endif",
        "safari_cb_affinity",
    ]

    public static func shouldStripUnsupportedDirective(_ trimmedLine: String) -> Bool {
        shouldStripUnsupportedDirective(trimmedLine[...])
    }

    static func shouldStripUnsupportedDirective(_ trimmedLine: Substring) -> Bool {
        guard let directiveName = preprocessorDirectiveName(in: trimmedLine) else { return false }

        return !preservedDirectiveNames.contains(directiveName)
    }

    private static func preprocessorDirectiveName(in trimmedLine: Substring) -> Substring? {
        let utf8 = trimmedLine.utf8
        guard utf8.starts(with: "!#".utf8) else { return nil }

        var index = utf8.index(utf8.startIndex, offsetBy: 2)
        guard index < trimmedLine.endIndex, trimmedLine[index].isLetter else { return nil }

        let nameStart = index
        while index < trimmedLine.endIndex, isDirectiveNameCharacter(trimmedLine[index]) {
            index = trimmedLine.index(after: index)
        }

        return trimmedLine[nameStart..<index]
    }

    private static func isDirectiveNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == "-"
    }
}

public enum FilterListContentProcessing {
    public static func parseMetadata(
        from content: String,
        maxLines: Int = 120,
        sanitize: Bool = false
    ) -> (title: String?, description: String?, version: String?) {
        let rawMetadata = FilterListMetadataParser.parse(from: content, maxLines: maxLines)

        let title = rawMetadata.title.map { value in
            let rewritten = value.replacingOccurrences(of: "/", with: " & ")
            return sanitize ? Self.sanitizeMetadata(rewritten) : rewritten
        }
        let description = rawMetadata.description.map { value in
            let rewritten = value.replacingOccurrences(of: "/", with: " & ")
            return sanitize ? Self.sanitizeMetadata(rewritten) : rewritten
        }
        let normalizedVersion = sanitize
            ? rawMetadata.version.map { Self.sanitizeMetadata($0) }
            : rawMetadata.version

        let version: String?
        if let normalizedVersion,
            normalizedVersion.contains("%"),
            (normalizedVersion.lowercased().contains("timestamp")
                || normalizedVersion.lowercased().contains("date"))
        {
            version = nil
        } else {
            version = normalizedVersion
        }

        return (title: title, description: description, version: version)
    }

    /// Drops unsupported `!#` directives and rewrites hosts-file entries
    /// (`0.0.0.0 ads.example`) and the lines of domain-only lists
    /// (`ads.example`) as `||ads.example^` rules.
    public static func normalizedContent(
        from content: String,
        onStrip: ((String) -> Void)? = nil
    ) -> String {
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
                ruleCount += hosts.count
                for host in hosts {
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

    /// The hostnames of a hosts-file line, or nil when the line is not one.
    /// Loopback names such as `localhost` map to an empty list.
    public static func hostsEntryHosts(_ trimmedLine: String) -> [String]? {
        hostsEntryHosts(trimmedLine[...])
    }

    static func hostsEntryHosts(_ trimmedLine: Substring) -> [String]? {
        // An address, then whitespace before the first name.
        let utf8 = trimmedLine.utf8
        guard let first = utf8.first,
              (first >= 0x30 && first <= 0x3A) || ((first | 0x20) >= 0x61 && (first | 0x20) <= 0x66),
              utf8.contains(where: { $0 == 0x20 || $0 == 0x09 || $0 >= 0x80 })
        else { return nil }
        let entry = utf8.firstIndex(of: UInt8(ascii: "#")).map { trimmedLine[..<$0] } ?? trimmedLine
        let fields = entry.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2, isHostsAddress(fields[0]) else { return nil }
        let names = fields.dropFirst()
        guard names.allSatisfy({ !$0.utf8.contains(UInt8(ascii: "/")) && !$0.utf8.contains(UInt8(ascii: "$")) }) else { return nil }
        var hosts: [String] = []
        hosts.reserveCapacity(names.count)
        for name in names where isHostsHostname(name.utf8) {
            let lower = RuleText.lowercased(name)
            if !loopbackHostnames.contains(lower) {
                hosts.append(lower)
            }
        }
        return hosts
    }

    public static func localDataForComparison(filter: FilterList, containerURL: URL) -> Data? {
        guard let localURL = ContentBlockerIncrementalCache.existingLocalFileURL(
            for: filter,
            containerURL: containerURL
        ) else {
            return nil
        }
        return try? Data(contentsOf: localURL)
    }

    public static func sanitizeMetadata(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        var sanitized = text
        for (regex, replacement) in sanitizationRegexes {
            let range = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
            sanitized = regex.stringByReplacingMatches(
                in: sanitized,
                options: [],
                range: range,
                withTemplate: replacement
            )
        }
        return sanitized
    }

    private static let sanitizationRegexes: [(regex: NSRegularExpression, replacement: String)] = {
        let patterns: [(pattern: String, replacement: String)] = [
            ("malicious", "suspicious"),
            ("malware", "unwanted software"),
            ("spyware", "tracking software"),
            ("harmful", "unwanted"),
            ("dangerous", "risky"),
        ]
        return patterns.compactMap { pattern, replacement in
            guard
                let regex = try? NSRegularExpression(
                    pattern: "\\b\(pattern)\\b",
                    options: [.caseInsensitive]
                )
            else { return nil }
            return (regex, replacement)
        }
    }()
}

public enum ContentBlockerIncrementalCache {
    // Bump when signature inputs/schema change so stale per-target signatures
    // do not suppress needed rebuilds.
    private static let inputSignatureSchemaVersion = "13"

    private struct State: Codable {
        var inputSignature: String
        var updatedAt: Int64
    }

    /// Keep rule order within each list intact. Target assignment and file
    /// fingerprints are stable, while callers pass the explicit compile order
    /// when output order matters.
    public static func canonicalFilterOrder(_ filters: [FilterList]) -> [FilterList] {
        filters.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// - Parameters:
    ///   - filters: Lists assigned to this target.
    ///   - affinityContributors: Lists assigned elsewhere whose
    ///     `!#safari_cb_affinity` blocks are replicated into this target. They
    ///     are part of the input, so they are part of the signature (#679).
    public static func computeInputSignature(
        filters: [FilterList],
        affinityContributors: [FilterList] = [],
        groupIdentifier: String,
        extraRulesText: String? = nil,
        cosmeticSites: CosmeticFilteringPreference.Sites = .all,
        compileOrder: [FilterList] = [],
        containerURL explicitContainerURL: URL? = nil
    ) -> String? {
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            return nil
        }

        var canonical = "schema=\(inputSignatureSchemaVersion)\ncompiler=\(SafariVersionDetection.compilerIdentity)\ncount=\(filters.count)\n"
        canonical.append("jsonBudget=\(ContentBlockerService.safariContentBlockerJSONSizeLimit)\n")
        canonical.reserveCapacity((filters.count + affinityContributors.count) * 64)

        for filter in canonicalFilterOrder(filters) {
            let fileMarker = localFileFingerprint(for: filter, containerURL: containerURL)
            canonical.append("\(filter.id.uuidString)|\(fileMarker)|\(filter.isTrustedSource)|\(siteScopeMarker(for: filter))\n")
        }
        if !affinityContributors.isEmpty {
            canonical.append("affinity=\(affinityContributors.count)\n")
            for filter in canonicalFilterOrder(affinityContributors) {
                let fileMarker = localFileFingerprint(for: filter, containerURL: containerURL)
                canonical.append("a|\(filter.id.uuidString)|\(fileMarker)|\(filter.isTrustedSource)|\(siteScopeMarker(for: filter))\n")
            }
        }

        if let extraRulesText, !extraRulesText.isEmpty {
            let extraFingerprint = DigestSupport.sha256Hex(extraRulesText)
            canonical.append("extra=\(extraFingerprint)\n")
        } else {
            canonical.append("extra=\n")
        }
        for filter in canonicalFilterOrder(filters + affinityContributors) {
            canonical.append("distribution=\(filter.id.uuidString)|\(filter.sourceRuleCount ?? 0)|\(filter.sourceSizeBytes ?? 0)\n")
        }
        if !compileOrder.isEmpty {
            canonical.append("compileOrder=\(compileOrder.map(\.id.uuidString).joined(separator: ","))\n")
        }
        if let marker = cosmeticSites.cacheMarker {
            canonical.append("cosmetic=\(marker)\n")
        }

        return DigestSupport.sha256Hex(canonical)
    }

    public static func loadInputSignature(
        targetRulesFilename: String,
        groupIdentifier: String,
        containerURL: URL? = nil
    ) -> String? {
        guard
            let url = stateFileURL(
                targetRulesFilename: targetRulesFilename,
                groupIdentifier: groupIdentifier,
                containerURL: containerURL
            ),
            let data = try? Data(contentsOf: url),
            let state = try? JSONDecoder().decode(State.self, from: data)
        else {
            return nil
        }
        return state.inputSignature
    }

    public static func saveInputSignature(
        _ signature: String,
        targetRulesFilename: String,
        groupIdentifier: String,
        containerURL: URL? = nil
    ) {
        guard let url = stateFileURL(
            targetRulesFilename: targetRulesFilename,
            groupIdentifier: groupIdentifier,
            containerURL: containerURL
        ) else {
            return
        }
        if loadInputSignature(
            targetRulesFilename: targetRulesFilename,
            groupIdentifier: groupIdentifier,
            containerURL: containerURL
        ) == signature {
            return
        }

        let state = State(
            inputSignature: signature,
            updatedAt: Int64(Date().timeIntervalSince1970)
        )

        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FilterArtifactStorage.write(data, to: url)
    }

    private static func isReadableRegularFile(at url: URL) -> Bool {
        guard FileManager.default.isReadableFile(atPath: url.path),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true
        else { return false }
        return true
    }

    /// A cache hit is valid only when every artifact needed to reproduce the
    /// target exists. In particular, a missing advanced sidecar must force a
    /// conversion rather than silently dropping advanced rules.
    public static func hasCoherentBaseRulesCache(
        targetRulesFilename: String,
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil
    ) -> Bool {
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else { return false }

        let baseURL = containerURL.appendingPathComponent(baseRulesFilename(for: targetRulesFilename))
        let countURL = containerURL.appendingPathComponent("\(baseURL.lastPathComponent).count")
        let advancedURL = containerURL.appendingPathComponent(baseAdvancedRulesFilename(for: targetRulesFilename))
        let compilerURL = containerURL.appendingPathComponent(baseCompilerFilename(for: targetRulesFilename))
        // The base JSON is parsed once at the call site, which also compares
        // the parsed rule count against the .count sidecar. Here we only check
        // the sidecars and the outer array shape so multi-megabyte JSON and
        // advanced rule files are not deserialized during validation.
        guard let countText = try? String(contentsOf: countURL, encoding: .utf8),
              let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)),
              count >= 0,
              looksLikeJSONArrayFile(at: baseURL),
              isReadableRegularFile(at: advancedURL),
              // Written last, so it also marks the cache complete.
              (try? String(contentsOf: compilerURL, encoding: .utf8)) == SafariVersionDetection.compilerIdentity
        else { return false }
        return true
    }

    /// Cheap structural check: a non-empty file whose first non-whitespace byte is
    /// "[" and last non-whitespace byte is "]". Catches truncated or empty caches
    /// without parsing the whole array.
    private static func looksLikeJSONArrayFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return false }
        let window: UInt64 = 64
        try? handle.seek(toOffset: 0)
        guard let head = try? handle.read(upToCount: Int(min(window, size))),
              let first = head.first(where: { !isJSONWhitespace($0) }),
              first == UInt8(ascii: "[")
        else { return false }
        let tailStart = size > window ? size - window : 0
        try? handle.seek(toOffset: tailStart)
        guard let tail = try? handle.readToEnd(),
              let last = tail.last(where: { !isJSONWhitespace($0) })
        else { return false }
        return last == UInt8(ascii: "]")
    }

    static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }

    public static func loadCachedAdvancedRules(
        targetRulesFilename: String,
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil
    ) -> String? {
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            return nil
        }
        // Only a cache this engine wrote: AdGuard-era advanced rules must not
        // reach the new runtime.
        guard hasCoherentBaseRulesCache(
            targetRulesFilename: targetRulesFilename, groupIdentifier: groupIdentifier, containerURL: containerURL
        ) else { return nil }
        let advancedURL = containerURL.appendingPathComponent(baseAdvancedRulesFilename(for: targetRulesFilename))
        return try? String(contentsOf: advancedURL, encoding: .utf8)
    }

    /// Per-list site scope changes the compiled output without touching
    /// the list file, so they must be part of the signature.
    private static func siteScopeMarker(for filter: FilterList) -> String {
        FilterListSiteExclusion.scopeMarker(excluding: filter.appliedExcludedSites, including: filter.appliedSelectedSites)
    }

    private static func localFileFingerprint(for filter: FilterList, containerURL: URL) -> String {
        let primaryURL = containerURL.appendingPathComponent(localFilename(for: filter))
        if let fingerprint = fileFingerprint(at: primaryURL) {
            return "p|\(fingerprint)"
        }
        return "missing"
    }

    private static func fileFingerprint(at url: URL) -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }

        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modDate = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let modMicros = Int64(modDate * 1_000_000)
        return "\(size)|\(modMicros)"
    }

    private static func stateFileURL(
        targetRulesFilename: String,
        groupIdentifier: String,
        containerURL explicitContainerURL: URL? = nil
    ) -> URL? {
        guard let containerURL = explicitContainerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else {
            return nil
        }
        return containerURL.appendingPathComponent("\(targetRulesFilename).incremental-state.json")
    }

    public static func localFilename(for filter: FilterList) -> String {
        if filter.isCustom {
            return "custom-\(filter.id.uuidString).txt"
        }
        guard isSafeFilenameComponent(filter.name) else {
            // Restored/corrupt non-custom metadata must not turn into a path.
            return "filter-\(filter.id.uuidString).txt"
        }
        return "\(filter.name).txt"
    }

    /// Removes every downloaded source artifact owned by a filter. Missing files
    /// are already a successful cleanup, including files removed concurrently.
    @discardableResult
    public static func removeFilterCacheFiles(
        for filter: FilterList,
        containerURL: URL,
        fileManager: FileManager = .default
    ) throws -> [URL] {
        let filename = localFilename(for: filter)
        let urls = [
            containerURL.appendingPathComponent(filename),
            containerURL.appendingPathComponent("diff-baseline-\(filename)")
        ]

        var firstError: Error?
        for url in urls {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                if (error as NSError).code != NSFileNoSuchFileError && firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
        return urls
    }

    private static func isSafeFilenameComponent(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
    }

    public static func existingLocalFileURL(
        for filter: FilterList,
        containerURL: URL
    ) -> URL? {
        let url = containerURL.appendingPathComponent(localFilename(for: filter))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Returns a legacy name-based cache/baseline path only when the name is a
    /// single safe filename component inside the expected app-group directory.
    /// Current ID-based paths must continue to use `localFilename(for:)`.
    public static func safeLegacyFileURL(
        name: String,
        containerURL: URL,
        prefix: String = ""
    ) -> URL? {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0"),
              name != ".",
              name != ".."
        else { return nil }

        let expectedDirectory = containerURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = containerURL
            .appendingPathComponent("\(prefix)\(name).txt", isDirectory: false)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let expectedPath = expectedDirectory.path.hasSuffix("/")
            ? expectedDirectory.path
            : expectedDirectory.path + "/"
        guard candidate.path.hasPrefix(expectedPath) else { return nil }
        return candidate
    }

    public static func baseRulesFilename(for targetRulesFilename: String) -> String {
        if targetRulesFilename.lowercased().hasSuffix(".json") {
            let stem = targetRulesFilename.dropLast(5)
            return "\(stem).base.json"
        }
        return "\(targetRulesFilename).base"
    }

    /// The compiler identity (SafariVersionDetection.compilerIdentity) that
    /// produced the base cache.
    public static func baseCompilerFilename(for targetRulesFilename: String) -> String {
        "\(baseRulesFilename(for: targetRulesFilename)).compiler"
    }

    public static func baseAdvancedRulesFilename(for targetRulesFilename: String) -> String {
        "\(baseRulesFilename(for: targetRulesFilename)).advanced.txt"
    }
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

    /// Zero-allocation exact or dot-boundary subdomain match against a single domain.
    public static func matches(host: String, domain: String) -> Bool {
        let trimmedHost = RuleText.trimmed(host, newlines: true)
        let trimmedDomain = RuleText.trimmed(domain, newlines: true)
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
        let trimmedHost = RuleText.trimmed(host, newlines: true)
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
