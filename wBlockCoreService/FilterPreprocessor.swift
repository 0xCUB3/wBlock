import Foundation

/// Evaluate conditions before expanding includes so excluded branches never fetch.
public actor FilterPreprocessor {
    private let resolver: IncludeResolver

    public init(urlSession: URLSession? = nil, onFetchError: IncludeResolver.FetchErrorHandler? = nil) {
        self.resolver = IncludeResolver(urlSession: urlSession, onFetchError: onFetchError)
    }

    public func preprocess(content: String, listURL: URL) async -> String {
        await preprocessIfNeeded(content: content, listURL: listURL) ?? content
    }

    /// Nil means the caller can reuse the original bytes, count and digest.
    func preprocessIfNeeded(content: String, listURL: URL) async -> String? {
        if let chunks = Self.conditionalChunks(content) {
            return chunks.isEmpty ? nil : ConditionalEvaluator.evaluate(lines: chunks).joined(separator: "\n")
        }

        let evaluated = ConditionalEvaluator.evaluate(content)
        let expanded = await resolver.expandIncludes(
            in: evaluated,
            baseURL: listURL.deletingLastPathComponent(),
            visited: [IncludeResolver.visitKey(for: listURL)],
            depth: 0
        )
        return expanded.joined(separator: "\n")
    }

    /// Plain LF lists already passed the download limits. Only apply the
    /// expansion budget when processing directives. Removing conditionals can only
    /// shrink the result. Group consecutive ordinary lines into one string
    /// so the evaluator only has to visit directives and the runs between.
    /// Includes and other line endings still need the full expansion path.
    private static func conditionalChunks(_ content: String) -> [String]? {
        var text = content
        return text.withUTF8 { bytes in
            var chunks: [String] = []
            var runStart = 0
            var lineStart = 0
            var lineBreaks = 0
            var atLineStart = true
            for index in bytes.indices {
                let byte = bytes[index]
                if atLineStart {
                    if byte == 0x20 || byte == 0x09 { continue }
                    if byte >= 0x80 {
                        // Only leading Unicode whitespace can hide a directive.
                        let start = content.utf8.index(content.startIndex, offsetBy: index)
                        if CharacterSet.whitespacesAndNewlines.contains(content.unicodeScalars[start]) { return nil }
                    }
                    if byte == 0x25, bytes[index...].starts(with: "%include ".utf8) { return nil }
                    if byte == 0x21, bytes[index...].starts(with: "!#".utf8) {
                        let tail = bytes[index...]
                        if tail.starts(with: "!#include".utf8) { return nil }
                        if tail.starts(with: "!#if".utf8) || tail.starts(with: "!#else".utf8)
                            || tail.starts(with: "!#endif".utf8) {
                            guard bytes.count < IncludeResolver.maxExpandedBytes,
                                  lineBreaks < IncludeResolver.maxExpandedLines else { return nil }
                            if runStart < lineStart {
                                chunks.append(String(decoding: bytes[runStart..<(lineStart - 1)], as: UTF8.self))
                            }
                            let end = tail.firstIndex(of: 0x0A) ?? bytes.count
                            chunks.append(String(decoding: bytes[lineStart..<end], as: UTF8.self))
                            runStart = end + 1
                        }
                    }
                    atLineStart = false
                }
                switch byte {
                case 0x0A:
                    lineBreaks += 1
                    if !chunks.isEmpty && lineBreaks >= IncludeResolver.maxExpandedLines { return nil }
                    lineStart = index + 1
                    atLineStart = true
                case 0x0B...0x0D:
                    return nil
                case 0xC2 where index + 1 < bytes.count && bytes[index + 1] == 0x85:
                    return nil
                case 0xE2 where index + 2 < bytes.count && bytes[index + 1] == 0x80:
                    if bytes[index + 2] == 0xA8 || bytes[index + 2] == 0xA9 { return nil }
                default:
                    break
                }
            }
            if chunks.isEmpty { return [] }
            if runStart <= bytes.count {
                chunks.append(String(decoding: bytes[runStart...], as: UTF8.self))
            }
            return chunks
        }
    }
}
