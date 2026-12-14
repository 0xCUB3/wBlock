import SwiftUI
import wBlockCoreService

extension AppFilterManager {
    // MARK: - List Management
    private func setFilterActionError(_ message: String) {
        statusDescription = message
        hasError = true
    }

    private func validateUserListInput(name: String, content: String) -> (name: String, content: String)? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = FilterListContentProcessing.userListContent(from: content)
        guard !trimmedName.isEmpty else {
            setFilterActionError(LocalizedStrings.text("Title is required.", comment: "User list validation error"))
            return nil
        }
        guard !trimmedContent.isEmpty else {
            setFilterActionError(LocalizedStrings.text("User list is empty.", comment: "User list validation error"))
            return nil
        }
        if let message = Self.userListContentError(content) {
            setFilterActionError(message)
            return nil
        }
        return (trimmedName, trimmedContent)
    }

    private func writeUserListContent(_ content: String, for filter: FilterList, failureLogMessage: String) -> Bool {
        guard let destinationURL = loader.localFileURL(for: filter) else {
            setFilterActionError(LocalizedStrings.text("Failed to access shared storage.", comment: "Shared storage access error"))
            return false
        }
        do {
            try content.write(to: destinationURL, atomically: true, encoding: .utf8)
            return true
        } catch {
            setFilterActionError(LocalizedStrings.text("Failed to save user list.", comment: "User list save error"))
            Task {
                await ConcurrentLogManager.shared.error(.system, failureLogMessage, metadata: ["error": LogErrorDescriber.describe(error)])
            }
            return false
        }
    }

    func addFilterList(
        name: String,
        urlString: String,
        category: FilterListCategory = .custom,
        hasUserProvidedName: Bool = false,
        hasUserProvidedDescription: Bool = false,
        isSelected: Bool = true,
        description: String? = nil,
        languages: [String] = [],
        annoyanceTopic: String? = nil
    ) {
        guard let url = FilterListURLSupport.validatedRemoteURL(from: urlString) else {
            setFilterActionError(LocalizedStrings.format("Invalid URL provided: %@", comment: "Custom filter validation error", urlString))
            Task {
                await ConcurrentLogManager.shared.error(
                    .system, LocalizedStrings.text("Invalid URL provided for new filter list"), metadata: ["url": urlString])
            }
            return
        }

        if hasFilterList(at: url) {
            setFilterActionError(LocalizedStrings.format("Filter list with this URL already exists: %@", comment: "Custom filter duplicate URL error", url.absoluteString))
            Task {
                await ConcurrentLogManager.shared.error(
                    .system, LocalizedStrings.text("Filter list with URL already exists"), metadata: ["url": url.absoluteString])
            }
            return
        }

        CloudSyncManager.shared.clearDeletedCustomListURL(url.absoluteString)

        let newName = Self.singleLineUserMetadata(name)
        let trimmedDescription = description.map(Self.singleLineUserMetadata)
        let newFilter = FilterList(
            id: UUID(),
            name: newName.isEmpty ? (url.host ?? LocalizedStrings.text("Custom Filter", comment: "Default custom filter name")) : newName,
            url: url, category: category, isCustom: true, isSelected: isSelected,
            description: trimmedDescription ?? "", sourceRuleCount: nil,
            languages: Self.regionalLanguages(languages, category: category),
            annoyanceTopic: Self.normalizedAnnoyanceTopic(annoyanceTopic, category: category),
            hasUserProvidedName: hasUserProvidedName, hasUserProvidedDescription: hasUserProvidedDescription)
        addCustomFilterList(newFilter)
    }

    /// Only Regional lists carry languages; they drive the flags and the Regional recommendations (#921).
    static func regionalLanguages(_ languages: [String], category: FilterListCategory) -> [String] {
        category == .foreign ? Array(Set(languages.map { $0.lowercased() })).sorted() : []
    }

    /// Only custom Annoyances lists carry a non-Other subcategory (#1142).
    static func normalizedAnnoyanceTopic(_ topic: String?, category: FilterListCategory) -> String? {
        guard category == .annoyances, let topic, let parsed = AnnoyanceTopic(rawValue: topic), parsed != .other else { return nil }
        return parsed.rawValue
    }

    private static func singleLineUserMetadata(_ value: String) -> String {
        value.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func addUserList(
        name: String,
        description: String? = nil,
        content: String,
        category: FilterListCategory = .custom,
        isSelected: Bool = true,
        lastUpdated: Date = Date(),
        languages: [String] = [],
        annoyanceTopic: String? = nil
    ) {
        guard let valid = validateUserListInput(name: name, content: content) else { return }
        let trimmedDescription = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let id = UUID()
        let newFilter = FilterList(
            id: id, name: valid.name, url: URL(string: "wblock://userlist/\(id.uuidString)")!,
            category: category, isCustom: true, isSelected: isSelected, description: trimmedDescription,
            sourceRuleCount: FilterList.countRules(in: valid.content), lastUpdated: lastUpdated,
            languages: Self.regionalLanguages(languages, category: category),
            annoyanceTopic: Self.normalizedAnnoyanceTopic(annoyanceTopic, category: category)
        )
        guard writeUserListContent(valid.content, for: newFilter, failureLogMessage: LocalizedStrings.text("Failed saving user list")) else { return }

        addCustomFilterListWithoutFetch(newFilter)
        refreshPendingChanges()
        statusDescription = LocalizedStrings.text("User list added. Apply changes to enable it.", comment: "User list added status")
        hasError = false
    }

    /// Canonical identity key for deduplicating URLs that resolve to the same
    /// built-in list (e.g. AdGuard Safari vs uBlock builds).
    static func canonicalIdentityKey(for url: URL) -> String {
        let address = FilterListLoader.migratedURL(for: url.absoluteString) ?? url
        return FilterListURLSupport.identityKey(for: address)
    }

    /// Returns the existing filter list matching `url` under any spelling of its
    /// address or a migrated/alias address of a built-in list.
    func existingFilterList(at url: URL) -> FilterList? {
        let address = FilterListLoader.migratedURL(for: url.absoluteString) ?? url
        return filterLists.first {
            FilterListURLSupport.isSameList($0.url, url) || FilterListURLSupport.isSameList($0.url, address)
        }
    }

    /// Whether a list at `url` exists, under any spelling of its address or an
    /// old address of a built-in list (FilterListLoader.migratedURL).
    func hasFilterList(at url: URL) -> Bool {
        existingFilterList(at: url) != nil
    }

    func removeFilterList(_ listToRemove: FilterList) {
        removeCustomFilterList(listToRemove)
    }

    func addCustomFilterList(_ filter: FilterList) {
        guard !hasFilterList(at: filter.url) else {
            Task {
                await ConcurrentLogManager.shared.warning(
                    .system, LocalizedStrings.text("Custom filter with URL already exists"),
                    metadata: ["url": filter.url.absoluteString])
            }
            return
        }
        filterLists.append(filter)
        filterLists = deduplicateFilterIDs(filterLists)
        saveFilterListsCoalesced()
        refreshPendingChanges()

        Task {
            await ConcurrentLogManager.shared.info(.system, LocalizedStrings.text("Added custom filter"), metadata: ["filter": filter.name])
            if await filterUpdater.fetchAndProcessFilter(filter) {
                let currentName = filterLists.first(where: { $0.id == filter.id })?.name ?? filter.name
                await ConcurrentLogManager.shared.info(
                    .filterUpdate, LocalizedStrings.text("Successfully downloaded custom filter"), metadata: ["filter": currentName])
                refreshPendingChanges()
                statusDescription = LocalizedStrings.format(
                    "Filter '%@' added successfully. Apply changes to enable it.", comment: "Custom filter added status", currentName)
                hasError = false
                saveFilterListsCoalesced()
                await checkForDuplicateLists()
            } else {
                await ConcurrentLogManager.shared.error(
                    .filterUpdate, LocalizedStrings.text("Failed to download custom filter"), metadata: ["filter": filter.name])
                guard filterLists.contains(where: { $0.id == filter.id }), !loader.filterFileExists(filter) else { return }
                acknowledgeUndownloadedFilter(filter.id)
                setFilterActionError(LocalizedStrings.text(
                    "Couldn't download this filter list. It was kept as not downloaded.",
                    comment: "Custom filter download failure; list is retained"))
            }
        }
    }

    internal func addCustomFilterListWithoutFetch(_ filter: FilterList) {
        guard !hasFilterList(at: filter.url) else { return }
        filterLists.append(filter)
        filterLists = deduplicateFilterIDs(filterLists)
        saveFilterListsCoalesced()
        refreshPendingChanges()

        Task {
            await ConcurrentLogManager.shared.info(
                .system, LocalizedStrings.text("Added user list"),
                metadata: ["filter": filter.name, "url": filter.url.absoluteString]
            )
        }
    }

    /// Drops downloaded state only after a remote filter or userscript is disabled and applied.
    /// The definition metadata remains so re-enabling can fetch the source again. What comes
    /// back is the latest revision, so anything not updating automatically keeps its download.
    @discardableResult
    func clearDownloadedStateForDeselectedRemoteFilters(
        appliedFilters: [FilterList],
        disabledScriptIDs: Set<UUID>
    ) async -> Bool {
        let scriptsCleared = await (filterUpdater.userScriptManager ?? UserScriptManager.shared)
            .removeDisabledRemoteScriptDownloads(disabledScriptIDs: disabledScriptIDs)
        if !scriptsCleared {
            await recordDownloadedStateCleanupFailure(filters: [], error: "Remote userscript cache cleanup failed")
            return false
        }
        let deselectedIDs = Set(appliedFilters.filter { !$0.isSelected }.map(\.id))
        let autoUpdateEnabled = dataManager.autoUpdateFiltersEnabled
        let filtersToClear = filterLists.filter {
            deselectedIDs.contains($0.id) && !$0.isSelected
                && $0.effectivelyUpdatesAutomatically(categoryEnabled: autoUpdateEnabled)
        }
        guard !filtersToClear.isEmpty else { return true }

        guard let containerURL = loader.getSharedContainerURL() else {
            await recordDownloadedStateCleanupFailure(
                filters: filtersToClear,
                error: "Shared app-group directory is unavailable"
            )
            return false
        }

        var failures: [String] = []
        for filter in filtersToClear {
            do {
                try ContentBlockerIncrementalCache.removeFilterCacheFiles(
                    for: filter,
                    containerURL: containerURL
                )
            } catch {
                failures.append("\(filter.name): \(LogErrorDescriber.describe(error))")
            }
        }

        guard failures.isEmpty else {
            await recordDownloadedStateCleanupFailure(
                filters: filtersToClear,
                error: failures.joined(separator: "; ")
            )
            return false
        }

        // Every field write on the published array re-renders the whole list, and
        // seven per disabled filter froze the UI after each Apply. Publish once.
        var lists = filterLists
        for filter in filtersToClear {
            guard let index = lists.firstIndex(where: { $0.id == filter.id }) else { continue }
            lists[index].version = ""
            lists[index].sourceRuleCount = nil
            lists[index].rawSourceRuleCount = nil
            lists[index].lastUpdated = nil
            lists[index].etag = nil
            lists[index].serverLastModified = nil
            lists[index].limitExceededReason = nil
        }
        if lists != filterLists { filterLists = lists }
        await dataManager.setFilterValidators(Dictionary(uniqueKeysWithValues: filtersToClear.map {
            ($0.id.uuidString, (etag: String?.none, lastModified: String?.none))
        }))

        await saveFilterLists()
        refreshDownloadedFilterIDs()
        return true
    }

    private func recordDownloadedStateCleanupFailure(filters: [FilterList], error: String) async {
        let names = filters.map(\.name).joined(separator: ", ")
        let message = LocalizedStrings.text(
            "Failed to clear downloaded content; apply again to retry.",
            comment: "Remote filter or userscript download cleanup failure status"
        )
        hasError = true
        statusDescription = message
        applyProgressViewModel.markFailed(message: message)
        applyProgressViewModel.updateIsLoading(false)
        markNonSelectionChangesPending()
        await ConcurrentLogManager.shared.error(
            .filterApply,
            message,
            metadata: ["filters": names, "error": error, "action": "Apply again to retry"]
        )
    }

    func removeCustomFilterList(_ filter: FilterList, recordDeletion: Bool = true) {
        if filter.isCustom && recordDeletion {
            CloudSyncManager.shared.recordDeletedCustomListURL(filter.url.absoluteString)
        }

        let removedIDs = filterLists.compactMap { existing -> UUID? in
            guard existing.id == filter.id || (existing.isCustom && existing.url == filter.url) else {
                return nil
            }
            return existing.id
        }
        filterLists.removeAll { $0.id == filter.id || ($0.isCustom && $0.url == filter.url) }
        PendingFilterUpdateRevisions.remove(filterIDs: Set(removedIDs.map { $0.uuidString }))
        refreshPendingChanges()
        Task { @MainActor [weak self] in
            guard let self else { return }
            for id in removedIDs {
                await self.dataManager.removeFilterList(withId: id)
            }
            await self.saveFilterLists()
        }

        if let containerURL = loader.getSharedContainerURL() {
            _ = try? ContentBlockerIncrementalCache.removeFilterCacheFiles(
                for: filter,
                containerURL: containerURL
            )
        }
        Task {
            await ConcurrentLogManager.shared.info(
                .system, LocalizedStrings.text("Removed custom filter"), metadata: ["filter": filter.name])
        }
    }

    /// Why pasted, imported, or edited rules can't be saved, or nil. Every
    /// line must be a rule, not just one of them (#943).
    nonisolated static func userListContentError(_ content: String) -> String? {
        if let line = FilterListContentValidator.firstInvalidRuleLine(in: content) {
            return LocalizedStrings.format(
                "Line %d isn’t a valid filter rule.", comment: "User list validation error", line)
        }
        guard FilterListContentValidator.appearsToBeFilterList(content) else {
            return LocalizedStrings.text("That doesn't look like a filter list.", comment: "User list validation error")
        }
        return nil
    }

    @discardableResult
    func updateCustomFilterList(
        id: UUID, name: String, category: FilterListCategory, description: String? = nil,
        languages: [String] = [], annoyanceTopic: String? = nil
    ) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let index = filterListIndex(for: id), filterLists[index].isCustom else {
            setFilterActionError(LocalizedStrings.text("Filter list not found.", comment: "Custom filter lookup error"))
            return false
        }
        if filterLists.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            setFilterActionError(LocalizedStrings.text("A filter list with this name already exists.", comment: "Custom filter duplicate name error"))
            return false
        }

        let oldCategory = filterLists[index].category
        let oldLanguages = filterLists[index].languages
        filterLists[index].name = trimmed
        filterLists[index].category = category
        filterLists[index].languages = Self.regionalLanguages(languages, category: category)
        filterLists[index].annoyanceTopic = Self.normalizedAnnoyanceTopic(annoyanceTopic, category: category)
        filterLists[index].hasUserProvidedName = true
        if let description {
            filterLists[index].description = description.trimmingCharacters(in: .whitespacesAndNewlines)
            filterLists[index].hasUserProvidedDescription = true
        }
        saveFilterListsCoalesced()

        if oldCategory != category || oldLanguages != filterLists[index].languages {
            markNonSelectionChangesPending()
            statusDescription = LocalizedStrings.text("Filter list updated. Apply changes to enable it.", comment: "Custom filter updated status")
        }
        hasError = false

        Task {
            await ConcurrentLogManager.shared.info(
                .system, LocalizedStrings.text("Updated custom filter list"),
                metadata: ["filterId": id.uuidString, "name": trimmed, "category": category.rawValue])
        }
        return true
    }

    func updateUserList(
        id: UUID, name: String, description: String, category: FilterListCategory,
        content: String, expectedOriginalContent: String? = nil
    ) {
        guard !isApplyInFlight else {
            statusDescription = LocalizedStrings.text("Apply already in progress.", comment: "User list edit blocked during apply")
            return
        }
        guard let valid = validateUserListInput(name: name, content: content) else { return }
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let index = filterListIndex(for: id), filterLists[index].isCustom else {
            setFilterActionError(LocalizedStrings.text("User list not found.", comment: "User list lookup error"))
            return
        }
        let filter = filterLists[index]
        guard filter.isInlineUserList else {
            setFilterActionError(LocalizedStrings.text("Only pasted user lists can be edited.", comment: "User list edit restriction"))
            return
        }
        if filterLists.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(valid.name) == .orderedSame }) {
            setFilterActionError(LocalizedStrings.text("A filter list with this name already exists.", comment: "Custom filter duplicate name error"))
            return
        }

        let diskContent = loader.readLocalFilterContent(filter)
        let normalizedExpected = expectedOriginalContent.map(FilterListContentProcessing.userListContent(from:))
        if valid.name == filter.name, trimmedDescription == filter.description, category == filter.category,
           normalizedExpected == valid.content || (normalizedExpected == nil && diskContent == valid.content) {
            hasError = false
            return
        }
        if let normalizedExpected, let diskContent,
           FilterListContentProcessing.userListContent(from: diskContent) != normalizedExpected {
            setFilterActionError(LocalizedStrings.text(
                "This list was updated on another device while you were editing. Tap Done again to save your version, or Cancel to keep the updated rules.",
                comment: "User list sync conflict error"))
            return
        }
        guard writeUserListContent(valid.content, for: filter, failureLogMessage: LocalizedStrings.text("Failed saving user list edits")) else { return }

        filterLists[index].name = valid.name
        filterLists[index].description = trimmedDescription
        filterLists[index].category = category
        filterLists[index].sourceRuleCount = FilterList.countRules(in: valid.content)
        filterLists[index].lastUpdated = Date()

        saveFilterListsCoalesced()
        markNonSelectionChangesPending()
        statusDescription = LocalizedStrings.text("User list updated. Apply changes to enable it.", comment: "User list updated status")
        hasError = false
    }

    // Set the UserScriptManager for the filter updater
    public func setUserScriptManager(_ userScriptManager: UserScriptManager) {
        filterUpdater.userScriptManager = userScriptManager
    }
}
