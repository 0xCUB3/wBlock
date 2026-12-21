import CryptoKit
import SwiftUI
import wBlockCoreService
#if os(iOS)
import UIKit
#endif

/// Cooperative cancel flag for the in-flight apply. Expiration callbacks set
/// this off the MainActor so checkpoints can unwind and drop app-group file
/// locks before iOS suspends (0xDEAD10CC).
private enum ApplyCancellation {
    private static let lock = NSLock()
    private static var cancelled = false

    static func reset() { lock.lock(); cancelled = false; lock.unlock() }
    static func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    static var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

#if os(iOS)
@MainActor
private final class ApplyBackgroundTaskHandle {
    private let application: UIApplication
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(application: UIApplication) { self.application = application }

    @discardableResult
    func start(name: String, onExpiration: @escaping @Sendable () -> Void) -> Bool {
        identifier = application.beginBackgroundTask(withName: name) { [weak self] in
            onExpiration()
            Task { @MainActor in self?.end() }
        }
        return identifier != .invalid
    }

    func end() {
        guard identifier != .invalid else { return }
        application.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif

extension AppFilterManager {
    private enum ApplyPipelineError: LocalizedError {
        case emptyRulesSaveFailed(targetName: String)
        case emptyRulesReloadFailed(targetName: String)

        var errorDescription: String? {
            switch self {
            case let .emptyRulesSaveFailed(targetName): "Failed to save cleared rules for \(targetName)."
            case let .emptyRulesReloadFailed(targetName): "Failed to reload \(targetName) after clearing rules."
            }
        }
    }

    private func clearRuleCountsAndSave() async {
        lastRuleCount = 0
        ruleCountsByExtension.removeAll()
        extensionsApproachingLimit.removeAll()
        await saveRuleCounts()
    }

    private func removeDeselectedPendingRevisions(previouslyApplied: Set<UUID>) {
        let deselectedIDs = Set(filterLists.filter { previouslyApplied.contains($0.id) && !$0.isSelected }.map { $0.id.uuidString })
        PendingFilterUpdateRevisions.remove(filterIDs: deselectedIDs)
    }

    private func failApplyRun(
        logMessage: String,
        metadata: [String: String] = [:],
        statusMessage: String? = nil,
        dismissProgressSheet: Bool = false,
        marksUpgradeFailed: Bool = true
    ) async {
        await ConcurrentLogManager.shared.error(.filterApply, logMessage, metadata: metadata)

        // The sheet shows this. A bare "Failed" left the reason in the logs.
        let resolvedStatusMessage = statusMessage ?? metadata["error"].map {
            LocalizedStrings.format("%@: %@", comment: "Apply failed: what failed, then why", logMessage, $0)
        } ?? logMessage
        autoApplyTask?.cancel()
        autoApplyTask = nil
        if marksUpgradeFailed { persistFailedUpgradeRebuildSignature() }
        lastApplySucceeded = false
        hasError = true
        statusDescription = resolvedStatusMessage
        isLoading = false
        applyProgressViewModel.markFailed(message: resolvedStatusMessage)
        if dismissProgressSheet { showingApplyProgressSheet = false }
    }

    private func unwindApplyAfterUserCancel() async {
        await ConcurrentLogManager.shared.info(
            .filterApply, LocalizedStrings.text("Apply cancelled by user", comment: "Apply pipeline user cancel"), metadata: [:])
        isLoading = false
        showingApplyProgressSheet = false
        applyProgressViewModel.announcesOutcome = false
        applyProgressViewModel.updateIsLoading(false)
    }

    /// Reports the compiled allocation, distinguishing Safari's rule-count cap
    /// from wBlock's loader byte budget. `target` is the fullest blocker.
    private static func overLimitStatus(
        _ target: ContentBlockerTargetInfo,
        needed: String, allowed: String, inMegabytes: Bool,
        blockersOver: Int = 1, blockerCount: Int = 1
    ) -> String {
        if inMegabytes, blockersOver > 1 {
            return LocalizedStrings.format(
                "The current allocation exceeds wBlock's size budget in %1$@ of %2$@ content blockers. The largest, %3$@, needs %4$@ MB; the budget is %5$@ MB per blocker on this version of iOS. Turn off some lists below and try again.",
                comment: "Apply failed: several allocations exceed the loader size budget",
                blockersOver.formatted(), blockerCount.formatted(), target.displayName, needed, allowed)
        }
        return inMegabytes
            ? LocalizedStrings.format(
                "The current allocation for %1$@ needs %2$@ MB. wBlock's size budget is %3$@ MB per content blocker on this version of iOS. Turn off some lists below and try again.",
                comment: "Apply failed: an allocation exceeds the loader size budget",
                target.displayName, needed, allowed)
            : LocalizedStrings.format(
                "The current allocation for %1$@ needs %2$@ rules. Safari allows %3$@ per content blocker. Turn off some lists below and try again.",
                comment: "Apply failed: a content blocker is over Safari's rule limit",
                target.displayName, needed, allowed)
    }

    static func megabytes(_ bytes: Int) -> String {
        (Double(bytes) / 1_000_000).formatted(.number.precision(.fractionLength(0...1)).locale(.appCurrent))
    }

    /// Measures each selected list across the shared blocker pool and previews
    /// removing it. Rows fill in as results arrive; the next apply cancels it.
    private func showListRemovalPreviews(
        inMegabytes: Bool, selected: [FilterList],
        targets: [ContentBlockerTargetInfo], disabledSites: [String], zapperRulesText: String?
    ) async {
        // The engine can route any selected list into the full blocker, not
        // just the lists in the earlier category-based mapping.
        let candidates = selected.sorted { ($0.sourceRuleCount ?? 0) > ($1.sourceRuleCount ?? 0) }
        let model = applyProgressViewModel
        let amount: (Int, Int) -> String = { bytes, rules in inMegabytes ? Self.megabytes(bytes) : rules.formatted() }
        model.showLimitFixes(candidates.map { ApplyLimitFix(id: $0.id, name: $0.name) })
        limitPreviewTask?.cancel()
        // Speculative work that compiles every list again: it yields to the
        // UI like the catch-up, which a dual-core iPad needs (1558).
        limitPreviewTask = Task.detached(priority: .utility) {
            let group = GroupIdentifier.shared.value
            let cancelled = { Task.isCancelled }
            await ContentBlockerService.withCompilationScope {
                var sizes: [UUID: Int] = [:]
                ContentBlockerService.measureListSizes(
                    candidates: candidates, targets: targets, disabledSites: disabledSites,
                    groupIdentifier: group, isCancelled: cancelled
                ) { id, bytes, rules in
                    sizes[id] = inMegabytes ? bytes : rules
                    let text = inMegabytes
                        ? LocalizedStrings.format("Across all blockers: %@ MB", comment: "Over-limit fix row: generated JSON size across all blockers", amount(bytes, rules))
                        : LocalizedStrings.format("Across all blockers: %@ rules", comment: "Over-limit fix row: emitted rules across all blockers", amount(bytes, rules))
                    Task { @MainActor in model.updateLimitFix(id) { $0.size = text } }
                }
                let ordered = candidates.enumerated().sorted { a, b in
                    let (l, r) = (sizes[a.element.id] ?? -1, sizes[b.element.id] ?? -1)
                    return l != r ? l > r : a.offset < b.offset
                }.map(\.element)
                await MainActor.run { model.orderLimitFixes(ordered.map(\.id)) }
                ContentBlockerService.previewListRemovals(
                    candidates: ordered, selectedFilters: selected, targets: targets, disabledSites: disabledSites,
                    extraRulesText: { $0.slot == 5 ? zapperRulesText : nil },
                    groupIdentifier: group, isCancelled: cancelled
                ) { preview in
                    let value = amount(preview.largestBytes, preview.largestRules)
                    let detail: String = switch (preview.fits, inMegabytes) {
                    case (true, true): LocalizedStrings.format("Turning it off is enough. The largest blocker would be %@ MB.", comment: "Over-limit fix row", value)
                    case (false, true): LocalizedStrings.format("Turning it off isn't enough. The largest blocker would be %@ MB.", comment: "Over-limit fix row", value)
                    case (true, false): LocalizedStrings.format("Turning it off is enough. The largest blocker would have %@ rules.", comment: "Over-limit fix row", value)
                    case (false, false): LocalizedStrings.format("Turning it off isn't enough. The largest blocker would have %@ rules.", comment: "Over-limit fix row", value)
                    }
                    Task { @MainActor in model.updateLimitFix(preview.filterID) { $0.detail = detail; $0.fits = preview.fits } }
                }
            }
            await MainActor.run { model.finishLimitFixes() }
        }
    }

    private func failApplyIfCancelled() async -> Bool {
        guard ApplyCancellation.isCancelled || Task.isCancelled else { return false }
        #if os(iOS)
        // An apply cut short by suspension did not fail, so the next launch may retry the upgrade rebuild.
        await failApplyRun(
            logMessage: LocalizedStrings.text("Apply cancelled to release file locks before suspension", comment: "Apply pipeline suspension cancel"),
            marksUpgradeFailed: false
        )
        #else
        await unwindApplyAfterUserCancel()
        #endif
        return true
    }

    // MARK: - Delegated methods

    /// Runs apply-related work exclusively. Concurrent callers are skipped.
    /// On iOS the session also holds a suspension shield so closing the app
    /// mid-apply can unwind shared-container locks instead of dying (0xDEAD10CC).
    @discardableResult
    func performExclusiveApply(_ work: @escaping @MainActor () async -> Void) async -> Bool {
        if isApplyInFlight {
            await ConcurrentLogManager.shared.warning(
                .filterApply, LocalizedStrings.text("Skipped overlapping apply request", comment: "Apply pipeline concurrency guard"), metadata: [:])
            return false
        }

        limitPreviewTask?.cancel()
        limitPreviewTask = nil
        isApplyInFlight = true
        await SharedAutoUpdateManager.shared.beginForegroundWork()
        #if os(macOS)
        statusDescription = LocalizedStrings.text("Checking for updates...", comment: "Apply pipeline waiting for background update lease")
        guard let lease = await SharedAutoUpdateLease.acquire(groupIdentifier: GroupIdentifier.shared.value, timeout: 60) else {
            isApplyInFlight = false
            await SharedAutoUpdateManager.shared.endForegroundWork()
            await ConcurrentLogManager.shared.warning(
                .filterApply, LocalizedStrings.text("Apply already in progress.", comment: "Apply pipeline lease contention status"),
                metadata: ["reason": "background_update_lease_timeout"])
            return false
        }
        defer { withExtendedLifetime(lease) {} }
        #endif
        defer {
            isApplyInFlight = false
            refreshRuleCountsFromStore()
            let shouldTriggerDeferredCatchUp = lastApplySucceeded && !hasError
            Task {
                await SharedAutoUpdateManager.shared.endForegroundWork()
                if shouldTriggerDeferredCatchUp { AppDelegate.current?.triggerDeferredForegroundCatchUpIfNeeded() }
            }
        }
        ApplyCancellation.reset()
        let applyTask = Task { await work() }
        #if os(iOS)
        let cancelApply: @Sendable () -> Void = { ApplyCancellation.cancel(); applyTask.cancel() }
        let shield = SuspensionShield(reason: "wBlock apply", onExpiration: cancelApply)
        let backgroundTask = ApplyBackgroundTaskHandle(application: .shared)
        backgroundTask.start(name: "wBlock apply", onExpiration: cancelApply)
        defer { shield.release(); backgroundTask.end() }
        #endif
        await applyTask.value
        return true
    }

    func applyChanges(
        allowUserInteraction: Bool = false,
        prepareState: Bool = true,
        skipPreApplyUpdates: Bool = false,
        allowPausedResume: Bool = false
    ) async {
        if prepareState {
            let started = await performExclusiveApply {
                await self.completeAdGuardHandover()
                await self.applyChangesUnlocked(
                    allowUserInteraction: allowUserInteraction, prepareState: true,
                    skipPreApplyUpdates: skipPreApplyUpdates, allowPausedResume: allowPausedResume
                )
            }
            if !started, isLoading && !showingApplyProgressSheet { isLoading = false }
            return
        }

        await applyChangesUnlocked(
            allowUserInteraction: allowUserInteraction, prepareState: false,
            skipPreApplyUpdates: skipPreApplyUpdates, allowPausedResume: allowPausedResume
        )
    }

    private func applyChangesUnlocked(
        allowUserInteraction: Bool,
        prepareState: Bool,
        skipPreApplyUpdates: Bool,
        allowPausedResume: Bool
    ) async {
        suppressBlockingOverlay = allowUserInteraction
        defer { suppressBlockingOverlay = false }
        let previouslyAppliedFilterIDs = appliedSelectedFilterIDs
        let userScriptManager = filterUpdater.userScriptManager ?? UserScriptManager.shared
        await userScriptManager.waitUntilReady()
        let disabledScriptIDs = Set(userScriptManager.userScripts.filter { !$0.isEnabled }.map(\.id))

        if prepareState {
            prepareApplyRunState()
            if !allowUserInteraction { showingApplyProgressSheet = true }
        }
        let pausedComponents: BlockingPauseComponents = allowPausedResume ? [] : BlockingPauseStore.pausedComponents()
        var runSnapshot = activeApplySnapshot ?? ApplyRunSnapshot(
            filters: filterLists, configurations: filterConfigurations,
            selectedFilterIDs: selectedFilterIDs, customFilterKeys: customFilterKeys,
            disabledSites: effectiveFilterDisabledSites(),
            activeZapperRules: dataManager.getActiveZapperRulesByHost(),
            disabledZapperDomains: Set(dataManager.getDisabledZapperDomains()),
            cosmeticSites: CosmeticFilteringPreference.effectiveSites(),
            unappliedChangesToken: UpgradeStateStore.unappliedFilterChangesToken()
        )

        // When both output-producing components are paused, keep the content blockers and
        // advanced engine inert. A userscript-only pause must still apply filter rules.
        if pausedComponents.contains(.filters) && pausedComponents.contains(.elementZapper) && !allowPausedResume {
            statusDescription = LocalizedStrings.text("Blocking is paused", comment: "Apply pipeline pause status")
            applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Blocking is paused", comment: "Apply pipeline stage"))
            applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: true)
            markNonSelectionChangesPending(persist: false)
            let cleared = await clearAllExtensionsAndEngine()
            let cleanupSucceeded = cleared
                ? await clearDownloadedStateForDeselectedRemoteFilters(appliedFilters: runSnapshot.filters, disabledScriptIDs: disabledScriptIDs)
                : false
            await clearRuleCountsAndSave()
            isLoading = false
            if cleared && cleanupSucceeded {
                showingApplyProgressSheet = false
                lastApplySucceeded = true
                persistUpgradeRebuildSignature()
                clearFailedUpgradeRebuildSignature()
                commitApplySnapshot(runSnapshot)
                removeDeselectedPendingRevisions(previouslyApplied: previouslyAppliedFilterIDs)
            } else if cleared {
                await failApplyRun(
                    logMessage: LocalizedStrings.text("Failed to clear downloaded state for deselected filters", comment: "Apply pipeline paused cleanup failure"),
                    marksUpgradeFailed: false
                )
            }
            return
        }

        if await failApplyIfCancelled() { return }

        await ConcurrentLogManager.shared.info(
            .filterApply, LocalizedStrings.text("Starting filter application process"),
            metadata: ["platform": currentPlatform == .macOS ? "macOS" : "iOS"])

        if skipPreApplyUpdates {
            applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: true, reading: false)
            statusDescription = LocalizedStrings.text("Applying filters...\n(This may take a while)", comment: "Apply pipeline filter application status")
            applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Applying filters...", comment: "Apply pipeline stage"))
        } else {
            statusDescription = LocalizedStrings.text("Checking for updates...", comment: "Apply pipeline status")
            applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Checking for updates...", comment: "Apply pipeline stage"))
            applyProgressViewModel.updatePhaseCompletion(updating: false)

            await updateVersionsAndCounts()

            let enabledFilters = pausedComponents.contains(.filters) ? [] : runSnapshot.filters.filter { $0.isSelected }
            if !enabledFilters.isEmpty {
                await dataManager.waitUntilLoaded()
                _ = await dataManager.refreshFromDiskIfModified()
            }
            let filtersToRefresh = enabledFilters.isEmpty ? [] : await filterUpdater.filtersNeedingRefresh(enabledFilters)
            let plannedScriptsCount: Int = if !pausedComponents.contains(.userScripts), let userScriptManager = filterUpdater.userScriptManager {
                await userScriptManager.autoUpdateCandidateCount(skipFresh: true)
            } else { 0 }
            if !filtersToRefresh.isEmpty || plannedScriptsCount > 0 {
                applyProgressViewModel.updateFiltersChecked(0, total: filtersToRefresh.count)
                applyProgressViewModel.updateScriptsChecked(0, total: plannedScriptsCount)
            }
            if !filtersToRefresh.isEmpty {
                let refreshResult = await filterUpdater.refreshFiltersIfNeeded(
                    filtersToRefresh, progressCallback: { prog in
                        await MainActor.run {
                            self.progress = prog.fraction * 0.1
                            self.applyProgressViewModel.updateFiltersChecked(prog.completed, total: prog.total)
                        }
                    }
                )
                let updatedFilters = refreshResult.updated
                applyProgressViewModel.updateFilterUpdatesFound(updatedFilters.count)

                if refreshResult.failedCount > 0 {
                    await ConcurrentLogManager.shared.warning(
                        .filterApply,
                        LocalizedStrings.text("Some pre-apply filter updates failed; continuing with available lists", comment: "Apply pipeline soft-fail for pre-apply updates"),
                        metadata: ["failed": "\(refreshResult.failedCount)", "updated": "\(updatedFilters.count)"]
                    )
                }
                if !updatedFilters.isEmpty {
                    await saveFilterLists()
                    await ConcurrentLogManager.shared.info(
                        .filterApply, LocalizedStrings.text("Downloaded updates before applying"),
                        metadata: ["count": "\(updatedFilters.count)"])
                } else {
                    await ConcurrentLogManager.shared.info(.filterApply, LocalizedStrings.text("No updates available"), metadata: [:])
                }
            } else if !enabledFilters.isEmpty {
                applyProgressViewModel.updateFilterUpdatesFound(0)
                await ConcurrentLogManager.shared.info(.filterApply, LocalizedStrings.text("No updates available"), metadata: [:])
            }

            applyProgressViewModel.updateCurrentFilter("")
            applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: false)

            if !pausedComponents.contains(.userScripts), let userScriptManager = filterUpdater.userScriptManager {
                let scriptsResult = await userScriptManager.autoUpdateEnabledUserScripts(
                    skipFresh: true, removeDisabledDownloads: false,
                    progressCallback: { prog in
                        let fraction: Float = prog.total > 0 ? Float(prog.completed) / Float(prog.total) : 1
                        self.progress = 0.1 + fraction * 0.05
                        self.applyProgressViewModel.updateScriptsChecked(prog.completed, total: prog.total)
                        self.applyProgressViewModel.updateCurrentScript(prog.currentScriptName)
                    }
                )
                for error in scriptsResult.errors {
                    await ConcurrentLogManager.shared.error(.userScript, LocalizedStrings.text("Failed to update script"), metadata: ["error": error])
                }
                applyProgressViewModel.updateCurrentScript("")
                applyProgressViewModel.updateScriptsUpdateResult(updated: scriptsResult.updated, failed: scriptsResult.failed)
            } else {
                applyProgressViewModel.updateScriptsUpdateResult(updated: 0, failed: 0)
            }
            statusDescription = LocalizedStrings.text("Applying filters...\n(This may take a while)", comment: "Apply pipeline filter application status")
            applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Applying filters...", comment: "Apply pipeline stage"))
            applyProgressViewModel.updatePhaseCompletion(scripts: true, reading: false)
        }

