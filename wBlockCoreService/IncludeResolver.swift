//
//  IncludeResolver.swift
//  wBlockCoreService
//
//  Fetches and recursively expands !#include and %include directives in filter list content.
//
//  Algorithm derived from AdGuard FiltersDownloader resolveInclude + validateUrl
//  (https://github.com/AdguardTeam/FiltersDownloader).
//
//  Key behaviors:
//  - Same-origin restriction: cross-origin includes return [] (PREP-03)
//  - Cycle detection: visited-URL Set<String> passed by value (PREP-04)
//  - Depth limit: maxDepth = 5; deeper chains return [] (PREP-04)
//  - Sub-list conditionals: ConditionalEvaluator.evaluate() runs before recursion (Pitfall 2)
//  - Failure policy: all error paths return [] — degraded-continue, never throw (Phase 5 SC3)
//  - Percent-encoded include paths preserve escaped filename characters.
//

import Foundation

/// Fetches sub-list content for `!#include` and `%include path%` directives and
/// recursively expands them. The second form is the EasyList template syntax
/// (e.g. RuAdList's `advblock.txt`); it takes the same path rules as `!#include`.
///
/// Each include line is resolved relative to the base URL of the containing file.
/// Safety guards:
/// - **Same-origin**: the sub-list URL must share scheme, host, and port with the base URL.
/// - Cycle detection: URL keys preserve case-sensitive paths and queries in a `Set<String>`
///   passed by value; re-visiting a URL in the same chain returns `[]`.
/// - **Depth limit**: chains deeper than `maxDepth` (5) are truncated and return `[]`.
///
/// All error paths (URL construction failure, cross-origin, cycle, HTTP error, decode error)
/// return an empty array — the caller's other lines are preserved (degraded-continue policy).
public actor IncludeResolver {

    /// Called when a sub-list fetch fails. Parameters: the sub-list URL that failed, and the
    /// HTTP status code (`nil` for network errors like timeout or DNS failure).
    public typealias FetchErrorHandler = @Sendable (URL, Int?) async -> Void

    private let urlSession: URLSession
    private let ownsURLSession: Bool
    private let onFetchError: FetchErrorHandler?

    /// Maximum recursion depth for nested `!#include` directives (PREP-04).
    public static let maxDepth = 5
    public static let maxIncludedFileBytes = 10 * 1024 * 1024
    public static let maxExpandedLines = 500_000
    public static let maxExpandedBytes = 50 * 1024 * 1024
    /// Lines an included file may contain before conditionals are evaluated.
    public static let maxSourceLines = 2 * maxExpandedLines
    /// Request and time budget per top-level expansion; drawn on across all depths.
    public static let maxIncludeFetches = 200
    public static let maxExpansionDuration: TimeInterval = 45

    private struct ExpansionResult {
        let lines: [String]
        let bytes: Int
    }

    private final class FetchBudget {
        var remainingFetches = IncludeResolver.maxIncludeFetches
        let deadline = Date().addingTimeInterval(IncludeResolver.maxExpansionDuration)
        var exhaustionReported = false
    }

    // MARK: - Initializer

    /// Creates an `IncludeResolver`.
    ///
    /// - Parameters:
    ///   - urlSession: Custom session for testing. When `nil` (default), a session
    ///     with a 15-second request timeout is created — shorter than the parent list's 30s
    ///     timeout to prevent timeout stacking across 5 recursion levels (Research Pitfall 4).
    ///   - onFetchError: Optional closure invoked when a sub-list fetch fails (HTTP error or
    ///     network error). Receives the failed URL and the HTTP status code (nil for network errors).
    ///     Default `nil` preserves all existing call-sites unchanged (OBSV-01).
    public init(urlSession: URLSession? = nil, onFetchError: FetchErrorHandler? = nil) {
        if let urlSession {
            self.urlSession = urlSession
            self.ownsURLSession = false
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 60
            self.urlSession = URLSession(configuration: config)
            self.ownsURLSession = true
        }
        self.onFetchError = onFetchError
    }

    deinit {
        // Only tear down sessions we created. Callers that inject a shared
        // session keep ownership of its lifetime.
        if ownsURLSession {
            urlSession.invalidateAndCancel()
        }
    }

    // MARK: - Public API

    /// Expands all `!#include` lines found in `lines`, returning the fully expanded result.
    ///
    /// Non-include lines are appended verbatim. This is the primary entry point for
    /// `FilterPreprocessor` (plan 02).
    ///
    /// - Parameters:
    ///   - lines: Lines from the parent filter list (after `ConditionalEvaluator.evaluate`).
    ///   - baseURL: URL of the directory that contains the parent filter list.
    ///   - visited: Normalized URLs already in the current include chain (cycle guard).
    ///   - depth: Current recursion depth (0-based; 0 means called from the top-level list).
    /// - Returns: Lines with all `!#include` directives replaced by their expanded content.
    public func expandIncludes(
        in lines: [String],
        baseURL: URL,
        visited: Set<String>,
        depth: Int
    ) async -> [String] {
        await expandIncludes(
            in: lines,
            baseURL: baseURL,
            sourceURL: baseURL,
            visited: visited,
            depth: depth,
            maximumLines: Self.maxExpandedLines,
            maximumBytes: Self.maxExpandedBytes,
            budget: FetchBudget()
        ).lines
    }

    private func expandIncludes(
        in lines: [String],
        baseURL: URL,
        sourceURL: URL,
        visited: Set<String>,
        depth: Int,
        maximumLines: Int,
        maximumBytes: Int,
        budget: FetchBudget
    ) async -> ExpansionResult {
        var result: [String] = []
        result.reserveCapacity(min(lines.count, maximumLines))
        var resultBytes = 0

        for line in lines {
            guard !Task.isCancelled, result.count < maximumLines, resultBytes < maximumBytes else {
                await onFetchError?(sourceURL, nil)
                return ExpansionResult(lines: [], bytes: 0)
            }
            let trimmed = RuleText.trimmed(line, newlines: true)
            if trimmed.hasPrefix("!#include") || trimmed.hasPrefix("%include "),
               let path = Self.includePath(from: String(trimmed)) {
                let expanded = await resolve(
                    rawPath: path,
                    baseURL: baseURL,
                    visited: visited,
                    depth: depth,
                    maximumLines: maximumLines - result.count,
                    maximumBytes: maximumBytes - resultBytes,
                    budget: budget
                )
                result.append(contentsOf: expanded.lines)
                resultBytes += expanded.bytes
            } else {
                let lineBytes = line.utf8.count + 1
                guard resultBytes + lineBytes <= maximumBytes else {
                    await onFetchError?(sourceURL, nil)
                    return ExpansionResult(lines: [], bytes: 0)
                }
                result.append(line)
                resultBytes += lineBytes
            }
        }
        return ExpansionResult(lines: result, bytes: resultBytes)
    }

    private func resolve(
        rawPath: String,
        baseURL: URL,
        visited: Set<String>,
        depth: Int,
        maximumLines: Int,
        maximumBytes: Int,
        budget: FetchBudget
    ) async -> ExpansionResult {
        guard let subURL = Self.resolveSublistURL(path: rawPath, relativeTo: baseURL),
              Self.isSameOrigin(subURL, as: baseURL) else {
            return ExpansionResult(lines: [], bytes: 0)
        }

        guard depth < Self.maxDepth, maximumLines > 0, maximumBytes > 0 else {
            await onFetchError?(subURL, nil)
            return ExpansionResult(lines: [], bytes: 0)
        }

        let normalizedKey = Self.visitKey(for: subURL)
        guard !visited.contains(normalizedKey) else {
            return ExpansionResult(lines: [], bytes: 0)
        }
        var nextVisited = visited
        nextVisited.insert(normalizedKey)

        guard budget.remainingFetches > 0, Date() < budget.deadline else {
            if !budget.exhaustionReported {
                budget.exhaustionReported = true
                await onFetchError?(subURL, nil)
            }
            return ExpansionResult(lines: [], bytes: 0)
        }
        budget.remainingFetches -= 1

        do {
            let (data, http) = try await FilterListFetchChain.loadBounded(
                URLRequest(url: subURL),
                session: urlSession,
                maxBytes: Self.maxIncludedFileBytes,
                allowRedirect: { Self.allowsRedirect(to: $0, from: baseURL) }
            )
            guard http.statusCode == 200 else {
                await onFetchError?(subURL, http.statusCode)
                return ExpansionResult(lines: [], bytes: 0)
            }
            guard let content = String(data: data, encoding: .utf8),
                  Self.withinSourceLineLimit(content) else {
                await onFetchError?(subURL, http.statusCode)
                return ExpansionResult(lines: [], bytes: 0)
            }

            let evaluated = ConditionalEvaluator.evaluate(content)
            return await expandIncludes(
                in: evaluated,
                baseURL: subURL.deletingLastPathComponent(),
                sourceURL: subURL,
                visited: nextVisited,
                depth: depth + 1,
                maximumLines: maximumLines,
                maximumBytes: maximumBytes,
                budget: budget
            )
        } catch {
            await onFetchError?(subURL, nil)
            return ExpansionResult(lines: [], bytes: 0)
        }
    }

    // MARK: - Path resolution

    /// Returns the include path from an `!#include path` or `%include path%` line,
    /// or `nil` when the line is not an include directive.
    ///
    /// EasyList template aliases such as `%include easylist:foo.txt%` name a
    /// repository the list does not point at, so they are not includes we can fetch.
    public static func includePath(from line: String) -> String? {
        if line.hasPrefix("!#include") {
            return String(line.dropFirst("!#include".count)).trimmingCharacters(in: .whitespaces)
        }
        guard line.hasPrefix("%include "), line.hasSuffix("%") else { return nil }
        let path = line.dropFirst("%include ".count).dropLast().trimmingCharacters(in: .whitespaces)
        guard !path.contains(":") || path.hasPrefix("https://") else { return nil }
        return path
    }

    /// Resolves an `!#include` path against the parent list's directory URL.
    ///
    /// Encode raw spaces and Unicode without decoding existing escapes into URL delimiters.
    public static func resolveSublistURL(path rawPath: String, relativeTo baseURL: URL) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "%#[]"))
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: encoded, relativeTo: baseURL)?.absoluteURL
    }

    static func visitKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    // MARK: - Private helpers

    /// Hosts that serve the same GitHub content; wBlock itself falls back between
    /// them, so a list served from one may include files addressed on the other.
    private static let githubContentHosts: Set<String> = ["raw.githubusercontent.com", "cdn.jsdelivr.net"]

    private static func githubRepositoryRevision(_ url: URL) -> String? {
        let parts = url.path.split(separator: "/").map(String.init)
        if url.host?.lowercased() == "raw.githubusercontent.com" {
            guard parts.count >= 3 else { return nil }
            let ref: String
            if parts[2] == "refs" {
                guard parts.count >= 5, parts[3] == "heads" || parts[3] == "tags" else { return nil }
                ref = parts[4]
            } else { ref = parts[2] }
            return "\(parts[0].lowercased())/\(parts[1].lowercased())@\(ref)"
        }
        guard parts.count >= 3, parts[0] == "gh" else { return nil }
        let repository = parts[2].split(separator: "@", omittingEmptySubsequences: false)
        guard repository.count == 2, !repository[0].isEmpty, !repository[1].isEmpty else { return nil }
        return "\(parts[1].lowercased())/\(repository[0].lowercased())@\(repository[1])"
    }

    /// Cross-host GitHub includes must stay within the same repository and revision.
    ///
    /// Nil host == nil host is treated as same-origin (covers the `file://` edge case).
    /// HTTP and HTTPS origins use their scheme default when no port is specified.
    static func isSameOrigin(_ url: URL, as base: URL) -> Bool {
        // Scheme must be present and equal (case-insensitive)
        guard let urlScheme = url.scheme?.lowercased(),
              let baseScheme = base.scheme?.lowercased(),
              urlScheme == baseScheme else {
            return false
        }

        // Host comparison (lowercased); nil == nil is same-origin
        let urlHost = url.host?.lowercased()
        let baseHost = base.host?.lowercased()
        if let urlHost, let baseHost, urlHost != baseHost,
           Self.githubContentHosts.contains(urlHost), Self.githubContentHosts.contains(baseHost) {
            return urlScheme == "https" && (url.port ?? 443) == 443 && (base.port ?? 443) == 443
                && url.user == nil && base.user == nil
                && githubRepositoryRevision(url) != nil
                && githubRepositoryRevision(url) == githubRepositoryRevision(base)
        }
        guard urlHost == baseHost else {
            return false
        }

        let defaultPort = urlScheme == "https" ? 443 : urlScheme == "http" ? 80 : nil
        guard (url.port ?? defaultPort) == (base.port ?? defaultPort) else {
            return false
        }

        return true
    }

    /// Redirects of an include fetch must stay within the including file's origin,
    /// except plain HTTP -> HTTPS upgrades on the same host (default ports only).
    static func allowsRedirect(to url: URL, from base: URL) -> Bool {
        if isSameOrigin(url, as: base) { return true }
        guard base.scheme?.lowercased() == "http", url.scheme?.lowercased() == "https",
              let baseHost = base.host?.lowercased(), url.host?.lowercased() == baseHost else {
            return false
        }
        return (base.port ?? 80) == 80 && (url.port ?? 443) == 443
    }

    private static func withinSourceLineLimit(_ content: String) -> Bool {
        var lineCount = 0
        RuleText.forEachLine(content, emptyLines: .keptPerScalar, limit: maxSourceLines + 1) { _ in lineCount += 1 }
        return lineCount <= maxSourceLines
    }
}
