import SwiftUI
import wBlockCoreService

extension AppFilterManager {
    func updateVersionsAndCounts() async {
        let initiallyLoadedLists = self.filterLists
        let updater = self.filterUpdater
        let updatedListsFromServer = await Task.detached(priority: .utility) {
            await updater.updateMissingVersionsAndCounts(filterLists: initiallyLoadedLists)
        }.value

        // Merge only the two fields the refresh computes, and only where the live list
        // still holds the snapshot value, so concurrent edits and syncs survive.
        var newFilterLists = self.filterLists
        var changed = false
        for (snapshot, updated) in zip(initiallyLoadedLists, updatedListsFromServer) {
            guard snapshot.id == updated.id,
                  let index = newFilterLists.firstIndex(where: { $0.id == snapshot.id })
            else { continue }
            if updated.version != snapshot.version, newFilterLists[index].version == snapshot.version {
                newFilterLists[index].version = updated.version
                changed = true
            }
            if updated.sourceRuleCount != snapshot.sourceRuleCount,
               newFilterLists[index].sourceRuleCount == snapshot.sourceRuleCount {
                newFilterLists[index].sourceRuleCount = updated.sourceRuleCount
                changed = true
            }
        }
        guard changed else { return }
        self.filterLists = newFilterLists
        saveFilterListsCoalesced()
    }

    enum UpdateCheckScope { case filters, scripts, all }
    enum UpdateCheckPresentation { case blocking, refresh }

    func checkForUpdates(
        scope: UpdateCheckScope = .all,
        presentation: UpdateCheckPresentation = .blocking
    ) async {
        // Standard layout applies updates directly; only Show All Lists reviews them
        // first (#1150). Decided here so menus, shortcuts and refreshes all agree.
        let autoApply = UserDefaults.standard.string(forKey: AppMode.storageKey) != AppMode.advanced.rawValue
        // A running auto-update is already checking and applying the same lists;
        // show its progress instead of ignoring the request.
        guard !isAutoUpdateRunning else {
            if !autoApply {
                showBackgroundApplyProgress()
            }
            return
        }
        clearBasicUpToDateStatus()
        if presentation == .refresh || autoApply {
            suppressBlockingOverlay = true
        }
        updateCheckProgress = nil
        showingNoUpdatesAlert = false
        isLoading = true
        defer {
            isLoading = false
            updateCheckProgress = nil
            if presentation == .refresh || autoApply {
                suppressBlockingOverlay = false
            }
            drainFollowUpBasicApplyIfNeeded()
        }

        // Holds off an auto-update run until the check ends, after waiting out
        // one that already started. One that ran alongside the check closed
        // the review sheet when it finished.
        await SharedAutoUpdateManager.shared.beginForegroundWork()
        defer { Task { await SharedAutoUpdateManager.shared.endForegroundWork() } }

        statusDescription = LocalizedStrings.text("Checking for updates...", comment: "Update check status")
        progress = 0
        // The helper may already have downloaded what the server now calls current.
        await adoptPersistedDownloadMetadata()

        switch scope {
        case .filters:
            await checkEnabledFilterUpdates()
            availableScriptUpdates = []
        case .scripts:
            availableUpdates = []
            await checkUserScriptUpdates()
        case .all:
            await checkEnabledFilterUpdates()
            await checkUserScriptUpdates()
        }

        let totalUpdates = availableUpdates.count + availableScriptUpdates.count
        if totalUpdates > 0 {
            if autoApply {
                let filtersToUpdate = availableUpdates.filter(\.updatesAutomatically)
                let scriptsToUpdate = availableScriptUpdates.filter(\.updatesAutomatically)
                if filtersToUpdate.isEmpty && scriptsToUpdate.isEmpty {
                    showBasicUpToDateBriefly()
                } else {
                    await downloadAndApplySelectedUpdates(
                        filters: filtersToUpdate,
                        scripts: scriptsToUpdate,
                        showProgressSheet: false
                    )
                }
            } else {
                applyProgressViewModel.presentReview()
                showingApplyProgressSheet = true
                Haptics.play(.found)
                statusDescription = totalUpdates == 1
                    ? LocalizedStrings.text("Found 1 update available.", comment: "Single update found status")
                    : LocalizedStrings.format(
                        "Found %d updates available.",
                        comment: "Plural updates found status",
                        totalUpdates
                    )
            }
        } else {
            if autoApply {
                showBasicUpToDateBriefly()
            } else {
                showingNoUpdatesAlert = true
            }
            Haptics.play(.upToDate)
            statusDescription = LocalizedStrings.text("No updates available.", comment: "No updates status")
            Task {
                await ConcurrentLogManager.shared.info(
                    .autoUpdate, LocalizedStrings.text("No updates available"), metadata: [:])
            }
        }
    }

    private func makeCheckProgressHandler(
        status: @escaping @Sendable (FilterListUpdater.FilterRefreshProgress) -> String
    ) -> @Sendable (FilterListUpdater.FilterRefreshProgress) async -> Void {
        { checkProgress in
            await MainActor.run {
                self.updateCheckProgress = checkProgress
                self.progress = checkProgress.fraction
                self.statusDescription = status(checkProgress)
            }
        }
    }

    private func checkEnabledFilterUpdates() async {
        await updateVersionsAndCounts()
        availableUpdates = await filterUpdater.checkForUpdates(
            filterLists: filterLists.filter(\.isSelected),
            progressCallback: makeCheckProgressHandler(status: Self.checkingStatus(for:))
        )
    }

    static func checkingStatus(for checkProgress: FilterListUpdater.FilterRefreshProgress) -> String {
        LocalizedStrings.text("Checking for updates...", comment: "Update check status")
    }

