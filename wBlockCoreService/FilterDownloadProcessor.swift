import Foundation

/// A list too big to convert. The engine needs about 1.4 GB per million
/// rules, so a 40-million-rule list got the app killed, and Safari holds
/// 150,000 rules per blocker anyway. Refused before decoding when the body
/// alone is too big, so the download can't exhaust memory either.
public struct FilterListTooLargeError: Error, Equatable {
    public static let maxBytes = 64 << 20
    public static let maxRules = 1_000_000
    /// Total lines (including comments/blank lines) allowed before preprocessing splits the list.
    public static let maxLines = 2 * maxRules
    /// Rules all selected lists may add up to before Apply refuses, well
    /// past real setups and short of what the device's memory can't hold.
    #if os(iOS)
    public static let maxApplyRules = 2_000_000
    #else
    public static let maxApplyRules = 4_000_000
    #endif
    /// Nil when the body was refused by size before its rules were counted.
    public let ruleCount: Int?
}

public enum FilterDownloadProcessor {
    /// Caps distinct unsupported `!#` directives remembered for logging so dedup stays O(1) per line.
    public static let maxReportedStrippedDirectives = 32
    /// Total budget for expanding all `!#include` directives of one list (below Apply's 60 s lease wait).
    private static let includeExpansionTimeout: TimeInterval = IncludeResolver.maxExpansionDuration
    private actor IncludeFailureTracker {
        private(set) var failed = false

        func markFailed() {
            failed = true
        }
    }

    private enum ProcessingError: Error, LocalizedError {
        case invalidContent
        case decodingFailed
        case publicationFailed(underlying: Error)

        var errorDescription: String? {
            switch self {
            case .invalidContent:
                return "Downloaded content is not a valid filter list"
            case .decodingFailed:
                return "Downloaded filter list could not be decoded"
            case .publicationFailed(let underlying):
                return "Failed to publish filter: \(LogErrorDescriber.describe(underlying))"
            }
        }
    }

    /// A list after normalization and include expansion, ready to stage.
    private struct ExpandedSource {
        var data: Data
        var filter: FilterList
        let strippedDirectives: [String]
        /// The raw body for uBO-style delta updates. Nil for lists without `! Diff-Path:`.
        let baselineData: Data?
        /// Only needed when the published bytes differ from the normalized input.
        let unexpandedDigest: String?
    }