        if await failApplyIfCancelled() { return }

        let compilationFilters = ContentBlockerMappingService.refreshingCompilationMetadata(
            snapshot: runSnapshot.filters,
            latest: filterLists
        )
        let allSelectedFilters = pausedComponents.contains(.filters)
            ? []
            : compilationFilters.filter { $0.isSelected }
        // Past this the engine runs the device out of memory and the app is
        // killed mid-apply; stop with the reason instead.
        let selectedSourceRules = allSelectedFilters.reduce(0) { $0 + ($1.sourceRuleCount ?? 0) }
        if selectedSourceRules > FilterListTooLargeError.maxApplyRules {
            await failApplyRun(
                logMessage: LocalizedStrings.text("Too many rules to convert"),
                metadata: ["rules": "\(selectedSourceRules)", "limit": "\(FilterListTooLargeError.maxApplyRules)"],
                statusMessage: LocalizedStrings.format(
                    "The enabled lists have %@ rules, more than wBlock can convert at once (%@). Turn off some lists and apply again.",
                    comment: "Apply refused: too many rules across enabled lists",
                    selectedSourceRules.formatted(), FilterListTooLargeError.maxApplyRules.formatted())
            )
            return
        }
        let generatedZapperRules = pausedComponents.contains(.elementZapper)
            ? []
            : ZapperContentBlockerRuleGenerator.generatedRules(
                from: runSnapshot.activeZapperRules,
                excludingDisabledHosts: Array(runSnapshot.disabledZapperDomains)
            )
        let generatedZapperRulesText = generatedZapperRules.isEmpty
            ? nil
            : generatedZapperRules.joined(separator: "\n")
        let pendingRevisionSnapshot = PendingFilterUpdateRevisions.snapshotPublished(
            filterIDs: Set(allSelectedFilters.map { $0.id.uuidString })
        )
        // Kept on the run snapshot so a later reload retry acks only what this compile used.
        activeApplySnapshot?.pendingRevisionsSnapshot = pendingRevisionSnapshot

