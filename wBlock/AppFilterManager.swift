//
//  AppFilterManager.swift
//  wBlock
//
//  Created by Alexander Skula on 5/23/25.
//

import SwiftUI
import Combine
import CoreFoundation
import wBlockCoreService

private extension Notification.Name {
    static let wBlockResumeRequest = Notification.Name("wBlockResumeRequest")
    static let wBlockFilterUpdateRequest = Notification.Name("wBlockFilterUpdateRequest")
}

struct ApplyRunSnapshot {
    let filters: [FilterList]
    let configurations: [ApplyFilterConfiguration]
    let selectedFilterIDs: Set<UUID>
    let customFilterKeys: Set<String>
    let disabledSites: [String]
    let activeZapperRules: [String: [String]]
    let disabledZapperDomains: Set<String>
    let cosmeticSites: CosmeticFilteringPreference.Sites
    /// Persisted pending-changes token captured when this apply started, so
    /// edits arriving mid-apply are never cleared when the older run finishes.
    let unappliedChangesToken: String?
    /// Revisions the run compiled. A targeted reload retry acknowledges exactly this
    /// snapshot, so revisions that arrived after the compile stay pending.
    var pendingRevisionsSnapshot: PendingFilterUpdateRevisions.Snapshot?
}

@MainActor
class AppFilterManager: ObservableObject {
    @Published var filterLists: [FilterList] = [] {
        // Updated with the lists, not from a view's onChange, so the list
        // presentation sees one input change instead of two per frame.
        didSet {
            let idsChanged = filterLists.count != oldValue.count
                || zip(filterLists, oldValue).contains { $0.id != $1.id }
            if idsChanged { refreshDownloadedFilterIDs() }
        }
    }
    /// Set when a download was refused as too large, for the download alert.
    @Published var downloadTooLarge: FilterListTooLargeError?
    @Published var isLoading: Bool = false {
        didSet { if oldValue && !isLoading { refreshDownloadedFilterIDs() } }
    }
    @Published var statusDescription: String = LocalizedStrings.text("Ready.", comment: "Filter manager idle status")
    @Published var lastConversionTime: String = LocalizedStrings.text("N/A", comment: "Unavailable metric placeholder")
    @Published var lastReloadTime: String = LocalizedStrings.text("N/A", comment: "Unavailable metric placeholder")
    @Published var lastRuleCount: Int = 0
    @Published var hasError: Bool = false
    /// Content blockers that did not reload on the last apply (#648). Cleared on
    /// the next apply and once a targeted retry succeeds.
    @Published var failedReloadTargets: [ContentBlockerTargetInfo] = []
    @Published var progress: Float = 0
    @Published var updateCheckProgress: FilterListUpdater.FilterRefreshProgress?
    /// Lists with content on disk, rebuilt only when the lists change, loading
    /// ends, or a download lands, so rows never stat the app group per render.
    @Published private(set) var downloadedFilterIDs: Set<UUID> = []
    var missingFilters: [FilterList] = []
    var missingUserScripts: [UserScript] = []
    @Published var availableUpdates: [FilterList] = []
    @Published var availableScriptUpdates: [UserScript] = []
    @Published var showingNoUpdatesAlert = false
    @Published var hasUnappliedChanges = false
    @Published var showingApplyProgressSheet = false {
        // Only a run the user watched ends in the Changes Applied card; one that
        // needs attention stays in the sheet, and background runs never had it.
        didSet {
            guard showingApplyProgressSheet != oldValue else { return }
            let state = applyProgressViewModel.state
            let isAdvancedLayout = UserDefaults.standard.string(forKey: AppMode.storageKey) == AppMode.advanced.rawValue
            showingAppliedBanner = isAdvancedLayout && !showingApplyProgressSheet && state.mode == .result
                && !state.resultNeedsAttention && failedReloadTargets.isEmpty
        }
    }
    /// Shared by every tab, so closing the card on one closes it on all of them.
    @Published var showingAppliedBanner = false {
        didSet {
            appliedBannerDismissTask?.cancel()
            appliedBannerDismissTask = nil
            guard showingAppliedBanner else { return }
            appliedBannerDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                self?.showingAppliedBanner = false
            }
        }
    }
    private var appliedBannerDismissTask: Task<Void, Never>?
    @Published var suppressBlockingOverlay = false
    @Published var isBlockingPaused: Bool = false
    @Published var pausedComponents: BlockingPauseComponents = []
    @Published var autoDisabledFilters: [FilterList] = []  // Filters auto-disabled due to rule limits
    @Published var showingAutoDisabledAlert = false
    /// A custom list that copies another one, asked about once (FilterListDuplicates).
    @Published var duplicateListPair: FilterListDuplicates.Pair?

    // Per-extension rule count tracking (extension bundle ID -> Safari rule count)
    // This is the source of truth since extensions can serve multiple categories
    @Published var ruleCountsByExtension: [String: Int] = [:]
    /// Rule type breakdown for the capacity sheet. Kept here because SwiftUI rebuilds
    /// the sheet on every app switch, and view state would reset and make it flicker.
    @Published var appliedRuleCounts: AppliedRuleCounts?
    @Published var extensionsApproachingLimit: Set<String> = []
    /// Which store revision the in-memory counts match, and whether a refused commit left them unsaved.
    var ruleCountsSync = ProtobufDataManager.AppliedRuleCountsSync()
    /// Latest breakdown request; an older load that finishes late is dropped.
    var appliedRuleCountsRequest = 0
    var ruleCountStoreObserver: AnyCancellable?

    // Performance tracking
    @Published var lastFastUpdateTime: String = LocalizedStrings.text("N/A", comment: "Unavailable metric placeholder")
    @Published var fastUpdateCount: Int = 0

    // New ViewModel-based progress tracking
    @Published var applyProgressViewModel = ApplyChangesViewModel()
    /// `applyOnce` keys whose changes setup has not saved yet.
    private var onceKeysAwaitingSave: [String] = []

    /// Ensures only one apply/update pipeline runs at a time across entry points.
    /// Published so views that disable themselves while an apply runs refresh when it ends.
    @Published var isApplyInFlight = false
    /// An auto-update run in this process (launch or foreground catch-up). It
    /// applies on its own, so the toolbar spins and the sheet mirrors its stages.
    @Published private(set) var isAutoUpdateRunning = false
    /// Any check, apply, or auto-update reload. Pausing or resuming then would
    /// start a second full reload, so the pause controls wait for it.
    var isReloadBusy: Bool { isLoading || isApplyInFlight || isAutoUpdateRunning }
    /// False when the run started while the sheet showed something else.
    private var autoUpdateOwnsProgressSheet = false
    /// Set only after the current apply has reached a successful terminal state.
    var lastApplySucceeded = false

    // Internal counters used for apply-run summary/progress math.
    var sourceRulesCount: Int = 0
    var processedFiltersCount: Int = 0
    @Published var currentPlatform: Platform

    // Dependencies
    let loader: FilterListLoader
    private(set) var filterUpdater: FilterListUpdater
    let logManager: ConcurrentLogManager
    let dataManager = ProtobufDataManager.shared
    private var setupTask: Task<Void, Never>?
    private var resumeRequestObserver: NSObjectProtocol?
    private var filterUpdateRequestObserver: NSObjectProtocol?
    private var resumeApplyInFlight = false
    private var filterUpdateInFlight = false

    deinit {
        setupTask?.cancel()
        if let resumeRequestObserver {
            NotificationCenter.default.removeObserver(resumeRequestObserver)
        }
        if let filterUpdateRequestObserver {
            NotificationCenter.default.removeObserver(filterUpdateRequestObserver)
        }
    }

    // Per-site disable tracking
    var lastKnownDisabledSites: [String] = []
    let disabledSitesDirectoryMonitor = ProtobufDataDirectoryMonitor(queue: DispatchQueue(label: "skula.wBlock.disabled-sites-monitor", qos: .utility))
    var customFilterLists: [FilterList] {
        filterLists.filter(\.isCustom)
    }

    @Published var appliedSelectedFilterIDs: Set<UUID> = []
    /// Monotonic local selection revision used to protect local choices during remote/async work.
    private(set) var selectionMutationRevision: UInt64 = 0
    private var appliedCustomFilterKeys: Set<String> = []
    private var appliedFilterConfigurations: [ApplyFilterConfiguration] = []
    var activeApplySnapshot: ApplyRunSnapshot?
    private var hasPendingSelectionChanges = false
    private var hasPendingNonSelectionChanges = false
    /// Pending work the filter list itself can't show, such as site or Zapper
    /// edits. Kept apart so a list edit that's undone clears only its own part.
    private var hasPendingExternalChanges = false

    var selectedFilterIDs: Set<UUID> {
        Set(filterLists.filter(\.isSelected).map(\.id))
    }

    var customFilterKeys: Set<String> {
        Set(filterLists.filter(\.isCustom).map(\.url.absoluteString))
    }

    var filterConfigurations: [ApplyFilterConfiguration] {
        filterLists.map(ApplyFilterConfiguration.init)
    }

    /// Single-ID lookup helper. Callers only ever look up one ID at a time, so a
    /// linear scan is cheaper than materializing a dictionary of every filter.
    func filterListIndex(for id: UUID) -> Int? {
        filterLists.firstIndex { $0.id == id }
    }

    func refreshPendingSelectionChanges() {
        hasPendingSelectionChanges = selectedFilterIDs != appliedSelectedFilterIDs
        refreshHasUnappliedChanges()
    }

    func refreshPendingChanges() {
        hasPendingSelectionChanges = selectedFilterIDs != appliedSelectedFilterIDs
        hasPendingNonSelectionChanges = hasPendingExternalChanges
            || filterConfigurations != appliedFilterConfigurations
            || customFilterKeys != appliedCustomFilterKeys
        refreshHasUnappliedChanges()
    }

    /// A custom list whose first download failed has nothing to apply, so it
    /// joins the applied baseline as-is instead of lighting up Apply.
    func acknowledgeUndownloadedFilter(_ id: UUID) {
        if let filter = filterLists.first(where: { $0.id == id }) {
            appliedCustomFilterKeys.insert(filter.url.absoluteString)
            appliedFilterConfigurations = ApplyFilterConfiguration.acknowledging(
                id, in: filterConfigurations, baseline: appliedFilterConfigurations)
            if filter.isSelected { appliedSelectedFilterIDs.insert(id) }
        }
        refreshPendingChanges()
    }

    func markNonSelectionChangesPending() {
        markNonSelectionChangesPending(persist: true)
    }

    private func markNonSelectionChangesPending(persist: Bool) {
        hasPendingExternalChanges = true
        hasPendingNonSelectionChanges = true
        refreshHasUnappliedChanges(persistPendingChange: persist)
    }

    var autoApplyTask: Task<Void, Never>?
    /// Measures what turning off each list gives after an over-limit failure.
    var limitPreviewTask: Task<Void, Never>?
    /// A rebuild that came due while an auto-update was rebuilding the same
    /// blockers; it runs when that update finishes, in the same sheet.
    private var autoApplyWaitingForAutoUpdate = false
    /// Basic mode debounced auto-apply tracking (2s debounce, silent, no modal).
    @Published private(set) var hasQueuedBasicAutoApply = false
    @Published private(set) var basicApplyCompletionToken = 0
    @Published private(set) var lastBasicApplyFailed = false
    @Published private(set) var lastBasicApplyFailedFilterIDs: Set<UUID> = []
    @Published var activeDownloadingFilterIDs: Set<UUID> = []
    @Published var pendingFilterSubscription: FilterListSubscriptionLink?
    @Published private(set) var showingBasicUpToDateStatus = false
    private var needsFollowUpBasicApply = false
    private var basicUpToDateTask: Task<Void, Never>?

    func showBasicUpToDateBriefly() {
        basicUpToDateTask?.cancel()
        showingBasicUpToDateStatus = true
        basicUpToDateTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.showingBasicUpToDateStatus = false
        }
    }

    func clearBasicUpToDateStatus() {
        basicUpToDateTask?.cancel()
        basicUpToDateTask = nil
        if showingBasicUpToDateStatus {
            showingBasicUpToDateStatus = false
        }
    }

    func markCurrentStateApplied(clearPersistedPending: Bool = true) {
        appliedSelectedFilterIDs = selectedFilterIDs
        appliedCustomFilterKeys = customFilterKeys
        appliedFilterConfigurations = filterConfigurations
        hasPendingSelectionChanges = false
        hasPendingNonSelectionChanges = false
        hasPendingExternalChanges = false
        hasUnappliedChanges = false
        hasQueuedBasicAutoApply = false
        autoApplyTask?.cancel()
        autoApplyTask = nil
        if clearPersistedPending, UpgradeStateStore.hasUnappliedFilterChanges() {
            UpgradeStateStore.clearUnappliedFilterChanges()
        }
    }

    private func storedUpgradeSignature() -> String? {
        UpgradeStateStore.lastAppliedUpgradeSignature()
    }

    /// Replaced AdGuard lists that were on when this device first ran the
    /// handover and have not handed over yet (completeAdGuardHandover).
    /// Device-local and recorded once, so a list turned on later, here or on a
    /// synced device, stays on.
    /// `.4` runs the 3.2.3 to 4.0 handover once more on 4.0.0 installs, so AdGuard
    /// lists turned on after the first run hand over as an upgrade from 3.2.3 does.
    private static let adGuardHandoverPendingKey = "wBlock.adGuardHandoverPending.4"

    var adGuardHandoverPending: Set<UUID> {
        get {
            UpgradeStateStore.adGuardHandoverPending(legacyKey: Self.adGuardHandoverPendingKey) ?? []
        }
        set {
            UpgradeStateStore.setAdGuardHandoverPending(newValue)
        }
    }

    private func recordAdGuardHandoverIfNeeded(_ lists: [FilterList]) {
        guard UpgradeStateStore.adGuardHandoverPending(legacyKey: Self.adGuardHandoverPendingKey) == nil else { return }
        adGuardHandoverPending = Set(lists.filter { $0.isSelected && FilterListLoader.isReplacedList($0) }.map(\.id))
    }

    /// `.2` applies the changed defaults once more on 4.0.0 installs, with the handover above.
    private static let changedDefaultsKey = "wBlock.changedDefaults.4.0.2"
    /// Its own key, so the defaults above don't come back on for people who turned them off.
    private static let adGuardAnnoyancesKey = "wBlock.adGuardAnnoyances.4"
    /// Swaps the remaining EasyList annoyance topics (Pop-ups & Banners, Social, Chat) to AdGuard (#1112).
    private static let adGuardTopicAnnoyancesKey = "wBlock.adGuardTopicAnnoyances.4"
    private static let generalAnnoyancesOffKey = "wBlock.generalAnnoyancesOff.4"
    /// Purges custom copies of retired/allowlist lists left over from 3.x/beta once,
    /// so any custom list a 4.0 user deliberately adds later is not deleted on relaunch.
    private static let purgedKeptCopiesKey = "wBlock.purgedKeptCopies.4.0"
    private static let oneTimeMigrationKeys = [
        changedDefaultsKey, adGuardAnnoyancesKey, adGuardTopicAnnoyancesKey,
        generalAnnoyancesOffKey, purgedKeptCopiesKey,
    ]

    /// Marks one-time upgrade migrations and the 4.0 welcome notice as already
    /// satisfied for a freshly onboarded 4.0 install so restarting onboarding
    /// and reopening the app never re-runs upgrade migrations over the user's
    /// new onboarding choices.
    func markFreshInstallMigrationsComplete(preservingPendingHandover: Bool = false) {
        UpgradeNotice.markSeen()
        for key in Self.oneTimeMigrationKeys {
            UpgradeStateStore.markMigrationCompleted(key)
        }
        if !preservingPendingHandover
            || UpgradeStateStore.adGuardHandoverPending(legacyKey: Self.adGuardHandoverPendingKey) == nil {
            adGuardHandoverPending = []
        }
    }

    /// Gives an existing install the defaults 4.0 changed after its first
    /// builds, once per device and `key`. New installs start from the current
    /// defaults. Returns whether the selection changed. A changed selection's
    /// flag is set only after setup saves it (onceKeysAwaitingSave), so a crash
    /// before the save applies the change again.
    private func applyOnce(_ key: String, _ change: ([FilterList]) -> [FilterList], to lists: inout [FilterList]) -> Bool {
        guard !UpgradeStateStore.hasCompletedMigration(key) else { return false }
        guard dataManager.hasCompletedOnboarding else {
            if dataManager.lastError == nil && !dataManager.didRecoverToDefaultData {
                UpgradeStateStore.markMigrationCompleted(key)
            }
            return false
        }
        let updated = change(lists)
        guard updated != lists else {
            UpgradeStateStore.markMigrationCompleted(key)
            return false
        }
        lists = updated
        onceKeysAwaitingSave.append(key)
        return true
    }

    private var catalogURLs: Set<URL> { Set(loader.getDefaultFilterLists().map(\.url)) }

    func persistUpgradeRebuildSignature() {
        UpgradeStateStore.setLastAppliedUpgradeSignature(ContentBlockerService.upgradeSignature)
    }

    func persistFailedUpgradeRebuildSignature() {
        UpgradeStateStore.setLastFailedUpgradeSignature(ContentBlockerService.upgradeSignature)
    }

    func clearFailedUpgradeRebuildSignature() {
        UpgradeStateStore.setLastFailedUpgradeSignature(nil)
    }

    private func storedFailedUpgradeSignature() -> String? {
        UpgradeStateStore.lastFailedUpgradeSignature()
    }

    func captureApplySnapshot() {
        activeApplySnapshot = ApplyRunSnapshot(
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
    }

    func commitApplySnapshot(_ snapshot: ApplyRunSnapshot) {
        appliedSelectedFilterIDs = snapshot.selectedFilterIDs
        appliedCustomFilterKeys = snapshot.customFilterKeys
        appliedFilterConfigurations = snapshot.configurations
        hasPendingSelectionChanges = selectedFilterIDs != snapshot.selectedFilterIDs
        let currentPersistedToken = UpgradeStateStore.unappliedFilterChangesToken()
        let externalTokenChanged = currentPersistedToken != nil
            && currentPersistedToken != snapshot.unappliedChangesToken
        hasPendingExternalChanges = externalTokenChanged
            || effectiveFilterDisabledSites() != snapshot.disabledSites
            || dataManager.getActiveZapperRulesByHost() != snapshot.activeZapperRules
            || Set(dataManager.getDisabledZapperDomains()) != snapshot.disabledZapperDomains
            || CosmeticFilteringPreference.effectiveSites() != snapshot.cosmeticSites
        hasPendingNonSelectionChanges = hasPendingExternalChanges
            || filterConfigurations != snapshot.configurations
            || customFilterKeys != snapshot.customFilterKeys
        hasUnappliedChanges = hasPendingSelectionChanges || hasPendingNonSelectionChanges
        if !hasUnappliedChanges {
            if let token = snapshot.unappliedChangesToken {
                UpgradeStateStore.clearUnappliedFilterChanges(ifMatching: token)
            }
            hasQueuedBasicAutoApply = false
            autoApplyTask?.cancel()
            autoApplyTask = nil
        } else if currentPersistedToken == nil, dataManager.hasCompletedOnboarding {
            UpgradeStateStore.markUnappliedFilterChanges()
        }
    }

    private func refreshHasUnappliedChanges(persistPendingChange: Bool = true) {
        hasUnappliedChanges = hasPendingSelectionChanges || hasPendingNonSelectionChanges
        if dataManager.hasCompletedOnboarding {
            if hasUnappliedChanges {
                if persistPendingChange,
                   activeApplySnapshot != nil || !UpgradeStateStore.hasUnappliedFilterChanges() {
                    UpgradeStateStore.markUnappliedFilterChanges()
                }
            } else if UpgradeStateStore.hasUnappliedFilterChanges() {
                UpgradeStateStore.clearUnappliedFilterChanges()
            }
        }
        // Edits wait for Apply (#1003). Only upgrades, disabled-site changes, and Basic mode apply on their own.
        if !hasUnappliedChanges {
            hasQueuedBasicAutoApply = false
            autoApplyTask?.cancel()
            autoApplyTask = nil
        }
    }

    /// `delay` is in seconds; a list handover applies at once so its new lists
    /// do not sit undownloaded behind the edit debounce. Passing `checkForUpdates: true`
    /// refreshes due lists (such as URL-migrated lists whose source moved) during the rebuild.
    func scheduleAutoApplyDebounce(
        delay: UInt64 = 60,
        showProgress: Bool = true,
        announcesOutcome: Bool = false,
        checkForUpdates: Bool = false,
        beforeApply: Task<Void, Never>? = nil
    ) {
        autoApplyTask?.cancel()
        autoApplyTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
            await beforeApply?.value
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.hasQueuedBasicAutoApply = false
            if self.isAutoUpdateRunning {
                self.autoApplyWaitingForAutoUpdate = true
                return
            }
            guard self.hasUnappliedChanges || !FilterListLoader.adGuardHandoverCandidates(
                self.filterLists, pending: self.adGuardHandoverPending, catalogURLs: self.catalogURLs).isEmpty,
                  !self.isLoading,
                  !self.isApplyInFlight,
                  !self.pausedComponents.contains(.filters)
            else { return }
            #if targetEnvironment(simulator)
            // Leave edits pending rather than presenting an unavoidable failure on every launch.
            let slots = await SafariExtensionSetupSupport.contentBlockerSlotStates()
            guard !Task.isCancelled, !SafariExtensionSetupSupport.simulatorLoaderUnavailable(slots) else { return }
            #endif
            // Applying pending edits must not double as an update check; only explicit
            // updates, URL migrations, and the auto-update scheduler refresh lists on disk.
            await self.performFilterUpdate(
                showProgress: showProgress,
                checkForUpdates: checkForUpdates,
                downloadMissing: true,
                announcesOutcome: announcesOutcome
            )
        }
    }

    func cancelQueuedBasicAutoApply() {
        autoApplyTask?.cancel()
        autoApplyTask = nil
        hasQueuedBasicAutoApply = false
        needsFollowUpBasicApply = false
    }

    /// Marks pending Basic edits so app-backgrounding or mode switching flushes
    /// them without starting the auto-apply timer while a picker is still open.
    func markPendingBasicAutoApply() {
        guard !pausedComponents.contains(.filters) else { return }
        if !hasUnappliedChanges {
            autoApplyTask?.cancel()
            autoApplyTask = nil
            hasQueuedBasicAutoApply = false
            needsFollowUpBasicApply = false
            return
        }
        hasQueuedBasicAutoApply = true
    }

    /// Basic mode debounced auto-apply (2s delay, silent progress, re-runs once
    /// if another toggle lands while an apply is already in flight).
    func scheduleBasicAutoApply() {
        guard !pausedComponents.contains(.filters) else { return }
        if isApplyInFlight || isLoading {
            needsFollowUpBasicApply = true
            hasQueuedBasicAutoApply = true
            // Only the final apply in a chain should buzz.
            applyProgressViewModel.announcesOutcome = false
            return
        }
        if !hasUnappliedChanges {
            autoApplyTask?.cancel()
            autoApplyTask = nil
            hasQueuedBasicAutoApply = false
            needsFollowUpBasicApply = false
            return
        }
        hasQueuedBasicAutoApply = true
        scheduleAutoApplyDebounce(delay: 2, showProgress: false, announcesOutcome: true)
    }

    /// Drains any Basic mode edits queued while loading or applying was active.
    func drainFollowUpBasicApplyIfNeeded() {
        guard needsFollowUpBasicApply, !isLoading, !isApplyInFlight else { return }
        needsFollowUpBasicApply = false
        hasQueuedBasicAutoApply = false
        guard hasUnappliedChanges, !pausedComponents.contains(.filters) else { return }
        Task { @MainActor [weak self] in
            await self?.performFilterUpdate(
                showProgress: false,
                checkForUpdates: false,
                downloadMissing: true,
                announcesOutcome: true
            )
        }
    }

    /// Immediately flushes any pending Basic auto-apply when the user switches
    /// to Safari (`scenePhase != .active`) or switches layouts. Passing
    /// `includeUnqueued: true` (when entering the simple layout) also applies
    /// edits made while Show All Lists was on so they are not left stranded
    /// without a manual Apply button.
    func flushBasicAutoApplyIfNeeded(includeUnqueued: Bool = false) {
        let shouldFlush = hasQueuedBasicAutoApply
            || (autoApplyTask != nil && hasUnappliedChanges)
            || (includeUnqueued && hasUnappliedChanges)
        guard shouldFlush else { return }
        guard !pausedComponents.contains(.filters) else {
            if !isApplyInFlight && !isLoading {
                autoApplyTask?.cancel()
                autoApplyTask = nil
            }
            hasQueuedBasicAutoApply = false
            return
        }
        if isApplyInFlight || isLoading {
            // Never cancel an active apply (for example the 4.0 upgrade rebuild)
            // when the user switches layouts or backgrounds the app; queue a
            // follow-up apply instead so the current pipeline finishes cleanly.
            needsFollowUpBasicApply = true
            hasQueuedBasicAutoApply = false
            applyProgressViewModel.announcesOutcome = false
            return
        }
        autoApplyTask?.cancel()
        autoApplyTask = nil
        hasQueuedBasicAutoApply = false
        guard hasUnappliedChanges else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performFilterUpdate(
                showProgress: false,
                checkForUpdates: false,
                downloadMissing: true,
                announcesOutcome: true
            )
        }
    }

    // Save filter lists
    @discardableResult
    func saveFilterLists() async -> Bool {
        // Use existing updateFilterLists method from ProtobufDataManager+Extensions
        await dataManager.updateFilterLists(filterLists)
    }

    var pendingSaveTask: Task<Void, Never>?

    func saveFilterListsCoalesced() {
        pendingSaveTask?.cancel()
        let delay: UInt64 = 50_000_000
        var task: Task<Void, Never>?
        task = Task { @MainActor [weak self] in
            defer {
                if let self, let task, self.pendingSaveTask == task {
                    self.pendingSaveTask = nil
                }
            }
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            await self.saveFilterLists()
        }
        pendingSaveTask = task
    }

    func flushPendingSave() {
        guard pendingSaveTask != nil else { return }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        Task { await saveFilterLists() }
    }

    func flushPendingSaveNow() async {
        guard pendingSaveTask != nil else { return }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        await saveFilterLists()
    }

    init() {
        self.logManager = ConcurrentLogManager.shared
        self.loader = FilterListLoader()
        self.filterUpdater = FilterListUpdater(loader: self.loader)

        #if os(macOS)
            self.currentPlatform = .macOS
        #else
            self.currentPlatform = .iOS
        #endif

        self.pausedComponents = BlockingPauseStore.pausedComponents()
        self.isBlockingPaused = !self.pausedComponents.isEmpty
        SharedAutoUpdateManager.runProgressHandler = { [weak self] in self?.showAutoUpdateProgress($0) }
        registerResumeRequestObserver()
        registerFilterUpdateRequestObserver()

        // Wait for ProtobufDataManager to finish loading before setting up.
        setupTask = Task { @MainActor [weak self] in
            await self?.setupAsync()
        }
    }

    private static let resumeRequestRelay: Void = {
        let notificationName = BlockingPauseStore.resumeRequestNotificationName as CFString
        // Darwin notifications do not retain their observer pointer. Keep this relay
        // process-global and forward locally; individual managers own removable
        // NotificationCenter tokens instead of registering an unowned self pointer.
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            nil,
            AppFilterManager.resumeRequestCallback,
            notificationName,
            nil,
            .deliverImmediately
        )
    }()

    private func registerResumeRequestObserver() {
        _ = Self.resumeRequestRelay
        resumeRequestObserver = NotificationCenter.default.addObserver(
            forName: .wBlockResumeRequest,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard BlockingPauseStore.consumeResumeRequest() else { return }
                await self.handleResumeRequest()
            }
        }

        if BlockingPauseStore.consumeResumeRequest() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.handleResumeRequest()
            }
        }
    }

    private func handleResumeRequest() async {
        guard !resumeApplyInFlight else { return }
        resumeApplyInFlight = true
        defer { resumeApplyInFlight = false }

        // The manager is created before launch migration and filter-list loading finish.
        // Waiting here prevents a Safari request from applying an empty startup snapshot.
        await waitUntilReady()
        guard BlockingPauseStore.isPaused() else {
            BlockingPauseStore.setResumeSucceeded()
            return
        }

        BlockingPauseStore.setResumeApplying()
        let succeeded = await setBlockingPaused(false)
        if succeeded {
            BlockingPauseStore.setResumeSucceeded()
        } else {
            BlockingPauseStore.setResumeFailed(
                statusDescription.isEmpty ? "Failed to resume blocking." : statusDescription
            )
        }
    }

    private static let resumeRequestCallback: CFNotificationCallback = { _, _, _, _, _ in
        NotificationCenter.default.post(name: .wBlockResumeRequest, object: nil)
    }

    private static let filterUpdateRequestRelay: Void = {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            nil,
            AppFilterManager.filterUpdateRequestCallback,
            FilterUpdatePopupStatus.requestNotificationName as CFString,
            nil,
            .deliverImmediately
        )
    }()

    private func registerFilterUpdateRequestObserver() {
        #if os(macOS)
        // In a headless launch the AppDelegate consumes the request itself.
        if HeadlessLaunch.isHeadlessProcess { return }
        #endif
        _ = Self.filterUpdateRequestRelay
        filterUpdateRequestObserver = NotificationCenter.default.addObserver(
            forName: .wBlockFilterUpdateRequest,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let claim = FilterUpdatePopupStatus.consumeUpdateRequest() else { return }
                await self.handleFilterUpdateRequest(claim: claim)
            }
        }

        if let claim = FilterUpdatePopupStatus.consumeUpdateRequest() {
            Task { @MainActor [weak self] in
                await self?.handleFilterUpdateRequest(claim: claim)
            }
        }
    }

    private func handleFilterUpdateRequest(claim: FilterUpdatePopupStatus.ClaimToken) async {
        guard !filterUpdateInFlight else { return }
        filterUpdateInFlight = true
        defer { filterUpdateInFlight = false }

        await waitUntilReady()
        let outcome = await SharedAutoUpdateManager.shared.maybeRunAutoUpdate(
            trigger: "Popup",
            force: true
        )
        FilterUpdatePopupStatus.finish(outcome, claim: claim)
    }

    private static let filterUpdateRequestCallback: CFNotificationCallback = { _, _, _, _, _ in
        NotificationCenter.default.post(name: .wBlockFilterUpdateRequest, object: nil)
    }

    /// Performs the complete reset used by every Restart Onboarding entry point.
    @MainActor
    func completeResetForOnboarding() async {
        resetOnboardingUserDefaults()
        UpgradeStateStore.reset()
        markFreshInstallMigrationsComplete(preservingPendingHandover: false)
        CloudSyncManager.shared.resetLocalSyncState()
        await dataManager.resetToDefaultData(preservingOnboardingCompletion: true)
        await resetForOnboarding()
        await ZapperRuleManager.shared.refreshNow()
        ZapperRuleManager.notifySafariRulesChanged()
        await UserScriptManager.shared.simulateFreshInstall()
        await SharedAutoUpdateManager.shared.resetScheduleAfterConfigurationChange()
        _ = await dataManager.setHasCompletedOnboarding(false)
    }

    private func resetOnboardingUserDefaults() {
        if let suiteDefaults = UserDefaults(suiteName: GroupIdentifier.shared.value) {
            suiteDefaults.removePersistentDomain(forName: GroupIdentifier.shared.value)
            suiteDefaults.synchronize()
        }
        if let bundleID = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
        }
        UserDefaults.standard.synchronize()
    }

    @MainActor
    func refreshDownloadedFilterIDs() {
        let ids = Set(filterLists.lazy.filter { self.loader.filterFileExists($0) }.map(\.id))
        if ids != downloadedFilterIDs { downloadedFilterIDs = ids }
    }

    /// Resets the manager to its initial state so onboarding can run again.
    @MainActor
    func resetForOnboarding() async {
        // The reset ends by presenting onboarding from the same view that owns the
        // blocking progress sheet. Presenting that sheet here and then the onboarding
        // cover while the sheet is still dismissing leaves the cover half-presented
        // over the tab view on iOS, so keep the blocking overlay suppressed for the
        // whole reset.
        suppressBlockingOverlay = true
        defer { suppressBlockingOverlay = false }
        cancelQueuedBasicAutoApply()
        BlockingPauseStore.setPausedComponents([])
        pausedComponents = []
        isBlockingPaused = false
        UserScriptManager.invalidateDocumentStartExecutionCache()
        isLoading = true
        statusDescription = LocalizedStrings.text("Resetting…", comment: "Filter manager reset status")
        markCurrentStateApplied()
        showingApplyProgressSheet = false
        missingFilters = []
        availableUpdates = []
        availableScriptUpdates = []
        ruleCountsByExtension = [:]
        extensionsApproachingLimit = []
        lastRuleCount = 0
        lastFastUpdateTime = LocalizedStrings.text("N/A", comment: "Unavailable metric placeholder")
        fastUpdateCount = 0
        sourceRulesCount = 0
        processedFiltersCount = 0

        filterLists = []
        markCurrentStateApplied()

        let defaultLists = loader.getDefaultFilterLists()
        filterLists = defaultLists
        markCurrentStateApplied()
        saveFilterListsCoalesced()

        var cacheCleanupError: Error?
        if let containerURL = loader.getSharedContainerURL() {
            do {
                try Self.removeDownloadedFilterCachesForOnboarding(
                    defaultLists: defaultLists,
                    containerURL: containerURL
                )
            } catch {
                cacheCleanupError = error
            }
        } else {
            cacheCleanupError = CocoaError(.fileNoSuchFile)
        }

        // The in-memory counts were zeroed above, so this stores zero totals and no flags.
        await saveRuleCounts()

        let groupIdentifier = GroupIdentifier.shared.value
        do {
            try await Task.detached {
                try ContentBlockerService.publishCombinedFilterEngine(
                    combinedAdvancedRules: "",
                    groupIdentifier: groupIdentifier
                )
            }.value
            if cacheCleanupError == nil {
                statusDescription = LocalizedStrings.text("Ready.", comment: "Filter manager idle status")
            }
        } catch {
            await ConcurrentLogManager.shared.error(
                .filterApply,
                LocalizedStrings.text("Failed to clear filter engine during onboarding reset"),
                metadata: ["error": LogErrorDescriber.describe(error)]
            )
            hasError = true
            statusDescription = LocalizedStrings.text("Failed", comment: "Generic failure status")
        }
        if let cacheCleanupError {
            await ConcurrentLogManager.shared.error(
                .filterApply,
                "Failed to clear downloaded filter caches during onboarding reset",
                metadata: ["error": LogErrorDescriber.describe(cacheCleanupError)]
            )
            hasError = true
            statusDescription = LocalizedStrings.text("Failed", comment: "Generic failure status")
        }
        isLoading = false
    }

    nonisolated private static func removeDownloadedFilterCachesForOnboarding(
        defaultLists: [FilterList],
        containerURL: URL
    ) throws {
        let fileManager = FileManager.default
        var firstError: Error?

        for filter in defaultLists {
            do {
                try ContentBlockerIncrementalCache.removeFilterCacheFiles(
                    for: filter,
                    containerURL: containerURL,
                    fileManager: fileManager
                )
            } catch {
                if firstError == nil {
                    firstError = error
                }
            }
        }

        let orphanPrefixes = [
            "custom-", "diff-baseline-custom-", "filter-", "diff-baseline-filter-"
        ]
        let contents = try fileManager.contentsOfDirectory(
            at: containerURL,
            includingPropertiesForKeys: nil
        )
        for url in contents {
            let filename = url.lastPathComponent
            guard filename.hasSuffix(".txt"),
                  orphanPrefixes.contains(where: filename.hasPrefix)
            else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                if (error as NSError).code != NSFileNoSuchFileError && firstError == nil {
                    firstError = error
                }
            }
        }

        if let firstError {
            throw firstError
        }
    }

    /// Completes after the launch migration and setup() (URL and catalog
    /// migrations, the handover, validator resets), so callers that need filter
    /// state, such as the initial iCloud sync, wait here.
    func waitUntilReady() async {
        await setupTask?.value
    }

    private func setupAsync() async {
        await dataManager.waitUntilLoaded()
        let migrationSaveTask = setup()
        await migrationSaveTask?.value

        // Launch readiness is complete once catalog/URL migrations and validator resets
        // are settled. Disk maintenance and DNR rule preparation run off the readiness
        // critical path so startup, iCloud sync, and foreground catch-up are not blocked.
        let container = loader.getSharedContainerURL()
        let generated: [String]
        if container != nil {
            let sources = filterLists.filter { !$0.isCustom }.map(ContentBlockerIncrementalCache.localFilename)
            let baselines = filterLists.map { "diff-baseline-\(ContentBlockerIncrementalCache.localFilename(for: $0))" }
            let rules = ContentBlockerTargetManager.shared.targets.flatMap { target -> [String] in
                let base = ContentBlockerIncrementalCache.baseRulesFilename(for: target.rulesFilename)
                return [target.rulesFilename, base, "\(base).count",
                        "\(base).plan-fingerprint", "\(base).pack-fingerprint",
                        ContentBlockerIncrementalCache.baseCompilerFilename(for: target.rulesFilename),
                        ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: target.rulesFilename),
                        "\(target.rulesFilename).incremental-state.json", "\(target.rulesFilename).source-rule-provenance.json",
                        "\(target.rulesFilename).published-state.json"]
            }
            generated = sources + baselines + rules + [
                RemoveParamDNRRuleGenerator.rulesFilename,
                RemoveParamDNRRuleGenerator.disabledSiteRulesFilename,
                RemoveParamDNRRuleGenerator.blockedCountRulesFilename,
                RemoveParamDNRRuleGenerator.pageRulesFilename, "dnr-generation-state.json",
                "dnr-extraction-cache.json", "removeparam-extraction-cache.json"
            ]
        } else {
            generated = []
        }
        let selected = filterLists.filter(\.isSelected)
        let disabled = effectiveFilterDisabledSites()
        let blockedCount = dataManager.isBlockedRequestCountEnabled
        setupTask = nil

        Task.detached(priority: .utility) {
            if let container {
                FilterArtifactStorage.maintain(container: container, generatedFilenames: generated)
            }
            // Schema and app-version changes cannot wait for the download throttle.
            // saveRules reuses unchanged inputs and performs no network requests.
            do {
                _ = try RemoveParamDNRRuleGenerator.saveRules(
                    for: selected,
                    disabledSites: disabled,
                    blockedCount: blockedCount,
                    groupIdentifier: GroupIdentifier.shared.value
                )
            } catch {
                await ConcurrentLogManager.shared.error(.filterApply, "Failed to prepare removeparam DNR rules",
                    metadata: ["error": LogErrorDescriber.describe(error)])
            }
        }
    }

    @discardableResult
    func setup() -> Task<Void, Never>? {
        filterUpdater.filterListManager = self

        // Load filter lists from protobuf data manager. Keep the in-memory
        // boundary unique even when older or concurrent data supplies repeats.
        var storedFilterLists = deduplicateFilterIDs(dataManager.getFilterLists())
        var selectedDeprecatedListWasRemoved = false
        var deprecatedListsChanged = false

        // Built-in lists wBlock no longer ships. A selected one becomes a custom
        // list so the user keeps it, unless it's purged (with any copy an
        // earlier release kept, purged once); the rest are deleted.
        let shouldPurgeCustomKeptCopies = dataManager.hasCompletedOnboarding
            && !UpgradeStateStore.hasCompletedMigration(Self.purgedKeptCopiesKey)
        let deprecatedFilterLists = storedFilterLists.filter { filter in
            if filter.isCustom {
                return shouldPurgeCustomKeptCopies && FilterListLoader.isPurgedBuiltIn(filter)
            }
            return FilterListLoader.isRetiredBuiltIn(filter)
        }
        let containerURL = loader.getSharedContainerURL()
        func dropCaches(_ lists: [FilterList]) {
            guard let containerURL else { return }
            for filter in lists { _ = try? ContentBlockerIncrementalCache.removeFilterCacheFiles(for: filter, containerURL: containerURL) }
        }
        if !deprecatedFilterLists.isEmpty {
            let removedFilters = deprecatedFilterLists.filter { !$0.isSelected || FilterListLoader.isPurgedBuiltIn($0) }
            let removedFilterIDs = Set(removedFilters.map(\.id)), deprecatedIDs = Set(deprecatedFilterLists.map(\.id))
            storedFilterLists = storedFilterLists.compactMap { filter in
                guard deprecatedIDs.contains(filter.id) else { return filter }
                guard !removedFilterIDs.contains(filter.id) else { return nil }
                var kept = filter
                kept.isCustom = true
                kept.hasUserProvidedName = true
                if let containerURL {
                    let oldName = ContentBlockerIncrementalCache.localFilename(for: filter)
                    let newName = ContentBlockerIncrementalCache.localFilename(for: kept)
                    for prefix in ["", "diff-baseline-"] {
                        FilterListLoader.migrateFileIfNeeded(
                            from: containerURL.appendingPathComponent(prefix + oldName),
                            to: containerURL.appendingPathComponent(prefix + newName))
                    }
                }
                return kept
            }
            dropCaches(removedFilters)
            deprecatedListsChanged = true
            Task {
                await ConcurrentLogManager.shared.info(
                    .system, LocalizedStrings.text("Removed deprecated filter list(s)"),
                    metadata: ["filters": deprecatedFilterLists.map(\.name).joined(separator: ", ")]
                )
            }
            if deprecatedFilterLists.contains(where: \.isSelected) {
                selectedDeprecatedListWasRemoved = true
                markNonSelectionChangesPending()
            }
        }
        if shouldPurgeCustomKeptCopies && deprecatedListsChanged {
            onceKeysAwaitingSave.append(Self.purgedKeptCopiesKey)
        } else if dataManager.lastError == nil && !dataManager.didRecoverToDefaultData
                    && !UpgradeStateStore.hasCompletedMigration(Self.purgedKeptCopiesKey) {
            UpgradeStateStore.markMigrationCompleted(Self.purgedKeptCopiesKey)
        }

        var migratedFilterLists = loader.migrateFilterURLs(in: storedFilterLists)
        let defaultLists = loader.getDefaultFilterLists()
        for defaultFilter in defaultLists { loader.migrateBuiltInFilterFilesIfNeeded(defaultFilter) }
        var addedDefaultFilters = false
        let originalURLsByID = Dictionary(storedFilterLists.map { ($0.id, $0.url) }, uniquingKeysWith: { first, _ in first })
        // Compute 3.x URL-migration IDs before hydrate folds custom mirror URLs.
        let migratedFrom3xIDs = Set(migratedFilterLists.compactMap { filter in
            originalURLsByID[filter.id].map { $0 != filter.url } == true ? filter.id : nil
        })

        if !migratedFilterLists.isEmpty {
            let existingURLs = Set(migratedFilterLists.map(\.url))
            for defaultFilter in defaultLists where !existingURLs.contains(defaultFilter.url) {
                var newFilter = defaultFilter
                newFilter.isSelected = defaultFilter.url == FilterListLoader.adTrackingHostsURL
                    && migratedFilterLists.contains(where: \.isSelected)
                migratedFilterLists.append(newFilter)
                addedDefaultFilters = true
            }
        }
        let customBeforeHydrate = migratedFilterLists.filter(\.isCustom)
        migratedFilterLists = FilterListSetup.hydrate(migratedFilterLists, defaults: defaultLists)
        let survivingCustomIDs = Set(migratedFilterLists.filter(\.isCustom).map(\.id))
        let foldedCustomFilters = customBeforeHydrate.filter { !survivingCustomIDs.contains($0.id) }
        let foldedCustomCopies = !foldedCustomFilters.isEmpty
        dropCaches(foldedCustomFilters)

        let withdrawnLanguages = ["AdGuard Russian filter": ["ru"], "AdGuard Ukrainian filter": ["uk"]]
        for index in migratedFilterLists.indices where !migratedFilterLists[index].isCustom && migratedFilterLists[index].languages.isEmpty {
            if let langs = withdrawnLanguages[migratedFilterLists[index].name] { migratedFilterLists[index].languages = langs }
        }

        recordAdGuardHandoverIfNeeded(migratedFilterLists)
        let defaultURLs = Set(defaultLists.map(\.url))
        let offAdGuard = FilterListLoader.handingOverReplacedAdGuardLists(
            migratedFilterLists, pending: adGuardHandoverPending, catalogURLs: defaultURLs, hasContent: { _ in false })
        migratedFilterLists = offAdGuard.lists
        dropCaches(offAdGuard.removed)
        adGuardHandoverPending.subtract(offAdGuard.settled)
        let handedOverSelections = !FilterListLoader.adGuardHandoverCandidates(
            migratedFilterLists, pending: adGuardHandoverPending, catalogURLs: defaultURLs).isEmpty

        let isThreeXUpgrade = !migratedFrom3xIDs.isEmpty || (storedUpgradeSignature()?.hasPrefix("3.") == true)
        let changedDefaults: Bool
        if isThreeXUpgrade {
            if !UpgradeStateStore.hasCompletedMigration(Self.changedDefaultsKey) { onceKeysAwaitingSave.append(Self.changedDefaultsKey) }
            changedDefaults = false
        } else {
            changedDefaults = applyOnce(Self.changedDefaultsKey, FilterListLoader.applyingChangedDefaults, to: &migratedFilterLists)
        }
        let swappedAnnoyances = applyOnce(Self.adGuardAnnoyancesKey, FilterListLoader.swappingToAdGuardAnnoyances, to: &migratedFilterLists)
        let swappedTopicAnnoyances = applyOnce(
            Self.adGuardTopicAnnoyancesKey,
            { FilterListLoader.swappingToAdGuardTopicAnnoyances($0, excludingIDs: migratedFrom3xIDs) },
            to: &migratedFilterLists
        )
        let generalOff = applyOnce(Self.generalAnnoyancesOffKey, AnnoyanceChoice.turningOffGeneral, to: &migratedFilterLists)
        let migratedAnnoyances = swappedAnnoyances || swappedTopicAnnoyances || generalOff
        migratedFilterLists = deduplicateFilterIDs(migratedFilterLists)
        // A list whose URL moved keeps validators, a last check and a delta baseline
        // from its old source. Clear them and its last update, so the planner treats
        // the list as due and no old `! Diff-Path:` resolves against the new URL.
        var clearIDs: [String] = []
        for index in migratedFilterLists.indices {
            let filter = migratedFilterLists[index]
            guard let originalURL = originalURLsByID[filter.id], originalURL != filter.url else { continue }
            clearIDs.append(filter.id.uuidString)
            migratedFilterLists[index].lastUpdated = nil
            if let containerURL {
                try? FileManager.default.removeItem(
                    at: FilterListFetchChain.diffBaselineURL(for: filter, containerURL: containerURL))
            }
        }

        filterLists = migratedFilterLists
        markCurrentStateApplied(clearPersistedPending: false)

        let hasURLMigrations = !clearIDs.isEmpty
        var migrationSaveTask: Task<Void, Never>?
        if hasURLMigrations || addedDefaultFilters || deprecatedListsChanged || selectedDeprecatedListWasRemoved
            || foldedCustomCopies || !offAdGuard.removed.isEmpty || changedDefaults || migratedAnnoyances
            || !onceKeysAwaitingSave.isEmpty {
            let onceKeys = onceKeysAwaitingSave
            onceKeysAwaitingSave = []
            migrationSaveTask = Task {
                guard await self.saveFilterLists() else { return }
                if !clearIDs.isEmpty {
                    let clearedValidators = Dictionary(uniqueKeysWithValues: clearIDs.map { ($0, (etag: String?.none, lastModified: String?.none)) })
                    let clearedTimes = Dictionary(uniqueKeysWithValues: clearIDs.map { ($0, Int64(0)) })
                    await self.dataManager.recordFilterCheckProgress(validators: clearedValidators, checkedTimes: clearedTimes)
                }
                for key in onceKeys { UpgradeStateStore.markMigrationCompleted(key) }
            }
        }

        // Only load defaults if truly no data exists
        if filterLists.isEmpty && !dataManager.isLoading {
            let defaultLists = loader.getDefaultFilterLists()
            filterLists = defaultLists
            saveFilterListsCoalesced()
        }

        // Load saved rule counts from protobuf data
        refreshRuleCountsFromStore()

        // Every save of the store, from this process or another, reloads the counts.
        ruleCountStoreObserver = dataManager.didSaveData
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                Task { @MainActor in self?.refreshRuleCountsFromStore() }
            }

        // Set up observer for disabled sites changes
        setupDisabledSitesObserver()

        let currentSignature = ContentBlockerService.upgradeSignature
        let storedSignature = storedUpgradeSignature()
        let signatureMismatch = storedSignature != currentSignature
        let needsRebuild = hasURLMigrations || selectedDeprecatedListWasRemoved || foldedCustomCopies
            || handedOverSelections || changedDefaults || migratedAnnoyances || signatureMismatch
        #if os(macOS)
        let isHeadless = HeadlessLaunch.isHeadlessProcess
        #else
        let isHeadless = false
        #endif
        let isAdvancedMode = UserDefaults.standard.string(forKey: AppMode.storageKey) == AppMode.advanced.rawValue
        let startupAction = UpgradeStateStore.startupPendingAction(
            hasCompletedOnboarding: dataManager.hasCompletedOnboarding,
            needsRebuild: needsRebuild,
            hasPersistedPendingChanges: UpgradeStateStore.hasUnappliedFilterChanges(),
            isAdvancedMode: isAdvancedMode,
            isHeadless: isHeadless
        )
        switch startupAction {
        case .rebuild:
            markNonSelectionChangesPending()
            if !isHeadless, let delay = ContentBlockerService.automaticRebuildDelay(
                signatureMismatch: signatureMismatch,
                failedCurrentUpgrade: storedFailedUpgradeSignature() == currentSignature,
                handoverPending: handedOverSelections,
                hasPublishedEngine: ContentBlockerService.hasPublishedFilterEngine(groupIdentifier: GroupIdentifier.shared.value)
            ) {
                scheduleAutoApplyDebounce(
                    delay: delay,
                    checkForUpdates: hasURLMigrations,
                    beforeApply: migrationSaveTask
                )
            }
        case .keepPending:
            markNonSelectionChangesPending(persist: false)
        case .scheduleBasicAutoApply:
            markNonSelectionChangesPending(persist: false)
            scheduleBasicAutoApply()
        case .none:
            markCurrentStateApplied(clearPersistedPending: false)
        }
        statusDescription = LocalizedStrings.format(
            "Initialized with %d filter list(s).",
            comment: "Filter manager initialization status",
            filterLists.count
        )
        // Update versions and counts in background without applying changes
        Task {
            await updateVersionsAndCounts()
            await checkForDuplicateLists()
        }
        return migrationSaveTask
    }


    func deduplicateFilterIDs(_ filters: [FilterList]) -> [FilterList] {
        var latestByID: [UUID: FilterList] = [:]
        var firstIDs: [UUID] = []
        var seenIDs = Set<UUID>()
        for filter in filters {
            latestByID[filter.id] = filter
            if seenIDs.insert(filter.id).inserted {
                firstIDs.append(filter.id)
            }
        }
        return firstIDs.compactMap { latestByID[$0] }
    }


    // MARK: - Core functionality
    /// Runs the complete filter update/apply pipeline and waits for it to finish.
    ///
    /// The same method is used by the UI-triggered path and by the headless App Intent.
    /// A headless run suppresses progress-sheet state but still uses the normal download,
    /// conversion, persistence, and content-blocker reload pipeline.
    private func refreshMissingItems() {
        missingFilters.removeAll()
        missingUserScripts.removeAll()

        for filter in filterLists where filter.isSelected && !loader.filterFileExists(filter) {
            missingFilters.append(filter)
        }

        if let userScriptManager = filterUpdater.userScriptManager {
            for script in userScriptManager.userScripts
            where script.isEnabled && !script.isDownloaded {
                missingUserScripts.append(script)
            }
        }
    }

    /// Downloads the replacements of each AdGuard list due to hand over, then
    /// hands over those whose replacements all arrived
    /// (FilterListLoader.handingOverReplacedAdGuardLists). One that cannot
    /// hand over yet keeps protecting and is retried on the next apply.
    @discardableResult
    func completeAdGuardHandover() async -> Bool {
        let pending = adGuardHandoverPending, catalogURLs = catalogURLs
        let needed = Set(FilterListLoader.adGuardHandoverCandidates(filterLists, pending: pending, catalogURLs: catalogURLs)
            .flatMap { FilterListLoader.listReplacements[$0.name] ?? [] })
        guard !needed.isEmpty else { return false }
        for list in filterLists where !list.isCustom && needed.contains(list.name) && !loader.filterFileExists(list) {
            _ = await filterUpdater.fetchAndProcessFilter(list)
        }
        let handover = FilterListLoader.handingOverReplacedAdGuardLists(
            filterLists, pending: pending, catalogURLs: catalogURLs, hasContent: loader.filterFileExists)
        if !handover.handedOver.isEmpty || !handover.removed.isEmpty {
            filterLists = handover.lists
            removeFilterLists(handover.removed)
            refreshMissingItems()
            await saveFilterLists()
            await ConcurrentLogManager.shared.info(
                .system, LocalizedStrings.text("Replaced AdGuard filter list(s) with uBlock Origin lists"),
                metadata: ["filters": handover.handedOver.map(\.name).joined(separator: ", ")]
            )
        }
        // After the selection is saved, so a crash in between retries the handover.
        adGuardHandoverPending = pending.subtracting(handover.settled)
        return !handover.handedOver.isEmpty
    }

    /// Deletes built-in lists that left the catalog, with their cached files.
    private func removeFilterLists(_ lists: [FilterList]) {
        guard !lists.isEmpty else { return }
        if let containerURL = loader.getSharedContainerURL() {
            for filter in lists {
                _ = try? ContentBlockerIncrementalCache.removeFilterCacheFiles(for: filter, containerURL: containerURL)
            }
        }
        Task {
            for filter in lists { await self.dataManager.removeFilterList(withId: filter.id) }
        }
    }

    /// `checkForUpdates: false` skips refreshing downloaded lists. Selected lists that have never
    /// been fetched are downloaded only when `downloadMissing` (default: `checkForUpdates`) is true.
    @discardableResult
    func performFilterUpdate(
        showProgress: Bool = true,
        checkForUpdates: Bool = true,
        downloadMissing: Bool? = nil,
        announcesOutcome: Bool = false
    ) async -> Bool {
        refreshMissingItems()

        let dirtyBeforeRun = selectedFilterIDs.symmetricDifference(appliedSelectedFilterIDs)
        var didHandOverAdGuardLists = false
        let started = await performExclusiveApply {
            self.prepareApplyRunState(announcesOutcome: announcesOutcome)
            self.showingApplyProgressSheet = showProgress
            // Download handover replacements inside the visible progress state,
            // then refresh the apply snapshot so the run compiles the handed-over selection.
            didHandOverAdGuardLists = await self.completeAdGuardHandover()
            self.captureApplySnapshot()

            if downloadMissing ?? checkForUpdates, !self.missingFilters.isEmpty || !self.missingUserScripts.isEmpty {
                await self.downloadMissingItemsSilently()
            }

            await self.applyChanges(
                prepareState: false,
                skipPreApplyUpdates: !checkForUpdates
            )
        }

        if started {
            if didHandOverAdGuardLists {
                await checkForDuplicateLists()
            }
            if lastApplySucceeded && !hasError && failedReloadTargets.isEmpty {
                lastBasicApplyFailed = false
                lastBasicApplyFailedFilterIDs = []
                basicApplyCompletionToken += 1
            } else if hasError || !failedReloadTargets.isEmpty {
                lastBasicApplyFailed = true
                lastBasicApplyFailedFilterIDs = dirtyBeforeRun
            }

            drainFollowUpBasicApplyIfNeeded()
        }

        if !started {
            await ConcurrentLogManager.shared.warning(
                .filterApply,
                LocalizedStrings.text(
                    "Skipped overlapping apply request",
                    comment: "Apply pipeline concurrency guard"
                ),
                metadata: ["entry": "performFilterUpdate"]
            )
        }
        return started
    }

    func checkAndEnableFilters(forceReload: Bool = false, announcesOutcome: Bool = false) {
        refreshMissingItems()
        let hasMissingItems = !missingFilters.isEmpty || !missingUserScripts.isEmpty
        if hasMissingItems || forceReload || hasUnappliedChanges {
            Task {
                await self.performFilterUpdate(announcesOutcome: announcesOutcome)
            }
        }
    }

    static func requiresFullApply(
        hasUnappliedChanges: Bool,
        missingFilterCount: Int,
        missingScriptCount: Int
    ) -> Bool {
        hasUnappliedChanges || missingFilterCount > 0 || missingScriptCount > 0
    }

    func applyOrCheckForUpdates() {
        guard !isLoading, !isApplyInFlight, !isAutoUpdateRunning else { return }
        isLoading = true
        statusDescription = LocalizedStrings.text("Checking for updates...", comment: "Update check status")
        Task {
            await self.waitUntilReady()
            await UserScriptManager.shared.waitUntilReady()
            if self.filterUpdater.userScriptManager == nil {
                self.setUserScriptManager(UserScriptManager.shared)
            }
            self.refreshMissingItems()
            if Self.requiresFullApply(
                hasUnappliedChanges: self.hasUnappliedChanges,
                missingFilterCount: self.missingFilters.count,
                missingScriptCount: self.missingUserScripts.count
            ) {
                let started = await self.performFilterUpdate()
                if !started {
                    self.isLoading = false
                }
            } else {
                await self.checkForUpdates()
            }
        }
    }

    /// A background apply (iCloud sync, catch-up) only spins the toolbar
    /// button; tapping it opens the sheet a foreground apply shows.
    func showBackgroundApplyProgress() {
        guard isApplyInFlight || (isAutoUpdateRunning && autoUpdateOwnsProgressSheet) else { return }
        showingApplyProgressSheet = true
    }

    /// An auto-update run, here or in the background helper, writes new list files
    /// and their metadata to disk. Rows kept the old version until relaunch while
    /// View Rules read the new file (#1033), so they take any newer download.
    func adoptPersistedDownloadMetadata() async {
        _ = await dataManager.refreshFromDiskIfModified()
        let stored = Dictionary(dataManager.getFilterLists().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var lists = filterLists
        var changed = false
        for index in lists.indices {
            guard let newer = stored[lists[index].id], let date = newer.lastUpdated else { continue }
            let hasNewerDate = date > (lists[index].lastUpdated ?? .distantPast)
            let hasMetadataChange = newer.version != lists[index].version
                || newer.sourceRuleCount != lists[index].sourceRuleCount
                || newer.uniqueRuleCount != lists[index].uniqueRuleCount
            guard hasNewerDate || (date == lists[index].lastUpdated && hasMetadataChange) else { continue }
            lists[index].version = newer.version
            lists[index].lastUpdated = date
            lists[index].sourceRuleCount = newer.sourceRuleCount
            lists[index].uniqueRuleCount = newer.uniqueRuleCount
            lists[index].etag = newer.etag
            lists[index].serverLastModified = newer.serverLastModified
            changed = true
        }
        if changed { filterLists = lists }
    }

    private func showAutoUpdateProgress(_ progress: SharedAutoUpdateManager.RunProgress) {
        let sheet = applyProgressViewModel
        if case .finished(let completion) = progress {
            guard isAutoUpdateRunning else { return }
            isAutoUpdateRunning = false
            refreshRuleCountsFromStore()
            let shouldFollowUpApply = autoApplyWaitingForAutoUpdate
            autoApplyWaitingForAutoUpdate = false
            let ownedSheet = autoUpdateOwnsProgressSheet
            let wasWatching = showingApplyProgressSheet
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.adoptPersistedDownloadMetadata()
                if shouldFollowUpApply,
                   self.hasUnappliedChanges, !self.isLoading, !self.isApplyInFlight, !self.pausedComponents.contains(.filters) {
                    // Hand the open sheet to the rebuild instead of closing it and
                    // floating a second "Applying filters" card over the app.
                    await self.performFilterUpdate(checkForUpdates: false, downloadMissing: true)
                    return
                }
                if ownedSheet {
                    let updatedFilters = completion?.updatedFilters ?? 0
                    let updatedScripts = completion?.updatedScripts ?? 0
                    let failedScripts = completion?.failedScripts ?? 0
                    sheet.updateFilterUpdatesFound(updatedFilters)
                    sheet.updateScriptsUpdateResult(updated: updatedScripts, failed: failedScripts)
                    let totalUpdated = updatedFilters + updatedScripts
                    if let completion, totalUpdated > 0 {
                        sheet.markFinished()
                        self.showingApplyProgressSheet = false
                        if !wasWatching,
                           UserDefaults.standard.string(forKey: AppMode.storageKey) == AppMode.advanced.rawValue,
                           !sheet.state.resultNeedsAttention, self.failedReloadTargets.isEmpty {
                            self.showingAppliedBanner = true
                        }
                    } else {
                        sheet.updateIsLoading(false)
                        self.showingApplyProgressSheet = false
                        if wasWatching, completion != nil, failedScripts == 0 {
                            self.showingNoUpdatesAlert = true
                        }
                    }
                }
            }
            return
        }
        if !isAutoUpdateRunning {
            isAutoUpdateRunning = true
            autoUpdateOwnsProgressSheet = !showingApplyProgressSheet
            if autoUpdateOwnsProgressSheet { sheet.beginProgressRun() }
        }
        guard autoUpdateOwnsProgressSheet else { return }
        switch progress {
        case .checking(let done, let total):
            sheet.updateFiltersChecked(done, total: total)
        case .converting(let done, let total):
            sheet.updatePhaseCompletion(scripts: true, reading: true)
            sheet.updateProcessedCount(done, total: total)
            sheet.updateConvertingDone(done)
        case .reloading(let done, let total):
            // A run with no filter changes reloads without converting first.
            sheet.updatePhaseCompletion(converting: true)
            sheet.updateProcessedCount(done, total: total)
            sheet.updateReloadingDone(done)
        case .saving:
            sheet.updatePhaseCompletion(reloading: true)
        case .finished:
            break
        }
    }

    func forceApplyChanges(checkForUpdates: Bool = false) {
        guard !isLoading, !isApplyInFlight, !isAutoUpdateRunning else { return }
        clearFailedUpgradeRebuildSignature()
        isLoading = true
        showingNoUpdatesAlert = false
        statusDescription = checkForUpdates
            ? LocalizedStrings.text("Checking for updates...", comment: "Apply pipeline status")
            : LocalizedStrings.text("Applying filters...", comment: "Apply pipeline stage")
        applyProgressViewModel.beginProgressRun()
        showingApplyProgressSheet = true
        Task {
            await self.waitUntilReady()
            await UserScriptManager.shared.waitUntilReady()
            if self.filterUpdater.userScriptManager == nil {
                self.setUserScriptManager(UserScriptManager.shared)
            }
            let started = await self.performFilterUpdate(
                checkForUpdates: checkForUpdates,
                announcesOutcome: true
            )
            if !started {
                if !self.isApplyInFlight {
                    self.showingApplyProgressSheet = false
                    self.isLoading = false
                }
            }
        }
    }

    /// Sets a filter's selection state without depending on the caller's stale toggle state.
    @discardableResult
    func setFilterListSelection(id: UUID, selected: Bool) -> Bool {
        setFilterListSelections([(id: id, selected: selected)])
    }

    /// Applies multiple filter selection changes in a single published update.
    @discardableResult
    func setFilterListSelections(_ updates: [(id: UUID, selected: Bool)]) -> Bool {
        var updatedLists = filterLists
        var selectedIDsToClear: Set<UUID> = []
        var mutated = false

        for update in updates {
            guard let index = filterListIndex(for: update.id),
                  updatedLists[index].isSelected != update.selected else {
                continue
            }
            updatedLists[index].isSelected = update.selected
            if update.selected {
                updatedLists[index].limitExceededReason = nil
                selectedIDsToClear.insert(update.id)
            }
            mutated = true
        }

        guard mutated else { return false }

        selectionMutationRevision &+= 1
        filterLists = updatedLists
        if !selectedIDsToClear.isEmpty {
            autoDisabledFilters.removeAll { selectedIDsToClear.contains($0.id) }
        }

        saveFilterListsCoalesced()
        refreshPendingChanges()
        return true
    }

    func setFilterList(_ id: UUID, updatesAutomatically: Bool, autoUpdateOptIn: Bool = false) {
        let normalizedOptIn = updatesAutomatically && autoUpdateOptIn
        guard let index = filterListIndex(for: id),
              filterLists[index].updatesAutomatically != updatesAutomatically
                || filterLists[index].autoUpdateOptIn != normalizedOptIn else { return }
        filterLists[index].updatesAutomatically = updatesAutomatically
        filterLists[index].autoUpdateOptIn = normalizedOptIn
        saveFilterListsCoalesced()
    }

    func setFilterList(_ id: UUID, autoUpdateToggle enabled: Bool, categoryEnabled: Bool) {
        guard let index = filterListIndex(for: id) else { return }
        var updated = filterLists[index]
        updated.applyAutoUpdateToggle(enabled, categoryEnabled: categoryEnabled)
        guard updated.updatesAutomatically != filterLists[index].updatesAutomatically
                || updated.autoUpdateOptIn != filterLists[index].autoUpdateOptIn else { return }
        filterLists[index] = updated
        saveFilterListsCoalesced()
        if !categoryEnabled {
            Task {
                await SharedAutoUpdateManager.shared.resetScheduleAfterConfigurationChange()
            }
        }
    }

    func setExcludedSites(_ sites: [String], for id: UUID) {
        updateSiteScope(\.excludedSites, FilterListSiteExclusion.normalizedDomains(from: sites), for: id)
    }

    func setSelectedSites(_ sites: [String], for id: UUID) {
        updateSiteScope(\.selectedSites, FilterListSiteExclusion.normalizedDomains(from: sites), for: id)
    }

    func setOnlySelectedSites(_ enabled: Bool, for id: UUID) {
        updateSiteScope(\.onlySelectedSites, enabled, for: id)
    }

    private func updateSiteScope<Value: Equatable>(_ keyPath: WritableKeyPath<FilterList, Value>, _ value: Value, for id: UUID) {
        guard let index = filterListIndex(for: id), filterLists[index][keyPath: keyPath] != value else { return }
        filterLists[index][keyPath: keyPath] = value
        saveFilterListsCoalesced()
        refreshPendingChanges()
    }
}
