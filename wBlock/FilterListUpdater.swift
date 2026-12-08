//
//  FilterListUpdater.swift
//  wBlock
//
//  Created by Alexander Skula on 5/23/25.
//

import Foundation
import wBlockCoreService

final class FilterListUpdater: @unchecked Sendable {
    private enum FilterFetchResult {
        case unchanged
        case updated
        case unavailable
        case failed

        var succeeded: Bool {
            switch self {
            case .unchanged, .updated: true
            case .unavailable, .failed: false
            }
        }
    }

    /// Body from a successful update check, reused by Update so the
    /// second pass does not fetch the same list again.
    private struct CachedFilterDownload: Sendable {
        let data: Data
        let sourceURL: URL
        let servedFallback: Bool
        let etag: String?
        let lastModified: String?

        init(from result: FilterListFetchResult) {
            data = result.data
            sourceURL = result.sourceURL
            servedFallback = result.servedFallback
            if result.servedFallback {
                etag = nil
                lastModified = nil
            } else {
                etag = result.response.value(forHTTPHeaderField: "ETag")
                lastModified = result.response.value(forHTTPHeaderField: "Last-Modified")
            }
        }
    }

    private actor PendingFilterDownloads {
        private struct Entry {
            let download: CachedFilterDownload
            let storedAt: Date
        }

        private var entries: [UUID: Entry] = [:]

        func removeAll() {
            entries.removeAll()
        }

        func store(_ id: UUID, download: CachedFilterDownload) {
            entries[id] = Entry(download: download, storedAt: Date())
        }

        func take(_ id: UUID, maxAge: TimeInterval = 15 * 60) -> CachedFilterDownload? {
            guard let entry = entries.removeValue(forKey: id) else { return nil }
            guard Date().timeIntervalSince(entry.storedAt) <= maxAge else { return nil }
            return entry.download
        }
    }

    private let loader: FilterListLoader
    private let pendingDownloads = PendingFilterDownloads()

    weak var filterListManager: AppFilterManager?
    weak var userScriptManager: UserScriptManager?