    public static func processAndPublish(
        data: Data,
        sourceURL: URL,
        filter: FilterList,
        containerURL: URL,
        etag: String?,
        lastModified: String?,
        urlSession: URLSession,
        onIncludeFetchError: IncludeResolver.FetchErrorHandler? = nil
    ) async throws -> (filter: FilterList, strippedDirectives: [String]) {
        var expanded = try await expandSource(
            data: data, sourceURL: sourceURL, filter: filter,
            urlSession: urlSession, onIncludeFetchError: onIncludeFetchError)
        expanded.filter.etag = etag
        expanded.filter.serverLastModified = lastModified

        let uuid = filter.id.uuidString
        let filename = ContentBlockerIncrementalCache.localFilename(for: filter)
        let fileURL = containerURL.appendingPathComponent(filename)
        let baselineURL = FilterListFetchChain.diffBaselineURL(for: filter, containerURL: containerURL)
        let stagedFileURL = containerURL.appendingPathComponent(
            ".pending-filter-\(uuid)-\(UUID().uuidString).txt",
            isDirectory: false
        )
        // Runs on every exit that does not publish. After a successful publish the
        // staged file has been moved into place, so this is a no-op.
        defer { try? FileManager.default.removeItem(at: stagedFileURL) }
        if filter.isCustom {
            try expanded.data.write(to: stagedFileURL, options: .atomic)
        } else {
            try FilterArtifactStorage.write(expanded.data, to: stagedFileURL)
        }
        let sourceSHA256 = FilterUpdateResponseClassifier.sha256Hex(expanded.data)
        // The staged copy is on disk, so drop the in-memory body before publishing.
        expanded.data = Data()

        let updatedFilter = expanded.filter
        let baselineData = expanded.baselineData
        let normalizedDigest = expanded.unexpandedDigest ?? sourceSHA256
        let strippedDirectives = expanded.strippedDirectives
        let revisionStoreURL = containerURL.appendingPathComponent(
            PendingFilterUpdateRevisions.filename,
            isDirectory: false
        )
        do {
            try PendingFilterUpdateRevisions.markDownloadedThrowing(
                filterID: uuid,
                etag: etag,
                lastModified: lastModified,
                version: updatedFilter.version.isEmpty ? nil : updatedFilter.version,
                sourceSHA256: sourceSHA256,
                sourceFilename: filename,
                stagedFilename: stagedFileURL.lastPathComponent,
                storeURL: revisionStoreURL,
                publish: {
                    // Clear stale delta state before exposing a new source. If writing
                    // the new baseline later fails, future updates safely use a full fetch.
                    if FileManager.default.fileExists(atPath: baselineURL.path) {
                        do {
                            try FileManager.default.removeItem(at: baselineURL)
                        } catch {
                            try FilterArtifactStorage.write(Data(), to: baselineURL)
                        }
                    }
                    // mmap'd by wbe; replace atomically with POSIX rename(2) in the same
                    // container instead of FileManager.replaceItemAt, which creates a temp
                    // directory that can fail inside App Group containers on iOS.
                    guard rename(stagedFileURL.path, fileURL.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    if !filter.isCustom { FilterArtifactStorage.excludeFromBackup(fileURL) }
                    FilterListNormalizedDigest.record(digest: normalizedDigest, for: filter, containerURL: containerURL)
                    if let baselineData {
                        do {
                            try FilterArtifactStorage.write(baselineData, to: baselineURL, sharingBlocksWith: fileURL)
                        } catch {
                            try? FileManager.default.removeItem(at: baselineURL)
                        }
                    }
                }
            )
        } catch {
            throw ProcessingError.publicationFailed(underlying: error)
        }

        return (filter: updatedFilter, strippedDirectives: strippedDirectives)
    }

    /// Decodes, normalizes, and expands includes. The raw and normalized copies
    /// are released as soon as the expanded body exists.
    private static func expandSource(
        data: Data,
        sourceURL: URL,
        filter: FilterList,
        urlSession: URLSession,
        onIncludeFetchError: IncludeResolver.FetchErrorHandler?
    ) async throws -> ExpandedSource {
        guard data.count <= FilterListTooLargeError.maxBytes else {
            throw FilterListTooLargeError(ruleCount: nil)
        }
        guard FilterUpdateResponseClassifier.looksLikeFilterListData(data) else {
            throw ProcessingError.decodingFailed
        }
        let normalized = try normalize(data)
        guard normalized.rawCount <= FilterListTooLargeError.maxRules else {
            throw FilterListTooLargeError(ruleCount: normalized.rawCount)
        }
        var lineCount = 0
        RuleText.forEachLine(
            normalized.content, emptyLines: .keptPerScalar, limit: FilterListTooLargeError.maxLines + 1
        ) { _ in lineCount += 1 }
        guard lineCount <= FilterListTooLargeError.maxLines else {
            throw FilterListTooLargeError(ruleCount: nil)
        }

        let expansion: String?
        if filter.isOptimizedBuiltin {
            expansion = nil
        } else {
            let includeFailureTracker = IncludeFailureTracker()
            let preprocessor = FilterPreprocessor(
                urlSession: urlSession,
                onFetchError: { url, statusCode in
                    await includeFailureTracker.markFailed()
                    await onIncludeFetchError?(url, statusCode)
                }
            )
            let contentToExpand = normalized.content
            expansion = try await withIncludeDeadline {
                await preprocessor.preprocessIfNeeded(
                    content: contentToExpand,
                    listURL: sourceURL
                )
            }
            try Task.checkCancellation()
            guard !(await includeFailureTracker.failed) else {
                throw ProcessingError.invalidContent
            }
        }

        try Task.checkCancellation()
        let finalContent = expansion ?? normalized.content
        guard FilterListContentValidator.appearsToBeFilterList(finalContent),
              let finalData = finalContent.data(using: .utf8) else {
            throw ProcessingError.invalidContent
        }
        guard finalData.count <= FilterListTooLargeError.maxBytes else {
            throw FilterListTooLargeError(ruleCount: nil)
        }

        let metadata = FilterListContentProcessing.parseMetadata(
            from: finalContent,
            sanitize: true
        )
        let expandedRuleCount = expansion.map(FilterList.countRules(in:)) ?? normalized.rawCount
        guard expandedRuleCount <= FilterListTooLargeError.maxRules else {
            throw FilterListTooLargeError(ruleCount: expandedRuleCount)
        }
        var updatedFilter = FilterListRemoteMetadataPolicy.applying(
            title: metadata.title,
            description: metadata.description,
            version: metadata.version,
            to: filter
        )
        updatedFilter.sourceRuleCount = expandedRuleCount
        updatedFilter.sourceSizeBytes = finalData.count
        updatedFilter.rawSourceRuleCount = normalized.rawCount
        updatedFilter.lastUpdated = Date()
        return ExpandedSource(
            data: finalData,
            filter: updatedFilter,
            strippedDirectives: normalized.strippedDirectives,
            // Stored as the raw body, so the delta baseline keeps the exact input bytes.
            baselineData: normalized.hasDiffMetadata ? data : nil,
            unexpandedDigest: expansion == nil ? nil : DigestSupport.sha256Hex(normalized.content)
        )
    }

    private static func withIncludeDeadline<T: Sendable>(
        _ expand: @escaping @Sendable () async -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { await expand() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(includeExpansionTimeout * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let result = first else {
                throw URLError(.timedOut)
            }
            return result
        }
    }

    private static func normalize(
        _ data: Data
    ) throws -> (content: String, rawCount: Int, strippedDirectives: [String], hasDiffMetadata: Bool) {
        guard let rawContent = String(data: data, encoding: .utf8) else {
            throw ProcessingError.decodingFailed
        }
        var strippedDirectives: [String] = []
        let (content, rawCount) = FilterListContentProcessing.normalize(from: rawContent) {
            guard strippedDirectives.count < Self.maxReportedStrippedDirectives,
                  !strippedDirectives.contains($0) else { return }
            strippedDirectives.append($0)
        }
        return (
            content: content,
            rawCount: rawCount,
            strippedDirectives: strippedDirectives,
            hasDiffMetadata: FilterDiffUpdater.parseMetadata(from: rawContent) != nil
        )
    }
}
