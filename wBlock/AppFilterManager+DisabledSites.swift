import Foundation
#if os(macOS)
import SafariServices
#endif
import wBlockCoreService

@MainActor
private var disabledSitesApplyRetryTask: Task<Void, Never>?
@MainActor
private var activeDNRRefreshTask: Task<Bool, Never>?
@MainActor
private var dnrRefreshNeedsRerun = false
@MainActor
private var dnrRefreshPendingDisabledSites: [String]?

extension AppFilterManager {
    /// Sets up an observer to automatically rebuild content blockers when disabled sites change
    func setupDisabledSitesObserver() {
        // Store the last known disabled sites to detect changes.
        lastKnownDisabledSites = effectiveFilterDisabledSites()


        disabledSitesDirectoryMonitor.stop()
        

        guard let directoryURL = dataManager.protobufDataDirectoryURL() else {
            Task {
                await ConcurrentLogManager.shared.warning(
                    .whitelist,
                    LocalizedStrings.text("Disabled sites monitor unavailable (no protobuf data directory)"),
                    metadata: [:]
                )
            }
            return
        }

        guard disabledSitesDirectoryMonitor.start(directoryURL: directoryURL, onChange: { [weak self] in
            Task { @MainActor [weak self] in
                await self?.checkForDisabledSitesChanges()
            }
        }) else {
            Task {
                await ConcurrentLogManager.shared.warning(
                    .whitelist,
                    LocalizedStrings.text("Failed to start disabled sites monitor"),
                    metadata: ["directory": directoryURL.path]
                )
            }
            return
        }
    }

    /// Returns the normalized union used only for content filtering.
    func effectiveFilterDisabledSites() -> [String] {
        DisabledSitesNormalizer.effectiveFilterDisabledDomains(
            master: dataManager.disabledSites,
            filterOnly: dataManager.filterDisabledSites
        )
    }

    nonisolated static func notifyDNRRulesChanged() {
        #if os(macOS)
        if SafariProcessAvailability.isSafariOrTechnologyPreviewRunning {
            SFSafariApplication.dispatchMessage(
                withName: "wblock:dnrRulesChanged",
                toExtensionWithIdentifier: "skula.wBlock.wBlock-Scripts",
                userInfo: ["action": "wblock:dnrRulesChanged"]
            ) { _ in }
        }
        #endif
    }