        let platformTargets = ContentBlockerTargetManager.shared.allTargets(forPlatform: self.currentPlatform)
        let orderedSelectedFilters = ContentBlockerMappingService.orderedForCompilation(allSelectedFilters)

        let filtersByTargetInfo = ContentBlockerMappingService.distribute(
            selectedFilters: allSelectedFilters,
            across: platformTargets
        )

        let totalFiltersCount = platformTargets.count
        sourceRulesCount = allSelectedFilters.reduce(0) { $0 + ($1.sourceRuleCount ?? 0) } + generatedZapperRules.count
        applyProgressViewModel.updateProcessedCount(0, total: totalFiltersCount)
        applyProgressViewModel.updateConvertingDone(0)
        applyProgressViewModel.updateReloadingDone(0)
        applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Starting conversion...", comment: "Apply pipeline stage"))

        if totalFiltersCount == 0 {
            statusDescription = LocalizedStrings.text("No matching extensions for selected filters.", comment: "Apply pipeline no matching extensions status")
            isLoading = false
            showingApplyProgressSheet = false
            applyProgressViewModel.updateIsLoading(false)
            return
        }

        var overallSafariRulesApplied = 0
        let overallConversionStartTime = Date()
        var conversionMetrics: [TargetConversionMetrics] = []
        processedFiltersCount = 0
        applyProgressViewModel.updateConvertingDone(0)
        var stagedRuleCounts: [String: Int] = [:]
        var stagedApproachingLimit: Set<String> = []
        var advancedRulesByTarget: [String: String] = [:]

        let ruleLimit = ContentBlockerService.safariContentBlockerRuleLimit
        let warningThreshold = ContentBlockerService.approachingRuleLimitThreshold