    // Configured URLSession for better resource management
    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        // Update checks must see a fresh push; filters send their own validators.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    init(loader: FilterListLoader) {
        self.loader = loader
    }
    
    private func storedValidators(for filter: FilterList) async -> (etag: String?, lastModified: String?) {
        await ProtobufDataManager.shared.waitUntilLoaded()
        let uuid = filter.id.uuidString
        return await MainActor.run {
            (ProtobufDataManager.shared.getFilterEtag(uuid), ProtobufDataManager.shared.getFilterLastModified(uuid))
        }
    }

    /// Counts effective rules in a given filter list content string.
    private func countRulesInContent(content: String) -> Int {
        FilterList.countRules(in: content)
    }

    /// Updates missing versions for filter lists and returns a dictionary of indices and versions
    func updateMissingVersionsAndCounts(filterLists: [FilterList]) async -> [FilterList] {
        var updatedLists = filterLists  // Create a mutable copy to return

        for (index, filter) in filterLists.enumerated() {
            guard filter.isSelected else { continue }
            var modifiedFilter = filter  // Work with a mutable copy of the current filter
            var filterWasModifiedThisIteration = false

            let shouldRead = (modifiedFilter.version.isEmpty || modifiedFilter.sourceRuleCount == nil)
                && loader.filterFileExists(modifiedFilter)
            let localContent = shouldRead ? loader.readLocalFilterContent(modifiedFilter) : nil

            if modifiedFilter.version.isEmpty, let localContent {
                let metadata = parseMetadata(from: localContent)
                if let newVersion = metadata.version {
                    modifiedFilter.version = newVersion
                    filterWasModifiedThisIteration = true
                    await ConcurrentLogManager.shared.info(
                        .filterUpdate, LocalizedStrings.text("Loaded local version for filter"),
                        metadata: ["filter": modifiedFilter.name, "version": newVersion])
                }
            }

            if modifiedFilter.sourceRuleCount == nil, let localContent {
                let ruleCount = countRulesInContent(content: localContent)
                modifiedFilter.sourceRuleCount = ruleCount
                filterWasModifiedThisIteration = true
                await ConcurrentLogManager.shared.info(
                    .filterUpdate, LocalizedStrings.text("Calculated source rule count for filter"),
                    metadata: ["filter": modifiedFilter.name, "ruleCount": "\(ruleCount)"])
            } else if modifiedFilter.sourceRuleCount == nil && shouldRead {
                await ConcurrentLogManager.shared.error(
                    .filterUpdate, LocalizedStrings.text("Failed to read local content for rule counting"),
                    metadata: ["filter": modifiedFilter.name])
            }

            if filterWasModifiedThisIteration {
                updatedLists[index] = modifiedFilter  // Update the list that will be returned
                // The actual update to filterListManager.filterLists will happen in AppFilterManager
            }
        }
        return updatedLists
    }

    /// Parses metadata from filter list content
    func parseMetadata(from content: String) -> (
        title: String?, description: String?, version: String?
    ) {
        FilterListContentProcessing.parseMetadata(from: content, sanitize: true)
    }

    /// Progress of a filter check or download pass, reported per finished list so
    /// the UI can show "12/87" instead of a bare percentage.
    struct FilterRefreshProgress: Sendable, Equatable {
        let completed: Int
        let total: Int

        var fraction: Float {
            guard total > 0 else { return 1 }
            return min(1, Float(min(completed, total)) / Float(total))
        }
    }

    func checkForUpdates(
        filterLists: [FilterList],
        progressCallback: (@Sendable (FilterRefreshProgress) async -> Void)? = nil
    ) async -> [FilterList] {
        await pendingDownloads.removeAll()
        await ProtobufDataManager.shared.waitUntilLoaded()
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        // Pre-fetch all validators on MainActor BEFORE entering the task group
        // to avoid deadlock (MainActor suspends waiting for group, child tasks
        // need MainActor to read validators).
        let eligibleFilters = filterLists
        var validatorsMap: [UUID: (etag: String?, lastModified: String?)] = [:]
        for filter in eligibleFilters {
            validatorsMap[filter.id] = loader.filterFileExists(filter)
                ? await storedValidators(for: filter)
                : (etag: nil, lastModified: nil)
        }

        // Freeze the preflight map before capturing it in concurrent child tasks.
        let validatorsByID = validatorsMap

        // Collect validator updates to apply after the group completes
        // (writing to ProtobufDataManager requires MainActor).
        let pendingValidatorUpdates = PendingValidatorUpdates()
        // Keep preflight update checks bounded so Apply Changes doesn't burst
        // one URLSession task per selected filter on iOS.
        var filtersWithUpdates: [FilterList] = []
        var verifiedTimes: [String: Int64] = [:]
        var failedChecks: [(name: String, error: String)] = []
        var checkedCount = 0
        let totalCount = eligibleFilters.count
        let now = Int64(Date().timeIntervalSince1970)
        let patches = FilterPatchCache()
        await progressCallback?(FilterRefreshProgress(completed: 0, total: totalCount))
        await boundedConcurrentForEach(eligibleFilters, operation: { filter in
            let validators = validatorsByID[filter.id] ?? (nil, nil)
            let outcome = await self.checkFilterUpdateNoMainActor(
                for: filter,
                validators: validators,
                patches: patches,
                pendingValidatorUpdates: pendingValidatorUpdates
            )
            return (filter, outcome)
        }, onResult: { (result: (FilterList, FilterUpdateCheckOutcome)) in
            switch result.1 {
            case .updateAvailable:
                filtersWithUpdates.append(result.0)
            case .upToDate:
                verifiedTimes[result.0.id.uuidString] = now
            case .failed(let error):
                failedChecks.append((name: result.0.name, error: error))
            }
            checkedCount += 1
            await progressCallback?(FilterRefreshProgress(completed: checkedCount, total: totalCount))
        })

        if !failedChecks.isEmpty {
            let noun = failedChecks.count == 1 ? "filter" : "filters"
            await ConcurrentLogManager.shared.warning(
                .filterUpdate,
                "\(failedChecks.count) \(noun) could not check for updates",
                metadata: [
                    "count": "\(failedChecks.count)",
                    "filters": failedChecks.map { "\($0.name): \($0.error)" }.joined(separator: "; "),
                ]
            )
        }

        // Apply deferred validator and per-filter check-time updates now that
        // we're back on the caller's context.
        let updates = await pendingValidatorUpdates.drain()
        if !updates.isEmpty || !verifiedTimes.isEmpty {
            await ProtobufDataManager.shared.recordFilterCheckProgress(
                validators: updates,
                checkedTimes: verifiedTimes
            )
        }

        let pendingAppliedIDs = PendingFilterUpdateRevisions.pendingFilterIDs(
            selectedFilterIDs: Set(eligibleFilters.map { $0.id.uuidString })
        )
        if !pendingAppliedIDs.isEmpty {
            let existingUpdateIDs = Set(filtersWithUpdates.map(\.id))
            for filter in eligibleFilters where pendingAppliedIDs.contains(filter.id.uuidString)
                && !existingUpdateIDs.contains(filter.id) {
                filtersWithUpdates.append(filter)
            }
        }

        return filtersWithUpdates
    }

    /// Actor-isolated storage for validator updates collected during concurrent checks.
    private actor PendingValidatorUpdates {
        var updates: [String: (etag: String?, lastModified: String?)] = [:]

        func add(uuid: String, etag: String?, lastModified: String?) {
            updates[uuid] = (etag, lastModified)
        }

        func drain() -> [String: (etag: String?, lastModified: String?)] {
            let result = updates
            updates.removeAll()
            return result
        }
    }

    private enum FilterUpdateCheckOutcome: Sendable {
        case updateAvailable
        case upToDate
        case failed(String)
    }

    /// Checks a filter without touching MainActor inside the task group.
    /// Validators are passed in pre-fetched, and validator writes are deferred.
    private func checkFilterUpdateNoMainActor(
        for filter: FilterList,
        validators: (etag: String?, lastModified: String?),
        patches: FilterPatchCache,
        pendingValidatorUpdates: PendingValidatorUpdates
    ) async -> FilterUpdateCheckOutcome {
        guard filter.isRemoteURL else { return .upToDate }
        do {
            let result = try await fetch(filter, validators: validators, patches: patches, timeout: 12)
            let data = result.data
            let httpResponse = result.response
            let responseStatus = FilterUpdateResponseClassifier.classify(
                statusCode: httpResponse.statusCode, responseData: data,
                localData: self.localDataForComparison(filter: filter),
                usedFallbackMirror: result.servedFallback,
                localNormalizedDigest: self.localNormalizedDigest(for: filter))

            if result.servedFallback {
                await pendingValidatorUpdates.add(
                    uuid: filter.id.uuidString, etag: nil, lastModified: nil)
            }

            switch responseStatus {
            case .notModified:
                return .upToDate
            case .updatedContent:
                await pendingDownloads.store(
                    filter.id, download: CachedFilterDownload(from: result))
                return .updateAvailable
            case .unchangedContent:
                // A successful primary response may refresh its validators.
                guard !result.servedFallback else { return .upToDate }
                let responseEtag = httpResponse.value(forHTTPHeaderField: "ETag")
                let responseLastModified = httpResponse.value(forHTTPHeaderField: "Last-Modified")
                if responseEtag != nil || responseLastModified != nil {
                    await pendingValidatorUpdates.add(
                        uuid: filter.id.uuidString,
                        etag: responseEtag,
                        lastModified: responseLastModified
                    )
                }
                return .upToDate
            case .invalidContent:
                await ConcurrentLogManager.shared.debug(
                    .filterUpdate, LocalizedStrings.text("Skipping update signal due to non-filter response body"),
                    metadata: ["filter": filter.name]
                )
                return .failed("non-filter response body")
            case .unexpectedStatus:
                throw URLError(.badServerResponse)
            @unknown default:
                throw URLError(.badServerResponse)
            }
        } catch {
            if Task.isCancelled { return .upToDate }
            let described = LogErrorDescriber.describe(error)
            await ConcurrentLogManager.shared.debug(
                .filterUpdate, LocalizedStrings.text("Conditional check failed"),
                metadata: ["filter": filter.name, "error": described])
            return .failed(described)
        }
    }

    /// Conditional GET, preceded by a uBO patch for lists that advertise one.
    private func fetch(
        _ filter: FilterList,
        validators: (etag: String?, lastModified: String?),
        patches: FilterPatchCache,
        timeout: TimeInterval
    ) async throws -> FilterListFetchResult {
        try await FilterListFetchChain.fetch(
            session: urlSession, primaryURL: filter.url,
            fallbackURLs: FilterListURLMirror.fallbackURLs(for: filter.url),
            etag: validators.etag, lastModified: validators.lastModified, timeout: timeout,
            diffBaselineURL: loader.getSharedContainerURL().map {
                FilterListFetchChain.diffBaselineURL(for: filter, containerURL: $0)
            },
            patches: patches)
    }

    private func localDataForComparison(filter: FilterList) -> Data? {
        guard let containerURL = loader.getSharedContainerURL() else { return nil }
        return FilterListContentProcessing.localDataForComparison(
            filter: filter,
            containerURL: containerURL
        )
    }

    private func localNormalizedDigest(for filter: FilterList) -> String? {
        guard let containerURL = loader.getSharedContainerURL() else { return nil }
        return FilterListNormalizedDigest.load(for: filter, containerURL: containerURL)
    }

    /// Fetches, processes, and saves a filter list.
    private func fetchAndProcessFilterResult(
        _ filter: FilterList, patches: FilterPatchCache
    ) async -> FilterFetchResult {
        if !filter.isRemoteURL {
            // Local / inline user lists are already stored on disk.
            return loader.filterFileExists(filter) ? .unchanged : .failed
        }
        await MainActor.run {
            filterListManager?.applyProgressViewModel.updateCurrentFilter(filter.name)
        }
        if let cached = await pendingDownloads.take(filter.id) {
            return await processDownloadedFilter(filter, download: cached)
        }
        // A helper's staged copy may already be stale; prefer the server and
        // fall back to the staged copy only when nothing newer arrives.
        let pending = PendingFilterUpdateRevisions.publishedRevision(filterID: filter.id.uuidString)
        let fetched = await fetchFromServer(filter, patches: patches)
        if fetched != .updated, let pending, await applyPublishedPendingRevision(pending, to: filter) {
            return .updated
        }
        return fetched
    }

    private func fetchFromServer(_ filter: FilterList, patches: FilterPatchCache) async -> FilterFetchResult {
        do {
            let validators = loader.filterFileExists(filter)
                ? await storedValidators(for: filter)
                : (etag: nil, lastModified: nil)
            let result = try await fetch(filter, validators: validators, patches: patches, timeout: 15)
            let httpResponse = result.response

            if httpResponse.statusCode == 304 {
                // No changes on the server.
                return .unchanged
            }

            guard httpResponse.statusCode == 200 else {
                await ConcurrentLogManager.shared.error(
                    .network, LocalizedStrings.text("Failed to fetch filter - HTTP error"),
                    metadata: [
                        "filter": filter.name,
                        "statusCode": "\(httpResponse.statusCode)",
                    ])
                return .unavailable
            }

            return await processDownloadedFilter(filter, download: CachedFilterDownload(from: result))
        } catch {
            await ConcurrentLogManager.shared.error(
                .network, LocalizedStrings.text("Error fetching filter"),
                metadata: ["filter": filter.name, "error": LogErrorDescriber.describe(error)])
            return .unavailable
        }
    }

    private func applyPublishedPendingRevision(
        _ revision: PendingFilterUpdateRevisions.Revision,
        to filter: FilterList
    ) async -> Bool {
        guard let content = loader.readLocalFilterContent(filter) else { return false }
        let metadata = parseMetadata(from: content)
        var recovered = FilterListRemoteMetadataPolicy.applying(
            title: metadata.title,
            description: metadata.description,
            version: revision.version ?? metadata.version,
            to: filter
        )
        recovered.sourceRuleCount = countRulesInContent(content: content)
        recovered.lastUpdated = Date(timeIntervalSince1970: revision.downloadedAt)
        recovered.etag = revision.etag
        recovered.serverLastModified = revision.lastModified

        await MainActor.run { [recovered] in
            guard let index = filterListManager?.filterLists.firstIndex(where: { $0.id == recovered.id }) else {
                return
            }
            let current = filterListManager!.filterLists[index]
            var merged = FilterSelectionRebaser.rebaseSelection(
                snapshot: [recovered],
                latestPersisted: [current]
            ).first ?? recovered
            merged.url = current.url
            merged.category = current.category
            merged.isCustom = current.isCustom
            filterListManager?.filterLists[index] = merged
            filterListManager?.objectWillChange.send()
        }
        return true
    }

    /// Saves a fetched (or previously checked) filter body. Shared by the
    /// review-sheet apply path so the second pass can skip another GET.
    private func processDownloadedFilter(
        _ filter: FilterList,
        download: CachedFilterDownload
    ) async -> FilterFetchResult {
        guard FilterUpdateResponseClassifier.looksLikeFilterListData(download.data) else {
            await ConcurrentLogManager.shared.error(
                .network, LocalizedStrings.text("Ignoring invalid filter response"), metadata: ["filter": filter.name])
            return .unavailable
        }

        let uuid = filter.id.uuidString
        if download.servedFallback {
            await ProtobufDataManager.shared.setFilterValidators(uuid, etag: nil, lastModified: nil)
        }
        let responseEtag = download.etag
        let responseLastModified = download.lastModified
        if !FilterUpdateResponseClassifier.contentDiffers(
            remoteData: download.data,
            localData: localDataForComparison(filter: filter),
            usedFallbackMirror: download.servedFallback,
            localNormalizedDigest: localNormalizedDigest(for: filter)
        ) {
            if responseEtag != nil || responseLastModified != nil {
                await ProtobufDataManager.shared.setFilterValidators(
                    uuid,
                    etag: responseEtag,
                    lastModified: responseLastModified
                )
            }
            return .unchanged
        }

        guard let containerURL = loader.getSharedContainerURL() else {
            await ConcurrentLogManager.shared.error(
                .system, LocalizedStrings.text("Unable to access shared container"), metadata: [:])
            return .failed
        }

        let processed: (filter: FilterList, strippedDirectives: [String])
        do {
            processed = try await FilterDownloadProcessor.processAndPublish(
                data: download.data,
                sourceURL: download.sourceURL,
                filter: filter,
                containerURL: containerURL,
                etag: responseEtag,
                lastModified: responseLastModified,
                urlSession: urlSession,
                onIncludeFetchError: { subURL, statusCode in
                    let statusStr = statusCode.map { "\($0)" } ?? "network error"
                    await ConcurrentLogManager.shared.warning(
                        .filterUpdate,
                        LocalizedStrings.text("!#include fetch failed"),
                        metadata: [
                            "filter": filter.name,
                            "subURL": subURL.absoluteString,
                            "status": statusStr,
                        ]
                    )
                }
            )
        } catch let tooLarge as FilterListTooLargeError {
            await ConcurrentLogManager.shared.error(
                .filterUpdate,
                LocalizedStrings.text("Filter list too large to convert"),
                metadata: ["filter": filter.name, "rules": tooLarge.ruleCount.map(String.init) ?? "over 64 MB"]
            )
            await MainActor.run { filterListManager?.downloadTooLarge = tooLarge }
            return .failed
        } catch {
            await ConcurrentLogManager.shared.error(
                .system,
                LocalizedStrings.text("Failed to save downloaded filter"),
                metadata: ["filter": filter.name, "error": LogErrorDescriber.describe(error)]
            )
            return .failed
        }

        if !processed.strippedDirectives.isEmpty {
            await ConcurrentLogManager.shared.debug(
                .filterUpdate,
                LocalizedStrings.text("Stripped unknown directives"),
                metadata: [
                    "filter": filter.name,
                    "directives": processed.strippedDirectives.joined(separator: ", "),
                ]
            )
        }

        FilterListNormalizedDigest.record(body: download.data, for: filter, containerURL: containerURL)

        await ProtobufDataManager.shared.setFilterValidators(
            uuid,
            etag: responseEtag,
            lastModified: responseLastModified
        )

        let finalFilter = processed.filter
        await MainActor.run {
            filterListManager?.refreshDownloadedFilterIDs()
            if let index = filterListManager?.filterLists.firstIndex(where: {
                $0.id == finalFilter.id
            }) {
                // Apply converts the captured snapshot. Preserve live user
                // configuration changed while the download was in flight.
                let current = filterListManager!.filterLists[index]
                var merged = FilterSelectionRebaser.rebaseSelection(
                    snapshot: [finalFilter],
                    latestPersisted: [current]
                ).first ?? finalFilter
                merged.url = current.url
                merged.category = current.category
                merged.isCustom = current.isCustom
                filterListManager?.filterLists[index] = merged
                filterListManager?.objectWillChange.send()
            }
        }

        return .updated
    }

    func fetchAndProcessFilter(_ filter: FilterList) async -> Bool {
        await fetchAndProcessFilterResult(filter, patches: FilterPatchCache()).succeeded
    }

    private func refreshFilters(
        _ filters: [FilterList],
        progressCallback: @escaping (FilterRefreshProgress) async -> Void
    ) async -> [(FilterList, FilterFetchResult)] {
        guard !filters.isEmpty else {
            await progressCallback(FilterRefreshProgress(completed: 0, total: 0))
            return []
        }

        let total = filters.count
        var resultsByID: [UUID: (FilterList, FilterFetchResult)] = [:]
        // Counts distinct lists that have a result, so the retry pass does not
        // push the counter past the total.
        await progressCallback(FilterRefreshProgress(completed: 0, total: total))

        func runDownloadPass(_ passFilters: [FilterList]) async {
            let patches = FilterPatchCache()
            await boundedConcurrentForEach(passFilters, operation: { filter in
                (filter, await self.fetchAndProcessFilterResult(filter, patches: patches))
            }, onResult: { result in
                resultsByID[result.0.id] = result
                await progressCallback(
                    FilterRefreshProgress(completed: min(resultsByID.count, total), total: total)
                )
            })
        }

        await runDownloadPass(filters)
        let filtersToRetry = filters.filter { resultsByID[$0.id]?.1.succeeded != true }
        if !filtersToRetry.isEmpty, !Task.isCancelled {
            await runDownloadPass(filtersToRetry)
        }
        await progressCallback(FilterRefreshProgress(completed: total, total: total))
        await MainActor.run {
            self.filterListManager?.applyProgressViewModel.updateCurrentFilter("")
        }

        return filters.map { filter in
            resultsByID[filter.id] ?? (filter, .unavailable)
        }
    }

    struct RefreshFiltersResult: Sendable {
        let updated: [FilterList]
        let failedCount: Int
    }

    /// Returns the subset of `filters` that currently need a network refresh check.
    func filtersNeedingRefresh(_ filters: [FilterList]) async -> [FilterList] {
        guard !filters.isEmpty else { return [] }
        let (autoUpdateEnabled, lastSuccessfulCheck, interval) = await refreshFreshnessWindow()
        let lastCheckedByID = await perFilterLastChecked(for: filters)
        return FilterRefreshPlanner.filtersRequiringNetworkRefresh(
            filters,
            fileExists: { loader.filterFileExists($0) },
            autoUpdateEnabled: autoUpdateEnabled,
            lastSuccessfulCheck: lastSuccessfulCheck,
            lastChecked: { lastCheckedByID[$0.id] },
            interval: interval
        )
    }

    /// Refreshes filters that need updates and continues even if some downloads fail.
    /// Every list that is verified gets its own check time, so when a run fails
    /// partway a retry resumes with only the lists that were not verified
    /// instead of starting over from the first list.
    func refreshFiltersIfNeeded(
        _ filters: [FilterList],
        progressCallback: @escaping (FilterRefreshProgress) async -> Void
    ) async -> RefreshFiltersResult {
        await ProtobufDataManager.shared.waitUntilLoaded()
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        let (autoUpdateEnabled, lastSuccessfulCheck, interval) = await refreshFreshnessWindow()
        let lastCheckedByID = await perFilterLastChecked(for: filters)
        let filtersToRefresh = FilterRefreshPlanner.filtersRequiringNetworkRefresh(
            filters,
            fileExists: { loader.filterFileExists($0) },
            autoUpdateEnabled: autoUpdateEnabled,
            lastSuccessfulCheck: lastSuccessfulCheck,
            lastChecked: { lastCheckedByID[$0.id] },
            interval: interval
        )
        guard !filtersToRefresh.isEmpty else {
            await progressCallback(FilterRefreshProgress(completed: 0, total: 0))
            return RefreshFiltersResult(updated: [], failedCount: 0)
        }

        var updated: [FilterList] = []
        var failedCount = 0
        var allSucceeded = true
        var verifiedTimes: [String: Int64] = [:]
        let now = Int64(Date().timeIntervalSince1970)
        for (filter, result) in await refreshFilters(filtersToRefresh, progressCallback: progressCallback) {
            switch result {
            case .updated:
                updated.append(filter)
                verifiedTimes[filter.id.uuidString] = now
            case .unchanged:
                verifiedTimes[filter.id.uuidString] = now
            case .failed:
                failedCount += 1
                allSucceeded = false
            case .unavailable:
                allSucceeded = false
            }
        }
        await ProtobufDataManager.shared.setFilterLastChecked(verifiedTimes)
        let checkedAllExisting = autoUpdateEnabled && (lastSuccessfulCheck.map { Date().timeIntervalSince($0) >= interval } ?? true)
        if checkedAllExisting && allSucceeded {
            await markRefreshCheckSuccessful()
        }
        return RefreshFiltersResult(updated: updated, failedCount: failedCount)
    }

    private func perFilterLastChecked(for filters: [FilterList]) async -> [UUID: Date] {
        await ProtobufDataManager.shared.waitUntilLoaded()
        return await MainActor.run {
            var result: [UUID: Date] = [:]
            for filter in filters {
                if let time = ProtobufDataManager.shared.getFilterLastChecked(filter.id.uuidString) {
                    result[filter.id] = Date(timeIntervalSince1970: TimeInterval(time))
                }
            }
            return result
        }
    }

    private func refreshFreshnessWindow() async -> (Bool, Date?, TimeInterval) {
        await ProtobufDataManager.shared.waitUntilLoaded()
        return await MainActor.run {
            let enabled = ProtobufDataManager.shared.autoUpdateFiltersEnabled
            let last = ProtobufDataManager.shared.autoUpdateLastSuccessfulTime
            let hours = ProtobufDataManager.shared.autoUpdateIntervalHours
            let intervalHours = hours.isFinite && hours > 0 ? min(max(hours, 1), 24 * 7) : 6
            let lastDate = last > 0 ? Date(timeIntervalSince1970: TimeInterval(last)) : nil
            return (enabled, lastDate, intervalHours * 3600)
        }
    }

    private func markRefreshCheckSuccessful() async {
        await ProtobufDataManager.shared.waitUntilLoaded()
        await ProtobufDataManager.shared.setAutoUpdateLastSuccessfulTime(Int64(Date().timeIntervalSince1970))
    }

    /// Updates selected filters and returns the list of successfully updated filters
    func updateSelectedFilters(
        _ selectedFilters: [FilterList],
        progressCallback: @escaping (FilterRefreshProgress) async -> Void
    ) async -> [FilterList] {
        let now = Int64(Date().timeIntervalSince1970)
        var verifiedTimes: [String: Int64] = [:]
        var succeeded: [FilterList] = []
        for (filter, result) in await refreshFilters(selectedFilters, progressCallback: progressCallback) {
            if result.succeeded {
                succeeded.append(filter)
                verifiedTimes[filter.id.uuidString] = now
            }
        }
        if !verifiedTimes.isEmpty {
            await ProtobufDataManager.shared.setFilterLastChecked(verifiedTimes)
        }
        return succeeded
    }

    /// Checks for updates to userscripts and returns those with available updates.
    /// Reports "checked/total" the same way `checkForUpdates` does for filter lists.
    func checkForScriptUpdates(
        scripts: [UserScript],
        progressCallback: (@Sendable (FilterRefreshProgress) async -> Void)? = nil
    ) async -> [UserScript] {
        let eligibleScripts = scripts.filter {
            $0.isEnabled && !$0.isLocal && $0.isDownloaded && $0.isEligibleForUpdateCheck
        }
        var scriptsWithUpdates: [UserScript] = []
        var checkedCount = 0
        let totalCount = eligibleScripts.count
        await progressCallback?(FilterRefreshProgress(completed: 0, total: totalCount))
        await boundedConcurrentForEach(eligibleScripts, operation: { script in
            let hasUpdate = await self.hasScriptUpdate(for: script)
            return hasUpdate ? script : nil
        }, onResult: { (script: UserScript?) in
            if let script { scriptsWithUpdates.append(script) }
            checkedCount += 1
            await progressCallback?(FilterRefreshProgress(completed: checkedCount, total: totalCount))
        })
        return scriptsWithUpdates
    }

    /// Checks if a specific userscript has an update available
    private func hasScriptUpdate(for script: UserScript) async -> Bool {
        guard !script.isLocal, script.isDownloaded, script.isEligibleForUpdateCheck else {
            return false
        }

        let metaURL = script.resolvedMetaURL
        let downloadURL = script.resolvedDownloadURL

        // Phase 1: Try checking metadata URL if available
        if let metaURL = metaURL {
            do {
                let (data, httpResponse) = try await FilterListFetchChain.loadBounded(
                    URLRequest(url: metaURL),
                    session: urlSession,
                    maxBytes: FilterListTooLargeError.maxBytes
                )
                if httpResponse.statusCode == 200,
                   let onlineContent = String(data: data, encoding: .utf8) {
                    var tempScript = UserScript(name: script.name, content: onlineContent)
                    tempScript.parseMetadata()

                    // If remote version is available, compare versions or treat missing local version as needing update
                    if !tempScript.version.isEmpty {
                        if script.version.isEmpty { return true }
                        return UserScript.isVersionNewer(tempScript.version, than: script.version)
                    }

                    // If the meta URL was the same as the full download URL, compare content directly
                    if metaURL == downloadURL {
                        return onlineContent != script.content
                    }
                }
            } catch {
                await ConcurrentLogManager.shared.error(
                    .userScript, LocalizedStrings.text("Error checking update for script"),
                    metadata: ["script": script.name, "error": LogErrorDescriber.describe(error)])
            }
        }

        // Phase 2: Inconclusive meta check or separate download URL: fall back to full download + content comparison
        guard let downloadURL = downloadURL, downloadURL != metaURL else {
            return false
        }

        do {
            let (data, httpResponse) = try await FilterListFetchChain.loadBounded(
                URLRequest(url: downloadURL),
                session: urlSession,
                maxBytes: FilterListTooLargeError.maxBytes
            )
            guard httpResponse.statusCode == 200,
                  let onlineContent = String(data: data, encoding: .utf8) else {
                return false
            }

            var tempScript = UserScript(name: script.name, content: onlineContent)
            tempScript.parseMetadata()

            if !tempScript.version.isEmpty {
                if script.version.isEmpty { return true }
                return UserScript.isVersionNewer(tempScript.version, than: script.version)
            }

            return onlineContent != script.content
        } catch {
            await ConcurrentLogManager.shared.error(
                .userScript, LocalizedStrings.text("Error checking update for script"),
                metadata: ["script": script.name, "error": LogErrorDescriber.describe(error)])
            return false
        }
    }

    /// Updates selected scripts and returns the list of successfully updated scripts.
    /// Progress is reported as "downloaded/total" and the script being fetched is
    /// published to the apply sheet, mirroring the filter download pass.
    func updateSelectedScripts(
        _ selectedScripts: [UserScript],
        progressCallback: @escaping (FilterRefreshProgress) async -> Void
    ) async -> [UserScript] {
        guard !selectedScripts.isEmpty else {
            await progressCallback(FilterRefreshProgress(completed: 0, total: 0))
            return []
        }

        let scriptsToUpdate = selectedScripts.filter { !$0.isLocal && $0.isEligibleForUpdateCheck }
        guard !scriptsToUpdate.isEmpty else {
            await progressCallback(FilterRefreshProgress(completed: 0, total: 0))
            return []
        }
        let total = scriptsToUpdate.count
        #if os(macOS)
        let maxConcurrent = 4
        #else
        let maxConcurrent = 3
        #endif

        var completedSteps = 0
        var updatedScripts: [UserScript] = []
        await progressCallback(FilterRefreshProgress(completed: 0, total: total))

        await boundedConcurrentForEach(scriptsToUpdate, maxConcurrent: maxConcurrent, operation: { script in
            await MainActor.run {
                self.filterListManager?.applyProgressViewModel.updateCurrentScript(script.name)
            }
            guard let manager = self.userScriptManager else {
                return (script, false)
            }
            let success = await manager.updateUserScript(script, showAlerts: false)
            return (script, success)
        }, onResult: { (script, success) in
            if success {
                if let updated = await self.userScriptManager?.userScript(withId: script.id) {
                    updatedScripts.append(updated)
                }
                await ConcurrentLogManager.shared.info(
                    .userScript, LocalizedStrings.text("Successfully updated script"), metadata: ["script": script.name])
            } else {
                await ConcurrentLogManager.shared.error(
                    .userScript, LocalizedStrings.text("Failed to update script"), metadata: ["script": script.name])
            }

            completedSteps += 1
            await progressCallback(FilterRefreshProgress(completed: completedSteps, total: total))
        })
        await MainActor.run {
            self.filterListManager?.applyProgressViewModel.updateCurrentScript("")
        }

        return updatedScripts
    }
}
