import Foundation

public struct FilterListFetchResult: Sendable {
    public let data: Data
    public let response: HTTPURLResponse
    public let sourceURL: URL
    public let servedFallback: Bool

    /// The same fact as `servedFallback`, under the name the response classifier takes.
    public var usedFallbackMirror: Bool { servedFallback }

    public init(data: Data, response: HTTPURLResponse, sourceURL: URL, servedFallback: Bool) {
        self.data = data; self.response = response; self.sourceURL = sourceURL; self.servedFallback = servedFallback
    }
}

/// One update run's uBO patch downloads. Every list in a uAssets release names
/// the same patch file, so each file is fetched once per run, not once per list.
public actor FilterPatchCache {
    private struct PatchDownload {
        let task: Task<(Data, URLResponse), Error>
        /// Callers that joined the download and have not cancelled. The shared
        /// task is cancelled only when the last of them cancels.
        var waiters: Int
    }

    private var downloads: [URL: PatchDownload] = [:]

    public init() {}

    func download(_ url: URL, session: URLSession, timeout: TimeInterval, requirePublicHTTPS: Bool = false) async throws -> (Data, URLResponse) {
        if requirePublicHTTPS, !UserScriptDownloadRedirectDelegate.isPublicHTTPS(url) {
            throw URLError(.unsupportedURL)
        }
        let task: Task<(Data, URLResponse), Error>
        if let existing = downloads[url] {
            downloads[url]?.waiters += 1
            task = existing.task
        } else {
            task = Task {
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
                let (data, response) = try await FilterListFetchChain.loadBounded(
                    request, session: session, maxBytes: FilterListTooLargeError.maxBytes,
                    requirePublicHTTPS: requirePublicHTTPS
                )
                return (data, response as URLResponse)
            }
            downloads[url] = PatchDownload(task: task, waiters: 1)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.release(url) }
        }
    }

    private func release(_ url: URL) {
        guard var entry = downloads[url] else { return }
        entry.waiters -= 1
        guard entry.waiters == 0 else {
            downloads[url] = entry
            return
        }
        entry.task.cancel()
        downloads[url] = nil
    }
}

public enum FilterListFetchChain {
    /// Validators and delta baselines outlive an evicted source file. Neither
    /// can establish "unchanged" until we have a usable local copy again.
    public static func fetchList(
        session: URLSession, filter: FilterList, containerURL: URL?,
        etag: String?, lastModified: String?, timeout: TimeInterval,
        patches: FilterPatchCache, hedgedFallback: Bool = false,
        log: (@Sendable (String) async -> Void)? = nil
    ) async throws -> FilterListFetchResult {
        let baseline = containerURL.flatMap { directory -> URL? in
            guard hasLocalSource(filter, in: directory) else { return nil }
            return diffBaselineURL(for: filter, containerURL: directory)
        }
        return try await fetch(
            session: session, primaryURL: filter.url, fallbackURLs: FilterListURLMirror.fallbackURLs(for: filter.url),
            etag: baseline == nil ? nil : etag, lastModified: baseline == nil ? nil : lastModified,
            timeout: timeout, diffBaselineURL: baseline, patches: patches, hedgedFallback: hedgedFallback, log: log)
    }