        // Re-read disabled sites right before writing outputs so site switches made in
        // Safari during downloads are not reverted.
        _ = await dataManager.refreshFromDiskIfModified()
        var disabledSites = effectiveFilterDisabledSites()
        runSnapshot.disabledSites = disabledSites
        activeApplySnapshot?.disabledSites = disabledSites
        let blockedCount = dataManager.isBlockedRequestCountEnabled
        if await failApplyIfCancelled() { return }
        let previousConfigByID = Dictionary(appliedFilterConfigurations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let previouslyAppliedFilters: [FilterList] = compilationFilters.compactMap { filter in
            guard previouslyAppliedFilterIDs.contains(filter.id) else { return nil }
            var previous = filter
            previous.isSelected = true
            if let config = previousConfigByID[filter.id] {
                previous.excludedSites = config.excludedSites
                previous.selectedSites = config.selectedSites ?? []
                previous.onlySelectedSites = config.selectedSites != nil
            }
            return previous
        }
        func saveDNRRules(for filters: [FilterList], sites: [String]) async -> Result<RemoveParamDNRRuleGenerator.Summary, Error> {
            await Task.detached(priority: .utility) {
                Result {
                    try RemoveParamDNRRuleGenerator.saveRules(
                        for: filters, disabledSites: sites, blockedCount: blockedCount, groupIdentifier: GroupIdentifier.shared.value)
                }
            }.value
        }
        let removeParamDNRResult = await saveDNRRules(for: allSelectedFilters, sites: disabledSites)
        var dnrRulesPublishedForNewSelection = false
        let rollbackDNRRulesIfNeeded: @MainActor () async -> Void = {
            guard dnrRulesPublishedForNewSelection else { return }
            dnrRulesPublishedForNewSelection = false
            let sites = self.effectiveFilterDisabledSites()
            if case .success = await saveDNRRules(for: previouslyAppliedFilters, sites: sites) {
                Self.notifyDNRRulesChanged()
                if previouslyAppliedFilters.count != previouslyAppliedFilterIDs.count { self.markNonSelectionChangesPending(persist: false) }
            } else {
                self.markNonSelectionChangesPending(persist: false)
            }
        }
        var removeParamTruncatedRules = 0
        if case .success(let summary) = removeParamDNRResult {
            dnrRulesPublishedForNewSelection = true
            Self.notifyDNRRulesChanged()
            removeParamTruncatedRules = summary.truncatedRules
            await ConcurrentLogManager.shared.info(
                .filterApply, LocalizedStrings.text("Prepared removeparam DNR rules"),
                metadata: [
                    "generated": "\(summary.generatedRules)", "sourceRemoveparam": "\(summary.removeParamRules)",
                    "exceptions": "\(summary.exceptionRules)", "skipped": "\(summary.skippedRules)",
                    "truncated": "\(summary.truncatedRules)", "disabledAllow": "\(summary.disabledSiteAllowRules)",
                    "resourceRedirects": "\(summary.resourceRedirectRules)", "redirectCarveOuts": "\(summary.redirectCarveOuts)",
                ]
            )
            if summary.truncatedRules > 0 {
                await ConcurrentLogManager.shared.warning(
                    .filterApply, LocalizedStrings.text("Dropped removeparam rules over Safari's dynamic rule limit"),
                    metadata: ["truncated": "\(summary.truncatedRules)", "limit": "\(RemoveParamDNRRuleGenerator.maxGeneratedRules)"]
                )
            }
        } else if case .failure(let error) = removeParamDNRResult {
            await ConcurrentLogManager.shared.warning(
                .filterApply, LocalizedStrings.text("Failed to prepare removeparam DNR rules"),
                error: error, metadata: ["filters": "\(allSelectedFilters.count)"])
        }
        if await failApplyIfCancelled() {
            await rollbackDNRRulesIfNeeded()
            return
        }

        applyProgressViewModel.updatePhaseCompletion(reading: true, converting: false)

        #if os(iOS)
        let isConversionCancelled: @Sendable () -> Bool = { ApplyCancellation.isCancelled || Task.isCancelled }
        #else
        let isConversionCancelled: @Sendable () -> Bool = { Task.isCancelled }
        #endif
        let compilationRequests = platformTargets.map { targetInfo in
            SharedAutoUpdateManager.TargetCompilationRequest(
                target: targetInfo,
                filters: filtersByTargetInfo[targetInfo] ?? [],
                allTargets: platformTargets,
                disabledSites: disabledSites,
                orderedFilters: orderedSelectedFilters,
                extraRulesText: targetInfo.slot == 5 ? generatedZapperRulesText : nil,
                deadline: nil,
                minimumTime: 0,
                isCancelled: isConversionCancelled
            )
        }
        var conversionCompletions: [ContentBlockerTargetInfo: SharedAutoUpdateManager.TargetCompilationResult] = [:]
        var overLimitStatus: String?
        var appliedSourceRuleCountsByFilterID: [UUID: Int] = [:]

        _ = await SharedAutoUpdateManager.compileTargets(compilationRequests, interactive: true) { completion in
            conversionCompletions[completion.target] = completion
            #if os(iOS)
            if ApplyCancellation.isCancelled || Task.isCancelled { return }
            #endif
            guard let conversionResult = completion.outcome else { return }
            let targetInfo = completion.target
            let blockerName = targetInfo.displayName
            let ruleCountForThisTarget = conversionResult.safariRulesCount
            let truncatedRuleCount = conversionResult.truncatedRuleCount
            stagedRuleCounts[targetInfo.bundleIdentifier] = ruleCountForThisTarget
            if truncatedRuleCount == 0 && ruleCountForThisTarget >= warningThreshold {
                stagedApproachingLimit.insert(targetInfo.bundleIdentifier)
            } else {
                stagedApproachingLimit.remove(targetInfo.bundleIdentifier)
            }

            await MainActor.run {
                self.applyProgressViewModel.updateStageDescription(
                    LocalizedStrings.format("Converting %@…", comment: "Apply pipeline converting stage", blockerName)
                )
                self.processedFiltersCount += 1
                self.progress = Float(self.processedFiltersCount) / Float(totalFiltersCount) * 0.7
                self.applyProgressViewModel.updateConvertingDone(self.processedFiltersCount)
                self.applyProgressViewModel.updateCurrentFilter(blockerName)

                if truncatedRuleCount > 0 {
                    self.hasError = true
                    let status = Self.overLimitStatus(
                        targetInfo,
                        needed: (ruleCountForThisTarget + truncatedRuleCount).formatted(),
                        allowed: ruleLimit.formatted(), inMegabytes: false
                    )
                    overLimitStatus = overLimitStatus ?? status
                    self.statusDescription = status
                }
            }

            if truncatedRuleCount > 0 {
                await ConcurrentLogManager.shared.error(
                    .filterApply, LocalizedStrings.text("Rule limit exceeded for blocker"),
                    metadata: ["blocker": blockerName, "bundleId": targetInfo.bundleIdentifier,
                               "ruleCount": "\(ruleCountForThisTarget)", "truncatedRules": "\(truncatedRuleCount)",
                               "ruleLimit": "\(ruleLimit)"]
                )
            }
        }
        // Element Zapper rules join slot 5; if they push slot 5 over Safari's limits,
        // retry without native Zapper rules so filter updates still apply.
        var skippedNativeZapperRules = false
        if generatedZapperRulesText != nil,
           let slot5 = platformTargets.first(where: { $0.slot == 5 }),
           let slot5Completion = conversionCompletions[slot5],
           let slot5Request = compilationRequests.first(where: { $0.target == slot5 }),
           slot5Completion.sizeLimitError != nil
               || (slot5Completion.outcome?.truncatedRuleCount ?? 0) > 0
               || (slot5Completion.failureDescription?.localizedCaseInsensitiveContains("capacity") == true) {
            let otherTargetsFailed = platformTargets.contains {
                $0 != slot5 && (conversionCompletions[$0]?.failureDescription != nil
                    || (conversionCompletions[$0]?.outcome?.truncatedRuleCount ?? 0) > 0)
            }
            let withoutExtra: (SharedAutoUpdateManager.TargetCompilationRequest) -> SharedAutoUpdateManager.TargetCompilationRequest = { req in
                SharedAutoUpdateManager.TargetCompilationRequest(
                    target: req.target, filters: req.filters, allTargets: req.allTargets,
                    disabledSites: req.disabledSites, orderedFilters: req.orderedFilters,
                    extraRulesText: nil, deadline: req.deadline, minimumTime: req.minimumTime, isCancelled: req.isCancelled
                )
            }
            let retryRequests: [SharedAutoUpdateManager.TargetCompilationRequest]
            if otherTargetsFailed {
                let otherOversized = platformTargets.contains { $0 != slot5 && conversionCompletions[$0]?.sizeLimitError != nil }
                retryRequests = otherOversized ? [] : compilationRequests.map(withoutExtra)
            } else {
                retryRequests = [withoutExtra(slot5Request)]
            }
            if !retryRequests.isEmpty {
                let retries = await SharedAutoUpdateManager.compileTargets(retryRequests, interactive: true)
                let allRetriedOK = retries.count == retryRequests.count && retries.allSatisfy {
                    $0.failureDescription == nil && ($0.outcome?.truncatedRuleCount ?? 0) == 0 && $0.outcome != nil
                }
                if allRetriedOK {
                    for retry in retries {
                        conversionCompletions[retry.target] = retry
                        if let outcome = retry.outcome {
                            stagedRuleCounts[retry.target.bundleIdentifier] = outcome.safariRulesCount
                            if outcome.safariRulesCount >= warningThreshold { stagedApproachingLimit.insert(retry.target.bundleIdentifier) }
                            else { stagedApproachingLimit.remove(retry.target.bundleIdentifier) }
                        }
                    }
                    skippedNativeZapperRules = true
                    overLimitStatus = nil
                    hasError = false
                    await ConcurrentLogManager.shared.warning(
                        .filterApply, LocalizedStrings.text("Skipped native Element Zapper rules to stay within Safari's limit"),
                        metadata: ["blocker": slot5.displayName])
                }
            }
        }

        if let missingOutcomeTarget = platformTargets.first(where: { targetInfo in
            guard let completion = conversionCompletions[targetInfo] else { return true }
            return completion.outcome == nil && completion.failureDescription == nil
        }) {
            if await failApplyIfCancelled() {
                await rollbackDNRRulesIfNeeded()
                return
            }
            await failApplyRun(
                logMessage: LocalizedStrings.text("Failed to convert rules for blocker"),
                metadata: [
                    "blocker": missingOutcomeTarget.displayName,
                    "error": "Conversion returned no result.",
                ]
            )
            await rollbackDNRRulesIfNeeded()
            return
        }

        if await failApplyIfCancelled() {
            await rollbackDNRRulesIfNeeded()
            return
        }

        if let failedTarget = platformTargets.first(where: {
            conversionCompletions[$0]?.failureDescription != nil
        }), let failureDescription = conversionCompletions[failedTarget]?.failureDescription {
            // Every blocker compiles on its own, so this counts all that are over.
            let oversized = platformTargets.compactMap { target in
                conversionCompletions[target]?.sizeLimitError.map { (target: target, error: $0) }
            }
            let fullest = oversized.max { $0.error.byteCount < $1.error.byteCount }
            await failApplyRun(
                logMessage: LocalizedStrings.text("Failed to convert rules for blocker"),
                metadata: [
                    "blocker": failedTarget.displayName,
                    "error": failureDescription,
                ],
                statusMessage: fullest.map {
                    Self.overLimitStatus(
                        $0.target,
                        needed: Self.megabytes($0.error.byteCount), allowed: Self.megabytes($0.error.limit),
                        inMegabytes: true, blockersOver: oversized.count, blockerCount: platformTargets.count
                    )
                }
            )
            await rollbackDNRRulesIfNeeded()
            if fullest != nil {
                await showListRemovalPreviews(
                    inMegabytes: true, selected: allSelectedFilters, targets: platformTargets,
                    disabledSites: disabledSites, zapperRulesText: skippedNativeZapperRules ? nil : generatedZapperRulesText
                )
            }
            return
        }

        for targetInfo in platformTargets {
            guard let completion = conversionCompletions[targetInfo],
                  let conversionResult = completion.outcome else {
                await failApplyRun(
                    logMessage: LocalizedStrings.text("Missing conversion result for blocker"),
                    metadata: ["blocker": targetInfo.displayName]
                )
                await rollbackDNRRulesIfNeeded()
                return
            }
            let filters = filtersByTargetInfo[completion.target] ?? []
            let blockerName = targetInfo.displayName
            let ruleCountForThisTarget = conversionResult.safariRulesCount

            if let advancedRulesText = conversionResult.advancedRulesText, !advancedRulesText.isEmpty {
                advancedRulesByTarget[targetInfo.bundleIdentifier] = advancedRulesText
            } else {
                advancedRulesByTarget.removeValue(forKey: targetInfo.bundleIdentifier)
            }

            // Counted in place: splitting megabytes of rules into strings only to count them was slow.
            let advancedCount = conversionResult.advancedRulesText.map { text in
                text.isEmpty ? 0 : text.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
            } ?? 0

            conversionMetrics.append(
                TargetConversionMetrics(
                    blockerName: blockerName,
                    filterCount: filters.count,
                    safariRules: ruleCountForThisTarget,
                    advancedRules: advancedCount,
                    truncatedRules: conversionResult.truncatedRuleCount,
                    reusedCachedBase: conversionResult.reusedCachedBase,
                    outputChanged: conversionResult.outputChanged,
                    durationMs: completion.durationMs
                )
            )


            for (filterID, count) in conversionResult.admittedSourceRuleCountsByFilterID {
                appliedSourceRuleCountsByFilterID[filterID, default: 0] += count
            }

            overallSafariRulesApplied += ruleCountForThisTarget
        }
        lastConversionTime = String(format: "%.2fs", Date().timeIntervalSince(overallConversionStartTime))
        await ConcurrentLogManager.shared.info(
            .filterApply, LocalizedStrings.text("Conversion phase summary"),
            metadata: [
                "targets": "\(conversionMetrics.count)",
                "assignedFilters": "\(conversionMetrics.reduce(0) { $0 + $1.filterCount })",
                "cacheHits": "\(conversionMetrics.filter(\.reusedCachedBase).count)",
                "cacheMisses": "\(conversionMetrics.filter { !$0.reusedCachedBase }.count)",
                "changedOutputs": "\(conversionMetrics.filter(\.outputChanged).count)",
                "unchangedOutputs": "\(conversionMetrics.filter { !$0.outputChanged }.count)",
                "totalRules": "\(conversionMetrics.reduce(0) { $0 + $1.safariRules })",
                "advancedRules": "\(conversionMetrics.reduce(0) { $0 + $1.advancedRules })",
                "truncatedRules": "\(conversionMetrics.reduce(0) { $0 + $1.truncatedRules })",
                "conversionTime": lastConversionTime,
                "avgTargetMs": conversionMetrics.isEmpty ? "0" : "\(conversionMetrics.reduce(0) { $0 + $1.durationMs } / conversionMetrics.count)",
                "slowestTarget": conversionMetrics.max(by: { $0.durationMs < $1.durationMs }).map { "\($0.blockerName)@\($0.durationMs)ms" } ?? "n/a",
            ])

        let totalTruncatedRules = conversionMetrics.reduce(0) { $0 + $1.truncatedRules }
        if totalTruncatedRules > 0 {
            await failApplyRun(
                logMessage: LocalizedStrings.text("Rule limit exceeded for blocker"),
                metadata: ["truncatedRules": "\(totalTruncatedRules)", "ruleLimit": "\(ruleLimit)"],
                statusMessage: overLimitStatus
            )
            await rollbackDNRRulesIfNeeded()
            await showListRemovalPreviews(
                inMegabytes: false, selected: allSelectedFilters, targets: platformTargets,
                disabledSites: disabledSites, zapperRulesText: skippedNativeZapperRules ? nil : generatedZapperRulesText
            )
            return
        }

        // Catch site switches made in Safari during conversion before reloading.
        _ = await dataManager.refreshFromDiskIfModified()
        let postCompileDisabledSites = effectiveFilterDisabledSites()
        if postCompileDisabledSites != disabledSites {
            disabledSites = postCompileDisabledSites
            runSnapshot.disabledSites = disabledSites
            activeApplySnapshot?.disabledSites = disabledSites
            _ = await Self.fastUpdateDisabledSitesTargets(platformTargets, disabledSites: disabledSites)
            if case .success = await saveDNRRules(for: allSelectedFilters, sites: disabledSites) {
                dnrRulesPublishedForNewSelection = true
                Self.notifyDNRRulesChanged()
            }
        }

        let publishedRuleCounts = stagedRuleCounts
        let publishedApproachingLimit = stagedApproachingLimit
        runSnapshot.publishedRuleCounts = publishedRuleCounts
        runSnapshot.publishedApproachingLimit = publishedApproachingLimit
        activeApplySnapshot?.publishedRuleCounts = publishedRuleCounts
        activeApplySnapshot?.publishedApproachingLimit = publishedApproachingLimit
        progress = 0.7
        applyProgressViewModel.updatePhaseCompletion(converting: true, reloading: false)

        // The per-page engine goes first so a Scripts extension that sees new native rules
        // finds the matching engine. A failed publish ends the run before any native reload.
        do {
            let combinedAdvancedRules: String
            if !advancedRulesByTarget.isEmpty {
                applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Building combined filter engine...", comment: "Apply pipeline stage"))
                combinedAdvancedRules = platformTargets.compactMap { advancedRulesByTarget[$0.bundleIdentifier] }.joined(separator: "\n")
                let totalLines = conversionMetrics.reduce(0) { $0 + $1.advancedRules }
                await ConcurrentLogManager.shared.info(
                    .filterApply, LocalizedStrings.text("Building filter engine"),
                    metadata: ["targetCount": "\(advancedRulesByTarget.count)", "totalLines": "\(totalLines)"])
            } else {
                combinedAdvancedRules = ""
                await ConcurrentLogManager.shared.debug(.filterApply, LocalizedStrings.text("No advanced rules found, clearing filter engine"), metadata: [:])
            }
            try await Task.detached {
                try ContentBlockerService.publishCombinedFilterEngine(
                    combinedAdvancedRules: combinedAdvancedRules, groupIdentifier: GroupIdentifier.shared.value)
            }.value
        } catch {
            await failApplyRun(
                logMessage: LocalizedStrings.text("Advanced engine publish failed"),
                metadata: ["error": LogErrorDescriber.describe(error)], dismissProgressSheet: false)
            await rollbackDNRRulesIfNeeded()
            return
        }
        // Safari's published outputs now diverge from the old baseline; mark pending before reloading.
        dnrRulesPublishedForNewSelection = false
        markNonSelectionChangesPending(persist: false)

        processedFiltersCount = 0
        applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Reloading Safari extensions...", comment: "Apply pipeline stage"))
        applyProgressViewModel.updateProcessedCount(0, total: totalFiltersCount)
        applyProgressViewModel.updateReloadingDone(0)
        applyProgressViewModel.updateCurrentFilter("")

        let reloadSummary: ReloadPhaseSummary
        var resumeWindowExpired = false
        let needsResumeWindow = allowPausedResume
            && (BlockingPauseStore.isPaused(.filters) || BlockingPauseStore.isPaused(.elementZapper))
        if needsResumeWindow {
            BlockingPauseStore.setResumeApplying()
            let (summary, windowOpen) = await BlockingPauseStore.withContentBlockingResumed {
                let heartbeat = Task.detached(priority: .utility) {
                    let key = BlockingPauseStore.contentBlockingResumingUntilKey
                    let stepNs = UInt64(max(10, BlockingPauseStore.resumeTimeout / 4) * 1_000_000_000)
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: stepNs)
                        guard !Task.isCancelled else { break }
                        let now = Date().timeIntervalSince1970
                        guard let defaults = GroupIdentifier.shared.userDefaults(for: GroupIdentifier.shared.value),
                              defaults.double(forKey: key) > now else { break }
                        defaults.set(now + BlockingPauseStore.resumeTimeout, forKey: key)
                        BlockingPauseStore.setResumeApplying()
                    }
                }
                defer { heartbeat.cancel() }
                let summary = await reloadContentBlockers(platformTargets, ruleCounts: publishedRuleCounts, failIfPaused: true)
                let stillOpen = (GroupIdentifier.shared.userDefaults(for: GroupIdentifier.shared.value)?
                    .double(forKey: BlockingPauseStore.contentBlockingResumingUntilKey) ?? 0) > Date().timeIntervalSince1970
                return (summary, stillOpen)
            }
            reloadSummary = summary
            resumeWindowExpired = !windowOpen
            if resumeWindowExpired {
                hasError = true
                statusDescription = LocalizedStrings.text("Resuming blocking timed out. Try again.", comment: "Apply pipeline resume timeout status")
            }
        } else {
            reloadSummary = await reloadContentBlockers(platformTargets, ruleCounts: publishedRuleCounts)
        }
        if await failApplyIfCancelled() { return }

