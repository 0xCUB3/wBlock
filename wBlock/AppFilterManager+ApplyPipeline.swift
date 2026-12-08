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

    static func reset() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }

    static func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    static var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

#if os(iOS)
@MainActor
private final class ApplyBackgroundTaskHandle {
    private let application: UIApplication
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(application: UIApplication) {
        self.application = application
    }

    @discardableResult
    func start(name: String, onExpiration: @escaping @Sendable () -> Void) -> Bool {
        identifier = application.beginBackgroundTask(withName: name) { [weak self] in
            onExpiration()
            Task { @MainActor in
                self?.end()
            }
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
    // MARK: - Helper Methods

    private enum ApplyPipelineError: LocalizedError {
        case emptyRulesSaveFailed(targetName: String)
        case emptyRulesReloadFailed(targetName: String)

        var errorDescription: String? {
            switch self {
            case let .emptyRulesSaveFailed(targetName):
                return "Failed to save cleared rules for \(targetName)."
            case let .emptyRulesReloadFailed(targetName):
                return "Failed to reload \(targetName) after clearing rules."
            }
        }
    }

    private func failApplyRun(
        logMessage: String,
        metadata: [String: String] = [:],
        statusMessage: String? = nil,
        dismissProgressSheet: Bool = false,
        marksUpgradeFailed: Bool = true
    ) async {
        await ConcurrentLogManager.shared.error(
            .filterApply,
            logMessage,
            metadata: metadata
        )

        // The sheet shows this. A bare "Failed" left the reason in the logs.
        let resolvedStatusMessage = statusMessage ?? metadata["error"].map {
            LocalizedStrings.format("%@: %@", comment: "Apply failed: what failed, then why", logMessage, $0)
        } ?? logMessage
        await MainActor.run {
            self.autoApplyTask?.cancel()
            self.autoApplyTask = nil
            if marksUpgradeFailed {
                self.persistFailedUpgradeRebuildSignature()
            }
            self.lastApplySucceeded = false
            self.hasError = true
            self.statusDescription = resolvedStatusMessage
            self.isLoading = false
            self.applyProgressViewModel.markFailed(message: resolvedStatusMessage)
            if dismissProgressSheet {
                self.showingApplyProgressSheet = false
            }
        }
    }

    private func unwindApplyAfterUserCancel() async {
        await ConcurrentLogManager.shared.info(
            .filterApply,
            LocalizedStrings.text(
                "Apply cancelled by user",
                comment: "Apply pipeline user cancel"
            ),
            metadata: [:]
        )
        await MainActor.run {
            self.isLoading = false
            self.showingApplyProgressSheet = false
            self.applyProgressViewModel.announcesOutcome = false
            self.applyProgressViewModel.updateIsLoading(false)
        }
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
        await MainActor.run {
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
                    // Biggest first, then measure what turning each one off gives.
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
    }

    /// Fails the in-flight apply when cancelled for iOS suspension.
    private func failApplyIfCancelled() async -> Bool {
        guard ApplyCancellation.isCancelled || Task.isCancelled else {
            return false
        }
        #if os(iOS)
        // An apply cut short by suspension did not fail, so the next launch may retry the upgrade rebuild.
        await failApplyRun(
            logMessage: LocalizedStrings.text(
                "Apply cancelled to release file locks before suspension",
                comment: "Apply pipeline suspension cancel"
            ),
            marksUpgradeFailed: false
        )
        return true
        #else
        await unwindApplyAfterUserCancel()
        return true
        #endif
    }

    // MARK: - Delegated methods

    /// Runs apply-related work exclusively. Concurrent callers are skipped.
    /// On iOS the session also holds a suspension shield so closing the app
    /// mid-apply can unwind shared-container locks instead of dying (0xDEAD10CC).
    @discardableResult
    func performExclusiveApply(_ work: @escaping () async -> Void) async -> Bool {
        if isApplyInFlight {
            await ConcurrentLogManager.shared.warning(
                .filterApply,
                LocalizedStrings.text(
                    "Skipped overlapping apply request",
                    comment: "Apply pipeline concurrency guard"
                ),
                metadata: [:]
            )
            return false
        }

        limitPreviewTask?.cancel()
        limitPreviewTask = nil
        isApplyInFlight = true
        // An auto-update run in this process holds no lease on iOS; this claim
        // is what keeps the two from rebuilding the same targets at once.
        await SharedAutoUpdateManager.shared.beginForegroundWork()
        #if os(macOS)
        // Keep FilterUpdateAgent from rebuilding the same targets mid-apply.
        // Await without blocking the main actor; refuse the apply if ownership
        // cannot be obtained before the bounded deadline.
        statusDescription = LocalizedStrings.text(
            "Checking for updates...",
            comment: "Apply pipeline waiting for background update lease"
        )
        guard let lease = await SharedAutoUpdateLease.acquire(
            groupIdentifier: GroupIdentifier.shared.value,
            timeout: 60
        ) else {
            isApplyInFlight = false
            await SharedAutoUpdateManager.shared.endForegroundWork()
            await ConcurrentLogManager.shared.warning(
                .filterApply,
                LocalizedStrings.text(
                    "Apply already in progress.",
                    comment: "Apply pipeline lease contention status"
                ),
                metadata: ["reason": "background_update_lease_timeout"]
            )
            return false
        }
        defer { withExtendedLifetime(lease) {} }
        #endif
        defer {
            isApplyInFlight = false
            // Store notifications that arrived during the apply were skipped. One reconcile
            // here shows the store: the counts this run committed, or the previous ones
            // when the run was cancelled before it committed. A refused commit keeps the
            // run's counts on screen instead (see saveRuleCounts).
            refreshRuleCountsFromStore()
            let shouldTriggerDeferredCatchUp = lastApplySucceeded && !hasError
            Task {
                await SharedAutoUpdateManager.shared.endForegroundWork()
                if shouldTriggerDeferredCatchUp {
                    await MainActor.run {
                        AppDelegate.current?.triggerDeferredForegroundCatchUpIfNeeded()
                    }
                }
            }
        }
        ApplyCancellation.reset()
        let applyTask = Task {
            await work()
        }
        #if os(iOS)
        let shield = SuspensionShield(reason: "wBlock apply") {
            ApplyCancellation.cancel()
            applyTask.cancel()
        }
        let backgroundTask = ApplyBackgroundTaskHandle(application: .shared)
        backgroundTask.start(name: "wBlock apply") {
            ApplyCancellation.cancel()
            applyTask.cancel()
        }
        defer { shield.release() }
        defer { backgroundTask.end() }
        await applyTask.value
        #else
        await applyTask.value
        #endif
        return true
    }

    func applyChanges(
        allowUserInteraction: Bool = false,
        prepareState: Bool = true,
        skipPreApplyUpdates: Bool = false,
        allowPausedResume: Bool = false
    ) async {
        // When prepareState is false, the caller already holds the exclusive apply session
        // (e.g. selected-update download → apply).
        if prepareState {
            let started = await performExclusiveApply {
                await self.completeAdGuardHandover()
                await self.applyChangesUnlocked(
                    allowUserInteraction: allowUserInteraction,
                    prepareState: true,
                    skipPreApplyUpdates: skipPreApplyUpdates,
                    allowPausedResume: allowPausedResume
                )
            }
            if !started {
                await MainActor.run {
                    // Avoid leaving the UI stuck in a loading state if a second apply was requested.
                    if self.isLoading && !self.showingApplyProgressSheet {
                        self.isLoading = false
                    }
                }
            }
            return
        }

        await applyChangesUnlocked(
            allowUserInteraction: allowUserInteraction,
            prepareState: false,
            skipPreApplyUpdates: skipPreApplyUpdates,
            allowPausedResume: allowPausedResume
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
            await MainActor.run {
                self.prepareApplyRunState()
                if !allowUserInteraction { self.showingApplyProgressSheet = true }
            }
        }
        let pausedComponents: BlockingPauseComponents = allowPausedResume
            ? []
            : BlockingPauseStore.pausedComponents()
        let runSnapshot = activeApplySnapshot ?? ApplyRunSnapshot(
            filters: filterLists,
            configurations: filterConfigurations,
            selectedFilterIDs: selectedFilterIDs,
            customFilterKeys: customFilterKeys,
            disabledSites: effectiveFilterDisabledSites(),
            activeZapperRules: dataManager.getActiveZapperRulesByHost(),
            disabledZapperDomains: Set(dataManager.getDisabledZapperDomains()),
            cosmeticSites: CosmeticFilteringPreference.effectiveSites(),
            unappliedChangesToken: UpgradeStateStore.unappliedFilterChangesToken()
        )

        // When both output-producing components are paused, keep the content blockers and
        // advanced engine inert. A userscript-only pause must still apply filter rules.
        if pausedComponents.contains(.filters)
            && pausedComponents.contains(.elementZapper)
            && !allowPausedResume {
            await MainActor.run {
                self.statusDescription = LocalizedStrings.text(
                    "Blocking is paused",
                    comment: "Apply pipeline pause status"
                )
                self.applyProgressViewModel.updateStageDescription(
                    LocalizedStrings.text(
                        "Blocking is paused",
                        comment: "Apply pipeline stage"
                    )
                )
                self.applyProgressViewModel.updatePhaseCompletion(
                    updating: true,
                    scripts: true
                )
            }
            let cleared = await clearAllExtensionsAndEngine()
            let cleanupSucceeded: Bool
            if cleared {
                cleanupSucceeded = await clearDownloadedStateForDeselectedRemoteFilters(
                    appliedFilters: runSnapshot.filters,
                    disabledScriptIDs: disabledScriptIDs
                )
            } else {
                cleanupSucceeded = false
            }
            await MainActor.run {
                self.lastRuleCount = 0
                self.ruleCountsByExtension.removeAll()
                self.extensionsApproachingLimit.removeAll()
            }
            await saveRuleCounts()
            await MainActor.run {
                self.isLoading = false
                self.showingApplyProgressSheet = !(cleared && cleanupSucceeded)
                if cleared && cleanupSucceeded {
                    self.lastApplySucceeded = true
                    self.persistUpgradeRebuildSignature()
                    self.clearFailedUpgradeRebuildSignature()
                    self.commitApplySnapshot(runSnapshot)
                    let deselectedAppliedIDs = Set(self.filterLists.filter {
                        previouslyAppliedFilterIDs.contains($0.id) && !$0.isSelected
                    }.map { $0.id.uuidString })
                    PendingFilterUpdateRevisions.remove(filterIDs: deselectedAppliedIDs)
                }
            }
            return
        }

        // Allow the apply progress UI to render fully before heavy work begins.
        let shouldDelayForUI = await MainActor.run { self.showingApplyProgressSheet }
        if shouldDelayForUI {
            await Task.yield()
            await Task.yield()
            try? await Task.sleep(nanoseconds: 280_000_000)  // ~0.28s for sheet presentation + layout
        }

        if await failApplyIfCancelled() { return }

        await ConcurrentLogManager.shared.info(
            .filterApply, LocalizedStrings.text("Starting filter application process"),
            metadata: ["platform": currentPlatform == .macOS ? "macOS" : "iOS"])

        if skipPreApplyUpdates {
            // Selected updates were already downloaded in the review flow. Keep those counts and
            // jump straight into conversion so the user's selection is respected.
            await MainActor.run {
                self.applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: true, reading: false)
                self.statusDescription = LocalizedStrings.text(
                    "Applying filters...\n(This may take a while)",
                    comment: "Apply pipeline filter application status"
                )
                self.applyProgressViewModel.updateStageDescription(
                    LocalizedStrings.text("Applying filters...", comment: "Apply pipeline stage")
                )
            }
        } else {
            // First, check for and download updates for enabled filters
            await MainActor.run {
                self.statusDescription = LocalizedStrings.text("Checking for updates...", comment: "Apply pipeline status")
                self.applyProgressViewModel.updateStageDescription(
                    LocalizedStrings.text("Checking for updates...", comment: "Apply pipeline stage")
                )
                self.applyProgressViewModel.updatePhaseCompletion(updating: false)  // Mark as active
            }

            await updateVersionsAndCounts()

            let enabledFilters = pausedComponents.contains(.filters)
                ? []
                : runSnapshot.filters.filter { $0.isSelected }
            let plannedFiltersCount = enabledFilters.isEmpty
                ? 0
                : await filterUpdater.filtersNeedingRefresh(enabledFilters).count
            let plannedScriptsCount: Int
            if !pausedComponents.contains(.userScripts),
               let userScriptManager = filterUpdater.userScriptManager {
                plannedScriptsCount = await userScriptManager.autoUpdateCandidateCount(skipFresh: true)
            } else {
                plannedScriptsCount = 0
            }
            if plannedFiltersCount > 0 || plannedScriptsCount > 0 {
                await MainActor.run {
                    self.applyProgressViewModel.updateFiltersChecked(0, total: plannedFiltersCount)
                    self.applyProgressViewModel.updateScriptsChecked(0, total: plannedScriptsCount)
                }
            }
            if !enabledFilters.isEmpty {
                let refreshResult = await filterUpdater.refreshFiltersIfNeeded(
                    enabledFilters, progressCallback: { prog in
                        await MainActor.run {
                            self.progress = prog.fraction * 0.1
                            self.applyProgressViewModel.updateFiltersChecked(
                                prog.completed, total: prog.total
                            )
                        }
                        await Self.allowProgressUIRefresh()
                    }
                )
                let updatedFilters = refreshResult.updated

                await MainActor.run {
                    self.applyProgressViewModel.updateFilterUpdatesFound(updatedFilters.count)
                }

                if refreshResult.failedCount > 0 {
                    await ConcurrentLogManager.shared.warning(
                        .filterApply,
                        LocalizedStrings.text(
                            "Some pre-apply filter updates failed; continuing with available lists",
                            comment: "Apply pipeline soft-fail for pre-apply updates"
                        ),
                        metadata: [
                            "failed": "\(refreshResult.failedCount)",
                            "updated": "\(updatedFilters.count)",
                        ]
                    )
                }

                if !updatedFilters.isEmpty {
                    await saveFilterLists()
                    await ConcurrentLogManager.shared.info(
                        .filterApply, LocalizedStrings.text("Downloaded updates before applying"),
                        metadata: ["count": "\(updatedFilters.count)"])
                } else {
                    await ConcurrentLogManager.shared.info(
                        .filterApply, LocalizedStrings.text("No updates available"), metadata: [:])
                }
            }

            // Clear the last filter name before userscripts/userstyles report theirs.
            await MainActor.run {
                self.applyProgressViewModel.updateCurrentFilter("")
                self.applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: false)
            }

            // Auto-update enabled userscripts as part of Apply Changes (helps YouTube, etc.).
            if !pausedComponents.contains(.userScripts),
               let userScriptManager = filterUpdater.userScriptManager {
                let scriptsResult = await userScriptManager.autoUpdateEnabledUserScripts(
                    skipFresh: true,
                    removeDisabledDownloads: false,
                    progressCallback: { prog in
                        let fraction: Float = prog.total > 0 ? Float(prog.completed) / Float(prog.total) : 1
                        self.progress = 0.1 + fraction * 0.05
                        self.applyProgressViewModel.updateScriptsChecked(prog.completed, total: prog.total)
                        self.applyProgressViewModel.updateCurrentScript(prog.currentScriptName)
                        await Self.allowProgressUIRefresh()
                    }
                )
                for error in scriptsResult.errors {
                    await ConcurrentLogManager.shared.error(
                        .userScript, LocalizedStrings.text("Failed to update script"),
                        metadata: ["error": error]
                    )
                }
                await MainActor.run {
                    self.applyProgressViewModel.updateCurrentScript("")
                    self.applyProgressViewModel.updateScriptsUpdateResult(
                        updated: scriptsResult.updated,
                        failed: scriptsResult.failed
                    )
                    self.statusDescription = LocalizedStrings.text(
                        "Applying filters...\n(This may take a while)",
                        comment: "Apply pipeline filter application status"
                    )
                    self.applyProgressViewModel.updateStageDescription(
                        LocalizedStrings.text("Applying filters...", comment: "Apply pipeline stage")
                    )
                    self.applyProgressViewModel.updatePhaseCompletion(scripts: true, reading: false)
                }
            } else {
                await MainActor.run {
                    self.applyProgressViewModel.updateScriptsUpdateResult(updated: 0, failed: 0)
                    self.statusDescription = LocalizedStrings.text(
                        "Applying filters...\n(This may take a while)",
                        comment: "Apply pipeline filter application status"
                    )
                    self.applyProgressViewModel.updateStageDescription(
                        LocalizedStrings.text("Applying filters...", comment: "Apply pipeline stage")
                    )
                    self.applyProgressViewModel.updatePhaseCompletion(scripts: true, reading: false)
                }
            }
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
                from: runSnapshot.activeZapperRules
            )
        let generatedZapperRulesText = generatedZapperRules.isEmpty
            ? nil
            : generatedZapperRules.joined(separator: "\n")
        let pendingRevisionSnapshot = PendingFilterUpdateRevisions.snapshotPublished(
            filterIDs: Set(allSelectedFilters.map { $0.id.uuidString })
        )
        // Kept on the run snapshot so a later reload retry acks only what this compile used.
        activeApplySnapshot?.pendingRevisionsSnapshot = pendingRevisionSnapshot

        if allSelectedFilters.isEmpty && generatedZapperRules.isEmpty {
            await MainActor.run {
                self.statusDescription = LocalizedStrings.text(
                    "No filter lists selected. Clearing rules from all extensions.",
                    comment: "Apply pipeline no filters status"
                )
            }
            await ConcurrentLogManager.shared.info(
                .filterApply, LocalizedStrings.text("No filters selected - clearing all extensions"), metadata: [:])

            let cleared = await clearAllExtensionsAndEngine()
            let cleanupSucceeded: Bool
            if cleared {
                cleanupSucceeded = await clearDownloadedStateForDeselectedRemoteFilters(
                    appliedFilters: runSnapshot.filters,
                    disabledScriptIDs: disabledScriptIDs
                )
            } else {
                cleanupSucceeded = false
            }
            await MainActor.run {
                self.isLoading = false
                self.showingApplyProgressSheet = !(cleared && cleanupSucceeded)
                if cleared && cleanupSucceeded {
                    self.lastApplySucceeded = true
                    self.persistUpgradeRebuildSignature()
                    self.clearFailedUpgradeRebuildSignature()
                    self.commitApplySnapshot(runSnapshot)
                    let deselectedAppliedIDs = Set(self.filterLists.filter {
                        previouslyAppliedFilterIDs.contains($0.id) && !$0.isSelected
                    }.map { $0.id.uuidString })
                    PendingFilterUpdateRevisions.remove(filterIDs: deselectedAppliedIDs)
                    self.lastRuleCount = 0
                    self.ruleCountsByExtension.removeAll()
                    self.extensionsApproachingLimit.removeAll()
                    for index in self.filterLists.indices {
                        self.filterLists[index].uniqueRuleCount = nil
                    }
                }
            }
            if cleared && cleanupSucceeded {
                await saveRuleCounts()
                await saveFilterLists()
            }
            return
        }

        let platformTargets = ContentBlockerTargetManager.shared.allTargets(forPlatform: self.currentPlatform)
        let orderedSelectedFilters = ContentBlockerMappingService.orderedForCompilation(allSelectedFilters)

        let filtersByTargetInfo = ContentBlockerMappingService.distribute(
            selectedFilters: allSelectedFilters,
            across: platformTargets
        )

        let totalFiltersCount = platformTargets.count
        await MainActor.run {
            self.sourceRulesCount = allSelectedFilters.reduce(0) {
                $0 + ($1.sourceRuleCount ?? 0)
            } + generatedZapperRules.count

            // Update ViewModel
            self.applyProgressViewModel.updateProcessedCount(0, total: totalFiltersCount)
            self.applyProgressViewModel.updateConvertingDone(0)
            self.applyProgressViewModel.updateReloadingDone(0)
            self.applyProgressViewModel.updateStageDescription(
                LocalizedStrings.text("Starting conversion...", comment: "Apply pipeline stage")
            )
        }

        if totalFiltersCount == 0 {
            await MainActor.run {
                self.statusDescription = LocalizedStrings.text(
                    "No matching extensions for selected filters.",
                    comment: "Apply pipeline no matching extensions status"
                )
                self.isLoading = false
                self.showingApplyProgressSheet = false
            }
            return
        }

        var overallSafariRulesApplied = 0
        let overallConversionStartTime = Date()
        var conversionMetrics: [TargetConversionMetrics] = []

        await MainActor.run {
            self.processedFiltersCount = 0

            self.applyProgressViewModel.updateConvertingDone(0)
        }
        // Per-blocker counts of this run. They are staged here and shown only with the total,
        // at the point the run's rules reach Safari; a staged file that never loads is not shown.
        var stagedRuleCounts: [String: Int] = [:]
        var stagedApproachingLimit: Set<String> = []

        // Collect advanced rules by target bundle ID (single storage)
        var advancedRulesByTarget: [String: String] = [:]  // bundleIdentifier -> advanced rules

        let ruleLimit = ContentBlockerService.safariContentBlockerRuleLimit
        let warningThreshold = ContentBlockerService.approachingRuleLimitThreshold

        let disabledSites = runSnapshot.disabledSites
        let blockedCount = await MainActor.run { dataManager.isBlockedRequestCountEnabled }
        if await failApplyIfCancelled() { return }
        let removeParamDNRResult = await Task.detached(priority: .utility) {
            Result {
                try RemoveParamDNRRuleGenerator.saveRules(
                    for: allSelectedFilters,
                    disabledSites: disabledSites,
                    blockedCount: blockedCount,
                    groupIdentifier: GroupIdentifier.shared.value
                )
            }
        }.value
        var removeParamTruncatedRules = 0
        if case .success(let removeParamDNRSummary) = removeParamDNRResult {
            removeParamTruncatedRules = removeParamDNRSummary.truncatedRules
            await ConcurrentLogManager.shared.info(
                .filterApply,
                LocalizedStrings.text("Prepared removeparam DNR rules"),
                metadata: [
                    "generated": "\(removeParamDNRSummary.generatedRules)",
                    "sourceRemoveparam": "\(removeParamDNRSummary.removeParamRules)",
                    "exceptions": "\(removeParamDNRSummary.exceptionRules)",
                    "skipped": "\(removeParamDNRSummary.skippedRules)",
                    "truncated": "\(removeParamDNRSummary.truncatedRules)",
                    "disabledAllow": "\(removeParamDNRSummary.disabledSiteAllowRules)",
                    "resourceRedirects": "\(removeParamDNRSummary.resourceRedirectRules)",
                    "redirectCarveOuts": "\(removeParamDNRSummary.redirectCarveOuts)",
                ]
            )
            if removeParamDNRSummary.truncatedRules > 0 {
                await ConcurrentLogManager.shared.warning(
                    .filterApply,
                    LocalizedStrings.text("Dropped removeparam rules over Safari's dynamic rule limit"),
                    metadata: [
                        "truncated": "\(removeParamDNRSummary.truncatedRules)",
                        "limit": "\(RemoveParamDNRRuleGenerator.maxGeneratedRules)",
                    ]
                )
            }
        } else if case .failure(let error) = removeParamDNRResult {
            await ConcurrentLogManager.shared.warning(
                .filterApply,
                LocalizedStrings.text("Failed to prepare removeparam DNR rules"),
                error: error,
                metadata: ["filters": "\(allSelectedFilters.count)"]
            )
        }
        if await failApplyIfCancelled() { return }

        await MainActor.run {
            self.applyProgressViewModel.updatePhaseCompletion(reading: true, converting: false)
        }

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
        if let missingOutcomeTarget = platformTargets.first(where: { targetInfo in
            guard let completion = conversionCompletions[targetInfo] else { return true }
            return completion.outcome == nil && completion.failureDescription == nil
        }) {
            if await failApplyIfCancelled() { return }
            await failApplyRun(
                logMessage: LocalizedStrings.text("Failed to convert rules for blocker"),
                metadata: [
                    "blocker": missingOutcomeTarget.displayName,
                    "error": "Conversion returned no result.",
                ]
            )
            return
        }

        if await failApplyIfCancelled() { return }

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
            if fullest != nil {
                await showListRemovalPreviews(
                    inMegabytes: true, selected: allSelectedFilters, targets: platformTargets,
                    disabledSites: disabledSites, zapperRulesText: generatedZapperRulesText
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
        await MainActor.run {
            self.lastConversionTime = String(
                format: "%.2fs", Date().timeIntervalSince(overallConversionStartTime))
        }
        await ConcurrentLogManager.shared.info(
            .filterApply, LocalizedStrings.text("Conversion phase summary"),
            metadata: [
                "targets": "\(conversionMetrics.count)",
                "assignedFilters": "\(conversionMetrics.reduce(0) { $0 + $1.filterCount })",
                "cacheHits": "\(conversionMetrics.filter { $0.reusedCachedBase }.count)",
                "cacheMisses": "\(conversionMetrics.filter { !$0.reusedCachedBase }.count)",
                "changedOutputs": "\(conversionMetrics.filter(\.outputChanged).count)",
                "unchangedOutputs": "\(conversionMetrics.filter { !$0.outputChanged }.count)",
                "totalRules": "\(conversionMetrics.reduce(0) { $0 + $1.safariRules })",
                "advancedRules": "\(conversionMetrics.reduce(0) { $0 + $1.advancedRules })",
                "truncatedRules": "\(conversionMetrics.reduce(0) { $0 + $1.truncatedRules })",
                "conversionTime": await MainActor.run { self.lastConversionTime },
                "avgTargetMs": conversionMetrics.isEmpty
                    ? "0"
                    : "\(conversionMetrics.reduce(0) { $0 + $1.durationMs } / conversionMetrics.count)",
                "slowestTarget": conversionMetrics.max(by: { $0.durationMs < $1.durationMs })
                    .map { "\($0.blockerName)@\($0.durationMs)ms" } ?? "n/a",
            ])

        let totalTruncatedRules = conversionMetrics.reduce(0) { $0 + $1.truncatedRules }
        if totalTruncatedRules > 0 {
            await failApplyRun(
                logMessage: LocalizedStrings.text("Rule limit exceeded for blocker"),
                metadata: ["truncatedRules": "\(totalTruncatedRules)", "ruleLimit": "\(ruleLimit)"],
                statusMessage: overLimitStatus
            )
            await showListRemovalPreviews(
                inMegabytes: false, selected: allSelectedFilters, targets: platformTargets,
                disabledSites: disabledSites, zapperRulesText: generatedZapperRulesText
            )
            return
        }

        let publishedRuleCounts = stagedRuleCounts
        let publishedApproachingLimit = stagedApproachingLimit
        await MainActor.run {
            self.progress = 0.7
            self.applyProgressViewModel.updatePhaseCompletion(converting: true, reloading: false)
        }

        // The per-page engine goes first: it is quick, and a Scripts extension
        // that sees the new native rules then finds the matching engine. A failed
        // publish ends the run before any native reload, so Safari keeps the rules
        // it already had.
        do {
            if !advancedRulesByTarget.isEmpty {
                await MainActor.run {
                    self.applyProgressViewModel.updateStageDescription(
                        LocalizedStrings.text("Building combined filter engine...", comment: "Apply pipeline stage")
                    )
                }

                let orderedAdvancedRules = platformTargets.compactMap {
                    advancedRulesByTarget[$0.bundleIdentifier]
                }

                let totalLines = conversionMetrics.reduce(0) { $0 + $1.advancedRules }
                try await Task.detached {
                    let combinedAdvancedRules = orderedAdvancedRules.joined(separator: "\n")
                    await ConcurrentLogManager.shared.info(
                        .filterApply, LocalizedStrings.text("Building filter engine"),
                        metadata: [
                            "targetCount": "\(advancedRulesByTarget.count)",
                            "totalLines": "\(totalLines)",
                        ])

                    try ContentBlockerService.publishCombinedFilterEngine(
                        combinedAdvancedRules: combinedAdvancedRules,
                        groupIdentifier: GroupIdentifier.shared.value
                    )
                }.value
            } else {
                await ConcurrentLogManager.shared.debug(
                    .filterApply, LocalizedStrings.text("No advanced rules found, clearing filter engine"), metadata: [:])
                try await Task.detached {
                    try ContentBlockerService.publishCombinedFilterEngine(
                        combinedAdvancedRules: "",
                        groupIdentifier: GroupIdentifier.shared.value
                    )
                }.value
            }
        } catch {
            await failApplyRun(
                logMessage: LocalizedStrings.text("Advanced engine publish failed"),
                metadata: ["error": LogErrorDescriber.describe(error)],
                dismissProgressSheet: false
            )
            return
        }

        // Reloading phase
        await MainActor.run {
            self.processedFiltersCount = 0
            self.applyProgressViewModel.updateStageDescription(
                LocalizedStrings.text("Reloading Safari extensions...", comment: "Apply pipeline stage")
            )
            self.applyProgressViewModel.updateProcessedCount(0, total: totalFiltersCount)
            self.applyProgressViewModel.updateReloadingDone(0)
            self.applyProgressViewModel.updateCurrentFilter("")
        }

        let reloadSummary: ReloadPhaseSummary
        if allowPausedResume {
            // Safari's extension reads the shared pause state, not this run's
            // allowPausedResume override. The resume window lets it load the
            // prepared rules rather than certify another inert list as a successful resume.
            BlockingPauseStore.setResumeApplying()
            reloadSummary = await BlockingPauseStore.withContentBlockingResumed {
                await reloadContentBlockers(platformTargets)
            }
        } else {
            reloadSummary = await reloadContentBlockers(platformTargets)
        }
        let allReloadsSuccessful = reloadSummary.allSuccessful
        let activeReloads = reloadSummary.metrics.filter { !$0.skipped }
        let reloadDurationMs = reloadSummary.durationMs

        await MainActor.run {
            self.lastReloadTime = String(format: "%.2fs", Double(reloadDurationMs) / 1000)
        }

        let failedReloads = activeReloads.filter { !$0.success && !$0.disabledInSafari }
        let failedReloadNames = Set(failedReloads.map(\.blockerName))
        let failedReloadIDs = Set(platformTargets.filter { failedReloadNames.contains($0.displayName) }.map(\.bundleIdentifier))
        await MainActor.run {
            self.failedReloadTargets = platformTargets.filter { failedReloadNames.contains($0.displayName) }
            // Keep previously loaded counts for any blocker whose reload failed.
            var mergedCounts = self.ruleCountsByExtension
            var mergedApproaching = self.extensionsApproachingLimit
            for target in platformTargets where !failedReloadIDs.contains(target.bundleIdentifier) {
                let id = target.bundleIdentifier
                if let count = publishedRuleCounts[id] {
                    mergedCounts[id] = count
                }
                if publishedApproachingLimit.contains(id) {
                    mergedApproaching.insert(id)
                } else {
                    mergedApproaching.remove(id)
                }
            }
            self.ruleCountsByExtension = mergedCounts
            self.extensionsApproachingLimit = mergedApproaching
            self.lastRuleCount = platformTargets.reduce(0) { $0 + (mergedCounts[$1.bundleIdentifier] ?? 0) }
        }
        let skippedReloads = reloadSummary.metrics.filter(\.skipped)
        let retriedReloads = activeReloads.filter { $0.attempts > 1 }
        let totalReloadAttempts = activeReloads.reduce(0) { $0 + $1.attempts }
        let reloadMetadata: [String: String] = [
            "targets": "\(reloadSummary.metrics.count)",
            "activeTargets": "\(activeReloads.count)",
            "failedTargets": "\(failedReloads.count)",
            "retriedTargets": "\(retriedReloads.count)",
            "totalAttempts": "\(totalReloadAttempts)",
            "avgAttempts": activeReloads.isEmpty ? "0" : String(
                format: "%.2f",
                Double(totalReloadAttempts) / Double(activeReloads.count)
            ),
            "reloadTime": await MainActor.run { self.lastReloadTime },
            "slowestTarget": activeReloads.max(by: { $0.durationMs < $1.durationMs })
                .map { "\($0.blockerName)@\($0.durationMs)ms" } ?? "n/a",
            "reloadDurationMs": "\(reloadDurationMs)",
            "failedNames": failedReloads.prefix(3).map(\.blockerName).joined(separator: ","),
            "skippedTargets": "\(skippedReloads.count)",
            "skippedNames": skippedReloads.map(\.blockerName).joined(separator: ","),
            "disabledTargets": "\(reloadSummary.disabledInSafariNames.count)",
            "disabledNames": reloadSummary.disabledInSafariNames.joined(separator: ","),
        ]

        if allReloadsSuccessful {
            await ConcurrentLogManager.shared.info(
                .filterApply, LocalizedStrings.text("Reload phase summary"),
                metadata: reloadMetadata)
        } else {
            await ConcurrentLogManager.shared.warning(
                .filterApply,
                LocalizedStrings.text("Reload phase had failures; continuing with advanced rules processing"),
                metadata: reloadMetadata)
        }

        if await failApplyIfCancelled() { return }

        await MainActor.run {
            self.progress = 0.9
            self.applyProgressViewModel.updatePhaseCompletion(reloading: true, saving: false)
        }

        let advancedEngineStatus = advancedRulesByTarget.isEmpty
            ? "cleared"
            : "\(advancedRulesByTarget.count) targets combined"
        await MainActor.run {
            self.progress = 1.0
            // The applied state is committed as the run ends, so pending
            // changes never outlive it and Apply can't flash (#1088). Ending
            // later showed the raw status line in the update banner (#1087).
            if allReloadsSuccessful && !self.hasError {
                self.commitApplySnapshot(runSnapshot)
            }
            self.isLoading = false

            // Hard failure already presented (e.g. advanced engine). Keep that terminal state.
            if self.applyProgressViewModel.state.mode == .failed {
                self.applyProgressViewModel.updateIsLoading(false)
                return
            }

            let advancedEngineAvailable = !self.hasError
            var resultWarning: String?

            if allReloadsSuccessful && advancedEngineAvailable {
                self.statusDescription =
                    "Applied rules to \(filtersByTargetInfo.keys.count) blocker(s). Total: \(overallSafariRulesApplied) Safari rules. Advanced engine: \(advancedEngineStatus)."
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
                        removeParamTruncatedRules,
                        RemoveParamDNRRuleGenerator.maxGeneratedRules
                    )
                }
            } else if !allReloadsSuccessful {
                // Prefer the concrete reload failure names when available.
                if self.statusDescription.lowercased().contains("failed to reload") {
                    resultWarning = self.statusDescription
                } else {
                    resultWarning = LocalizedStrings.text(
                        "Converted rules, but one or more extensions failed to reload after 5 attempts.",
                        comment: "Apply pipeline partial reload failure warning"
                    )
                    self.statusDescription = resultWarning ?? self.statusDescription
                }
            } else if !advancedEngineAvailable {
                resultWarning = self.statusDescription
            }

            self.applyProgressViewModel.markFinished(
                statusMessage: self.statusDescription,
                resultWarning: resultWarning
            )
            self.applyProgressViewModel.updateIsLoading(false)
        }

        let applySucceeded = await MainActor.run {
            allReloadsSuccessful && !self.hasError
        }
        if applySucceeded {
            PendingFilterUpdateRevisions.acknowledge(pendingRevisionSnapshot)
            // Cleanup is deliberately post-success: a failed conversion/reload/engine publish
            // must leave the previous downloadable baseline and validators intact.
            let cleanupSucceeded = await clearDownloadedStateForDeselectedRemoteFilters(
                appliedFilters: runSnapshot.filters,
                disabledScriptIDs: disabledScriptIDs
            )
            await MainActor.run {
                if cleanupSucceeded {
                    self.lastApplySucceeded = true
                    self.persistUpgradeRebuildSignature()
                    self.clearFailedUpgradeRebuildSignature()
                    CosmeticFilteringPreference.recordCompiledSites(runSnapshot.cosmeticSites)
                } else {
                    // Leftover downloads of turned-off lists need another apply.
                    self.markNonSelectionChangesPending()
                }
            }
            await refreshAppliedSourceRuleCounts(
                for: allSelectedFilters,
                admittedCountsByFilterID: appliedSourceRuleCountsByFilterID
            )
        }

        // Keep showingApplyProgressSheet = true until user dismisses it if it was successful or had errors.
        // Or: showingApplyProgressSheet = false // if you want it to auto-dismiss on error

        await saveFilterLists()

        // Persist the counts this run loaded into Safari. A run cancelled before here
        // returned above and commits nothing, so the counts fall back to the stored ones.
        // Limit: a cancel during the reload phase can leave Safari holding new rules for
        // blockers that reloaded before the cancel, and their counts lag until the next apply.
        // Reload failures still commit, as before.
        await saveRuleCounts()

        // Final summary log
        let (hasErrorValueForLog, statusDesc) = await MainActor.run { (self.hasError, self.statusDescription) }

        if allReloadsSuccessful && !hasErrorValueForLog {
            await ConcurrentLogManager.shared.info(
                .filterApply, LocalizedStrings.text("Process completed successfully"), metadata: ["status": statusDesc])
        } else if !hasErrorValueForLog {
            await ConcurrentLogManager.shared.warning(
                .filterApply, LocalizedStrings.text("Process completed with reload issues"),
                metadata: ["status": statusDesc])
        } else {
            await ConcurrentLogManager.shared.error(
                .filterApply, LocalizedStrings.text("Process completed with errors"), metadata: ["status": statusDesc])
        }
    }

    /// Clears the advanced (WebExtension) filter engine, remove-param DNR rules, and writes
    /// an inert no-op rule list to every content blocker target, then reloads each target.
    /// Used both by the "no filters selected" apply path and by the global pause toggle.
    /// Returns `true` on success, `false` after reporting the failure via `failApplyRun`.
    func clearAllExtensionsAndEngine(ignoringCancellation: Bool = false) async -> Bool {
        if !ignoringCancellation, await failApplyIfCancelled() { return false }

        let currentPlatform = self.currentPlatform

        do {
            let skippedNames = try await Task.detached { () throws -> [String] in
                let groupIdentifier = GroupIdentifier.shared.value
                try ContentBlockerService.publishCombinedFilterEngine(
                    combinedAdvancedRules: "",
                    groupIdentifier: groupIdentifier
                )
                _ = try RemoveParamDNRRuleGenerator.clearSavedRules(
                    groupIdentifier: groupIdentifier
                )

                let platformTargets = ContentBlockerTargetManager.shared.allTargets(
                    forPlatform: currentPlatform
                )
                var saveFailures: [String] = []

                for targetInfo in platformTargets {
                    let saveResult = try ContentBlockerService.saveContentBlockerIfChanged(
                        jsonRules: Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8),
                        groupIdentifier: groupIdentifier,
                        targetRulesFilename: targetInfo.rulesFilename
                    )
                    if saveResult.ruleCount != ContentBlockerService.inertContentBlockerRuleCount {
                        saveFailures.append(targetInfo.displayName)
                    }
                }

                if !saveFailures.isEmpty {
                    throw ApplyPipelineError.emptyRulesSaveFailed(
                        targetName: saveFailures.joined(separator: ", ")
                    )
                }

                var reloadFailures: [String] = []
                var skippedNames: [String] = []
                let pass = await ContentBlockerReloadPolicy.reloadPass(
                    ContentBlockerReloadPolicy.orderedTargets(platformTargets, ruleCounts: self.ruleCountsByExtension, groupIdentifier: groupIdentifier),
                    groupIdentifier: groupIdentifier
                )
                for (targetInfo, result) in pass.results.sorted(by: { $0.target.slot < $1.target.slot }) {
                    if result.skipped {
                        skippedNames.append(targetInfo.displayName)
                    } else if !result.success {
                        reloadFailures.append(targetInfo.displayName)
                    }
                }

                if !reloadFailures.isEmpty {
                    throw ApplyPipelineError.emptyRulesReloadFailed(
                        targetName: reloadFailures.joined(separator: ", ")
                    )
                }
                return skippedNames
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
    func setPausedComponents(_ components: BlockingPauseComponents) async -> Bool {
        let normalized = components.intersection(.all)
        await ConcurrentLogManager.shared.operation("pause-request", fields: ["components": String(normalized.rawValue)])
        // An auto-update reload doesn't hold the apply lock; pausing on top of it
        // would race its rule writes and queue a second full reload.
        guard !isAutoUpdateRunning else { return false }
        if normalized.isEmpty {
            let result = await resumeBlocking()
            await ConcurrentLogManager.shared.operation("resume-result", fields: ["result": result ? "succeeded" : "failed"], level: result ? .info : .error)
            Haptics.play(result ? .resumed : .failure)
            return result
        }

        guard !isApplyInFlight else { return false }
        // Cancel any pending basic auto-apply and publish the paused state
        // before performExclusiveApply sets isApplyInFlight so the Hero goes
        // straight to Protection Paused without flashing "Applying Filters…" (#1162).
        if normalized.contains(.filters) {
            cancelQueuedBasicAutoApply()
        }
        hasError = false
        pausedComponents = normalized
        isBlockingPaused = true

        let started = await performExclusiveApply { [self] in
            lastApplySucceeded = false
            if normalized == .all {
                BlockingPauseStore.setPaused(true)
            } else {
                BlockingPauseStore.setPausedComponents(normalized)
            }
            UserScriptManager.invalidateDocumentStartExecutionCache()
            if normalized.contains(.elementZapper) {
                ZapperRuleManager.notifySafariRulesChanged()
            }
            await MainActor.run {
                self.hasError = false
                self.pausedComponents = normalized
                self.isBlockingPaused = true
                self.statusDescription = LocalizedStrings.text(
                    "Pausing blocking...",
                    comment: "Apply pipeline pause status"
                )
                self.applyProgressViewModel.updateStageDescription(
                    LocalizedStrings.text("Pausing blocking...", comment: "Apply pipeline stage")
                )
                self.applyProgressViewModel.updatePhaseCompletion(updating: true, scripts: true)
            }

            if normalized == .all {
                let cleared = await self.clearAllExtensionsAndEngine()
                await MainActor.run {
                    self.lastRuleCount = 0
                    self.ruleCountsByExtension.removeAll()
                    self.extensionsApproachingLimit.removeAll()
                }
                await self.saveRuleCounts()
                await MainActor.run {
                    self.isLoading = false
                    self.showingApplyProgressSheet = false
                    if cleared {
                        self.lastApplySucceeded = true
                        self.persistUpgradeRebuildSignature()
                        self.clearFailedUpgradeRebuildSignature()
                        self.markCurrentStateApplied()
                        self.statusDescription = LocalizedStrings.text(
                            "Blocking paused", comment: "Apply pipeline pause status"
                        )
                    }
                }
            } else {
                await applyChangesUnlocked(
                    allowUserInteraction: false,
                    prepareState: true,
                    skipPreApplyUpdates: false,
                    allowPausedResume: false
                )
            }
        }

        if !started {
            let persisted = BlockingPauseStore.pausedComponents()
            self.pausedComponents = persisted
            self.isBlockingPaused = !persisted.isEmpty
        }

        let succeeded = started && lastApplySucceeded && !hasError
        if started && !succeeded {
            await failClosedAfterStartedPauseTransition()
        }
        if !succeeded {
            Haptics.play(.failure)
        }
        await ConcurrentLogManager.shared.operation("pause-result", fields: ["result": succeeded ? "succeeded" : "failed", "started": String(started), "components": String(BlockingPauseStore.pausedComponents().rawValue)], level: succeeded ? .info : .error)
        return succeeded
    }

    private func failClosedAfterStartedPauseTransition() async {
        BlockingPauseStore.setPaused(true)
        UserScriptManager.invalidateDocumentStartExecutionCache()
        await MainActor.run {
            self.pausedComponents = .all
            self.isBlockingPaused = true
            if self.statusDescription.isEmpty {
                self.statusDescription = LocalizedStrings.text(
                    "Failed",
                    comment: "Apply pipeline pause failure status"
                )
            }
        }
    }

    @discardableResult
    func setBlockingPaused(_ paused: Bool) async -> Bool {
        await setPausedComponents(paused ? .all : [])
    }

    private func resumeBlocking() async -> Bool {
        guard !BlockingPauseStore.pausedComponents().isEmpty else {
            await MainActor.run {
                self.pausedComponents = []
                self.isBlockingPaused = false
            }
            return true
        }

        let started = await performExclusiveApply { [self] in
            lastApplySucceeded = false
            BlockingPauseStore.setResumeApplying()
            // Keep shared consumers paused while preparing the rules. The reload
            // phase temporarily lets Safari read them before we commit the resume.
            BlockingPauseStore.setPaused(true)
            UserScriptManager.invalidateDocumentStartExecutionCache()
            await MainActor.run {
                self.pausedComponents = []
                self.isBlockingPaused = false
                self.statusDescription = LocalizedStrings.text(
                    "Applying filters...\n(This may take a while)",
                    comment: "Apply pipeline resume status"
                )
            }
            await Task.yield()
            await applyChangesUnlocked(
                allowUserInteraction: false,
                prepareState: true,
                skipPreApplyUpdates: false,
                allowPausedResume: true
            )

            let succeeded = lastApplySucceeded && !hasError
                && !Task.isCancelled && !ApplyCancellation.isCancelled
            if succeeded {
                BlockingPauseStore.setPaused(false)
                UserScriptManager.invalidateDocumentStartExecutionCache()
                ZapperRuleManager.notifySafariRulesChanged()
                await MainActor.run {
                    self.pausedComponents = []
                    self.isBlockingPaused = false
                    self.statusDescription = LocalizedStrings.text(
                        "Blocking resumed", comment: "Apply pipeline resume status"
                    )
                }
            } else {
                BlockingPauseStore.setPaused(true)
                UserScriptManager.invalidateDocumentStartExecutionCache()
                ZapperRuleManager.notifySafariRulesChanged()
                // Some targets may already have loaded active rules. Undo that
                // even on cancellation; changing the flag alone cannot change
                // Safari's compiled lists. Cleanup runs in its own detached task.
                _ = await clearAllExtensionsAndEngine(ignoringCancellation: true)
                lastApplySucceeded = false
                await MainActor.run {
                    self.pausedComponents = .all
                    self.isBlockingPaused = true
                    if self.statusDescription.isEmpty {
                        self.statusDescription = LocalizedStrings.text(
                            "Failed to resume blocking.",
                            comment: "Apply pipeline resume failure status"
                        )
                    }
                }
            }
        }
        let resumed = started && lastApplySucceeded && !BlockingPauseStore.isPaused()
        // An in-app resume must also end the shared status; left at applying, the
        // Safari popup would keep reading "Resuming" after a failure.
        if started {
            if resumed {
                BlockingPauseStore.setResumeSucceeded()
            } else {
                BlockingPauseStore.setResumeFailed(
                    statusDescription.isEmpty ? "Failed to resume blocking." : statusDescription
                )
            }
        }
        return resumed
    }

    func prepareApplyRunState(announcesOutcome: Bool = false) {
        captureApplySnapshot()
        // A retry offered by an earlier run must not outlive the run that replaces its rules.
        failedReloadTargets = []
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
        await MainActor.run {
            for index in self.filterLists.indices {
                let filterID = self.filterLists[index].id
                if let count = admittedCountsByFilterID[filterID] {
                    self.filterLists[index].uniqueRuleCount = count
                } else if selectedIDs.contains(filterID) || !self.filterLists[index].isSelected {
                    self.filterLists[index].uniqueRuleCount = nil
                }
            }
        }
    }

    /// Reloads only the blockers that failed on the last apply (#648). Rules on
    /// disk are already current, so this skips conversion and just asks Safari
    /// again, with the full attempt budget for each remaining target. It runs in
    /// the same exclusive apply session as a normal run. A clean reload commits the
    /// snapshot that run took and acknowledges the revisions that run compiled.
    /// Revisions published after that compile stay pending.
    func retryFailedReloads() {
        let targets = failedReloadTargets
        guard !targets.isEmpty, !isLoading, !isApplyInFlight else { return }
        showingApplyProgressSheet = true
        isLoading = true
        applyProgressViewModel.announcesOutcome = true
        applyProgressViewModel.updateIsLoading(true)
        // Nothing before the reload runs again, so the sheet opens on that
        // phase instead of replaying the update check from zero.
        applyProgressViewModel.updatePhaseCompletion(
            updating: true, reading: true, converting: true, reloading: false)
        applyProgressViewModel.updateProcessedCount(0, total: targets.count)
        applyProgressViewModel.updateReloadingDone(0)
        applyProgressViewModel.updateCurrentFilter("")
        applyProgressViewModel.updateStageDescription(
            LocalizedStrings.text("Reloading Safari extensions...", comment: "Apply pipeline stage")
        )
        Task {
            let started = await performExclusiveApply { [self] in
                let summary = await reloadContentBlockers(targets)
                let stillFailing = Set(summary.metrics.filter { !$0.success && !$0.disabledInSafari }.map(\.blockerName))
                await MainActor.run {
                    self.failedReloadTargets = targets.filter { stillFailing.contains($0.displayName) }
                    self.lastReloadTime = String(format: "%.2fs", Double(summary.durationMs) / 1000)
                    let warning: String?
                    if self.failedReloadTargets.isEmpty {
                        warning = nil
                        self.hasError = false
                        self.lastApplySucceeded = true
                        if let snapshot = self.activeApplySnapshot {
                            self.commitApplySnapshot(snapshot)
                            if let pendingRevisions = snapshot.pendingRevisionsSnapshot {
                                PendingFilterUpdateRevisions.acknowledge(pendingRevisions)
                            }
                        }
                        self.persistUpgradeRebuildSignature()
                        self.clearFailedUpgradeRebuildSignature()
                        self.statusDescription = LocalizedStrings.text(
                            "All extensions reloaded.", comment: "Targeted reload retry succeeded")
                    } else {
                        warning = LocalizedStrings.format(
                            "%@ still failed to reload. Safari may need a restart.",
                            comment: "Targeted reload retry still failing",
                            self.failedReloadTargets.map(\.displayName).joined(separator: ", ")
                        )
                        self.statusDescription = warning ?? self.statusDescription
                    }
                    self.applyProgressViewModel.markFinished(
                        statusMessage: self.statusDescription,
                        resultWarning: warning
                    )
                    self.isLoading = false
                }
                await saveRuleCounts()
            }
            if !started {
                await MainActor.run {
                    self.isLoading = false
                    self.showingApplyProgressSheet = false
                    self.applyProgressViewModel.cancelProgressRun()
                }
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




    func reloadContentBlockers(_ targets: [ContentBlockerTargetInfo]) async -> ReloadPhaseSummary {
        let totalCount = targets.count

        let groupIdentifier = GroupIdentifier.shared.value
        var completed = 0

        let pass = await ContentBlockerReloadPolicy.reloadPass(
            ContentBlockerReloadPolicy.orderedTargets(targets, ruleCounts: self.ruleCountsByExtension, groupIdentifier: groupIdentifier),
            groupIdentifier: groupIdentifier,
            onResult: { item in
            completed += 1
            let name = item.target.displayName
            await MainActor.run {
                self.processedFiltersCount = completed
                self.applyProgressViewModel.updateCurrentFilter(name)
                self.applyProgressViewModel.updateReloadingDone(completed)
                self.progress =
                    0.7 + (Float(completed) / Float(max(1, totalCount)) * 0.2)
            }
            if !item.reload.skipped {
                await Self.allowProgressUIRefresh()
            }
            _ = await self.failApplyIfCancelled()
        })

        // Preserve slot order for stable logging/UI.
        let orderedResults = pass.results.sorted { $0.target.slot < $1.target.slot }

        var allSuccessful = true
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

        await MainActor.run {
            guard !failedNames.isEmpty else { return }
            if !self.hasError {
                self.statusDescription = LocalizedStrings.format(
                    "Failed to reload %@.",
                    comment: "Apply pipeline reload failure status",
                    failedNames.joined(separator: ", ")
                )
            }
            self.hasError = true
        }

        return ReloadPhaseSummary(
            allSuccessful: allSuccessful,
            metrics: metrics,
            disabledInSafariNames: disabledInSafariNames,
            durationMs: pass.durationMs
        )
    }

    static func allowProgressUIRefresh() async {
        #if os(iOS)
        if ApplyCancellation.isCancelled || Task.isCancelled {
            return
        }
        do {
            try await Task.sleep(nanoseconds: 16_000_000)
            try Task.checkCancellation()
        } catch {
            return
        }
        #else
        try? await Task.sleep(nanoseconds: 16_000_000)
        #endif
    }

}