    static func hasLocalSource(_ filter: FilterList, in directory: URL) -> Bool {
        let url = directory.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: filter))
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return false }
        return attrs[.type] as? FileAttributeType == .typeRegular && (attrs[.size] as? Int ?? 0) > 0
    }

    /// Raw copy of a list's last full download that advertised `! Diff-Path:`,
    /// which that list's next patch applies to.
    public static func diffBaselineURL(for filter: FilterList, containerURL: URL) -> URL {
        containerURL.appendingPathComponent("diff-baseline-\(ContentBlockerIncrementalCache.localFilename(for: filter))")
    }

    /// Reads `! Expires: <n> days|hours|minutes` (or `6h`, `4d`, `1 day`) from the
    /// header of a list. The result is clamped to 1 hour through 14 days, and nil
    /// when the header has no usable value.
    public static func parseExpiresInterval(from headerPrefix: String) -> TimeInterval? {
        for line in headerPrefix.split(whereSeparator: \.isNewline) {
            let text = line.drop(while: { $0 == "!" || $0 == " " || $0 == "\t" })
            guard text.lowercased().hasPrefix("expires:") else { continue }
            let seconds = FilterDiffExpiresParser.parseSeconds(String(text.dropFirst("expires:".count)))
            return seconds > 0 ? min(max(seconds, 3_600), 14 * 86_400) : nil
        }
        return nil
    }

    /// With `diffBaselineURL` and `patches`, a list that advertised
    /// `! Diff-Path:` is first brought up to date from its uBO patch. A patch
    /// that is not published yet means the list has not changed, reported as a
    /// 304. A patched list is reported as a 200 without validators, since the
    /// server's validators for the new body are unknown. Any patch failure
    /// falls through to the conditional GET.
    ///
    /// With `hedgedFallback`, the first fallback starts `hedgeDelay` seconds
    /// after the primary begins, if the primary has not answered by then. The
    /// first valid response wins and the other request is cancelled.
    public static func fetch(
        session: URLSession,
        primaryURL: URL,
        fallbackURLs: [URL],
        etag: String? = nil,
        lastModified: String? = nil,
        timeout: TimeInterval = 15,
        retryDelay: TimeInterval = 2,
        diffBaselineURL: URL? = nil,
        patches: FilterPatchCache? = nil,
        hedgedFallback: Bool = false,
        hedgeDelay: TimeInterval = 3,
        log: (@Sendable (String) async -> Void)? = nil
    ) async throws -> FilterListFetchResult {
        if let diffBaselineURL, let patches,
           let delta = await patchedContent(
               listURL: primaryURL, baselineURL: diffBaselineURL, session: session,
               patches: patches, timeout: timeout, log: log ?? { _ in }) {
            // A cancelled waiter that was not the last one returns here, once the shared patch lands.
            try Task.checkCancellation()
            let response = HTTPURLResponse(
                url: primaryURL, statusCode: delta == nil ? 304 : 200, httpVersion: nil, headerFields: nil)!
            return FilterListFetchResult(data: delta ?? Data(), response: response, sourceURL: primaryURL, servedFallback: false)
        }
        try Task.checkCancellation()

        let fallbacks = fallbackURLs.filter { $0 != primaryURL }
        let fetched: FilterListFetchResult
        if hedgedFallback, let hedge = fallbacks.first {
            do {
                fetched = try await hedgedFetch(
                    session: session, primaryURL: primaryURL, hedge: hedge, etag: etag,
                    lastModified: lastModified, timeout: timeout, retryDelay: retryDelay, hedgeDelay: hedgeDelay)
            } catch {
                if Task.isCancelled || error is FilterListTooLargeError { throw error }
                fetched = try await walkFallbacks(Array(fallbacks.dropFirst()), session: session, timeout: timeout, lastError: error)
            }
        } else {
            do {
                fetched = try await fetchPrimary(
                    session: session, url: primaryURL, etag: etag, lastModified: lastModified,
                    timeout: timeout, retryDelay: retryDelay)
            } catch {
                if Task.isCancelled || error is FilterListTooLargeError { throw error }
                fetched = try await walkFallbacks(fallbacks, session: session, timeout: timeout, lastError: error)
            }
        }

        // A lagging CDN (such as jsDelivr's branch cache) or fallback mirror can serve
        // an older full list whose uBO `.patch` is already published. Bringing that body
        // forward in-memory avoids landing one revision behind and tripping an immediate
        // follow-up manual refresh.
        if let patches, fetched.response.statusCode == 200 {
            return await patchFetchedBodyIfAvailable(
                fetched, session: session, patches: patches, timeout: timeout, log: log ?? { _ in })
        }
        return fetched
    }

    /// The primary URL with a conditional GET. One retry after a retryable
    /// failure. Other statuses end the attempt at once.
    private static func fetchPrimary(
        session: URLSession,
        url: URL,
        etag: String?,
        lastModified: String?,
        timeout: TimeInterval,
        retryDelay: TimeInterval
    ) async throws -> FilterListFetchResult {
        var lastError: Error = URLError(.badServerResponse)
        for attempt in 0..<2 {
            try Task.checkCancellation()
            var request = NetworkRequestFactory.makeConditionalRequest(
                url: url, etag: etag, lastModified: lastModified, timeout: timeout)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response): (Data, HTTPURLResponse)
            do {
                (data, response) = try await load(request, session: session)
            } catch let tooLarge as FilterListTooLargeError {
                throw tooLarge
            } catch {
                if Task.isCancelled { throw error }
                lastError = error
                if attempt == 0 && retryDelay > 0 {
                    try await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
                }
                continue
            }
            if response.statusCode == 304, etag?.isEmpty == false || lastModified?.isEmpty == false {
                return FilterListFetchResult(data: data, response: response, sourceURL: response.url ?? url, servedFallback: false)
            }
            if isValidList(data, response) {
                return FilterListFetchResult(data: data, response: response, sourceURL: response.url ?? url, servedFallback: false)
            }
            guard FilterUpdateResponseClassifier.isRetryable(statusCode: response.statusCode) || response.statusCode == 200 else {
                lastError = URLError(.badServerResponse)
                break
            }
            lastError = URLError(.badServerResponse)
            if attempt == 0 && retryDelay > 0 {
                try await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            }
        }
        throw lastError
    }

    /// One unconditional GET. A 304 is not usable here, so only a valid 200 counts.
    private static func fetchFallback(_ url: URL, session: URLSession, timeout: TimeInterval) async throws -> FilterListFetchResult {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        let (data, response) = try await load(request, session: session)
        guard isValidList(data, response) else { throw URLError(.badServerResponse) }
        return FilterListFetchResult(data: data, response: response, sourceURL: response.url ?? url, servedFallback: true)
    }

    /// Tries each fallback in order and returns the first valid one. Once the
    /// task is cancelled, the walk stops instead of trying the next mirror.
    private static func walkFallbacks(
        _ urls: [URL],
        session: URLSession,
        timeout: TimeInterval,
        lastError: Error
    ) async throws -> FilterListFetchResult {
        var lastError = lastError
        for url in urls {
            try Task.checkCancellation()
            do {
                return try await fetchFallback(url, session: session, timeout: timeout)
            } catch {
                if Task.isCancelled { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    /// Runs the primary chain and the first fallback concurrently. The fallback
    /// starts after `hedgeDelay` seconds. The first valid response wins and
    /// cancels the other request. Throws only when both fail.
    private static func hedgedFetch(
        session: URLSession,
        primaryURL: URL,
        hedge: URL,
        etag: String?,
        lastModified: String?,
        timeout: TimeInterval,
        retryDelay: TimeInterval,
        hedgeDelay: TimeInterval
    ) async throws -> FilterListFetchResult {
        let outcome = await withTaskGroup(of: Result<FilterListFetchResult, Error>.self) { group in
            group.addTask {
                await attempt {
                    try await fetchPrimary(
                        session: session, url: primaryURL, etag: etag, lastModified: lastModified,
                        timeout: timeout, retryDelay: retryDelay)
                }
            }
            group.addTask {
                await attempt {
                    try await Task.sleep(nanoseconds: UInt64(max(0, hedgeDelay) * 1_000_000_000))
                    return try await fetchFallback(hedge, session: session, timeout: timeout)
                }
            }
            var lastError: Error = URLError(.badServerResponse)
            var tooLargeError: Error?
            for await child in group {
                switch child {
                case .success:
                    group.cancelAll()
                    return child
                case .failure(let error):
                    if error is FilterListTooLargeError { tooLargeError = error }
                    lastError = error
                }
            }
            return .failure(tooLargeError ?? lastError)
        }
        return try outcome.get()
    }

    /// A 200 whose body reads as a filter list. The only response a list fetch accepts as content.
    private static func isValidList(_ data: Data, _ response: HTTPURLResponse) -> Bool {
        guard response.statusCode == 200, let content = String(data: data, encoding: .utf8) else { return false }
        return FilterListContentValidator.appearsToBeFilterList(content)
    }

    /// Streams a response in chunks and aborts the transfer immediately if the
    /// declared or received size exceeds `maxBytes`. Redirect hops are always
    /// validated: custom `allowRedirect` if supplied, otherwise public-HTTPS /
    /// same-origin rules via `UserScriptDownloadRedirectDelegate` (plus peer-IP
    /// checks on cross-host or public-HTTPS fetches).
    public static func loadBounded(
        _ request: URLRequest,
        session: URLSession,
        maxBytes: Int,
        requirePublicHTTPS: Bool = false,
        allowRedirect: (@Sendable (URL) -> Bool)? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        if requirePublicHTTPS, let url = request.url, !UserScriptDownloadRedirectDelegate.isPublicHTTPS(url) {
            throw URLError(.unsupportedURL)
        }
        let delegate = BoundedDownloadDelegate(
            requestedURL: request.url,
            maxBytes: maxBytes,
            requirePublicHTTPS: requirePublicHTTPS,
            allowRedirect: allowRedirect
        )
        let task = session.dataTask(with: request)
        task.delegate = delegate
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel(task: task)
        }
    }

    private static func load(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try await loadBounded(request, session: session, maxBytes: FilterListTooLargeError.maxBytes)
    }

    final class BoundedDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private static let maxRedirects = 10
        private let maxBytes: Int
        private let redirectGuard: UserScriptDownloadRedirectDelegate?
        private let allowRedirect: (@Sendable (URL) -> Bool)?
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        private var response: HTTPURLResponse?
        private var buffer = Data()
        private var redirectCount = 0
        private var settled = false

        init(
            requestedURL: URL? = nil,
            maxBytes: Int,
            requirePublicHTTPS: Bool = false,
            allowRedirect: (@Sendable (URL) -> Bool)? = nil
        ) {
            self.maxBytes = maxBytes
            self.redirectGuard = requestedURL.map {
                UserScriptDownloadRedirectDelegate(requestedURL: $0, requirePublicHTTPS: requirePublicHTTPS)
            }
            self.allowRedirect = allowRedirect
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            redirectCount += 1
            let exceeded = redirectCount > Self.maxRedirects
            lock.unlock()
            guard !exceeded, let url = request.url, url.user == nil, url.password == nil else {
                completionHandler(nil)
                return
            }
            let allowed: Bool
            if let allowRedirect {
                allowed = allowRedirect(url)
            } else if let redirectGuard {
                allowed = redirectGuard.allows(url)
            } else {
                allowed = UserScriptDownloadRedirectDelegate.isPublicHTTPS(url)
            }
            guard allowed else {
                completionHandler(nil)
                return
            }
            var sanitized = request
            if response.url?.scheme?.lowercased() != url.scheme?.lowercased()
                || response.url?.host?.lowercased() != url.host?.lowercased()
                || response.url?.port != url.port {
                for name in ["Authorization", "Cookie", "Proxy-Authorization"] {
                    sanitized.setValue(nil, forHTTPHeaderField: name)
                }
            }
            completionHandler(sanitized)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            redirectGuard?.urlSession(session, task: task, didFinishCollecting: metrics)
        }

        func start(task: URLSessionDataTask, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
            lock.lock()
            if settled {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }

        func cancel(task: URLSessionDataTask) {
            task.cancel()
            finish(.failure(CancellationError()))
        }

        private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
            lock.lock()
            guard !settled else {
                lock.unlock()
                return
            }
            settled = true
            let cont = continuation
            continuation = nil
            lock.unlock()
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(URLError(.badServerResponse)))
                return
            }
            if http.expectedContentLength > Int64(maxBytes) {
                completionHandler(.cancel)
                finish(.failure(FilterListTooLargeError(ruleCount: nil)))
                return
            }
            lock.lock()
            self.response = http
            if http.expectedContentLength > 0 {
                buffer.reserveCapacity(min(Int(http.expectedContentLength), maxBytes))
            }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if settled {
                lock.unlock()
                return
            }
            if buffer.count + data.count > maxBytes {
                buffer.removeAll(keepingCapacity: false)
                lock.unlock()
                dataTask.cancel()
                finish(.failure(FilterListTooLargeError(ruleCount: nil)))
                return
            }
            buffer.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(error))
                return
            }
            if redirectGuard?.hasDisallowedRemoteAddress == true {
                finish(.failure(URLError(.resourceUnavailable)))
                return
            }
            lock.lock()
            let http = response
            let data = buffer
            buffer = Data()
            lock.unlock()
            guard let http else {
                finish(.failure(URLError(.badServerResponse)))
                return
            }
            finish(.success((data, http)))
        }
    }

    /// Captures a child's outcome as a value, so one failed attempt does not end a race.
    private static func attempt<T>(_ body: () async throws -> T) async -> Result<T, Error> {
        do {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }

    /// Upper bound on how long a baseline's `Diff-Path` date or `Diff-Expires` can defer
    /// asking the list's server, matching `parseExpiresInterval`'s 14-day ceiling.
    private static let maxPatchDeferral: TimeInterval = 14 * 86_400

    /// Only HTTP 404 inside the patch validity window means "nopatch-yet" (the list has
    /// not changed since the baseline). Rate limits (429), forbidden (403), and server
    /// errors (5xx) are transient failures that must fall back to a full fetch instead of
    /// silently reporting 304 Not Modified.
    public static func shouldDeferMissingPatch(
        statusCode: Int,
        hasAvailability: Bool,
        diffExpiresSeconds: TimeInterval,
        elapsedSinceAvailability: TimeInterval
    ) -> Bool {
        guard statusCode == 404, hasAvailability, diffExpiresSeconds > 0 else { return false }
        return elapsedSinceAvailability < 4 * diffExpiresSeconds
    }

    /// Applies an already-published uBO patch to a freshly fetched 200 body when a CDN
    /// or mirror served a stale full copy. Never defers or throws; returns `result` as-is
    /// if the body has no `Diff-Path`, its patch is not due yet, or patching fails.
    private static func patchFetchedBodyIfAvailable(
        _ result: FilterListFetchResult,
        session: URLSession,
        patches: FilterPatchCache,
        timeout: TimeInterval,
        log: @Sendable (String) async -> Void
    ) async -> FilterListFetchResult {
        let headerData = result.data.prefix(4096)
        guard let metadata = FilterDiffUpdater.parseMetadata(from: String(decoding: headerData, as: UTF8.self))
        else { return result }
        let now = Date()
        if let availability = FilterDiffUpdater.patchAvailabilityTime(metadata: metadata, now: now), now < availability {
            return result
        }
        guard let patchURL = FilterDiffUpdater.resolvePatchURL(metadata: metadata, listURL: result.sourceURL)
        else { return result }
        let crossHost = patchURL.host?.lowercased() != result.sourceURL.host?.lowercased()
        guard let (data, response) = try? await patches.download(
                patchURL, session: session, timeout: timeout, requirePublicHTTPS: crossHost
              ),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let patchText = String(data: data, encoding: .utf8),
              let block = FilterDiffUpdater.parsePatchFile(patchText)?[metadata.diffName],
              let baselineText = String(data: result.data, encoding: .utf8),
              case .success(let patchedText) = FilterDiffUpdater.applyBlock(block, to: baselineText)
        else { return result }
        await log("caught up stale full fetch with \(patchText.utf8.count) byte patch from \(patchURL.absoluteString)")
        let patchedResponse = HTTPURLResponse(
            url: result.sourceURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return FilterListFetchResult(
            data: Data(patchedText.utf8), response: patchedResponse, sourceURL: result.sourceURL, servedFallback: result.servedFallback)
    }

    /// uBO-style delta update. `nil` means fall back to a full fetch,
    /// `.some(nil)` means no patch is due yet, and `.some(data)` is the patched list.
    ///
    /// Only the first 4 KB of the baseline is read until a patch block is in hand,
    /// since the header decides whether a patch is due at all.
    private static func patchedContent(
        listURL: URL,
        baselineURL: URL,
        session: URLSession,
        patches: FilterPatchCache,
        timeout: TimeInterval,
        log: @Sendable (String) async -> Void
    ) async -> Data?? {
        guard let header = baselineHeader(at: baselineURL),
              let metadata = FilterDiffUpdater.parseMetadata(from: header)
        else { return nil }
        let now = Date()
        let availability = FilterDiffUpdater.patchAvailabilityTime(metadata: metadata, now: now)

        // uBO's "nopatch-yet" gate: the list and its patch ship together.
        if let availability, now < availability {
            guard availability.timeIntervalSince(now) <= maxPatchDeferral else {
                await log("patch is dated too far ahead (\(availability)); falling back to full fetch")
                return nil
            }
            await log("deferring patch fetch (expected at \(availability))")
            return .some(nil)
        }
        guard let patchURL = FilterDiffUpdater.resolvePatchURL(metadata: metadata, listURL: listURL) else { return nil }
        let crossHost = patchURL.host?.lowercased() != listURL.host?.lowercased()

        let patchText: String
        do {
            let (data, response) = try await patches.download(
                patchURL, session: session, timeout: timeout, requirePublicHTTPS: crossHost
            )
            guard let http = response as? HTTPURLResponse else { return nil }
            guard (200..<300).contains(http.statusCode) else {
                // Within the validity window a 404 is "nopatch-yet"; non-404 errors
                // (429/403/5xx) and expired windows fall back to a full fetch.
                let elapsedSinceAvailability = availability.map { now.timeIntervalSince($0) } ?? 0
                if elapsedSinceAvailability < maxPatchDeferral, shouldDeferMissingPatch(
                    statusCode: http.statusCode,
                    hasAvailability: availability != nil,
                    diffExpiresSeconds: metadata.diffExpiresSeconds,
                    elapsedSinceAvailability: elapsedSinceAvailability
                ) {
                    await log("no patch yet (status \(http.statusCode)); deferring")
                    return .some(nil)
                }
                await log("patch fetch returned status \(http.statusCode); falling back to full fetch")
                return nil
            }
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            patchText = text
        } catch {
            await log("patch fetch failed (\(error.localizedDescription)); falling back to full fetch")
            return nil
        }

        guard let block = FilterDiffUpdater.parsePatchFile(patchText)?[metadata.diffName] else {
            await log("patch at \(patchURL.absoluteString) has no usable block '\(metadata.diffName)'; falling back to full fetch")
            return nil
        }
        guard let baselineText = try? String(contentsOf: baselineURL, encoding: .utf8) else { return nil }
        switch FilterDiffUpdater.applyBlock(block, to: baselineText) {
        case .success(let patchedText):
            await log("applied \(patchText.utf8.count) byte patch from \(patchURL.absoluteString)")
            return .some(Data(patchedText.utf8))
        case .badPatch:
            await log("patch failed to apply (malformed); falling back to full fetch")
            return nil
        case .checksumMismatch(let expected, let computed):
            await log("checksum mismatch (expected \(expected), computed \(computed)); falling back to full fetch")
            return nil
        }
    }

    /// The first 4 KB of a baseline file. The `! Diff-*` fields sit within its first 1 KB.
    private static func baselineHeader(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4096) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// SHA-256 of a saved list's normalized body from before `!#include` expansion.
/// The saved bytes are expanded, so a 200 without validators can only be compared
/// against this digest. The sidecar records the saved file's size and mtime, so a
/// file another path rewrote never matches a digest from an earlier download.
public enum FilterListNormalizedDigest {
    private static func sidecarURL(for filter: FilterList, containerURL: URL) -> URL {
        containerURL.appendingPathComponent("\(ContentBlockerIncrementalCache.localFilename(for: filter)).normalized-sha256")
    }

    private static func savedFileURL(for filter: FilterList, containerURL: URL) -> URL {
        containerURL.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: filter))
    }

    /// `size|mtime` of the saved file, or nil when it does not exist.
    private static func identity(of url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size], let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return "\(size)|\(modified.timeIntervalSince1970)"
    }

    /// Associate the normalized, unexpanded digest with the file just published.
    static func record(digest: String, for filter: FilterList, containerURL: URL) {
        let fileURL = savedFileURL(for: filter, containerURL: containerURL)
        guard let saved = identity(of: fileURL) else { return }
        try? "\(digest)|\(saved)".write(to: sidecarURL(for: filter, containerURL: containerURL), atomically: true, encoding: .utf8)
    }

    /// The recorded digest, or nil when the saved file has changed since it was recorded.
    public static func load(for filter: FilterList, containerURL: URL) -> String? {
        let fileURL = savedFileURL(for: filter, containerURL: containerURL)
        guard let text = try? String(contentsOf: sidecarURL(for: filter, containerURL: containerURL), encoding: .utf8),
              let separator = text.firstIndex(of: "|"),
              let saved = identity(of: fileURL),
              text[text.index(after: separator)...] == saved
        else { return nil }
        return String(text[..<separator])
    }
}