        let allReloadsSuccessful = reloadSummary.allSuccessful && !resumeWindowExpired
        let activeReloads = reloadSummary.metrics.filter { !$0.skipped }
        let reloadDurationMs = reloadSummary.durationMs
        lastReloadTime = String(format: "%.2fs", Double(reloadDurationMs) / 1000)

        let failedReloads = activeReloads.filter { !$0.success && !$0.disabledInSafari }
        let failedReloadNames = Set(failedReloads.map(\.blockerName))
        let failedReloadIDs = Set(platformTargets.filter { failedReloadNames.contains($0.displayName) }.map(\.bundleIdentifier))
        failedReloadTargets = platformTargets.filter { failedReloadNames.contains($0.displayName) }
        // Keep previously loaded counts for any blocker whose reload failed.
        let settledIDs = Set(platformTargets.map(\.bundleIdentifier)).subtracting(failedReloadIDs)
        mergeReloadedRuleCounts(
            allTargets: platformTargets,
            settledIDs: settledIDs,
            publishedCounts: publishedRuleCounts,
            publishedApproaching: publishedApproachingLimit
        )

        let skippedReloads = reloadSummary.metrics.filter(\.skipped)
        let retriedReloads = activeReloads.filter { $0.attempts > 1 }
        let totalReloadAttempts = activeReloads.reduce(0) { $0 + $1.attempts }
        let reloadMetadata: [String: String] = [
            "targets": "\(reloadSummary.metrics.count)", "activeTargets": "\(activeReloads.count)",
            "failedTargets": "\(failedReloads.count)", "retriedTargets": "\(retriedReloads.count)",
            "totalAttempts": "\(totalReloadAttempts)",
            "avgAttempts": activeReloads.isEmpty ? "0" : String(format: "%.2f", Double(totalReloadAttempts) / Double(activeReloads.count)),
            "reloadTime": lastReloadTime,
            "slowestTarget": activeReloads.max(by: { $0.durationMs < $1.durationMs }).map { "\($0.blockerName)@\($0.durationMs)ms" } ?? "n/a",
            "reloadDurationMs": "\(reloadDurationMs)",
            "failedNames": failedReloads.prefix(3).map(\.blockerName).joined(separator: ","),
            "skippedTargets": "\(skippedReloads.count)", "skippedNames": skippedReloads.map(\.blockerName).joined(separator: ","),
            "disabledTargets": "\(reloadSummary.disabledInSafariNames.count)",
            "disabledNames": reloadSummary.disabledInSafariNames.joined(separator: ","),
        ]
        if allReloadsSuccessful {
            await ConcurrentLogManager.shared.info(.filterApply, LocalizedStrings.text("Reload phase summary"), metadata: reloadMetadata)
        } else {
            await ConcurrentLogManager.shared.warning(
                .filterApply, LocalizedStrings.text("Reload phase had failures; continuing with advanced rules processing"), metadata: reloadMetadata)
        }