    /// Rewrites the DNR rule files from the lists already on disk, so a
    /// blocked-request count, disabled-site, or regex redirect change applies before the next apply.
    @discardableResult
    func refreshDNRRules(disabledSites overrideDisabledSites: [String]? = nil) async -> Bool {
        guard !BlockingPauseStore.isPaused(.filters) else { return false }
        if let active = activeDNRRefreshTask {
            dnrRefreshNeedsRerun = true
            if let overrideDisabledSites {
                dnrRefreshPendingDisabledSites = overrideDisabledSites
            }
            return await active.value
        }

        var nextOverride = overrideDisabledSites
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            var lastSaved = false
            while true {
                dnrRefreshNeedsRerun = false
                let overrideForPass = nextOverride
                nextOverride = nil
                guard !BlockingPauseStore.isPaused(.filters) else {
                    lastSaved = false
                    break
                }
                let selectedFilters = self.filterLists.filter { $0.isSelected }
                let disabledSites = overrideForPass ?? self.effectiveFilterDisabledSites()
                let blockedCount = self.dataManager.isBlockedRequestCountEnabled
                lastSaved = await Task.detached(priority: .userInitiated) {
                    (try? RemoveParamDNRRuleGenerator.saveRules(
                        for: selectedFilters,
                        disabledSites: disabledSites,
                        blockedCount: blockedCount,
                        groupIdentifier: GroupIdentifier.shared.value
                    )) != nil
                }.value
                if lastSaved { Self.notifyDNRRulesChanged() }
                if !dnrRefreshNeedsRerun { break }
                nextOverride = dnrRefreshPendingDisabledSites
                dnrRefreshPendingDisabledSites = nil
            }
            return lastSaved
        }
        activeDNRRefreshTask = task
        let result = await task.value
        if activeDNRRefreshTask == task {
            activeDNRRefreshTask = nil
        }
        return result
    }

    /// Checks for changes in disabled sites and triggers fast rebuild if needed
    @MainActor
    func checkForDisabledSitesChanges() async {
        // Only reload protobuf data when the shared file actually changed.
        let didRefresh = await dataManager.refreshFromDiskIfModified()
        let currentDisabledSites = effectiveFilterDisabledSites()
        guard didRefresh || currentDisabledSites != lastKnownDisabledSites else { return }

        if didRefresh {
            // Sync per-list site exclusions changed from the Safari extension popover.
            let diskByID = Dictionary(dataManager.getFilterLists().map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
            var syncedListSiteScopes = false
            for index in filterLists.indices {
                guard let diskList = diskByID[filterLists[index].id] else { continue }
                if filterLists[index].excludedSites != diskList.excludedSites
                    || filterLists[index].selectedSites != diskList.selectedSites
                    || filterLists[index].onlySelectedSites != diskList.onlySelectedSites {
                    filterLists[index].excludedSites = diskList.excludedSites
                    filterLists[index].selectedSites = diskList.selectedSites
                    filterLists[index].onlySelectedSites = diskList.onlySelectedSites
                    syncedListSiteScopes = true
                }
            }
            if syncedListSiteScopes {
                markNonSelectionChangesPending()
            }
        }

        if currentDisabledSites != lastKnownDisabledSites {
            if ContentBlockerService.isDisabledSitesApplyInProgress(
                groupIdentifier: GroupIdentifier.shared.value
            ) {
                scheduleDisabledSitesApplyRetry()
                return
            }

            await ConcurrentLogManager.shared.info(
                .whitelist, LocalizedStrings.text("Disabled sites changed, fast rebuilding content blockers"),
                metadata: [
                    "previousCount": "\(lastKnownDisabledSites.count)",
                    "newCount": "\(currentDisabledSites.count)",
                ])

            // Only rebuild if we have applied filters (don't rebuild on startup). Keep the
            // old snapshot until the complete fast transaction succeeds so failures stay dirty.
            if !hasUnappliedChanges && lastRuleCount > 0 {
                await fastApplyDisabledSitesChanges()
            } else {
                lastKnownDisabledSites = currentDisabledSites
            }
        }
    }

    /// Retries the directory-monitor check after an extension-owned site toggle
    /// has had time to finish its Safari reload. Replacing the task coalesces
    /// repeated filesystem events without marking the app state dirty.
    private func scheduleDisabledSitesApplyRetry() {
        disabledSitesApplyRetryTask?.cancel()
        disabledSitesApplyRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.checkForDisabledSitesChanges()
        }
    }

    /// Fast rebuild for disabled sites changes only - skips SafariConverterLib conversion.
    /// It uses the same exclusivity gate as the full apply pipeline.
    func fastApplyDisabledSitesChanges() async {
        let started = await performExclusiveApply {
            _ = await self.performFastDisabledSitesApply()
        }
        if !started {
            // Retry once after the active apply instead of polling during a long conversion.
            markNonSelectionChangesPending()
            lastApplySucceeded = false
            scheduleAutoApplyDebounce()
        }
    }

    private func performFastDisabledSitesApply() async -> Bool {
        let appliedSnapshot = effectiveFilterDisabledSites()
        await MainActor.run {
            self.isLoading = true
            self.statusDescription = LocalizedStrings.text(
                "Updating disabled sites...",
                comment: "Disabled sites update status"
            )
        }
        let disabledSites = appliedSnapshot
        await ConcurrentLogManager.shared.info(
            .whitelist, LocalizedStrings.text("Fast applying disabled sites changes without full conversion"),
            metadata: [:])

        // Refresh DNR rules alongside the content blocker update so Site Settings
        // changes do not leave removeparam or blocked-count DNR rules stale.
        async let dnrRefresh = refreshDNRRules(disabledSites: disabledSites)

        // Get all platform targets that need updating
        let currentPlatform = self.currentPlatform
        let platformTargets = await Task.detached {
            ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        }.value

        let updateResult = await Self.fastUpdateDisabledSitesTargets(
            platformTargets,
            disabledSites: disabledSites
        )
        let targetsToReload = updateResult.targetsToReload
        let updateFailureCount = updateResult.failures.count
        for failure in updateResult.failures {
            await ConcurrentLogManager.shared.error(
                .whitelist,
                LocalizedStrings.text("Failed to update disabled sites for blocker"),
                error: failure.error,
                metadata: ["blocker": failure.name]
            )
        }

        let reloadSummary = await Self.reloadDisabledSitesTargetsInParallel(targetsToReload)
        await dnrRefresh
        let skippedCount = reloadSummary.skippedTargets
        let reloadTime = String(format: "%.2fs", Double(reloadSummary.reloadDurationMs) / 1000)

        let succeeded = updateFailureCount == 0 && reloadSummary.failedTargets == 0

        await MainActor.run {
            self.lastReloadTime = reloadTime
            self.lastFastUpdateTime = reloadTime
            self.fastUpdateCount += 1
            self.isLoading = false
            // Do not clear the dirty/error state on a partial update. The directory monitor
            // will retry because lastKnownDisabledSites is advanced only on success.
            self.hasError = !succeeded
            self.lastApplySucceeded = succeeded
            if !succeeded {
                self.markNonSelectionChangesPending()
            }

            if succeeded {
                self.statusDescription = LocalizedStrings.format(
                    "Disabled sites updated successfully in %@ (fast update #%d)",
                    comment: "Disabled sites update success status",
                    reloadTime,
                    self.fastUpdateCount
                )
            } else {
                self.statusDescription = LocalizedStrings.format(
                    "Updated %d/%d extensions in %@",
                    comment: "Disabled sites partial update status",
                    reloadSummary.reloadedTargets + reloadSummary.skippedTargets,
                    targetsToReload.count + updateFailureCount,
                    reloadTime
                )
            }
        }

        await ConcurrentLogManager.shared.info(
            .whitelist, LocalizedStrings.text("Fast disabled sites update completed"),
            metadata: [
                "successCount": "\(reloadSummary.reloadedTargets)",
                "totalCount": "\(targetsToReload.count)",
                "updateFailureCount": "\(updateFailureCount)",
                "skippedCount": "\(skippedCount)",
                "skippedNames": reloadSummary.skippedNames.joined(separator: ","),
                "failedCount": "\(reloadSummary.failedTargets)",
                "reloadTime": reloadTime,
            ])

        if succeeded {
            lastKnownDisabledSites = appliedSnapshot
            // If a newer snapshot arrived during the update, immediately schedule one
            // follow-up rather than publishing the intermediate snapshot as current.
            if effectiveFilterDisabledSites() != appliedSnapshot {
                markNonSelectionChangesPending()
                scheduleAutoApplyDebounce()
            }
        }
        return succeeded
    }

    nonisolated private static func fastUpdateDisabledSitesTargets(
        _ targets: [ContentBlockerTargetInfo],
        disabledSites: [String]
    ) async -> (targetsToReload: [ContentBlockerTargetInfo], failures: [(name: String, error: Error)]) {
        let maxConcurrent = ContentBlockerReloadPolicy.defaultConcurrency(interactive: true)
        var orderedOutcomes = Array<Result<ContentBlockerTargetInfo, any Error>?>(repeating: nil, count: targets.count)
        await boundedConcurrentForEach(Array(targets.enumerated()), maxConcurrent: maxConcurrent, operation: { index, targetInfo in
            do {
                _ = try ContentBlockerService.fastUpdateDisabledSites(
                    groupIdentifier: GroupIdentifier.shared.value,
                    targetRulesFilename: targetInfo.rulesFilename,
                    disabledSites: disabledSites,
                    includeAdvancedRules: false
                )
                return (index, Result<ContentBlockerTargetInfo, any Error>.success(targetInfo))
            } catch {
                return (index, Result<ContentBlockerTargetInfo, any Error>.failure(error))
            }
        }, onResult: { index, outcome in
            orderedOutcomes[index] = outcome
        })

        var targetsToReload: [ContentBlockerTargetInfo] = []
        var failures: [(name: String, error: Error)] = []
        for (index, outcome) in orderedOutcomes.enumerated() {
            switch outcome {
            case .success(let targetInfo):
                targetsToReload.append(targetInfo)
            case .failure(let error):
                failures.append((targets[index].displayName, error))
            case nil:
                break
            }
        }
        return (targetsToReload, failures)
    }

    nonisolated private static func reloadDisabledSitesTargetsInParallel(_ targets: [ContentBlockerTargetInfo]) async -> (
        reloadedTargets: Int,
        skippedTargets: Int,
        failedTargets: Int,
        reloadDurationMs: Int,
        skippedNames: [String]
    ) {
        var reloadedTargets = 0
        var skippedTargets = 0
        var failedTargets = 0
        var skippedNames: [String] = []
        let pass = await ContentBlockerReloadPolicy.reloadPass(
            targets,
            groupIdentifier: GroupIdentifier.shared.value,
            maxConcurrent: ContentBlockerReloadPolicy.defaultConcurrency(interactive: true)
        )
        for (target, result) in pass.results {
            if result.skipped {
                skippedTargets += 1
                skippedNames.append(target.displayName)
            } else if result.success {
                reloadedTargets += 1
            } else {
                failedTargets += 1
                await ConcurrentLogManager.shared.error(
                    .whitelist,
                    LocalizedStrings.text("Failed to reload content blocker"),
                    metadata: [
                        "blocker": target.displayName,
                        "bundleId": target.bundleIdentifier,
                        "attempts": "\(result.attempts)",
                        "error": result.failureReason ?? "unknown",
                    ]
                )
            }
        }
        return (reloadedTargets, skippedTargets, failedTargets, pass.durationMs, skippedNames)
    }
}
