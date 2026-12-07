//
//  AdGuardSyntaxHighlighter.swift
//  wBlock
//

import Foundation

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

struct AdGuardSyntaxHighlighter {

    // MARK: - Platform typealiases

    #if canImport(AppKit)
    typealias PlatformColor = NSColor
    typealias PlatformFont = NSFont
    #elseif canImport(UIKit)
    typealias PlatformColor = UIColor
    typealias PlatformFont = UIFont
    #endif

    // MARK: - Theme

    struct Theme {
        let comment: PlatformColor
        let sectionHeader: PlatformColor
        let elementHiding: PlatformColor
        let urlBlocking: PlatformColor
        let exception: PlatformColor
        let modifier: PlatformColor
        let extendedCSS: PlatformColor
        let scriptlet: PlatformColor
        let htmlFiltering: PlatformColor
        let regexPattern: PlatformColor
        let defaultText: PlatformColor

        /// Custom amber for HTML filtering rules (systemYellow has poor contrast on light backgrounds)
        private static let amberColor = PlatformColor(red: 0.8, green: 0.6, blue: 0.0, alpha: 1.0)

        static var `default`: Theme {
            #if canImport(AppKit)
            return Theme(
                comment: NSColor.secondaryLabelColor,
                sectionHeader: NSColor.secondaryLabelColor,
                elementHiding: NSColor.systemPurple,
                urlBlocking: NSColor.systemBlue,
                exception: NSColor.systemGreen,
                modifier: NSColor.systemOrange,
                extendedCSS: NSColor.systemTeal,
                scriptlet: NSColor.systemPink,
                htmlFiltering: amberColor,
                regexPattern: NSColor.systemCyan,
                defaultText: NSColor.labelColor
            )
            #else
            return Theme(
                comment: UIColor.secondaryLabel,
                sectionHeader: UIColor.secondaryLabel,
                elementHiding: UIColor.systemPurple,
                urlBlocking: UIColor.systemBlue,
                exception: UIColor.systemGreen,
                modifier: UIColor.systemOrange,
                extendedCSS: UIColor.systemTeal,
                scriptlet: UIColor.systemPink,
                htmlFiltering: amberColor,
                regexPattern: UIColor.systemCyan,
                defaultText: UIColor.label
            )
            #endif
        }
    }

    /// Semantic token categories used by `tokenize(_:)`.
    ///
    /// Each `TokenType` maps deterministically to a highlight `Theme` color (`.plain`
    /// maps to `defaultText`). `SyntaxHighlightingTextView` and `tokenize(_:)` share
    /// these categories so tests can assert against a stable vocabulary independent of
    /// the attributed-string run layout.
    enum TokenType: String, Equatable {
        case plain
        case comment
        case sectionHeader
        case elementHiding
        case urlBlocking
        case exception
        case modifier
        case extendedCSS
        case scriptlet
        case htmlFiltering
        case regexPattern
    }

    // MARK: - Rule patterns