        if await failApplyIfCancelled() { return }

        progress = 0.9
        applyProgressViewModel.updatePhaseCompletion(reloading: true, saving: false)

        let advancedEngineStatus = advancedRulesByTarget.isEmpty ? "cleared" : "\(advancedRulesByTarget.count) targets combined"
        progress = 1.0
        if allReloadsSuccessful && !hasError { commitApplySnapshot(runSnapshot) }
        isLoading = false

        if applyProgressViewModel.state.mode == .failed {
            applyProgressViewModel.updateIsLoading(false)
        } else {
            let advancedEngineAvailable = !hasError
            var resultWarning: String?
            if allReloadsSuccessful && advancedEngineAvailable {
                statusDescription = "Applied rules to \(filtersByTargetInfo.keys.count) blocker(s). Total: \(overallSafariRulesApplied) Safari rules. Advanced engine: \(advancedEngineStatus)."
                if !reloadSummary.disabledInSafariNames.isEmpty {
                    resultWarning = LocalizedStrings.format(
                        "%@ turned off in Safari. Enable them in Safari settings to load the applied rules.",
                        comment: "Apply pipeline warning for extensions disabled in Safari settings",
                        reloadSummary.disabledInSafariNames.joined(separator: ", ")
                    )
                } else if removeParamTruncatedRules > 0 {
                    resultWarning = LocalizedStrings.format(
                        "%d URL parameter rules were dropped: Safari allows at most %d.",
                        comment: "Apply pipeline warning when removeparam rules exceed Safari's dynamic rule limit",
                        removeParamTruncatedRules, RemoveParamDNRRuleGenerator.maxGeneratedRules
                    )
                }
            } else if !allReloadsSuccessful {
                if statusDescription.lowercased().contains("failed to reload") {
                    resultWarning = statusDescription
                } else {
                    resultWarning = LocalizedStrings.text(
                        "Converted rules, but one or more extensions failed to reload after 5 attempts.",
                        comment: "Apply pipeline partial reload failure warning"
                    )
                    statusDescription = resultWarning ?? statusDescription
                }
            } else if !advancedEngineAvailable {
                resultWarning = statusDescription
            }
            applyProgressViewModel.markFinished(statusMessage: statusDescription, resultWarning: resultWarning)
        }

        if allReloadsSuccessful && !hasError {
            PendingFilterUpdateRevisions.acknowledge(pendingRevisionSnapshot)
            removeDeselectedPendingRevisions(previouslyApplied: previouslyAppliedFilterIDs)
            // Cleanup is deliberately post-success: a failed conversion/reload/engine publish
            // must leave the previous downloadable baseline and validators intact.
            let cleanupSucceeded = await clearDownloadedStateForDeselectedRemoteFilters(
                appliedFilters: runSnapshot.filters, disabledScriptIDs: disabledScriptIDs
            )
            if cleanupSucceeded {
                lastApplySucceeded = true
                persistUpgradeRebuildSignature()
                clearFailedUpgradeRebuildSignature()
                CosmeticFilteringPreference.recordCompiledSites(runSnapshot.cosmeticSites)
            } else {
                markNonSelectionChangesPending()
            }
            await refreshAppliedSourceRuleCounts(for: allSelectedFilters, admittedCountsByFilterID: appliedSourceRuleCountsByFilterID)
            _ = await dataManager.refreshFromDiskIfModified()
            if !allSelectedFilters.isEmpty, effectiveFilterDisabledSites() != disabledSites,
               await performFastDisabledSitesApply(), cleanupSucceeded {
                runSnapshot.disabledSites = lastKnownDisabledSites
                commitApplySnapshot(runSnapshot)
            }
        }

        await saveFilterLists()
        await saveRuleCounts()

