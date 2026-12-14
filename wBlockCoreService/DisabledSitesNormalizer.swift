import Foundation
internal import WBEngine

public enum DisabledSitesNormalizer {
    public static func normalizedDomain(_ rawDomain: String) -> String? {
        var candidate = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !candidate.isEmpty else { return nil }

        // Accept full URLs by reducing them to their host: strip the scheme,
        // path/query/fragment, credentials, and port.
        if let schemeRange = candidate.range(of: "://") {
            candidate = String(candidate[schemeRange.upperBound...])
        }
        if let separator = candidate.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            candidate = String(candidate[..<separator])
        }
        if let credentialsEnd = candidate.lastIndex(of: "@") {
            candidate = String(candidate[candidate.index(after: credentialsEnd)...])
        }
        if let portStart = candidate.firstIndex(of: ":") {
            candidate = String(candidate[..<portStart])
        }
        // Strip a single trailing ASCII DNS root dot on hostnames ("example.com." -> "example.com").
        if candidate.hasSuffix(".") {
            let withoutDot = String(candidate.dropLast())
            if !isIPv4Address(withoutDot) {
                candidate = withoutDot
            }
        }
        // Every site entry already covers its subdomains, so "*.example.com"
        // means the same as "example.com" (#870).
        if candidate.hasPrefix("*.") {
            candidate.removeFirst(2)
        }
        // Treat "www.example.com" the same as "example.com" when the parent is
        // a registrable domain (avoids turning "www.com" or "www.co.uk" into a TLD).
        if candidate.hasPrefix("www.") {
            let parent = String(candidate.dropFirst(4))
            if WBEngine.registrableDomain(of: parent) != nil {
                candidate = parent
            }
        }

        let range = NSRange(candidate.startIndex..., in: candidate)
        guard isIPv4Address(candidate)
            || hostnameRegex.firstMatch(in: candidate, options: [], range: range) != nil
        else { return nil }

        return candidate
    }

    /// Hostnames, including single-label and .local names on a LAN (#868). The last
    /// label must contain a letter so malformed dotted numbers fall to the IPv4 check.
    /// Compiled once; normalizedDomain runs for every entry whenever site lists are
    /// normalized, and compiling the pattern per call dominated that loop.
    private static let hostnameRegex = try! NSRegularExpression(
        pattern: #"^(?:[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?\.)*(?=[a-z0-9\-]*[a-z])[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?$"#
    )

    /// Zero-allocation fast path matching `hostnameRegex` for already-normalized lowercase ASCII hosts.
    /// Excludes `www.` prefixes so `normalizedDomain` can apply registrable-domain stripping.
    static func isNormalizedASCIIHostname(_ utf8: Substring.UTF8View) -> Bool {
        guard !utf8.isEmpty, !utf8.starts(with: "www.".utf8) else { return false }
        var labelLength = 0
        var lastByte: UInt8 = 0
        var lastLabelHasAlpha = false

        for byte in utf8 {
            if byte == UInt8(ascii: ".") {
                guard labelLength >= 1, lastByte != UInt8(ascii: "-") else { return false }
                labelLength = 0
                lastByte = 0
                lastLabelHasAlpha = false
                continue
            }

            let isLowerAlpha = byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")
            let isDigit = byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
            let isHyphen = byte == UInt8(ascii: "-")
            guard isLowerAlpha || isDigit || isHyphen else { return false }
            if labelLength == 0 && isHyphen { return false }

            labelLength += 1
            guard labelLength <= 63 else { return false }
            if isLowerAlpha { lastLabelHasAlpha = true }
            lastByte = byte
        }

        return labelLength >= 1 && lastByte != UInt8(ascii: "-") && lastLabelHasAlpha
    }

    private static func isIPv4Address(_ candidate: String) -> Bool {
        let octets = candidate.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { octet in
            (1...3).contains(octet.count)
                && octet.allSatisfy(\.isASCII) && octet.allSatisfy(\.isNumber)
                && (octet == "0" || octet.first != "0")
                && Int(octet).map { $0 <= 255 } == true
        }
    }

    public static func normalizedDomains(from rawDomains: [String]) -> [String] {
        Array(Set(rawDomains.compactMap(normalizedDomain))).sorted()
    }

    public static func effectiveFilterDisabledDomains(
        master: [String],
        filterOnly: [String]
    ) -> [String] {
        normalizedDomains(from: master + filterOnly)
    }
}