    private static let sectionHeaderRegex = compileRegex(#"^\[.+\]\s*$"#)
    private static let scriptletRegex = compileRegex(#"^.+?#%#"#)
    private static let htmlFilteringRegex = compileRegex(#"^.+?\$\$"#)
    private static let elementHidingRegex = compileRegex(#"(##|#@#|#\?#|#\$#)"#)
    private static let modifierRegex = compileRegex(#"\$(~?[\w-]+(?:=[^,\s]*)?(?:,~?[\w-]+(?:=[^,\s]*)?)*)$"#)
    private static let extendedCSSRegex = compileRegex(#":(has|contains|matches-css|matches-attr|matches-property|if|if-not|nth-ancestor|upward|xpath|remove|remove-attr|remove-class|not)\("#)
    private static let regexPatternRegex = compileRegex(#"^/.*/$"#)

    private static func compileRegex(_ pattern: String) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern)
    }

    private struct LineFlags: OptionSet {
        let rawValue: UInt8
        static let hash = LineFlags(rawValue: 1 << 0)
        static let dollar = LineFlags(rawValue: 1 << 1)
        static let colon = LineFlags(rawValue: 1 << 2)
        static let openParen = LineFlags(rawValue: 1 << 3)
        static let scriptlet = LineFlags(rawValue: 1 << 4)
        static let html = LineFlags(rawValue: 1 << 5)
    }

    private let theme: Theme
    let baseFont: PlatformFont
    let italicFont: PlatformFont
    private let defaultAttributes: [NSAttributedString.Key: Any]

    // MARK: - Init

    init(theme: Theme = .default, fontSize: CGFloat = 13) {
        self.theme = theme

        #if canImport(AppKit)
        self.baseFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        self.italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        #else
        self.baseFont = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        if let descriptor = baseFont.fontDescriptor.withSymbolicTraits(.traitItalic) {
            self.italicFont = UIFont(descriptor: descriptor, size: fontSize)
        } else {
            self.italicFont = baseFont
        }
        #endif

        self.defaultAttributes = [
            .foregroundColor: theme.defaultText,
            .font: baseFont
        ]
    }

    // MARK: - Highlight

    func highlight(_ text: String) -> NSAttributedString {
        guard !text.isEmpty else { return NSAttributedString() }

        let result = NSMutableAttributedString(string: text, attributes: defaultAttributes)
        // Use the NSString-backed backing string for NSRegularExpression so repeated
        // subrange matching avoids re-bridging native Swift String storage per call.
        let regexText = result.string

        result.beginEditing()
        defer { result.endEditing() }

        Self.forEachLine(in: text) { bytes, start, end, lineRange, _ in
            guard lineRange.length > 0 else { return }
            if let token = Self.leadingFullLineToken(bytes: bytes, start: start, end: end, in: regexText, lineRange: lineRange) {
                result.addAttribute(.foregroundColor, value: color(for: token), range: lineRange)
                if token == .sectionHeader {
                    result.addAttribute(.font, value: italicFont, range: lineRange)
                }
                return
            }
            let flags = Self.scanFlags(bytes, start: start, end: end)
            if let token = Self.flaggedFullLineToken(flags: flags, in: regexText, lineRange: lineRange) {
                result.addAttribute(.foregroundColor, value: color(for: token), range: lineRange)
                return
            }
            Self.forEachInlineMatch(bytes: bytes, start: start, end: end, flags: flags, in: regexText, lineRange: lineRange) { token, range in
                result.addAttribute(.foregroundColor, value: color(for: token), range: range)
            }
        }

        return result
    }

    /// Tokenizes `text` into ordered `(TokenType, substring)` pairs covering every
    /// character (line breaks included). Suitable for unit testing the classifier
    /// without round-tripping through an `NSAttributedString`. The visible output
    /// of `highlight(_:)` is produced from the same per-line classification, so the
    /// two are guaranteed to agree.
    ///
    /// Each input line is classified as follows:
    /// 1. If a full-line pattern matches, the whole line gets that pattern's type.
    /// 2. Otherwise every character starts as `.plain`, then each inline pattern
    ///    overwrites the types of its matched ranges in declaration order (later
    ///    patterns win on overlap), reproducing the prior overlay coloring.
    /// Consecutive equal-type characters are merged into one token.
    func tokenize(_ text: String) -> [(token: TokenType, str: String)] {
        let nsText = text as NSString
        var result: [(token: TokenType, str: String)] = []

        Self.forEachLine(in: text) { bytes, start, end, lineRange, hasTrailingNewline in
            if lineRange.length > 0 {
                appendTokens(bytes: bytes, start: start, end: end, in: text, nsText: nsText, lineRange: lineRange, to: &result)
            }
            if hasTrailingNewline {
                result.append((.plain, "\n"))
            }
        }
        return result
    }

    // MARK: - Internals

    private func appendTokens(
        bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        in text: String,
        nsText: NSString,
        lineRange: NSRange,
        to result: inout [(token: TokenType, str: String)]
    ) {
        if let fullToken = Self.leadingFullLineToken(bytes: bytes, start: start, end: end, in: text, lineRange: lineRange) {
            result.append((fullToken, nsText.substring(with: lineRange)))
            return
        }
        let flags = Self.scanFlags(bytes, start: start, end: end)
        if let fullToken = Self.flaggedFullLineToken(flags: flags, in: text, lineRange: lineRange) {
            result.append((fullToken, nsText.substring(with: lineRange)))
            return
        }

        let length = lineRange.length
        var classes: [TokenType]?
        Self.forEachInlineMatch(bytes: bytes, start: start, end: end, flags: flags, in: text, lineRange: lineRange) { token, range in
            let relStart = range.location - lineRange.location
            guard relStart >= 0, relStart + range.length <= length else { return }
            if classes == nil {
                classes = Array(repeating: .plain, count: length)
            }
            for i in relStart..<(relStart + range.length) {
                classes![i] = token
            }
        }

        guard let classes else {
            result.append((.plain, nsText.substring(with: lineRange)))
            return
        }

        var i = 0
        while i < length {
            let t = classes[i]
            var j = i + 1
            while j < length, classes[j] == t { j += 1 }
            result.append((t, nsText.substring(with: NSRange(location: lineRange.location + i, length: j - i))))
            i = j
        }
    }

    private static func forEachLine(
        in text: String,
        _ body: (UnsafeBufferPointer<UInt8>, Int, Int, NSRange, Bool) -> Void
    ) {
        var copy = text
        copy.withUTF8 { bytes in
            var start = 0
            var utf16Offset = 0
            var index = 0
            let count = bytes.count
            while index <= count {
                if index == count || bytes[index] == 0x0A {
                    let utf16Length = start < index ? utf16Count(bytes, start: start, end: index) : 0
                    let lineRange = NSRange(location: utf16Offset, length: utf16Length)
                    body(bytes, start, index, lineRange, index < count)
                    utf16Offset += utf16Length + 1
                    start = index + 1
                }
                index += 1
            }
        }
    }

    private static func utf16Count(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Int {
        var length = 0
        for i in start..<end {
            let b = bytes[i]
            if (b & 0xC0) != 0x80 {
                length += b >= 0xF0 ? 2 : 1
            }
        }
        return length
    }

    private static func isCommentLine(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> Bool {
        guard start < end else { return false }
        let first = bytes[start]
        if first == UInt8(ascii: "!") { return true }
        guard first == UInt8(ascii: "#") else { return false }
        // A leading `#` NOT immediately followed by a cosmetic-marker character
        // (`@`, `?`, `%`, `$`, or a second `#`) is a comment, mirroring AdGuard's
        // `RuleFactory.isComment`.
        guard start + 1 < end else { return true }
        let second = bytes[start + 1]
        return second != UInt8(ascii: "#")
            && second != UInt8(ascii: "@")
            && second != UInt8(ascii: "?")
            && second != UInt8(ascii: "%")
            && second != UInt8(ascii: "$")
    }

    private static func scanFlags(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> LineFlags {
        var flags: LineFlags = []
        for i in start..<end {
            switch bytes[i] {
            case UInt8(ascii: "#"):
                flags.insert(.hash)
                if !flags.contains(.scriptlet), i > start, i + 2 < end,
                   bytes[i + 1] == UInt8(ascii: "%"), bytes[i + 2] == UInt8(ascii: "#") {
                    flags.insert(.scriptlet)
                }
            case UInt8(ascii: "$"):
                flags.insert(.dollar)
                if !flags.contains(.html), i > start, i + 1 < end, bytes[i + 1] == UInt8(ascii: "$") {
                    flags.insert(.html)
                }
            case UInt8(ascii: ":"):
                flags.insert(.colon)
            case UInt8(ascii: "("):
                flags.insert(.openParen)
            default:
                break
            }
        }
        return flags
    }

    private static func leadingFullLineToken(
        bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        in text: String,
        lineRange: NSRange
    ) -> TokenType? {
        if isCommentLine(bytes, start: start, end: end) {
            return .comment
        }
        if bytes[start] == UInt8(ascii: "["), end - start >= 3,
           sectionHeaderRegex.firstMatch(in: text, options: [], range: lineRange) != nil {
            return .sectionHeader
        }
        return nil
    }

    private static func flaggedFullLineToken(
        flags: LineFlags,
        in text: String,
        lineRange: NSRange
    ) -> TokenType? {
        if flags.contains(.scriptlet),
           scriptletRegex.firstMatch(in: text, options: [], range: lineRange) != nil {
            return .scriptlet
        }
        if flags.contains(.html),
           htmlFilteringRegex.firstMatch(in: text, options: [], range: lineRange) != nil {
            return .htmlFiltering
        }
        return nil
    }

    private static func forEachInlineMatch(
        bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        flags: LineFlags,
        in text: String,
        lineRange: NSRange,
        body: (TokenType, NSRange) -> Void
    ) {
        let count = end - start
        guard count > 0 else { return }
        let first = bytes[start]
        let second: UInt8 = count > 1 ? bytes[start + 1] : 0

        // Inline patterns in declaration order (later patterns win on overlap).
        if first == UInt8(ascii: "@"), second == UInt8(ascii: "@") {
            body(.exception, NSRange(location: lineRange.location, length: 2))
        }
        if flags.contains(.hash) {
            elementHidingRegex.enumerateMatches(in: text, options: [], range: lineRange) { match, _, _ in
                if let range = match?.range, range.location != NSNotFound {
                    body(.elementHiding, range)
                }
            }
        }
        if first == UInt8(ascii: "|"), second == UInt8(ascii: "|") {
            body(.urlBlocking, NSRange(location: lineRange.location, length: 2))
        }
        if flags.contains(.dollar) {
            modifierRegex.enumerateMatches(in: text, options: [], range: lineRange) { match, _, _ in
                if let range = match?.range, range.location != NSNotFound {
                    body(.modifier, range)
                }
            }
        }
        if flags.contains([.colon, .openParen]) {
            extendedCSSRegex.enumerateMatches(in: text, options: [], range: lineRange) { match, _, _ in
                if let range = match?.range, range.location != NSNotFound {
                    body(.extendedCSS, range)
                }
            }
        }
        let last = (count >= 2 && bytes[end - 1] == 0x0D) ? end - 2 : end - 1
        if last > start, first == UInt8(ascii: "/"), bytes[last] == UInt8(ascii: "/"),
           let match = regexPatternRegex.firstMatch(in: text, options: [], range: lineRange),
           match.range.location != NSNotFound {
            body(.regexPattern, match.range)
        }
    }

    func color(for token: TokenType) -> PlatformColor {
        switch token {
        case .plain:            return theme.defaultText
        case .comment:          return theme.comment
        case .sectionHeader:    return theme.sectionHeader
        case .elementHiding:    return theme.elementHiding
        case .urlBlocking:      return theme.urlBlocking
        case .exception:        return theme.exception
        case .modifier:         return theme.modifier
        case .extendedCSS:      return theme.extendedCSS
        case .scriptlet:        return theme.scriptlet
        case .htmlFiltering:    return theme.htmlFiltering
        case .regexPattern:     return theme.regexPattern
        }
    }
}