        if allReloadsSuccessful && !hasError {
            await ConcurrentLogManager.shared.info(.filterApply, LocalizedStrings.text("Process completed successfully"), metadata: ["status": statusDescription])
        } else if !hasError {
            await ConcurrentLogManager.shared.warning(.filterApply, LocalizedStrings.text("Process completed with reload issues"), metadata: ["status": statusDescription])
        } else {
            await ConcurrentLogManager.shared.error(.filterApply, LocalizedStrings.text("Process completed with errors"), metadata: ["status": statusDescription])
        }
    }

    /// Clears the advanced (WebExtension) filter engine, remove-param DNR rules, and writes
    /// an inert no-op rule list to every content blocker target, then reloads each target.
    /// Used both by the "no filters selected" apply path and by the global pause toggle.
    /// Returns `true` on success, `false` after reporting the failure via `failApplyRun`.
    func clearAllExtensionsAndEngine(ignoringCancellation: Bool = false) async -> Bool {
        if !ignoringCancellation, await failApplyIfCancelled() { return false }

        let currentPlatform = self.currentPlatform
        let ruleCountsSnapshot = self.ruleCountsByExtension

        do {
            let skippedNames = try await Task.detached { () throws -> [String] in
                let groupIdentifier = GroupIdentifier.shared.value
                let platformTargets = ContentBlockerTargetManager.shared.allTargets(
                    forPlatform: currentPlatform
                )
                let result = try await ContentBlockerService.clearBlockingOutputs(
                    targets: platformTargets,
                    ruleCounts: ruleCountsSnapshot,
                    groupIdentifier: groupIdentifier,
                    reloadContentBlockers: true,
                    forceReload: false,
                    abortOnSaveFailure: true,
                    interactive: true
                )
                if !result.failedSaveNames.isEmpty {
                    throw ApplyPipelineError.emptyRulesSaveFailed(
                        targetName: result.failedSaveNames.joined(separator: ", ")
                    )
                }
                if !result.failedReloadNames.isEmpty {
                    throw ApplyPipelineError.emptyRulesReloadFailed(
                        targetName: result.failedReloadNames.joined(separator: ", ")
                    )
                }
                return result.skippedReloadNames
            }.value
            if !skippedNames.isEmpty {
                await ConcurrentLogManager.shared.info(
                    .filterApply,
                    LocalizedStrings.text("Process completed successfully"),
                    metadata: ["skippedTargets": skippedNames.joined(separator: ",")]
                )
            }
            return true
        } catch {
            await failApplyRun(
                logMessage: LocalizedStrings.text("Failed to clear extensions and advanced engine"),
                metadata: ["error": LogErrorDescriber.describe(error)]
            )
            return false
        }
    }

    /// Sets the independently paused components. The primary Pause Blocking control calls
    /// this with `.all` or `[]`; clearing the selection runs the canonical resume apply.
    @discardableResult
    func setPausedComponents(
        _ components: BlockingPauseComponents,
        showProgressSheet: Bool = false
    ) async -> Bool {
        let normalized = components.intersection(.all)
        // An auto-update reload doesn't hold the apply lock; pausing on top of it
        // would race its rule writes and queue a second full reload.
        guard !isAutoUpdateRunning else { return false }

        if isPauseTransitionInFlight {
            pausedComponents = normalized
            pendingPausedComponents = normalized
            if showProgressSheet { pendingPauseShowProgressSheet = true }
            return true
        }

        guard !isApplyInFlight else { return false }

        let persisted = BlockingPauseStore.pausedComponents()
        if persisted.symmetricDifference(normalized).isDisjoint(with: [.filters, .elementZapper]) {
            BlockingPauseStore.setPausedComponents(normalized)
            UserScriptManager.invalidateDocumentStartExecutionCache()
            pausedComponents = normalized
            if normalized.isEmpty {
                let status = BlockingPauseStore.resumeStatus().status
                if status == .pending || status == .applying {
                    BlockingPauseStore.setResumeSucceeded()
                }
            }
            return true
        }

        // Update UI state synchronously before any await so toggles never bounce back.
        pausedComponents = normalized
        isPauseTransitionInFlight = true
        pendingPausedComponents = nil
        pendingPauseShowProgressSheet = false
        defer {
            isPauseTransitionInFlight = false
            pendingPausedComponents = nil
            pendingPauseShowProgressSheet = false
        }

        var target = normalized
        var wantsSheet = showProgressSheet

        while true {
            let currentPersisted = BlockingPauseStore.pausedComponents()
            let succeeded: Bool

            if currentPersisted.symmetricDifference(target).isDisjoint(with: [.filters, .elementZapper]) {
                BlockingPauseStore.setPausedComponents(target)
                UserScriptManager.invalidateDocumentStartExecutionCache()
                pausedComponents = pendingPausedComponents ?? target
                if target.isEmpty {
                    let status = BlockingPauseStore.resumeStatus().status
                    if status == .pending || status == .applying {
                        BlockingPauseStore.setResumeSucceeded()
                    }
                }
                succeeded = true
            } else if target.isEmpty {
                let result = await resumeBlocking(allowUserInteraction: !wantsSheet)
                Haptics.play(result ? .resumed : .failure)
                succeeded = result
                if result {
                    await ConcurrentLogManager.shared.info(.filterApply, LocalizedStrings.text("Blocking resumed"))
                } else {
                    await ConcurrentLogManager.shared.error(.filterApply, LocalizedStrings.text("Failed to resume blocking."))
                }
            } else {
                // Cancel any pending basic auto-apply and publish the paused state
                // before performExclusiveApply sets isApplyInFlight so the Hero goes
                // straight to Protection Paused without flashing "Applying Filters…" (#1162).
                if target.contains(.filters) {
                    cancelQueuedBasicAutoApply()
                }
                hasError = false
                failedReloadTargets = []
                retryFailedReloadsShouldResume = false
                pausedComponents = pendingPausedComponents ?? target

                let started = await performExclusiveApply { [self] in
                    lastApplySucceeded = false
                    BlockingPauseStore.setPausedComponents(target)
                    UserScriptManager.invalidateDocumentStartExecutionCache()
                    if target.contains(.elementZapper) { ZapperRuleManager.notifySafariRulesChanged() }
                    hasError = false
                    pausedComponents = pendingPausedComponents ?? target
                    statusDescription = LocalizedStrings.text("Pausing blocking...", comment: "Apply pipeline pause status")
                    applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Pausing blocking...", comment: "Apply pipeline stage"))
                    applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: true)

                    if target == .all {
                        let cleared = await clearAllExtensionsAndEngine()
                        await clearRuleCountsAndSave()
                        isLoading = false
                        showingApplyProgressSheet = false
                        if cleared {
                            lastApplySucceeded = true
                            persistUpgradeRebuildSignature()
                            clearFailedUpgradeRebuildSignature()
                            markCurrentStateApplied()
                            statusDescription = LocalizedStrings.text("Blocking paused", comment: "Apply pipeline pause status")
                        }
                    } else {
                        await applyChangesUnlocked(
                            allowUserInteraction: !wantsSheet,
                            prepareState: true,
                            skipPreApplyUpdates: true,
                            allowPausedResume: false
                        )
                    }
                }

                if !started {
                    pausedComponents = BlockingPauseStore.pausedComponents()
                }

                let pauseSucceeded = started && lastApplySucceeded && !hasError
                if started && !pauseSucceeded { await failClosedAfterStartedPauseTransition() }
                if !pauseSucceeded { Haptics.play(.failure) }
                succeeded = pauseSucceeded
                if pauseSucceeded {
                    await ConcurrentLogManager.shared.info(
                        .filterApply,
                        LocalizedStrings.text("Blocking paused"),
                        metadata: ["components": PauseBlockingCopy.pausedSummary(for: target)]
                    )
                } else {
                    await ConcurrentLogManager.shared.error(
                        .filterApply,
                        LocalizedStrings.text("Failed to pause blocking"),
                        metadata: ["components": PauseBlockingCopy.pausedSummary(for: target)]
                    )
                }
            }

            if !succeeded {
                pausedComponents = BlockingPauseStore.pausedComponents()
                return false
            }

            if let nextTarget = pendingPausedComponents {
                target = nextTarget
                wantsSheet = pendingPauseShowProgressSheet
                pendingPausedComponents = nil
                pendingPauseShowProgressSheet = false
                continue
            }

            pausedComponents = BlockingPauseStore.pausedComponents()
            return true
        }
    }

    private func failClosedAfterStartedPauseTransition() async {
        BlockingPauseStore.setPaused(true)
        UserScriptManager.invalidateDocumentStartExecutionCache()
        pausedComponents = .all
        if statusDescription.isEmpty { statusDescription = LocalizedStrings.text("Failed", comment: "Apply pipeline pause failure status") }
    }

    @discardableResult
    func setBlockingPaused(_ paused: Bool, showProgressSheet: Bool = false) async -> Bool {
        await setPausedComponents(paused ? .all : [], showProgressSheet: showProgressSheet)
    }

    private func resumeBlocking(allowUserInteraction: Bool = true) async -> Bool {
        guard !BlockingPauseStore.pausedComponents().isEmpty else {
            pausedComponents = pendingPausedComponents ?? []
            return true
        }

        let started = await performExclusiveApply { [self] in
            let priorPaused = BlockingPauseStore.pausedComponents()
            let wasContentBlockingPaused = priorPaused.contains(.filters) && priorPaused.contains(.elementZapper)
            lastApplySucceeded = false
            BlockingPauseStore.setResumeApplying()
            BlockingPauseStore.setPausedComponents(priorPaused)
            UserScriptManager.invalidateDocumentStartExecutionCache()
            pausedComponents = pendingPausedComponents ?? []
            statusDescription = LocalizedStrings.text("Applying filters...\n(This may take a while)", comment: "Apply pipeline resume status")
            await Task.yield()
            await applyChangesUnlocked(allowUserInteraction: allowUserInteraction, prepareState: true, skipPreApplyUpdates: true, allowPausedResume: true)

            let succeeded = lastApplySucceeded && !hasError && !Task.isCancelled && !ApplyCancellation.isCancelled
            if succeeded {
                BlockingPauseStore.setPaused(false)
                UserScriptManager.invalidateDocumentStartExecutionCache()
                ZapperRuleManager.notifySafariRulesChanged()
                pausedComponents = pendingPausedComponents ?? []
                retryFailedReloadsShouldResume = false
                statusDescription = LocalizedStrings.text("Blocking resumed", comment: "Apply pipeline resume status")
            } else {
                let failureDescription = statusDescription
                let failureReloadTargets = failedReloadTargets
                let failureState = applyProgressViewModel.state
                let failureSheetWasVisible = showingApplyProgressSheet
                BlockingPauseStore.setPausedComponents(priorPaused)
                UserScriptManager.invalidateDocumentStartExecutionCache()
                ZapperRuleManager.notifySafariRulesChanged()
                if wasContentBlockingPaused {
                    _ = await clearAllExtensionsAndEngine(ignoringCancellation: true)
                    await clearRuleCountsAndSave()
                } else if priorPaused.contains(.filters) || priorPaused.contains(.elementZapper) {
                    if !Task.isCancelled && !ApplyCancellation.isCancelled {
                        // Reset the failed resume's flags before running the nested rollback
                        // apply (`prepareState: false`), or `!hasError` gates force a full wipe.
                        hasError = false
                        lastApplySucceeded = false
                        await applyChangesUnlocked(allowUserInteraction: allowUserInteraction, prepareState: false, skipPreApplyUpdates: true, allowPausedResume: false)
                    }
                    if !lastApplySucceeded {
                        _ = await clearAllExtensionsAndEngine(ignoringCancellation: true)
                        await clearRuleCountsAndSave()
                        markNonSelectionChangesPending(persist: false)
                    }
                }
                failedReloadTargets = failureReloadTargets
                retryFailedReloadsShouldResume = !priorPaused.isEmpty
                lastApplySucceeded = false
                hasError = true
                pausedComponents = priorPaused
                statusDescription = failureDescription.isEmpty
                    ? LocalizedStrings.text("Failed to resume blocking.", comment: "Apply pipeline resume failure status")
                    : failureDescription
                if applyProgressViewModel.state != failureState {
                    if failureState.mode == .failed {
                        applyProgressViewModel.markFailed(
                            message: failureState.failureMessage.isEmpty ? statusDescription : failureState.failureMessage
                        )
                    } else {
                        let warning = failureState.resultWarning.isEmpty ? statusDescription : failureState.resultWarning
                        applyProgressViewModel.markFinished(statusMessage: statusDescription, resultWarning: warning)
                    }
                }
                showingApplyProgressSheet = failureSheetWasVisible
            }
        }
        let resumed = started && lastApplySucceeded && !BlockingPauseStore.isPaused()
        if started {
            if resumed { BlockingPauseStore.setResumeSucceeded() }
            else { BlockingPauseStore.setResumeFailed(statusDescription.isEmpty ? "Failed to resume blocking." : statusDescription) }
        }
        return resumed
    }

    func prepareApplyRunState(announcesOutcome: Bool = false) {
        captureApplySnapshot()
        // A retry offered by an earlier run must not outlive the run that replaces its rules.
        failedReloadTargets = []
        retryFailedReloadsShouldResume = false
        lastApplySucceeded = false
        isLoading = true
        hasError = false
        progress = 0
        statusDescription = LocalizedStrings.text("Checking for updates...", comment: "Apply pipeline status")

        applyProgressViewModel.announcesOutcome = announcesOutcome
        applyProgressViewModel.beginProgressRun()

        sourceRulesCount = 0
        processedFiltersCount = 0
    }

    // MARK: - Static helpers

    struct TargetConversionMetrics {
        let blockerName: String
        let filterCount: Int
        let safariRules: Int
        let advancedRules: Int
        let truncatedRules: Int
        let reusedCachedBase: Bool
        let outputChanged: Bool
        let durationMs: Int
    }


    struct TargetReloadMetrics {
        let blockerName: String
        let success: Bool
        let skipped: Bool
        let disabledInSafari: Bool
        let attempts: Int
        let durationMs: Int
        let failureReason: String?
    }

    /// Stores per-list source rule counts only when they came from the compile
    /// pipeline's target outcomes. Missing counts are cleared instead of
    /// carrying forward stale estimates.
    private func refreshAppliedSourceRuleCounts(
        for selectedFilters: [FilterList],
        admittedCountsByFilterID: [UUID: Int]
    ) async {
        let selectedIDs = Set(selectedFilters.map(\.id))
        for index in filterLists.indices {
            let filterID = filterLists[index].id
            if let count = admittedCountsByFilterID[filterID] {
                filterLists[index].uniqueRuleCount = count
            } else if selectedIDs.contains(filterID) || !filterLists[index].isSelected {
                filterLists[index].uniqueRuleCount = nil
            }
        }
    }

    private func mergeReloadedRuleCounts(
        allTargets: [ContentBlockerTargetInfo],
        settledIDs: Set<String>,
        publishedCounts: [String: Int],
        publishedApproaching: Set<String>
    ) {
        let merged = ApplyRuleCountMerge.merge(
            allTargetIDs: allTargets.map(\.bundleIdentifier),
            settledIDs: settledIDs,
            existingCounts: ruleCountsByExtension,
            existingApproaching: extensionsApproachingLimit,
            publishedCounts: publishedCounts,
            publishedApproaching: publishedApproaching
        )
        ruleCountsByExtension = merged.counts
        extensionsApproachingLimit = merged.approaching
        lastRuleCount = merged.total
    }

    func retryFailedReloads() {
        let targets = failedReloadTargets
        guard !targets.isEmpty, !isReloadBusy else { return }
        if retryPausedResumeIfNeeded() { return }
        showingApplyProgressSheet = true
        isLoading = true
        applyProgressViewModel.announcesOutcome = true
        applyProgressViewModel.updateIsLoading(true)
        applyProgressViewModel.updatePhaseCompletion(updating: true, reading: true, converting: true, reloading: false)
        applyProgressViewModel.updateProcessedCount(0, total: targets.count)
        applyProgressViewModel.updateReloadingDone(0)
        applyProgressViewModel.updateCurrentFilter("")
        applyProgressViewModel.updateStageDescription(LocalizedStrings.text("Reloading Safari extensions...", comment: "Apply pipeline stage"))
        Task {
            let started = await performExclusiveApply { [self] in
                let snapshot = activeApplySnapshot
                let summary = await reloadContentBlockers(targets, ruleCounts: snapshot?.publishedRuleCounts)
                if await failApplyIfCancelled() { return }
                let settled = Set(summary.metrics.filter { $0.success || $0.disabledInSafari }.map(\.blockerName))
                let settledIDs = Set(targets.filter { settled.contains($0.displayName) }.map(\.bundleIdentifier))
                if let snapshot, !settledIDs.isEmpty {
                    let allTargets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
                    mergeReloadedRuleCounts(
                        allTargets: allTargets,
                        settledIDs: settledIDs,
                        publishedCounts: snapshot.publishedRuleCounts,
                        publishedApproaching: snapshot.publishedApproachingLimit
                    )
                }
                failedReloadTargets = targets.filter { !settled.contains($0.displayName) }
                lastReloadTime = String(format: "%.2fs", Double(summary.durationMs) / 1000)
                let warning: String?
                if ApplyRetryPolicy.shouldCommitRetry(
                    isCancelled: ApplyCancellation.isCancelled || Task.isCancelled,
                    failedReloadCount: failedReloadTargets.count
                ) {
                    warning = nil
                    hasError = false
                    lastApplySucceeded = true
                    if let snapshot {
                        commitApplySnapshot(snapshot)
                        if let pendingRevisions = snapshot.pendingRevisionsSnapshot {
                            PendingFilterUpdateRevisions.acknowledge(pendingRevisions)
                        }
                    }
                    persistUpgradeRebuildSignature()
                    clearFailedUpgradeRebuildSignature()
                    statusDescription = LocalizedStrings.text("All extensions reloaded.", comment: "Targeted reload retry succeeded")
                } else {
                    warning = LocalizedStrings.format(
                        "%@ still failed to reload. Safari may need a restart.",
                        comment: "Targeted reload retry still failing",
                        failedReloadTargets.map(\.displayName).joined(separator: ", ")
                    )
                    statusDescription = warning ?? statusDescription
                }
                applyProgressViewModel.markFinished(statusMessage: statusDescription, resultWarning: warning)
                isLoading = false
                await saveRuleCounts()
            }
            if !started {
                isLoading = false
                showingApplyProgressSheet = false
                applyProgressViewModel.cancelProgressRun()
            }
        }
    }

    struct ReloadPhaseSummary {
        /// True when every target either reloaded or is turned off in Safari.
        let allSuccessful: Bool
        let metrics: [TargetReloadMetrics]
        let disabledInSafariNames: [String]
        let durationMs: Int
    }
    func reloadContentBlockers(
        _ targets: [ContentBlockerTargetInfo],
        ruleCounts: [String: Int]? = nil,
        failIfPaused: Bool = false
    ) async -> ReloadPhaseSummary {
        let totalCount = targets.count

        let groupIdentifier = GroupIdentifier.shared.value
        var completed = 0

        let pass = await ContentBlockerReloadPolicy.reloadPass(
            ContentBlockerReloadPolicy.orderedTargets(
                targets,
                ruleCounts: ruleCounts ?? self.ruleCountsByExtension,
                groupIdentifier: groupIdentifier
            ),
            groupIdentifier: groupIdentifier,
            maxConcurrent: ContentBlockerReloadPolicy.defaultConcurrency(interactive: true),
            failIfPaused: failIfPaused,
            onResult: { item in
            guard !ApplyCancellation.isCancelled && !Task.isCancelled else { return }
            completed += 1
            let name = item.target.displayName
            await MainActor.run {
                self.processedFiltersCount = completed
                self.applyProgressViewModel.updateCurrentFilter(name)
                self.applyProgressViewModel.updateReloadingDone(completed)
                self.progress =
                    0.7 + (Float(completed) / Float(max(1, totalCount)) * 0.2)
            }
        })

        // Preserve slot order for stable logging/UI.
        let orderedResults = pass.results.sorted { $0.target.slot < $1.target.slot }

        var allSuccessful = orderedResults.count == targets.count
        var metrics: [TargetReloadMetrics] = []
        var failedNames: [String] = []
        var disabledInSafariNames: [String] = []

        for result in orderedResults {
            let name = result.target.displayName
            if result.reload.disabledInSafari {
                disabledInSafariNames.append(name)
            } else if !result.reload.success {
                failedNames.append(name)
            }
            metrics.append(
                TargetReloadMetrics(
                    blockerName: name,
                    success: result.reload.success,
                    skipped: result.reload.skipped,
                    disabledInSafari: result.reload.disabledInSafari,
                    attempts: result.reload.attempts,
                    durationMs: result.reload.durationMs,
                    failureReason: result.reload.failureReason
                )
            )
            // An extension turned off in Safari cannot be reloaded, but its rules
            // are on disk. Treating that as a failure would leave every apply
            // failed and keep the Apply button pending forever.
            allSuccessful = allSuccessful && (result.reload.success || result.reload.disabledInSafari)
        }

        if !disabledInSafariNames.isEmpty {
            await ConcurrentLogManager.shared.warning(
                .filterApply,
                LocalizedStrings.text("Skipped reload for extensions turned off in Safari"),
                metadata: ["disabledNames": disabledInSafariNames.joined(separator: ",")]
            )
        }

        // One entry per failed blocker with the actual Safari error, so the
        // summary's failedNames is never the only clue left in the log.
        for result in orderedResults where !result.reload.success && !result.reload.disabledInSafari {
            await ConcurrentLogManager.shared.error(
                .filterApply,
                LocalizedStrings.text("Failed to reload content blocker"),
                metadata: [
                    "blocker": result.target.displayName,
                    "bundleId": result.target.bundleIdentifier,
                    "attempts": "\(result.reload.attempts)",
                    "durationMs": "\(result.reload.durationMs)",
                    "error": result.reload.failureReason ?? "unknown",
                ]
            )
        }

        if !failedNames.isEmpty {
            if !hasError {
                statusDescription = LocalizedStrings.format(
                    "Failed to reload %@.", comment: "Apply pipeline reload failure status", failedNames.joined(separator: ", "))
            }
            hasError = true
        }

        return ReloadPhaseSummary(
            allSuccessful: allSuccessful,
            metrics: metrics,
            disabledInSafariNames: disabledInSafariNames,
            durationMs: pass.durationMs
        )
    }

}