    private func checkUserScriptUpdates() async {
        let userScriptManager = filterUpdater.userScriptManager ?? UserScriptManager.shared
        await userScriptManager.waitUntilReady()
        if filterUpdater.userScriptManager == nil { setUserScriptManager(userScriptManager) }
        availableScriptUpdates = await filterUpdater.checkForScriptUpdates(
            scripts: userScriptManager.userScripts,
            progressCallback: makeCheckProgressHandler(status: Self.checkingScriptsStatus(for:))
        )
    }

    static func checkingScriptsStatus(for checkProgress: FilterListUpdater.FilterRefreshProgress) -> String {
        LocalizedStrings.text("Checking for script updates...", comment: "Script update check status")
    }

    /// Downloads the selected filter/script updates, then runs the shared apply pipeline.
    func downloadAndApplySelectedUpdates(
        filters selectedFilters: [FilterList],
        scripts selectedScripts: [UserScript],
        showProgressSheet: Bool = true
    ) async {
        let started = await performExclusiveApply {
            self.prepareApplyRunState(announcesOutcome: true)
            self.showingApplyProgressSheet = showProgressSheet

            let downloadingStatus = LocalizedStrings.text(
                "Downloading selected updates...",
                comment: "Selected update download status"
            )
            self.statusDescription = downloadingStatus
            self.applyProgressViewModel.updateStageDescription(downloadingStatus)

            let updatableScriptsCount = selectedScripts.filter { !$0.isLocal && $0.isEligibleForUpdateCheck }.count
            if !selectedFilters.isEmpty || updatableScriptsCount > 0 {
                self.applyProgressViewModel.updateFiltersChecked(0, total: selectedFilters.count)
                self.applyProgressViewModel.updateScriptsChecked(0, total: updatableScriptsCount)
            }

            var successfullyUpdatedFilters: [FilterList] = []
            if !selectedFilters.isEmpty {
                successfullyUpdatedFilters = await self.filterUpdater.updateSelectedFilters(
                    selectedFilters,
                    progressCallback: { newProgress in
                        await MainActor.run {
                            self.progress = newProgress.fraction * 0.2
                            self.applyProgressViewModel.updateFiltersChecked(
                                newProgress.completed, total: newProgress.total
                            )
                            self.applyProgressViewModel.updateStageDescription(downloadingStatus)
                        }
                    }
                )

                self.applyProgressViewModel.updateCurrentFilter("")
                self.saveFilterListsCoalesced()
            }

            var successfullyUpdatedScripts: [UserScript] = []
            if !selectedScripts.isEmpty {
                self.applyProgressViewModel.updateCurrentFilter("")
                self.applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: false)

                let scriptsStatus = LocalizedStrings.text(
                    "Downloading selected scripts...",
                    comment: "Selected script download status"
                )
                self.statusDescription = scriptsStatus
                self.applyProgressViewModel.updateStageDescription(scriptsStatus)

                successfullyUpdatedScripts = await self.filterUpdater.updateSelectedScripts(selectedScripts) {
                    newProgress in
                    await MainActor.run {
                        // Keep some headroom for the shared apply pipeline after downloads.
                        self.progress = 0.2 + (newProgress.fraction * 0.1)
                        self.applyProgressViewModel.updateScriptsChecked(
                            newProgress.completed, total: newProgress.total
                        )
                        self.applyProgressViewModel.updateStageDescription(scriptsStatus)
                    }
                }

                let failedCount = selectedScripts.filter { !$0.isLocal && $0.isEligibleForUpdateCheck }.count - successfullyUpdatedScripts.count
                self.applyProgressViewModel.updateScriptsUpdateResult(
                    updated: successfullyUpdatedScripts.count,
                    failed: max(0, failedCount)
                )
            }

            self.applyProgressViewModel.updateFilterUpdatesFound(successfullyUpdatedFilters.count)

            // Continue into the normal apply pipeline (convert / save / reload).
            // Keep the existing progress sheet state so review → progress feels continuous,
            // and skip the automatic pre-apply update pass so the user's selection is respected.
            await self.applyChanges(prepareState: false, skipPreApplyUpdates: true)

            if self.lastApplySucceeded && !self.hasError {
                let updatedFilterIDs = Set(successfullyUpdatedFilters.map(\.id))
                self.availableUpdates.removeAll { updatedFilterIDs.contains($0.id) }

                let updatedScriptIDs = Set(successfullyUpdatedScripts.map(\.id))
                self.availableScriptUpdates.removeAll { updatedScriptIDs.contains($0.id) }
            }
        }

        if !started {
            statusDescription = LocalizedStrings.text(
                "Apply already in progress.",
                comment: "Apply pipeline concurrency guard status"
            )
        }
    }

    func downloadMissingItemsSilently() async {
        defer { activeDownloadingFilterIDs.removeAll() }
        let updater = filterUpdater
        let filtersToDownload = missingFilters
        if !filtersToDownload.isEmpty {
            activeDownloadingFilterIDs.formUnion(filtersToDownload.map(\.id))
            await boundedConcurrentForEach(filtersToDownload, operation: { filter in
                (filter.id, await updater.fetchAndProcessFilter(filter))
            }, onResult: { filterID, downloaded in
                self.activeDownloadingFilterIDs.remove(filterID)
                if downloaded {
                    self.missingFilters.removeAll { $0.id == filterID }
                }
            })
        }

        if let userScriptManager = updater.userScriptManager {
            let scriptsToDownload = missingUserScripts.filter { $0.url != nil }
            await boundedConcurrentForEach(scriptsToDownload, operation: { script in
                (script.id, await userScriptManager.downloadUserScript(script))
            }, onResult: { scriptID, downloaded in
                if downloaded {
                    self.missingUserScripts.removeAll { $0.id == scriptID }
                }
            })
        }

        saveFilterListsCoalesced()
    }
}
