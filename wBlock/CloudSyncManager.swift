import CloudKit
import Combine
import Foundation
import os.log
import Security
import wBlockCoreService

private enum CloudSyncError: Error, LocalizedError {
    case cloudKitUnavailable
    case unsupportedSchemaVersion(Int)

    var errorDescription: String? {
        switch self {
        case .cloudKitUnavailable:
            return LocalizedStrings.text("iCloud Sync is unavailable on this device.", comment: "iCloud sync unavailable error")
        case .unsupportedSchemaVersion:
            return LocalizedStrings.text(
                "This iCloud sync data was created by a newer version of wBlock. Update wBlock on this device to sync.",
                comment: "iCloud sync newer schema error"
            )
        }
    }
}

private enum CloudSyncErrorPolicy {
    static func retryDelay(for error: CKError) -> AsyncDelay? {
        if let seconds = error.userInfo[CKErrorRetryAfterKey] as? TimeInterval, seconds > 0 {
            return .milliseconds(max(250, Int(seconds * 1000)))
        }
        let description = error.localizedDescription.lowercased()
        if description.contains("pcs") || description.contains("oplock") { return .seconds(3) }
        switch error.code {
        case .networkUnavailable, .networkFailure: return .seconds(2)
        case .serviceUnavailable, .requestRateLimited, .zoneBusy,
             .accountTemporarilyUnavailable, .internalError, .serverRejectedRequest: return .seconds(3)
        default: return nil
        }
    }

    static func perform<T>(
        operation: () async throws -> T,
        sleep: (AsyncDelay) async throws -> Void = { try await TaskSleep.sleep(for: $0) }
    ) async throws -> T {
        var retries = 0
        while true {
            do { return try await operation() }
            catch let error as CKError {
                guard error.code != .serverRecordChanged, retries < 2,
                      let delay = retryDelay(for: error) else { throw error }
                retries += 1
                try await sleep(delay)
            }
        }
    }
}

@MainActor
final class CloudSyncManager: ObservableObject {
    typealias SyncStatus = CloudSyncStatus

    static let shared = CloudSyncManager()

    /// Check whether the running binary was signed with the iCloud entitlement.
    /// Direct-distribution builds strip it to avoid AMFI rejection.
    private static let hasCloudKitEntitlement: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
        return value != nil
        #else
        return true
        #endif
    }()

    @Published private(set) var isCloudKitAvailable: Bool
    @Published private(set) var isEnabled = false
    @Published private(set) var syncUserScriptEnabledStates = true
    @Published private(set) var syncRegexRedirects = true
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var status: SyncStatus = .off
    @Published private(set) var statusLine: String = String(localized: "Sync: Off")
    @Published private(set) var lastSyncDate: Date?
    var lastSyncLine: String { CloudSyncTimestampFormatter.lastSyncLine(for: lastSyncDate) }
    @Published private(set) var lastErrorMessage: String?

    private var statusState = CloudSyncStatusState()

    private weak var filterManager: AppFilterManager?

    private let logger = Logger(subsystem: "skula.wBlock", category: "CloudSync")
    private let dataManager = ProtobufDataManager.shared
    private let userScriptManager = UserScriptManager.shared

    private let defaults = GroupIdentifier.shared.sharedDefaults ?? .standard
    private lazy var database: CKDatabase? = {
        guard isCloudKitAvailable else {
            logger.info("CloudKit unavailable (no iCloud entitlement)")
            return nil
        }
        return CKContainer.default().privateCloudDatabase
    }()
    private let recordID = CKRecord.ID(recordName: "wblock-sync-config")
    private let recordType = "wBlockSync"

    private var cancellables = Set<AnyCancellable>()
    private var hasActivatedObservers = false
    private var hasCompletedLaunchSetup = false
    private var launchSetupWaiters: [CheckedContinuation<Void, Never>] = []
    private var deferredInFlightSyncTrigger: String?
    private var deferredSyncTrigger: String?
    private var hasPendingExplicitRemoteDownload = false
    private var pendingUploadTask: Task<Void, Never>?
    private var pendingSyncTask: Task<Void, Never>?
    private var hasPendingLocalSave: Bool = false
    private var isApplyingRemoteChanges: Bool = false
    private var cachedSyncBase: SyncPayload?
    private var hasLoadedSyncBase = false
    private var lastSyncedTriggerFingerprint: String?

    private struct LocalMutationRevisionSnapshot: Equatable {
        let filterSelection: UInt64
        let userScripts: UInt64
        let userScriptDisabledHosts: [String: [String]]
        let userScriptAllowedHosts: [String: [String]]
        let filterOrder: Data
        let scriptOrder: Data
    }

    private func localMutationRevisionSnapshot() -> LocalMutationRevisionSnapshot {
        LocalMutationRevisionSnapshot(
            filterSelection: filterManager?.selectionMutationRevision ?? 0,
            userScripts: userScriptManager.localMutationRevision,
            userScriptDisabledHosts: dataManager.getUserScriptDisabledHosts(),
            userScriptAllowedHosts: dataManager.getUserScriptAllowedHosts(),
            filterOrder: ListDisplayOrder.saved(ListDisplayOrder.filtersKey),
            scriptOrder: ListDisplayOrder.saved(ListDisplayOrder.scriptsKey)
        )
    }

    private func stableLocalPayloadAndMutationBaseline() async throws -> (
        payload: SyncPayload, baseline: LocalMutationRevisionSnapshot
    ) {
        let stable = try await StableSnapshot.build(
            state: { self.localMutationRevisionSnapshot() },
            value: { try await self.buildPayloadRefreshingSnapshot() })
        return (stable.value, stable.state)
    }

    private var uploadCoordinator = CloudSyncUploadCoordinator()
    private let deletedMarkerTTLDays: Double = 90
    /// Minimum interval between automatic (AppActive) syncs. Manual/Launch triggers bypass it.
    private let minimumAutomaticSyncInterval: TimeInterval = 120
    private var lastAutomaticSyncAt: TimeInterval = 0
    private let sortedJSONEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private init() {
        isCloudKitAvailable = Self.hasCloudKitEntitlement
        reloadFromDefaults()
    }

    /// Reads the settings this manager mirrors. Restart Onboarding clears the
    /// defaults under it. Before this reload, sync stayed on in memory during
    /// onboarding and merged the iCloud lists back in (Strawberry, Discord).
    func reloadFromDefaults() {
        isEnabled = defaults.bool(forKey: Keys.enabled)
        syncUserScriptEnabledStates = CloudSyncUserScriptEnabledStatePolicy.syncEnabled(in: defaults)
        syncRegexRedirects = CloudSyncRegexRedirectPolicy.syncEnabled(in: defaults)
        if !isEnabled { deferredSyncTrigger = nil }
        refreshStatusFromDefaults()
    }

    /// Clears local sync state when restarting onboarding so stale sync bases
    /// or queued uploads from before the reset cannot interfere afterward.
    func resetLocalSyncState() {
        pendingUploadTask?.cancel(); pendingUploadTask = nil
        pendingSyncTask?.cancel(); pendingSyncTask = nil
        hasPendingLocalSave = false
        deferredSyncTrigger = nil
        deferredInFlightSyncTrigger = nil
        _ = uploadCoordinator.takeDeferredTrigger()
        saveSyncBase(nil)
        for key in [Keys.lastAccountRecordID, Keys.needsRegexRedirectMerge, Keys.sharedRegexRedirectRules,
                    Keys.regexRedirectOptOutBaseline, Keys.pendingReplaceRemote] {
            defaults.removeObject(forKey: key)
        }
        reloadFromDefaults()
    }

    var hasPendingUpload: Bool {
        isCloudKitAvailable && isEnabled && (hasPendingLocalSave || pendingUploadTask != nil)
    }

    func flushPendingUploadIfNeeded() async {
        guard hasPendingUpload else { return }
        pendingUploadTask?.cancel()
        pendingUploadTask = nil
        hasPendingLocalSave = false
        await uploadLatestPayload(trigger: "FlushBeforeClose")
    }

    func activateAfterLaunchSetup() {
        guard !hasActivatedObservers else { return }
        hasActivatedObservers = true
        hasCompletedLaunchSetup = true
        let waiters = launchSetupWaiters
        launchSetupWaiters.removeAll()
        waiters.forEach { $0.resume() }
        observeLocalSaves()
        observeLocalUserScriptChanges()
        observeiCloudAccountChanges()
        if isCloudKitAvailable, defaults.string(forKey: Keys.lastAccountRecordID) == nil {
            Task { @MainActor [weak self] in
                guard let self,
                      let recordID = try? await CKContainer.default().userRecordID().recordName else { return }
                self.defaults.set(recordID, forKey: Keys.lastAccountRecordID)
            }
        }

        let trigger = deferredSyncTrigger
            ?? ((isCloudKitAvailable && isEnabled && !hasPendingExplicitRemoteDownload) ? "Launch" : nil)
        deferredSyncTrigger = nil
        guard let trigger else { return }
        Task { @MainActor [weak self] in await self?.syncNow(trigger: trigger) }
    }

    private func waitUntilLaunchSetupComplete() async {
        if hasCompletedLaunchSetup { return }
        await withCheckedContinuation { continuation in
            Task { @MainActor [weak self] in
                guard let self, !self.hasCompletedLaunchSetup else { continuation.resume(); return }
                self.launchSetupWaiters.append(continuation)
            }
        }
    }

    func recordDeletedCustomListURL(_ urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { mergeDeletedCustomListURLs([trimmed]) }
    }

    func clearDeletedCustomListURL(_ urlString: String) { clearDeletedCustomListURLs([urlString]) }

    func recordDeletedRemoteUserScriptURL(_ urlString: String) {
        let normalized = CloudSyncRemoteUserScriptReconciler.normalizedURL(urlString)
        guard !normalized.isEmpty,
              !userScriptManager.userScripts.contains(where: {
                  !$0.isLocal && CloudSyncRemoteUserScriptReconciler.normalizedURL(
                      $0.url?.absoluteString ?? ""
                  ) == normalized
              }) else { return }
        var additions = pendingRemoteScriptAdditions()
        additions.removeValue(forKey: normalized)
        defaults.set(additions, forKey: Keys.pendingRemoteScriptAdditions)
        mergeDeletedRemoteUserScriptURLs([normalized])
    }

    func clearDeletedRemoteUserScriptURL(_ urlString: String) {
        let normalized = CloudSyncRemoteUserScriptReconciler.normalizedURL(urlString)
        guard !normalized.isEmpty else { return }
        // This entry point is called for explicit local imports/restores, not
        // ordinary presence in the local collection or remote synchronization.
        var additions = pendingRemoteScriptAdditions()
        additions[normalized] = CloudSyncRemoteUserScriptReconciler.makePendingAdditionToken()
        defaults.set(additions, forKey: Keys.pendingRemoteScriptAdditions)
        // Re-adding the same URL can recreate an identical content hash. It is
        // still a newer user decision than a previously synced deletion.
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastLocalUpdatedAt)
        clearDeletedRemoteUserScriptURLs([normalized])
    }

    func recordDeletedLocalUserScriptName(_ name: String, identity: String? = nil) {
        // Removing one copy must not tombstone another copy of the same sync identity.
        guard CloudSyncLocalUserScriptReconciler.shouldRecordDeletion(
            name: name, identity: identity, survivingScripts: userScriptManager.userScripts
        ) else { return }
        if let identity = CloudSyncLocalUserScriptReconciler.normalizedIdentity(identity) {
            mergeDeletedLocalUserScriptIdentities([identity])
            return
        }
        mergeDeletedLocalUserScriptNames([name])
        // If a pre-3.0 copy without an identity was deleted while another device already
        // synced it with a content/file identity, also tombstone that unique base identity.
        let normalized = CloudSyncLocalUserScriptReconciler.normalizedName(name)
        let matchingBaseIdentities = Set(
            (loadSyncBase()?.userScripts.local ?? []).compactMap { baseScript -> String? in
                guard CloudSyncLocalUserScriptReconciler.normalizedName(baseScript.name) == normalized else { return nil }
                return CloudSyncLocalUserScriptReconciler.normalizedIdentity(baseScript.localImportIdentity)
            }
        )
        if matchingBaseIdentities.count == 1 {
            mergeDeletedLocalUserScriptIdentities(matchingBaseIdentities)
        }
    }

    func clearDeletedLocalUserScriptName(_ name: String, identity: String? = nil) {
        if let identity = CloudSyncLocalUserScriptReconciler.normalizedIdentity(identity) {
            clearDeletedLocalUserScriptIdentities([identity])
            // Stable identity records do not participate in the legacy name
            // tombstone namespace; clearing by name could affect a duplicate.
            return
        }
        clearDeletedLocalUserScriptNames([name])
    }

    private func clearDeletedLocalUserScriptNames(_ names: Set<String>) {
        clearNormalizedMarkers(names, key: Keys.deletedLocalUserScriptNames, normalize: CloudSyncLocalUserScriptReconciler.normalizedName)
    }

    private func clearDeletedLocalUserScriptIdentities(_ identities: Set<String>) {
        clearNormalizedMarkers(identities, key: Keys.deletedLocalUserScriptIdentities, normalize: { CloudSyncLocalUserScriptReconciler.normalizedIdentity($0) ?? "" })
    }

    func attach(filterManager: AppFilterManager) {
        self.filterManager = filterManager
    }

    func setEnabled(_ enabled: Bool, startSync: Bool = true) {
        guard isCloudKitAvailable else { return }
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        defaults.set(enabled, forKey: Keys.enabled)
        refreshStatusFromDefaults()

        if !enabled {
            deferredSyncTrigger = nil
            defaults.removeObject(forKey: Keys.pendingReplaceRemote)
            return
        }

        if startSync {
            guard hasCompletedLaunchSetup else {
                deferredSyncTrigger = "Enabled"
                return
            }
            Task { await syncNow(trigger: "Enabled") }
        }
    }

    /// Local-only policy for userscript enabled states; all other script fields keep syncing.
    func setSyncUserScriptEnabledStates(_ enabled: Bool) {
        guard !isSyncing, enabled != syncUserScriptEnabledStates else { return }
        syncUserScriptEnabledStates = enabled
        CloudSyncUserScriptEnabledStatePolicy.setSyncEnabled(enabled, in: defaults)
        if !enabled { freezeCurrentUserScriptEnabledStates() }
        guard enabled else { return }
        Task { await syncNow(trigger: "UserScriptEnabledStates") }
    }

    /// Local-only policy for syncing regex redirect rules through iCloud.
    func setSyncRegexRedirects(_ enabled: Bool) {
        guard !isSyncing, enabled != syncRegexRedirects else { return }
        syncRegexRedirects = enabled
        CloudSyncRegexRedirectPolicy.setSyncEnabled(enabled, in: defaults)
        if !enabled {
            freezeCurrentRegexRedirectRules()
            if let preOptOut = loadSyncBase()?.regexRedirectRules ?? loadSharedRegexRedirectRules() {
                saveCodable(preOptOut, forKey: Keys.regexRedirectOptOutBaseline)
            }
            setNeedsRegexRedirectMerge(false)
            return
        }
        setNeedsRegexRedirectMerge(true)
        Task { await syncNow(trigger: "RegexRedirects") }
    }

    func syncNow(trigger: String) async {
        guard isCloudKitAvailable, isEnabled else { return }
        guard hasCompletedLaunchSetup else { deferredSyncTrigger = trigger; return }
        // CloudKit calls don't honour cancellation, so queue the latest trigger to run after
        // the current cycle instead of dropping it. Apply the AppActive throttle after this.
        if isSyncing { deferredInFlightSyncTrigger = trigger; return }
        if trigger == "AppActive" {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastAutomaticSyncAt >= minimumAutomaticSyncInterval else { return }
            lastAutomaticSyncAt = now
        }

        pendingSyncTask?.cancel()
        var task: Task<Void, Never>?
        task = Task { @MainActor [weak self] in
            defer { if let self, let task, self.pendingSyncTask == task { self.pendingSyncTask = nil } }
            await self?.performTwoWaySync(trigger: trigger)
        }
        pendingSyncTask = task
    }

    struct RemoteConfigProbe: Sendable {
        let exists: Bool
        let updatedAt: TimeInterval?
        let schemaVersion: Int?
        /// Set when iCloud couldn't be checked. Treating that as "nothing in
        /// iCloud" turned sync on unasked, and with no sync base iCloud then won.
        var error: String? = nil
    }

    func probeRemoteConfig() async -> RemoteConfigProbe {
        guard isCloudKitAvailable else { return RemoteConfigProbe(exists: false, updatedAt: nil, schemaVersion: nil) }
        do {
            guard let record = try await fetchRecord(desiredKeys: ["updatedAt", "schemaVersion"]) else {
                return RemoteConfigProbe(exists: false, updatedAt: nil, schemaVersion: nil)
            }
            let updatedAt = (record["updatedAt"] as? Date)?.timeIntervalSince1970
            return RemoteConfigProbe(
                exists: true,
                updatedAt: (updatedAt ?? 0) > 0 ? updatedAt : nil,
                schemaVersion: record["schemaVersion"] as? Int
            )
        } catch {
            return RemoteConfigProbe(exists: false, updatedAt: nil, schemaVersion: nil, error: userFacingErrorMessage(for: error))
        }
    }

    func downloadAndApplyLatestRemoteConfig(trigger: String) async -> Bool {
        guard isCloudKitAvailable else { return false }
        if !hasCompletedLaunchSetup {
            hasPendingExplicitRemoteDownload = true
            defer { hasPendingExplicitRemoteDownload = false }
            await waitUntilLaunchSetupComplete()
        }

        await dataManager.waitUntilLoaded()
        await userScriptManager.waitUntilReady()
        defaults.removeObject(forKey: Keys.pendingReplaceRemote)

        guard beginSyncCycle(phase: .downloading) else { return false }
        defer { finishSyncCycle() }

        do {
            let stableLocal = try await stableLocalPayloadAndMutationBaseline()
            guard let record = try await fetchRecord() else { return false }
            try ensureRemoteSchemaCompatible(record)
            let payload = try await decodePayload(from: record)
            try ensureSchemaCompatible(schemaVersion: payload.schemaVersion)

            let baseBeforeDownload = await loadSyncBaseAsync()
            try await applyRemotePayload(
                payload, trigger: trigger, localPayloadBaseline: stableLocal.payload,
                localMutationBaseline: stableLocal.baseline,
                adoptingLegacyPayload: baseBeforeDownload == nil && (payload.writerGeneration ?? 0) < 4,
                hasSyncBase: baseBeforeDownload != nil
            )
            logger.info("✅ Applied remote sync payload (\(trigger, privacy: .public))")
            return true
        } catch {
            markSyncFailed(error)
            logger.error("❌ Download/apply failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Local change tracking / upload

    private func observeLocalSaves() {
        dataManager.didSaveData
            .receive(on: RunLoop.main)
            .handleEvents(receiveOutput: { [weak self] _ in
                guard let self, self.isCloudKitAvailable, self.isEnabled, !self.isApplyingRemoteChanges else { return }
                self.hasPendingLocalSave = true
            })
            .debounce(for: .seconds(1.5), scheduler: RunLoop.main)
            .sink { [weak self] in self?.handleLocalSave() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .regexRedirectRulesDidChange)
            .filter { ($0.object as? String).map { $0 == GroupIdentifier.shared.value } ?? true }
            .receive(on: RunLoop.main)
            .handleEvents(receiveOutput: { [weak self] _ in
                guard let self, self.isCloudKitAvailable, self.isEnabled, self.syncRegexRedirects, !self.isApplyingRemoteChanges else { return }
                self.hasPendingLocalSave = true
            })
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in if self?.syncRegexRedirects == true { self?.handleLocalSave() } }
            .store(in: &cancellables)
    }

    private func observeLocalUserScriptChanges() {
        // Reordering only writes UserDefaults.standard, so scope to it and short-circuit while sync is off.
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .filter { [weak self] _ in self?.isEnabled == true }
            .prepend(Notification(name: UserDefaults.didChangeNotification, object: UserDefaults.standard))
            .map { _ in [ListDisplayOrder.filtersKey, ListDisplayOrder.scriptsKey].map(ListDisplayOrder.saved) }
            .removeDuplicates()
            .dropFirst()
            .filter { [weak self] _ in self?.isApplyingRemoteChanges == false }
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.handleLocalSave() }
            .store(in: &cancellables)

        userScriptManager.$tubeCleanerFeatures
            .combineLatest(userScriptManager.$tubeCleanerDeArrow, userScriptManager.$playerCleanerFeatures)
            .dropFirst()
            .filter { [weak self] _ in self?.isApplyingRemoteChanges == false }
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.handleLocalSave() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .userScriptManagerDidUpsertUserScript)
            .sink { [weak self] in self?.handleScriptNotification($0, isRemoval: false) }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: .userScriptManagerDidRemoveUserScript)
            .sink { [weak self] in self?.handleScriptNotification($0, isRemoval: true) }
            .store(in: &cancellables)
    }

    private func handleScriptNotification(_ notification: Notification, isRemoval: Bool) {
        let info = notification.userInfo
        if isRemoval {
            guard info?[UserScriptManagerNotificationKey.isRemoteSync] as? Bool != true else { return }
        } else {
            guard UserScriptManagerNotificationKey.identifiesLocalAddition(info) else { return }
        }
        if info?[UserScriptManagerNotificationKey.isLocal] as? Bool ?? false {
            guard let name = info?[UserScriptManagerNotificationKey.name] as? String else { return }
            let identity = info?[UserScriptManagerNotificationKey.localImportIdentity] as? String
            if isRemoval { recordDeletedLocalUserScriptName(name, identity: identity) }
            else { clearDeletedLocalUserScriptName(name, identity: identity) }
        } else if let urlString = info?[UserScriptManagerNotificationKey.url] as? String {
            if isRemoval { recordDeletedRemoteUserScriptURL(urlString) }
            else { clearDeletedRemoteUserScriptURL(urlString) }
        }
    }

    private func observeiCloudAccountChanges() {
        guard isCloudKitAvailable else { return }
        NotificationCenter.default.publisher(for: .CKAccountChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isEnabled else { return }
                // An account change (sign-in/sign-out/switch) can flip which records are
                // reachable, so bypass the AppActive throttle and reconcile promptly.
                // Only clear the sync base when the iCloud user record ID actually changed:
                // CloudKit also posts CKAccountChanged on routine token refreshes and unlocks,
                // where clearing the base would let remote overwrite unsynced local toggles.
                self.lastAutomaticSyncAt = 0
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let currentRecordID = try? await CKContainer.default().userRecordID().recordName {
                        let previousRecordID = self.defaults.string(forKey: Keys.lastAccountRecordID)
                        if let previousRecordID, previousRecordID != currentRecordID {
                            self.saveSyncBase(nil)
                            self.defaults.removeObject(forKey: Keys.regexRedirectOptOutBaseline)
                            self.defaults.removeObject(forKey: Keys.pendingReplaceRemote)
                        }
                        self.defaults.set(currentRecordID, forKey: Keys.lastAccountRecordID)
                    }
                    await self.syncNow(trigger: "AccountChanged")
                }
            }
            .store(in: &cancellables)
    }

    private func handleLocalSave() {
        guard isCloudKitAvailable, isEnabled, !isApplyingRemoteChanges else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.dataManager.waitUntilLoaded()
            await self.userScriptManager.waitUntilReady()
            if self.pendingRemoteScriptAdditions().isEmpty,
               let lastFingerprint = self.lastSyncedTriggerFingerprint,
               self.localSyncTriggerFingerprint() == lastFingerprint {
                self.hasPendingLocalSave = false
                return
            }
            self.scheduleUpload(trigger: "LocalSave")
        }
    }

    /// Lightweight metadata + file-stamp fingerprint for gating spurious
    /// `didSaveData` triggers (such as rule-count or apply-progress saves)
    /// without reading inline filter lists or local userscript bodies.
    private func localSyncTriggerFingerprint() -> String {
        let storage = CloudSyncFilterStorageAdapter(filterManager: filterManager, dataManager: dataManager)
        let filterSummary = storage.filterLists.map { list -> String in
            var stamp = ""
            if let inlineID = Self.inlineUserListID(from: list.url.absoluteString),
               let path = Self.inlineUserListFileURL(id: inlineID)?.path {
                var info = stat()
                if stat(path, &info) == 0 {
                    stamp = "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
                }
            }
            return "\(list.url.absoluteString)|\(list.name)|\(list.description)|\(list.category.rawValue)|\(list.isSelected)|\(list.isCustom)|\(list.updatesAutomatically)|\(list.autoUpdateOptIn)|\(list.excludedSites.joined(separator: ","))|\(list.selectedSites.joined(separator: ","))|\(list.onlySelectedSites)|\(stamp)"
        }.sorted().joined(separator: ";")

        let cosmeticSites = CosmeticFilteringPreference.sites()
        let disabledZapper = Set(dataManager.getDisabledZapperDomains())
        let projectedRedirects = CloudSyncRegexRedirectPolicy.projectedRules(
            syncEnabled: syncRegexRedirects,
            local: RegexRedirectPreference.rules(),
            shared: loadSharedRegexRedirectRules()
        )
        let redirectsSummary = projectedRedirects
            .flatMap { try? sortedJSONEncoder.encode($0) }
            .map { $0.base64EncodedString() } ?? "nil"
        let parts: [String] = [
            dataManager.selectedBlockingLevel,
            String(dataManager.isBadgeCounterEnabled),
            String(dataManager.autoUpdateEnabled),
            String(dataManager.autoUpdateFiltersDisabled),
            String(dataManager.autoUpdateUserScriptsDisabled),
            String(dataManager.autoUpdateIntervalHours),
            String(dataManager.getUserScriptShowEnabledOnly()),
            String(dataManager.isBlockedRequestCountEnabled),
            dataManager.getExcludedDefaultUserScriptURLs().sorted().joined(separator: ","),
            dataManager.getWhitelistedDomains().sorted().joined(separator: ","),
            dataManager.filterDisabledSites.sorted().joined(separator: ","),
            String(dataManager.isNoAutoplayEnabled),
            dataManager.noAutoplayAllowedSites.sorted().joined(separator: ","),
            dataManager.noAutoplayBlockedSites.sorted().joined(separator: ","),
            String(dataManager.isGlobalPrivacyControlEnabled),
            dataManager.userScriptsDisabledSites.sorted().joined(separator: ","),
            String(cosmeticSites.includesGeneric),
            String(cosmeticSites.onlySelectedSites),
            cosmeticSites.excludedSites.sorted().joined(separator: ","),
            (cosmeticSites.selectedSites ?? []).sorted().joined(separator: ","),
            dataManager.getZapperDomains().sorted().map { "\($0):\(disabledZapper.contains($0)):\(dataManager.getZapperRules(forHost: $0).joined(separator: ","))" }.joined(separator: ";"),
            String(userScriptManager.localMutationRevision),
            dataManager.getUserScriptDisabledHosts().sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.joined(separator: ","))" }.joined(separator: ";"),
            dataManager.getUserScriptAllowedHosts().sorted { $0.key < $1.key }.map { "\($0.key):\($0.value.joined(separator: ","))" }.joined(separator: ";"),
            String(describing: TubeCleanerDeArrowPreference.features()),
            String(describing: TubeCleanerDeArrowPreference.settings()),
            String(describing: PlayerCleanerPreference.features()),
            ListDisplayOrder.saved(ListDisplayOrder.filtersKey).base64EncodedString(),
            ListDisplayOrder.saved(ListDisplayOrder.scriptsKey).base64EncodedString(),
            redirectsSummary,
            filterSummary
        ]
        return DigestSupport.sha256Hex(Data(parts.joined(separator: "\n").utf8))
    }

    private func ensureSchemaCompatible(schemaVersion: Int?, minReaderSchema: Int? = nil) throws {
        if case .requiresAppUpdate(let remoteVersion) = CloudSyncSchemaPolicy.evaluate(
            remoteSchemaVersion: schemaVersion, remoteMinReaderSchema: minReaderSchema
        ) {
            throw CloudSyncError.unsupportedSchemaVersion(remoteVersion)
        }
    }

    private func ensureRemoteSchemaCompatible(_ record: CKRecord) throws {
        try ensureSchemaCompatible(
            schemaVersion: record["schemaVersion"] as? Int,
            minReaderSchema: record["minReaderSchema"] as? Int
        )
    }

    private func scheduleUpload(trigger: String) {
        switch uploadCoordinator.actionForUploadRequest(trigger: trigger, isSyncing: isSyncing) {
        case .deferUntilIdle:
            logger.info("Deferring upload until current sync finishes (\(trigger, privacy: .public))")
        case let .startNow(immediateTrigger):
            pendingUploadTask?.cancel()
            var task: Task<Void, Never>?
            task = Task { @MainActor [weak self] in
                defer { if let self, let task, self.pendingUploadTask == task { self.pendingUploadTask = nil } }
                guard let self else { return }
                try? await TaskSleep.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await self.uploadLatestPayload(trigger: immediateTrigger)
            }
            pendingUploadTask = task
        @unknown default:
            logger.error("Unknown CloudSync upload action; deferring upload")
        }
    }

    private func setLastSyncError(_ error: Error) {
        let failure = error as NSError
        Task { await ConcurrentLogManager.shared.operation("icloud-error", fields: ["domain": failure.domain, "code": String(failure.code)], level: .error) }
        lastErrorMessage = userFacingErrorMessage(for: error)
    }

    private func userFacingErrorMessage(for error: Error) -> String {
        guard let ckError = error as? CKError else { return error.localizedDescription }
        let description = ckError.localizedDescription.lowercased()
        let code: CKError.Code = description.contains("pcs") || description.contains("oplock")
            ? .notAuthenticated : ckError.code
        let message: String? = switch code {
        case .networkUnavailable, .networkFailure:
            "iCloud Sync couldn't reach iCloud. Check your connection and try again."
        case .serviceUnavailable, .requestRateLimited, .zoneBusy:
            "iCloud Sync is temporarily unavailable. Try again in a moment."
        case .notAuthenticated, .accountTemporarilyUnavailable:
            "iCloud Sync couldn't access your iCloud account. Try again, then check your iCloud sign-in in Settings."
        case .quotaExceeded:
            "iCloud Sync couldn't save because your iCloud storage is full."
        case .permissionFailure:
            "iCloud Sync doesn't have permission to write to your iCloud account."
        case .serverRejectedRequest, .internalError:
            "iCloud Sync hit an iCloud server error. Try again in a moment."
        default:
            nil
        }
        return message.map { LocalizedStrings.text($0, comment: "iCloud sync error") } ?? ckError.localizedDescription
    }

    /// Start Fresh: turns sync on and replaces the iCloud setup with this
    /// device's. Two-way sync lets iCloud win without a sync base, and a reset
    /// clears the base, so the old setup came back (Dalsu, Strawberry, Discord).
    func enableReplacingRemote() {
        guard isCloudKitAvailable else { return }
        defaults.set(true, forKey: Keys.pendingReplaceRemote)
        setEnabled(true, startSync: false)
        Task { await uploadLatestPayload(trigger: "StartFresh", replacingRemote: true) }
    }

    private func uploadLatestPayload(
        trigger: String,
        withinSyncSession: Bool = false,
        replacingRemote: Bool = false,
        prefetchedLocalPayload: SyncPayload? = nil,
        prefetchedRemoteRecord: CKRecord? = nil,
        remoteConfirmedUnchanged: Bool = false
    ) async {
        guard isCloudKitAvailable, isEnabled else { return }
        hasPendingLocalSave = false

        if !withinSyncSession {
            switch uploadCoordinator.actionForUploadRequest(trigger: trigger, isSyncing: isSyncing) {
            case .deferUntilIdle:
                logger.info("Skipping overlapping upload, queued for later (\(trigger, privacy: .public))")
                return
            case .startNow:
                guard beginSyncCycle(phase: .uploading) else { return }
            @unknown default:
                logger.error("Unknown CloudSync upload action; skipping upload")
                return
            }
        }
        defer { if !withinSyncSession { finishSyncCycle() } }

        await dataManager.waitUntilLoaded()
        await userScriptManager.waitUntilReady()

        let isReplacingRemote = replacingRemote || defaults.bool(forKey: Keys.pendingReplaceRemote)
        do {
            // Skip routine saves only when local matches the shared base.
            let base = await loadSyncBaseAsync()
            let preCheckPayload: SyncPayload
            if let prefetchedLocalPayload { preCheckPayload = prefetchedLocalPayload }
            else { preCheckPayload = try await stableLocalPayloadAndMutationBaseline().payload }
            if !remoteConfirmedUnchanged, !isReplacingRemote, !needsRegexRedirectMerge, pendingRemoteScriptAdditions().isEmpty,
               preCheckPayload.contentHash == base?.contentHash {
                markUpToDate(from: preCheckPayload)
                return
            }

            var record: CKRecord
            if remoteConfirmedUnchanged {
                if let prefetchedRemoteRecord { try ensureRemoteSchemaCompatible(prefetchedRemoteRecord) }
                record = prefetchedRemoteRecord ?? CKRecord(recordType: recordType, recordID: recordID)
            } else {
                let metadata = try await fetchRecord(desiredKeys: ["contentHash", "updatedAt", "schemaVersion", "minReaderSchema"])
                if let metadata { try ensureRemoteSchemaCompatible(metadata) }
                let remoteHash = metadata?["contentHash"] as? String
                if !isReplacingRemote, let metadata, base == nil || remoteHash != base?.contentHash || needsRegexRedirectMerge {
                    let fullRecord = try await fetchRecord() ?? metadata
                    try ensureRemoteSchemaCompatible(fullRecord)
                    record = fullRecord
                    let remotePayload = try await decodePayload(from: fullRecord)
                    try ensureSchemaCompatible(schemaVersion: remotePayload.schemaVersion)
                    if base == nil || remotePayload.contentHash != base?.contentHash || needsRegexRedirectMerge {
                        setSyncPhase(.downloading)
                        try await applyRemotePayload(
                            remotePayload, trigger: "\(trigger)-RemoteChanged",
                            localPayloadBaseline: base ?? preCheckPayload,
                            localMutationBaseline: localMutationRevisionSnapshot(),
                            adoptingLegacyPayload: base == nil && (remotePayload.writerGeneration ?? 0) < 4,
                            hasSyncBase: base != nil
                        )
                        return
                    }
                    try await reconcileMissingDefinitionsIfNeeded(from: remotePayload)
                } else {
                    record = metadata ?? CKRecord(recordType: recordType, recordID: recordID)
                }
            }

            let additionsForUpload = pendingRemoteScriptAdditions()
            let payload: SyncPayload
            if remoteConfirmedUnchanged, let prefetchedLocalPayload { payload = prefetchedLocalPayload }
            else { payload = try await stableLocalPayloadAndMutationBaseline().payload }

            let encoded = try await applyPayloadFields(payload, to: &record)
            defer { try? FileManager.default.removeItem(at: encoded.url) }

            let saved = try await saveRecordWithConflictResolution(
                record, payload: payload, encodedData: encoded.data, trigger: trigger, replacingRemote: isReplacingRemote)
            defaults.removeObject(forKey: Keys.pendingReplaceRemote)
            saveSyncBase(saved.payload, preencodedData: saved.encodedData)
            setNeedsRegexRedirectMerge(false)
            lastSyncedTriggerFingerprint = localSyncTriggerFingerprint()
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastUploadedAt)
            finalizeSyncedPayload(saved.payload, acknowledging: additionsForUpload)

            await ConcurrentLogManager.shared.operation("icloud-upload", fields: ["result": "succeeded", "trigger": trigger])
            logger.info("✅ Uploaded sync payload (\(trigger, privacy: .public))")
        } catch {
            markSyncFailed(error)
            logger.error("❌ Upload failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Two-way sync

    private func performTwoWaySync(trigger: String) async {
        guard isCloudKitAvailable, isEnabled else { return }
        await dataManager.waitUntilLoaded()
        await userScriptManager.waitUntilReady()

        guard beginSyncCycle(phase: .checking) else { return }
        defer {
            if trigger == "Manual" { Haptics.play(lastErrorMessage == nil ? .success : .failure) }
            finishSyncCycle()
        }

        do {
            let additionsAtStart = pendingRemoteScriptAdditions()
            let stableLocal = try await stableLocalPayloadAndMutationBaseline()
            let localPayload = stableLocal.payload

            let uploadLocalNewer: (CKRecord, Bool) async -> Void = { record, replacing in
                if !replacing, self.hasPendingAdGuardHandover() {
                    self.logger.info("⏳ Deferring pre-handover LocalNewer sync upload until AdGuard → uBO handover settles")
                    return
                }
                self.setSyncPhase(.uploading)
                await self.uploadLatestPayload(
                    trigger: "\(trigger)-\(replacing ? "StartFresh" : "LocalNewer")",
                    withinSyncSession: true, replacingRemote: replacing,
                    prefetchedLocalPayload: localPayload, prefetchedRemoteRecord: record, remoteConfirmedUnchanged: true
                )
            }

            guard let remoteMetadata = try await fetchRecord(desiredKeys: ["contentHash", "updatedAt", "schemaVersion", "minReaderSchema"]) else {
                setSyncPhase(.uploading)
                await uploadLatestPayload(
                    trigger: "\(trigger)-NoRemote", withinSyncSession: true,
                    prefetchedLocalPayload: localPayload, prefetchedRemoteRecord: nil, remoteConfirmedUnchanged: true
                )
                return
            }
            try ensureRemoteSchemaCompatible(remoteMetadata)
            if defaults.bool(forKey: Keys.pendingReplaceRemote) { await uploadLocalNewer(remoteMetadata, true); return }

            let remoteContentHash = remoteMetadata["contentHash"] as? String
            if let remoteContentHash, remoteContentHash == localPayload.contentHash {
                markUpToDate(from: localPayload, acknowledging: additionsAtStart); return
            }

            // Direction follows what changed since this device last agreed with iCloud, never wall-clock stamps (#995).
            let base = await loadSyncBaseAsync()
            if !needsRegexRedirectMerge, let base, let remoteContentHash, remoteContentHash == base.contentHash {
                await uploadLocalNewer(remoteMetadata, false); return
            }

            guard let remoteRecord = try await fetchRecord() else { throw CKError(.unknownItem) }
            try ensureRemoteSchemaCompatible(remoteRecord)
            let remotePayload = try await decodePayload(from: remoteRecord)
            try ensureSchemaCompatible(schemaVersion: remotePayload.schemaVersion)
            if remotePayload.contentHash == localPayload.contentHash {
                markUpToDate(from: localPayload, acknowledging: additionsAtStart); return
            }
            if !needsRegexRedirectMerge, let base, remotePayload.contentHash == base.contentHash {
                await uploadLocalNewer(remoteRecord, false); return
            }
            setSyncPhase(.downloading)
            try await applyRemotePayload(
                remotePayload, trigger: trigger, localPayloadBaseline: base ?? localPayload,
                localMutationBaseline: stableLocal.baseline,
                adoptingLegacyPayload: base == nil && (remotePayload.writerGeneration ?? 0) < 4,
                hasSyncBase: base != nil
            )
        } catch {
            markSyncFailed(error)
            logger.error("❌ Sync failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func applyRemotePayload(
        _ payload: SyncPayload,
        trigger: String,
        localPayloadBaseline: SyncPayload,
        localMutationBaseline: LocalMutationRevisionSnapshot,
        adoptingLegacyPayload: Bool = false,
        hasSyncBase: Bool = true
    ) async throws {
        let isLegacyRemotePayload = (payload.writerGeneration ?? 0) < 4
        var didMutateBlockingState = false
        let currentContent = try await buildPayloadContent()
        logger.info("⬇️ Applying remote payload (\(trigger, privacy: .public))")
        let additionsAtStart = pendingRemoteScriptAdditions()
        refreshSharedUserScriptEnabledStates(from: payload)
        refreshSharedRegexRedirectRules(from: payload)
        let filterSelectionRevisionAtStart = localMutationBaseline.filterSelection
        let userScriptMutationRevisionAtStart = localMutationBaseline.userScripts
        let settingsBaseline = localPayloadBaseline.settings
        let filtersBaseline = localPayloadBaseline.filters
        let sharedBase = await loadSyncBaseAsync()
        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }

        let currentSettings = currentContent.settings
        func applySetting<T: Equatable>(_ cur: T, _ base: T, _ remote: T, _ set: (T) async -> Void) async -> Bool {
            guard cur == base, cur != remote else { return false }
            await set(remote); return true
        }
        _ = await applySetting(currentSettings.selectedBlockingLevel, settingsBaseline.selectedBlockingLevel, payload.settings.selectedBlockingLevel) { await dataManager.setSelectedBlockingLevel($0) }
        _ = await applySetting(currentSettings.isBadgeCounterEnabled, settingsBaseline.isBadgeCounterEnabled, payload.settings.isBadgeCounterEnabled) { await dataManager.setIsBadgeCounterEnabled($0) }
        let autoFiltersDisabledChanged = await applySetting(
            currentSettings.resolvedAutoUpdateFiltersDisabled, settingsBaseline.resolvedAutoUpdateFiltersDisabled,
            payload.settings.autoUpdateFiltersDisabled ?? currentSettings.resolvedAutoUpdateFiltersDisabled) { await dataManager.setAutoUpdateFiltersDisabled($0) }
        let autoScriptsDisabledChanged = await applySetting(
            currentSettings.resolvedAutoUpdateUserScriptsDisabled, settingsBaseline.resolvedAutoUpdateUserScriptsDisabled,
            payload.settings.autoUpdateUserScriptsDisabled ?? currentSettings.resolvedAutoUpdateUserScriptsDisabled) { await dataManager.setAutoUpdateUserScriptsDisabled($0) }
        let autoEnabledChanged = await applySetting(currentSettings.autoUpdateEnabled, settingsBaseline.autoUpdateEnabled, payload.settings.autoUpdateEnabled) { await dataManager.setAutoUpdateEnabled($0) }
        let autoIntervalChanged = await applySetting(currentSettings.autoUpdateIntervalHours, settingsBaseline.autoUpdateIntervalHours, payload.settings.autoUpdateIntervalHours) { await dataManager.setAutoUpdateIntervalHours($0) }
        if autoEnabledChanged || autoFiltersDisabledChanged || autoScriptsDisabledChanged || autoIntervalChanged {
            await SharedAutoUpdateManager.shared.resetScheduleAfterConfigurationChange()
        }
        _ = await applySetting(currentSettings.userScriptShowEnabledOnly, settingsBaseline.userScriptShowEnabledOnly, payload.settings.userScriptShowEnabledOnly) { dataManager.setUserScriptShowEnabledOnly($0) }
        if let remote = payload.settings.tubeCleanerFeatures {
            let current = TubeCleanerDeArrowPreference.features()
            let merged = remote.merged(local: current, baseline: settingsBaseline.tubeCleanerFeatures, isLegacyRemote: isLegacyRemotePayload)
            if merged != current { userScriptManager.setTubeCleanerFeatures(merged) }
        }
        if let remote = payload.settings.tubeCleanerDeArrow {
            _ = await applySetting(currentSettings.tubeCleanerDeArrow, settingsBaseline.tubeCleanerDeArrow, Optional(remote)) { _ in userScriptManager.setTubeCleanerDeArrow(remote) }
        }
        if let remote = payload.settings.playerCleanerFeatures {
            _ = await applySetting(currentSettings.playerCleanerFeatures, settingsBaseline.playerCleanerFeatures, Optional(remote)) { _ in userScriptManager.setPlayerCleanerFeatures(remote) }
        }
        let desiredExcluded = Set(CloudSyncMerge.strings(
            local: currentSettings.excludedDefaultUserScriptURLs, baseline: settingsBaseline.excludedDefaultUserScriptURLs, remote: payload.settings.excludedDefaultUserScriptURLs))
        let currentExcluded = Set(dataManager.getExcludedDefaultUserScriptURLs())
        desiredExcluded.subtracting(currentExcluded).forEach { dataManager.addExcludedDefaultUserScriptURL($0) }
        currentExcluded.subtracting(desiredExcluded).forEach { dataManager.removeExcludedDefaultUserScriptURL($0) }

        // Normalize site spellings so a 3.x base/remote ("www.example.com") matches the
        // 4.x store ("example.com") instead of registering as a fake local addition.
        func mergeList(_ local: [String], _ baseline: [String], _ remote: [String], apply: ([String]) async -> Void) async {
            let normLocal = DisabledSitesNormalizer.normalizedDomains(from: local)
            let merged = CloudSyncMerge.strings(
                local: normLocal,
                baseline: DisabledSitesNormalizer.normalizedDomains(from: baseline),
                remote: DisabledSitesNormalizer.normalizedDomains(from: remote)
            )
            if merged != normLocal { await apply(merged); didMutateBlockingState = true }
        }
        await mergeList(currentContent.whitelistDomains, localPayloadBaseline.whitelistDomains, payload.whitelistDomains) { await dataManager.setWhitelistedDomains($0) }
        if let remote = payload.filterDisabledDomains {
            await mergeList(currentContent.filterDisabledDomains ?? [], localPayloadBaseline.filterDisabledDomains ?? [], remote) { await dataManager.setFilterDisabledDomains($0) }
        }
        if (currentContent.noAutoplayEnabled ?? false) == (localPayloadBaseline.noAutoplayEnabled ?? false),
           let remote = payload.noAutoplayEnabled, (currentContent.noAutoplayEnabled ?? false) != remote {
            await dataManager.setNoAutoplayEnabled(remote); didMutateBlockingState = true
        }
        if let remote = payload.noAutoplayAllowedSites {
            await mergeList(currentContent.noAutoplayAllowedSites ?? [], localPayloadBaseline.noAutoplayAllowedSites ?? [], remote) { await dataManager.setNoAutoplayAllowedSites($0) }
        }
        if let remote = payload.noAutoplayBlockedSites {
            await mergeList(currentContent.noAutoplayBlockedSites ?? [], localPayloadBaseline.noAutoplayBlockedSites ?? [], remote) { await dataManager.setNoAutoplayBlockedSites($0) }
        }
        if let remote = payload.userScriptsDisabledSites {
            await mergeList(currentContent.userScriptsDisabledSites ?? [], localPayloadBaseline.userScriptsDisabledSites ?? [], remote) { await dataManager.setUserScriptsDisabledSites($0) }
        }
        let cosmeticBefore = CosmeticFilteringPreference.sites()
        applyRemoteCosmeticSites(payload, current: currentContent, baseline: localPayloadBaseline)
        if CosmeticFilteringPreference.sites() != cosmeticBefore { didMutateBlockingState = true }
        let privacy = await mergePrivacySettings(payload, base: sharedBase)
        if privacy.gpc { didMutateBlockingState = true }
        if currentSettings.isBlockedRequestCountEnabled == settingsBaseline.isBlockedRequestCountEnabled,
           let remote = payload.settings.isBlockedRequestCountEnabled,
           currentSettings.isBlockedRequestCountEnabled != remote {
            await dataManager.setBlockedRequestCountEnabled(remote); didMutateBlockingState = true
        }

        // Merge each host's zapper selectors and disabled hosts using canonical host keys.
        let localZapperRules = Self.zapperRulesByStoredHost(currentContent.zapperRules ?? [:])
        let mergedZapperRules = payload.zapperRules.map {
            Self.mergeZapperRules(local: localZapperRules, baseline: localPayloadBaseline.zapperRules ?? [:], remote: $0)
        } ?? localZapperRules
        let localZapperDisabled = (currentContent.zapperDisabledDomains ?? []).map(Self.normalizedZapperHost)
        var mergedZapperDisabled = payload.zapperDisabledDomains.map { remote in
            CloudSyncMerge.strings(
                local: localZapperDisabled,
                baseline: (localPayloadBaseline.zapperDisabledDomains ?? []).map(Self.normalizedZapperHost),
                remote: remote.map(Self.normalizedZapperHost)
            )
        } ?? localZapperDisabled
        if payload.zapperDisabledDomains != nil, isLegacyRemotePayload {
            // 3.2.3 omits switch-only disabled Zapper hosts (hosts with no saved rules).
            let hostsWithRules = Set(localZapperRules.keys).union(Self.zapperRulesByStoredHost(payload.zapperRules ?? [:]).keys)
            let switchOnlyDisabled = Set(localZapperDisabled).subtracting(hostsWithRules)
            if !switchOnlyDisabled.isEmpty {
                mergedZapperDisabled = Array(Set(mergedZapperDisabled).union(switchOnlyDisabled)).sorted()
            }
        }
        if mergedZapperRules != localZapperRules || mergedZapperDisabled != localZapperDisabled.sorted() {
            didMutateBlockingState = true
        }
        await applyRemoteZapperRules(
            mergedZapperRules,
            disabledDomains: mergedZapperDisabled,
            disabledDomainsAtStart: Set(localZapperDisabled)
        )

        let filterResult = try await applyRemoteFilters(
            payload.filters,
            baselineFilters: filtersBaseline,
            localSelectionRevisionAtStart: filterSelectionRevisionAtStart,
            isLegacyRemotePayload: isLegacyRemotePayload,
            adoptLegacyAddresses: adoptingLegacyPayload,
            hasSyncBase: hasSyncBase
        )
        if filterResult.mutated { didMutateBlockingState = true }

        // User scripts (remote URLs + local imports)
        let userScriptResult = await applyRemoteUserScripts(
            payload.userScripts,
            baselineScripts: localPayloadBaseline.userScripts,
            disabledHostsBaseline: localMutationBaseline.userScriptDisabledHosts,
            allowedHostsBaseline: localMutationBaseline.userScriptAllowedHosts,
            localMutationRevisionAtStart: userScriptMutationRevisionAtStart,
            remoteUpdatedAt: payload.updatedAt,
            isLegacyRemotePayload: isLegacyRemotePayload,
            hasSyncBase: hasSyncBase,
            remoteHasAutoUpdateOptIn: payload.settings.autoUpdateUserScriptsDisabled != nil
        )
        applyRemoteDisplayOrders(payload, filters: localMutationBaseline.filterOrder, scripts: localMutationBaseline.scriptOrder)

        let filterMutatedBeforeRebuild = filterManager.map { $0.selectionMutationRevision != filterSelectionRevisionAtStart } ?? false
        if let filterManager, filterMutatedBeforeRebuild {
            await filterManager.saveFilterLists()
        }
        let userScriptsMutatedBeforeRebuild = userScriptManager.localMutationRevision != userScriptMutationRevisionAtStart
        let skippedRemoteSection = filterResult.skippedSelection || userScriptResult.skippedApply
            || filterMutatedBeforeRebuild || userScriptsMutatedBeforeRebuild

        await ConcurrentLogManager.shared.operation("icloud-download", fields: ["result": "received", "trigger": trigger])

        // Mark pending and flush the store before writing the sync base and running the
        // long blocker rebuild, so quitting mid-rebuild cannot leave adopted state paired
        // with an older base (which would otherwise resurrect deleted lists on next sync).
        if didMutateBlockingState { filterManager?.markNonSelectionChangesPending() }
        let storeFlushed = await dataManager.saveDataImmediately()

        var base = payload
        let baseSelection = CloudSyncCustomFilterReconciler.baselineSelection(
            remote: (payload.filters.selectedURLs, payload.filters.knownURLs),
            previous: (filtersBaseline.selectedURLs, filtersBaseline.knownURLs),
            local: (currentContent.filters.selectedURLs, currentContent.filters.knownURLs ?? []),
            remoteCustomURLs: Set(payload.filters.customLists.map(\.url)),
            canonicalize: FilterListLoader.canonicalFilterURLString,
            olderVersionsReconcile: { FilterListLoader.threeXAddresses[$0] != nil },
            adoptLegacyAddresses: adoptingLegacyPayload)
        base.filters.selectedURLs = baseSelection.selected
        base.filters.knownURLs = baseSelection.known
        base.filters.siteScopes = base.filters.siteScopes ?? filtersBaseline.siteScopes
        base.filters.autoUpdateOptIns = base.filters.autoUpdateOptIns ?? filtersBaseline.autoUpdateOptIns
        base.noAutoplayBlockedSites = base.noAutoplayBlockedSites ?? localPayloadBaseline.noAutoplayBlockedSites
        base.userScriptsDisabledSites = base.userScriptsDisabledSites ?? localPayloadBaseline.userScriptsDisabledSites
        base.cosmeticFilteringSites = base.cosmeticFilteringSites ?? localPayloadBaseline.cosmeticFilteringSites
        base.genericCosmeticFilteringEnabled = base.genericCosmeticFilteringEnabled ?? localPayloadBaseline.genericCosmeticFilteringEnabled
        base.regexRedirectRules = base.regexRedirectRules ?? sharedBase?.regexRedirectRules
        base.globalPrivacyControlEnabled = base.globalPrivacyControlEnabled ?? sharedBase?.globalPrivacyControlEnabled
        base.settings.isBlockedRequestCountEnabled = base.settings.isBlockedRequestCountEnabled ?? settingsBaseline.isBlockedRequestCountEnabled
        base.settings.autoUpdateFiltersDisabled = base.settings.autoUpdateFiltersDisabled ?? settingsBaseline.autoUpdateFiltersDisabled
        base.settings.autoUpdateUserScriptsDisabled = base.settings.autoUpdateUserScriptsDisabled ?? settingsBaseline.autoUpdateUserScriptsDisabled
        if isLegacyRemotePayload {
            base.settings.tubeCleanerFeatures = base.settings.tubeCleanerFeatures?.carryingForwardMissingNewKeys(
                from: settingsBaseline.tubeCleanerFeatures) ?? settingsBaseline.tubeCleanerFeatures
        }

        let shouldRebuildBlocking = didMutateBlockingState
        let rebuildIfNeeded: () async -> Void = {
            if let filterManager = self.filterManager, (shouldRebuildBlocking || filterManager.hasUnappliedChanges) {
                await filterManager.applyChanges(allowUserInteraction: true)
            } else if let filterManager = self.filterManager, privacy.redirects {
                await filterManager.refreshDNRRules()
            }
        }

        // If a remote local userscript failed to import (e.g. unreachable @resource), never
        // advance base.contentHash to payload.contentHash or schedule an upload that would
        // delete the script from iCloud and every other device.
        if let importError = userScriptResult.failedLocalImportError {
            if sharedBase != nil, storeFlushed {
                base.contentHash = "incomplete:\(payload.contentHash)"
                await saveSyncBaseAsync(base)
            }
            await rebuildIfNeeded()
            markSyncFailed(importError)
            return
        }

        // If a local tap mid-apply caused remote selections or userscripts to be skipped,
        // keep the prior sync base so the debounced follow-up re-merges cleanly instead of
        // overwriting the other device's changes.
        if skippedRemoteSection {
            await rebuildIfNeeded()
            scheduleUpload(trigger: "\(trigger)-LocalMutationDuringApply")
            return
        }

        if storeFlushed {
            await saveSyncBaseAsync(base)
            // Advance known-synced local script tracking immediately for scripts actually
            // adopted from this payload, even if unrelated local edits keep the apply from
            // converging or if the app quits mid-rebuild.
            recordSyncedLocalUserScripts(from: payload)
        }

        await rebuildIfNeeded()

        // Finalize from a payload that no mutation slipped past during rebuild.
        let (finalLocalPayload, finalMutations) = try await stableLocalPayloadAndMutationBaseline()
        let localMutationDuringRebuild = finalMutations.filterSelection != filterSelectionRevisionAtStart
            || finalMutations.userScripts != userScriptMutationRevisionAtStart
        let localPayloadDiffersFromRemote = finalLocalPayload.contentHash != payload.contentHash

        if !localMutationDuringRebuild && !localPayloadDiffersFromRemote {
            defaults.set(payload.contentHash, forKey: Keys.lastLocalHash)
            defaults.set(payload.updatedAt, forKey: Keys.lastLocalUpdatedAt)
            defaults.set(payload.contentHash, forKey: Keys.lastDownloadedHash)
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastDownloadedAt)
            finalizeSyncedPayload(payload, acknowledging: additionsAtStart)
        }

        if userScriptResult.keptUnsyncedLocalScripts {
            scheduleUpload(trigger: "\(trigger)-KeepUnsyncedLocal")
        } else if localMutationDuringRebuild || localPayloadDiffersFromRemote {
            scheduleUpload(trigger: "\(trigger)-LocalMutationDuringApply")
        }
    }

    private static func customFilterEqualForSync(
        _ lhs: SyncPayload.CustomFilterList?,
        _ rhs: SyncPayload.CustomFilterList?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (left?, right?):
            // 3.x sync bases have no siteScope; nil on either side is not a local edit.
            if let leftScope = left.siteScope, let rightScope = right.siteScope, leftScope != rightScope {
                return false
            }
            // Non-user-provided titles/descriptions drift on filter header updates and are not local edits.
            return left.url == right.url
                && (left.name == right.name || !left.resolvedUserProvidedName)
                && (left.description == right.description || !left.resolvedUserProvidedDescription)
                && left.category == right.category
                && left.isSelected == right.isSelected
                && left.resolvedUpdatesAutomatically == right.resolvedUpdatesAutomatically
                && left.content == right.content
                && (left.languages ?? []) == (right.languages ?? [])
                && left.annoyanceTopic == right.annoyanceTopic
                && left.resolvedUserProvidedName == right.resolvedUserProvidedName
                && left.resolvedUserProvidedDescription == right.resolvedUserProvidedDescription
        default: return false
        }
    }

    private static func normalizedZapperHost(_ host: String) -> String {
        DisabledSitesNormalizer.normalizedDomain(host)
            ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func zapperRulesByStoredHost(_ rulesByHost: [String: [String]]) -> [String: [String]] {
        var rekeyed: [String: [String]] = [:]
        for (host, rules) in rulesByHost {
            rekeyed[normalizedZapperHost(host), default: []] += rules
        }
        return rekeyed
    }

    private static func mergeDictionary<Key: Hashable, Value: Equatable>(
        local: [Key: Value],
        baseline: [Key: Value],
        remote: [Key: Value]
    ) -> [Key: Value] {
        var merged = remote
        for key in Set(baseline.keys).union(local.keys) where local[key] != baseline[key] {
            merged[key] = local[key]
        }
        return merged
    }

    /// Selectors zapped on the same site on two devices must both survive.
    private static func mergeZapperRules(
        local: [String: [String]],
        baseline: [String: [String]],
        remote: [String: [String]]
    ) -> [String: [String]] {
        let local = zapperRulesByStoredHost(local)
        let baseline = zapperRulesByStoredHost(baseline)
        let remote = zapperRulesByStoredHost(remote)
        var merged: [String: [String]] = [:]
        for host in Set(local.keys).union(baseline.keys).union(remote.keys) {
            let rules = CloudSyncMerge.strings(local: local[host] ?? [], baseline: baseline[host] ?? [], remote: remote[host] ?? [])
            if !rules.isEmpty { merged[host] = rules }
        }
        return merged
    }

    @MainActor
    private struct CloudSyncFilterStorageAdapter {
        let filterManager: AppFilterManager?
        let dataManager: ProtobufDataManager

        var filterLists: [FilterList] {
            filterManager?.filterLists ?? dataManager.getFilterLists()
        }

        var selectionMutationRevision: UInt64? {
            filterManager?.selectionMutationRevision
        }

        func commit(
            _ filterLists: [FilterList],
            selectionChanged: Bool = false,
            nonSelectionChanged: Bool = false
        ) async {
            let filterLists = filterManager?.deduplicateFilterIDs(filterLists) ?? filterLists
            if let filterManager {
                filterManager.filterLists = filterLists
                if nonSelectionChanged {
                    filterManager.markNonSelectionChangesPending()
                } else if selectionChanged {
                    filterManager.refreshPendingSelectionChanges()
                }
            }
            await dataManager.updateFilterLists(filterLists)
        }
    }

    private static func removeTombstonedCustomLists(
        _ tombstonedURLs: Set<String>,
        snapshotCustomURLs: Set<String>,
        from filterLists: inout [FilterList]
    ) -> Bool {
        let urlsToDelete = CloudSyncCustomFilterReconciler.tombstonedURLsToDelete(
            tombstonedURLs: tombstonedURLs,
            snapshotCustomURLs: snapshotCustomURLs,
            liveCustomURLs: Set(filterLists.filter(\.isCustom).map { $0.url.absoluteString })
        )
        let removed = filterLists.filter { $0.isCustom && urlsToDelete.contains($0.url.absoluteString) }
        guard !removed.isEmpty else { return false }
        removed.forEach { deleteInlineUserListContentIfNeeded(urlString: $0.url.absoluteString) }
        filterLists.removeAll { $0.isCustom && urlsToDelete.contains($0.url.absoluteString) }
        return true
    }

    private static func matchesLocalScriptDeletion(
        _ script: UserScript,
        deletedNames: Set<String>,
        deletedIdentities: Set<String>,
        excludingIdentities: Set<String> = []
    ) -> Bool {
        guard script.isLocal else { return false }
        if let identity = CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity) {
            return deletedIdentities.contains(identity) && !excludingIdentities.contains(identity)
        }
        return deletedNames.contains(CloudSyncLocalUserScriptReconciler.normalizedName(script.name))
    }

    private func importRemoteLocalUserScript(
        _ local: CloudSyncLocalUserScript,
        existing: UserScript? = nil,
        base: CloudSyncLocalUserScript? = nil,
        localMutationRevisionAtStart: UInt64
    ) async -> Error? {
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return nil }
        let syncedState: UserScriptSyncedState? = existing == nil ? UserScriptSyncedState(
            isEnabled: syncUserScriptEnabledStates ? local.isEnabled : true,
            disabledHosts: Self.normalizedDisabledHosts(local.disabledHosts ?? []),
            siteAccess: local.siteAccess ?? UserScriptSiteAccess()
        ) : nil
        if let importError = await userScriptManager.addUserScript(
            fromSourceContent: local.content,
            nameOverride: local.name,
            descriptionOverride: local.description ?? existing?.description,
            category: local.category.flatMap(FilterListCategory.init(rawValue:)),
            localImportIdentity: local.localImportIdentity,
            legacyLocalImportMatching: local.localImportIdentity == nil,
            origin: .remoteSync,
            syncedState: syncedState
        ) {
            return importError
        }
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart,
              let imported = userScriptManager.userScripts.first(where: {
                  CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local)
              }) else { return nil }
        let desiredEnabled = existing.map { Self.mergeThreeWay(local: $0.isEnabled, baseline: base?.isEnabled, remote: local.isEnabled) } ?? (local.isEnabled && imported.isEnabled)
        let desiredAuto = existing.map { Self.mergeThreeWay(local: $0.updatesAutomatically, baseline: base?.resolvedUpdatesAutomatically, remote: local.resolvedUpdatesAutomatically) } ?? local.resolvedUpdatesAutomatically
        await applyRemoteUserScriptState(
            imported, isEnabled: desiredEnabled, updatesAutomatically: desiredAuto,
            category: local.category, localMutationRevisionAtStart: localMutationRevisionAtStart
        )
        return nil
    }

    private func applyRemoteFilters(
        _ filters: SyncPayload.Filters,
        baselineFilters: SyncPayload.Filters,
        localSelectionRevisionAtStart: UInt64,
        isLegacyRemotePayload: Bool = false,
        adoptLegacyAddresses: Bool = false,
        hasSyncBase: Bool = true
    ) async throws -> (mutated: Bool, skippedSelection: Bool) {
        // Inline-content reads suspend after capturing filter metadata. Retry if
        // a category edit would otherwise be invisible to conflict detection.
        let currentFilters = try await StableSnapshot.build(
            state: { self.currentFilterLists() },
            value: { try await self.buildPayloadContent().filters }
        ).value
        let baselineCustomByURL = Dictionary(baselineFilters.customLists.map { ($0.url, $0) }, uniquingKeysWith: { _, latest in latest })
        let currentCustomByURL = Dictionary(currentFilters.customLists.map { ($0.url, $0) }, uniquingKeysWith: { _, latest in latest })
        let locallyChangedCustomURLs = Set(Set(baselineCustomByURL.keys).union(currentCustomByURL.keys).filter {
            !Self.customFilterEqualForSync(currentCustomByURL[$0], baselineCustomByURL[$0])
        })

        let currentDeleted = Set(currentFilters.deletedCustomURLs ?? [])
        var mergedDeleted = Set(CloudSyncMerge.strings(
            local: Array(currentDeleted),
            baseline: baselineFilters.deletedCustomURLs ?? [],
            remote: filters.deletedCustomURLs ?? []
        ))
        for url in locallyChangedCustomURLs where currentCustomByURL[url] != nil { mergedDeleted.remove(url) }
        clearDeletedCustomListURLs(currentDeleted.subtracting(mergedDeleted))
        mergeDeletedCustomListURLs(mergedDeleted.subtracting(currentDeleted))

        let storage = CloudSyncFilterStorageAdapter(filterManager: filterManager, dataManager: dataManager)
        var filterLists = storage.filterLists
        let foldedBaseline = CloudSyncCustomFilterReconciler.foldedBuiltInBaselineURLs(
            baselineSelectedCustomURLs: baselineFilters.customLists.filter(\.isSelected).map(\.url),
            currentCustomURLs: Set(currentCustomByURL.keys),
            currentDeletedURLs: currentDeleted,
            remoteSelectedCustomURLs: Set(filters.customLists.filter(\.isSelected).map(\.url)),
            builtInURLs: filterLists.filter { !$0.isCustom }.map(\.url),
            canonicalize: FilterListLoader.canonicalFilterURLString
        )
        let (desiredSelected, knownURLs) = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
            local: currentFilters.selectedURLs,
            baseline: baselineFilters.selectedURLs + foldedBaseline,
            remote: filters.selectedURLs,
            remoteKnown: filters.knownURLs,
            remoteCustomURLs: Set(filters.customLists.map(\.url)),
            canonicalize: FilterListLoader.canonicalFilterURLString,
            olderVersionsReconcile: { FilterListLoader.threeXAddresses[$0] != nil },
            adoptLegacyAddresses: adoptLegacyAddresses
        )
        let mayApplyRemoteSelection = storage.selectionMutationRevision.map { $0 == localSelectionRevisionAtStart } ?? true
        var selectionChanged = false
        var nonSelectionChanged = false
        var updateSettingsChanged = false
        let liveAutomaticUpdates = Self.builtInMap(filterLists) { $0.updatesAutomatically }
        let automaticUpdates = Self.mergeDictionary(
            local: liveAutomaticUpdates,
            baseline: Self.canonicalKeyed(baselineFilters.automaticUpdates) ?? [:],
            remote: Self.canonicalKeyed(filters.automaticUpdates) ?? liveAutomaticUpdates
        )
        let liveAutoUpdateOptIns = Self.builtInMap(filterLists) { $0.updatesAutomatically && $0.autoUpdateOptIn }
        let autoUpdateOptIns = Self.mergeDictionary(
            local: liveAutoUpdateOptIns,
            baseline: Self.canonicalKeyed(baselineFilters.autoUpdateOptIns) ?? [:],
            remote: Self.canonicalKeyed(filters.autoUpdateOptIns) ?? liveAutoUpdateOptIns
        )
        let liveSiteScopes = Self.builtInMap(filterLists) { list -> SyncPayload.SiteScope? in
            let scope = SyncPayload.SiteScope.of(list)
            return scope == .unscoped ? nil : scope
        }
        let siteScopes = Self.mergeDictionary(
            local: liveSiteScopes,
            baseline: Self.canonicalKeyed(baselineFilters.siteScopes) ?? [:],
            remote: Self.canonicalKeyed(filters.siteScopes) ?? liveSiteScopes
        )

        // Even after a 90-day tombstone expires, an idle device with a real sync base must
        // delete a custom list that was synced, unchanged locally, and absent from iCloud.
        var tombstonedCustomURLs = mergedDeleted.subtracting(locallyChangedCustomURLs)
        if hasSyncBase && !isLegacyRemotePayload {
            let remoteCustomURLSet = Set(filters.customLists.map(\.url))
            let remoteBuiltInSet = Set((filters.knownURLs ?? filters.selectedURLs).map(FilterListLoader.canonicalFilterURLString))
            for url in baselineCustomByURL.keys where currentCustomByURL[url] != nil
                && !remoteCustomURLSet.contains(url)
                && !locallyChangedCustomURLs.contains(url)
                && !remoteBuiltInSet.contains(FilterListLoader.canonicalFilterURLString(url)) {
                tombstonedCustomURLs.insert(url)
            }
        }
        if Self.removeTombstonedCustomLists(tombstonedCustomURLs, snapshotCustomURLs: Set(currentCustomByURL.keys), from: &filterLists) {
            nonSelectionChanged = true
        }

        var adoptedHandoverIDs: Set<UUID> = []
        for index in filterLists.indices where !filterLists[index].isCustom {
            let url = FilterListLoader.canonicalFilterURLString(filterLists[index].url.absoluteString)
            if let enabled = automaticUpdates[url], filterLists[index].updatesAutomatically != enabled {
                filterLists[index].updatesAutomatically = enabled; updateSettingsChanged = true
            }
            let optIn = filterLists[index].updatesAutomatically && (autoUpdateOptIns[url] ?? false)
            if filterLists[index].autoUpdateOptIn != optIn {
                filterLists[index].autoUpdateOptIn = optIn; updateSettingsChanged = true
            }
            let scope = siteScopes[url] ?? .unscoped
            if SyncPayload.SiteScope.of(filterLists[index]) != scope {
                scope.apply(to: &filterLists[index]); updateSettingsChanged = true
            }
            guard knownURLs.contains(url), mayApplyRemoteSelection else { continue }
            let selected = desiredSelected.contains(url)
            if filterLists[index].isSelected != selected {
                filterLists[index].isSelected = selected; selectionChanged = true
            }
            if adoptLegacyAddresses && selected && FilterListLoader.isReplacedList(filterLists[index]) {
                adoptedHandoverIDs.insert(filterLists[index].id)
            }
        }
        if adoptLegacyAddresses && mayApplyRemoteSelection {
            let adoptedReplacementNames = Set(filters.selectedURLs.flatMap { FilterListLoader.withdrawnReplacementNames(forURL: $0) ?? [] })
            for index in filterLists.indices where !filterLists[index].isCustom && adoptedReplacementNames.contains(filterLists[index].name) && !filterLists[index].isSelected {
                filterLists[index].isSelected = true; selectionChanged = true
            }
            if !adoptedHandoverIDs.isEmpty, let filterManager { filterManager.adGuardHandoverPending.formUnion(adoptedHandoverIDs) }
        }

        for remoteCustom in importableCustomLists(filters.customLists, builtIns: filterLists) {
            guard !locallyChangedCustomURLs.contains(remoteCustom.url),
                  !mergedDeleted.contains(remoteCustom.url),
                  let url = URL(string: remoteCustom.url),
                  url.scheme != "wblock-invalid-filter" else { continue }
            var replacedInlineContent: String?
            if let inlineID = Self.inlineUserListID(from: remoteCustom.url) {
                guard let content = remoteCustom.content else { continue }
                if currentCustomByURL[remoteCustom.url]?.content != content {
                    Self.writeInlineUserListContent(id: inlineID, content: content)
                    replacedInlineContent = content
                    nonSelectionChanged = true
                }
            }
            let category = remoteCustom.resolvedCategory
            var existingUpdatesAutomatically: Bool?
            var existingAutoUpdateOptIn: Bool?
            if var index = filterLists.firstIndex(where: { $0.isCustom && $0.url.absoluteString == remoteCustom.url }) {
                existingUpdatesAutomatically = filterLists[index].updatesAutomatically
                existingAutoUpdateOptIn = filterLists[index].autoUpdateOptIn
                if let inlineID = Self.inlineUserListID(from: remoteCustom.url), filterLists[index].id != inlineID {
                    let oldID = filterLists[index].id
                    filterLists.removeAll { $0.id == oldID }
                    nonSelectionChanged = true
                    index = filterLists.endIndex
                }
                if index < filterLists.endIndex {
                    if let enabled = remoteCustom.updatesAutomatically,
                       filterLists[index].updatesAutomatically == (baselineCustomByURL[remoteCustom.url]?.resolvedUpdatesAutomatically ?? true),
                       filterLists[index].updatesAutomatically != enabled {
                        filterLists[index].updatesAutomatically = enabled; updateSettingsChanged = true
                    }
                    if let optIn = remoteCustom.autoUpdateOptIn {
                        let baselineOptIn = baselineCustomByURL[remoteCustom.url]?.resolvedAutoUpdateOptIn ?? false
                        let desiredOptIn = filterLists[index].updatesAutomatically && optIn
                        if filterLists[index].autoUpdateOptIn == baselineOptIn, filterLists[index].autoUpdateOptIn != desiredOptIn {
                            filterLists[index].autoUpdateOptIn = desiredOptIn; updateSettingsChanged = true
                        }
                    } else if !filterLists[index].updatesAutomatically && filterLists[index].autoUpdateOptIn {
                        filterLists[index].autoUpdateOptIn = false; updateSettingsChanged = true
                    }
                    if let replacedInlineContent {
                        filterLists[index].sourceRuleCount = FilterList.countRules(in: replacedInlineContent)
                        filterLists[index].lastUpdated = Date()
                    }
                    func assign<T: Equatable>(_ kp: WritableKeyPath<FilterList, T>, _ value: T) {
                        if filterLists[index][keyPath: kp] != value { filterLists[index][keyPath: kp] = value; nonSelectionChanged = true }
                    }
                    assign(\.name, remoteCustom.name)
                    assign(\.hasUserProvidedName, remoteCustom.resolvedUserProvidedName)
                    if let description = remoteCustom.resolvedDescription { assign(\.description, description) }
                    assign(\.hasUserProvidedDescription, remoteCustom.resolvedUserProvidedDescription)
                    assign(\.category, category)
                    if let languages = remoteCustom.languages { assign(\.languages, languages) }
                    let syncedTopic: String? = filterLists[index].category == .annoyances
                        ? ((isLegacyRemotePayload && remoteCustom.annoyanceTopic == nil) ? filterLists[index].annoyanceTopic : remoteCustom.annoyanceTopic)
                        : nil
                    if filterLists[index].annoyanceTopic != syncedTopic { filterLists[index].annoyanceTopic = syncedTopic; nonSelectionChanged = true }
                    // 3.x never synced scopes, so keep a local scope the baseline has no record of.
                    let localScope = SyncPayload.SiteScope.of(filterLists[index])
                    let baselineScope = baselineCustomByURL[remoteCustom.url]?.siteScope ?? .unscoped
                    if let scope = remoteCustom.siteScope, scope != localScope, localScope == baselineScope {
                        scope.apply(to: &filterLists[index]); nonSelectionChanged = true
                    }
                    if mayApplyRemoteSelection, filterLists[index].isSelected != remoteCustom.isSelected {
                        filterLists[index].isSelected = remoteCustom.isSelected; selectionChanged = true
                    }
                    continue
                }
            }
            filterLists.append(remoteCustom.makeFilterList(
                url: url,
                isSelected: mayApplyRemoteSelection ? remoteCustom.isSelected : false,
                updatesAutomatically: remoteCustom.updatesAutomatically ?? existingUpdatesAutomatically ?? true,
                autoUpdateOptIn: remoteCustom.autoUpdateOptIn ?? existingAutoUpdateOptIn ?? false
            ))
            nonSelectionChanged = true
        }

        let mutated = selectionChanged || nonSelectionChanged || updateSettingsChanged
        if mutated {
            await storage.commit(filterLists, selectionChanged: selectionChanged, nonSelectionChanged: nonSelectionChanged)
        }
        return (mutated, !mayApplyRemoteSelection)
    }

    /// Remote custom lists this device may import (CloudSyncCustomFilterReconciler.isImportable).
    private func importableCustomLists(
        _ lists: [SyncPayload.CustomFilterList], builtIns: [FilterList]
    ) -> [SyncPayload.CustomFilterList] {
        let builtInURLs = Set(builtIns.filter { !$0.isCustom }.map(Self.filterOrderKey))
        return lists.filter {
            CloudSyncCustomFilterReconciler.isImportable(
                $0.url, builtInURLs: builtInURLs, canonicalize: FilterListLoader.canonicalFilterURLString)
        }
    }

    private static func builtInMap<V>(_ filters: [FilterList], _ transform: (FilterList) -> V?) -> [String: V] {
        Dictionary(
            filters.filter { !$0.isCustom }.compactMap { list in transform(list).map { (filterOrderKey(list), $0) } },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    private static func canonicalKeyed<V>(_ map: [String: V]?) -> [String: V]? {
        map.map { Dictionary($0.map { (FilterListLoader.canonicalFilterURLString($0.key), $0.value) }, uniquingKeysWith: { _, latest in latest }) }
    }

    private static func filterOrderKey(_ filter: FilterList) -> String {
        FilterListLoader.canonicalFilterURLString(filter.url.absoluteString)
    }

    private var orderableUserScripts: [UserScript] {
        userScriptManager.userScripts.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Display order is local unless the remote has one and this device has not reordered since the baseline.
    /// Compares against the blobs from sync start at write time, so a reorder made during the awaits survives.
    private func applyRemoteDisplayOrders(_ payload: SyncPayload, filters: Data, scripts: Data) {
        ListDisplayOrder.adopt(
            payload.filters.order, to: orderableFilters, key: ListDisplayOrder.filtersKey,
            baseline: filters, itemKey: Self.filterOrderKey)
        ListDisplayOrder.adopt(
            payload.userScripts.order, to: orderableUserScripts, key: ListDisplayOrder.scriptsKey,
            baseline: scripts, itemKey: CloudSyncUserScriptEnabledStatePolicy.key(for:))
    }

    /// Uploads and conflict retries: a device that has not reordered since the last agreement adopts the
    /// server's order (including the [] reset) rather than exporting nil over it.
    private func adoptServerDisplayOrders(_ payload: SyncPayload) {
        isApplyingRemoteChanges = true
        applyRemoteDisplayOrders(
            payload, filters: ListDisplayOrder.synced(ListDisplayOrder.filtersKey),
            scripts: ListDisplayOrder.synced(ListDisplayOrder.scriptsKey))
        isApplyingRemoteChanges = false
    }

    private func markDisplayOrdersSynced(_ payload: SyncPayload) {
        ListDisplayOrder.markSynced(
            payload.filters.order, items: orderableFilters, key: ListDisplayOrder.filtersKey, itemKey: Self.filterOrderKey)
        ListDisplayOrder.markSynced(
            payload.userScripts.order, items: orderableUserScripts, key: ListDisplayOrder.scriptsKey,
            itemKey: CloudSyncUserScriptEnabledStatePolicy.key(for:))
    }

    private var orderableFilters: [FilterList] {
        FilterListPresentation.ordered(currentFilterLists(), order: ListDisplayOrder.cleared)
    }

    private func applyRemoteUserScriptState(
        _ script: UserScript,
        isEnabled: Bool,
        updatesAutomatically: Bool,
        autoUpdateOptIn: Bool = false,
        category: String?,
        name: String? = nil,
        description: String? = nil,
        author: String? = nil,
        homepage: String? = nil,
        applyAuthorAndHomepage: Bool = false,
        localMutationRevisionAtStart: UInt64
    ) async {
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart,
              let current = userScriptManager.userScripts.first(where: { $0.id == script.id }) else { return }
        let targetName = name ?? current.name
        let targetDescription = description ?? current.description
        let targetAuthor = applyAuthorAndHomepage ? (author ?? current.author) : current.metadataAuthorOverride
        let targetHomepage = applyAuthorAndHomepage ? (homepage ?? current.homepage) : current.metadataHomepageOverride
        if (name != nil || description != nil || applyAuthorAndHomepage),
           current.name != targetName || current.description != targetDescription
            || (applyAuthorAndHomepage && (current.author != targetAuthor || current.homepage != targetHomepage)) {
            await userScriptManager.setUserScriptMetadataOverrides(
                for: script.id,
                name: targetName,
                description: targetDescription,
                author: targetAuthor,
                homepage: targetHomepage,
                origin: .remoteSync
            )
            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return }
        }
        let targetEnabled = syncUserScriptEnabledStates ? isEnabled : current.isEnabled
        if current.isEnabled != targetEnabled {
            await userScriptManager.setUserScript(script, isEnabled: targetEnabled, origin: .remoteSync)
            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return }
        }
        let targetOptIn = updatesAutomatically && autoUpdateOptIn
        if current.updatesAutomatically != updatesAutomatically || current.autoUpdateOptIn != targetOptIn {
            await userScriptManager.setUserScript(
                script,
                updatesAutomatically: updatesAutomatically,
                autoUpdateOptIn: targetOptIn,
                origin: .remoteSync
            )
            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return }
        }
        if let category, let resolvedCategory = FilterListCategory(rawValue: category), current.category != resolvedCategory {
            await userScriptManager.setUserScript(script, category: resolvedCategory, origin: .remoteSync)
        }
    }

    private static func mergeThreeWay<T: Equatable>(local: T, baseline: T?, remote: T) -> T {
        guard let baseline else { return remote }
        return local == baseline ? remote : local
    }

    private static func mergeSiteAccess(
        local: UserScriptSiteAccess,
        baseline: UserScriptSiteAccess?,
        remote: UserScriptSiteAccess,
        hasBaselineRecord: Bool
    ) -> UserScriptSiteAccess {
        guard hasBaselineRecord else { return remote }
        guard let baseline else { return local.onlySelectedSites ? local : remote }
        if local == baseline { return remote }
        if remote == baseline { return local }
        if local.onlySelectedSites && remote.onlySelectedSites {
            return UserScriptSiteAccess(
                onlySelectedSites: true,
                hosts: CloudSyncMerge.strings(local: local.hosts, baseline: baseline.hosts, remote: remote.hosts)
            )
        }
        return local
    }

    /// Upgrades identity-less pre-3.0 local scripts to a matching remote record's stable
    /// `localImportIdentity` when name and source match, migrating any device-local enabled state.
    private func adoptRemoteLocalImportIdentities(from remoteLocalScripts: [CloudSyncLocalUserScript]) async {
        let currentLocal = await userScriptManager.cloudSyncLocalUserScripts()
        let contentByID = Dictionary(uniqueKeysWithValues: currentLocal.map { ($0.id, $0.content) })
        var sharedStates = loadSharedUserScriptEnabledStates()
        var sharedChanged = false

        for index in userScriptManager.userScripts.indices {
            let script = userScriptManager.userScripts[index]
            guard script.isLocal,
                  CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity) == nil else { continue }
            let localName = CloudSyncLocalUserScriptReconciler.normalizedName(script.name)
            let localContent = contentByID[script.id] ?? script.content
            guard let remoteIdentity = remoteLocalScripts.first(where: { remote in
                CloudSyncLocalUserScriptReconciler.normalizedName(remote.name) == localName
                    && remote.content == localContent
                    && CloudSyncLocalUserScriptReconciler.normalizedIdentity(remote.localImportIdentity) != nil
            }).flatMap({ CloudSyncLocalUserScriptReconciler.normalizedIdentity($0.localImportIdentity) }) else { continue }

            userScriptManager.userScripts[index].localImportIdentity = remoteIdentity
            await dataManager.updateUserScript(userScriptManager.userScripts[index])

            let oldKey = CloudSyncUserScriptEnabledStatePolicy.localKey(identity: nil, name: script.name)
            let newKey = CloudSyncUserScriptEnabledStatePolicy.localKey(identity: remoteIdentity, name: script.name)
            if let saved = sharedStates.removeValue(forKey: oldKey), sharedStates[newKey] == nil {
                sharedStates[newKey] = saved
                sharedChanged = true
            }
        }
        if sharedChanged { saveSharedUserScriptEnabledStates(sharedStates) }
    }

    private func deletedIdentityNamesForLegacyMatch(
        baselineLocal: [CloudSyncLocalUserScript],
        deletedIdentities: Set<String>
    ) -> Set<String> {
        let survivingNames = Set(userScriptManager.userScripts.filter(\.isLocal).map {
            CloudSyncLocalUserScriptReconciler.normalizedName($0.name)
        })
        return Set(baselineLocal.compactMap { script -> String? in
            guard let id = CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity),
                  deletedIdentities.contains(id) else { return nil }
            let name = CloudSyncLocalUserScriptReconciler.normalizedName(script.name)
            return (!name.isEmpty && !survivingNames.contains(name)) ? name : nil
        })
    }

    private func removeTombstonedRemoteScripts(_ urlsToDelete: Set<String>, protectedAdditions: Set<String>) async {
        guard !urlsToDelete.isEmpty else { return }
        let scriptsToDelete = userScriptManager.userScripts.filter { script in
            guard !script.isLocal, let urlString = script.url?.absoluteString else { return false }
            let norm = CloudSyncRemoteUserScriptReconciler.normalizedURL(urlString)
            return urlsToDelete.contains(norm) && !protectedAdditions.contains(norm)
        }
        var staleAdditions = pendingRemoteScriptAdditions()
        var additionsChanged = false
        for script in scriptsToDelete {
            guard let urlString = script.url?.absoluteString else { continue }
            let norm = CloudSyncRemoteUserScriptReconciler.normalizedURL(urlString)
            // Skip only if a brand-new local re-add arrived during this sync, not on unrelated script toggles.
            if let liveToken = pendingRemoteScriptAdditions()[norm], staleAdditions[norm] != liveToken { continue }
            await userScriptManager.removeUserScript(script, origin: .remoteSync)
            if staleAdditions.removeValue(forKey: norm) != nil { additionsChanged = true }
        }
        if additionsChanged { defaults.set(staleAdditions, forKey: Keys.pendingRemoteScriptAdditions) }
    }

    private func importMissingRemoteScripts(
        _ missingRemoteScripts: [SyncPayload.RemoteUserScript],
        localMutationRevisionAtStart: UInt64,
        remoteHasAutoUpdateOptIn: Bool
    ) async {
        guard !missingRemoteScripts.isEmpty else { return }
        struct RemoteImport: Sendable {
            let url: URL
            let syncedState: UserScriptSyncedState
        }
        let imports: [RemoteImport] = missingRemoteScripts.compactMap { remote in
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { return nil }
            let syncedState = UserScriptSyncedState(
                isEnabled: syncUserScriptEnabledStates ? remote.isEnabled : true,
                disabledHosts: Self.normalizedDisabledHosts(remote.disabledHosts ?? []),
                siteAccess: remote.siteAccess ?? UserScriptSiteAccess()
            )
            return RemoteImport(url: url, syncedState: syncedState)
        }
        let manager = userScriptManager
        await boundedConcurrentForEach(imports, operation: { item in
            guard await manager.currentLocalSyncMutationRevision() == localMutationRevisionAtStart else { return }
            await manager.addUserScript(from: item.url, origin: .remoteSync, syncedState: item.syncedState)
        }, onResult: { _ in })

        for remote in missingRemoteScripts {
            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { break }
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { continue }
            if let added = userScriptManager.userScripts.first(where: { $0.url == url }) {
                await applyRemoteUserScriptState(
                    added,
                    isEnabled: remote.isEnabled && added.isEnabled,
                    updatesAutomatically: remote.resolvedUpdatesAutomatically,
                    autoUpdateOptIn: remoteHasAutoUpdateOptIn ? remote.resolvedAutoUpdateOptIn : added.autoUpdateOptIn,
                    category: remote.category,
                    name: remote.name,
                    description: remote.description,
                    localMutationRevisionAtStart: localMutationRevisionAtStart
                )
            }
        }
    }

    private func applyRemoteUserScripts(
        _ scripts: SyncPayload.UserScripts,
        baselineScripts: SyncPayload.UserScripts,
        disabledHostsBaseline: [String: [String]],
        allowedHostsBaseline: [String: [String]],
        localMutationRevisionAtStart: UInt64,
        remoteUpdatedAt: TimeInterval,
        isLegacyRemotePayload: Bool,
        hasSyncBase: Bool,
        remoteHasAutoUpdateOptIn: Bool
    ) async -> (keptUnsyncedLocalScripts: Bool, skippedApply: Bool, failedLocalImportError: Error?) {
        let remoteDeletedURLs = Set(scripts.deletedRemoteURLs ?? [])
        let normalizedRemoteDeletedURLs = normalizedSet(from: Array(remoteDeletedURLs), normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL)
        let defaultRemoteScriptURLs = Set(userScriptManager.userScripts.compactMap { script -> String? in
            guard !script.isLocal, userScriptManager.isDefaultUserScript(script),
                  let url = script.url?.absoluteString else { return nil }
            let norm = CloudSyncRemoteUserScriptReconciler.normalizedURL(url)
            return norm.isEmpty ? nil : norm
        })
        // A non-default script listed in both `remote` and `deletedRemoteURLs` is an unremoved
        // leftover on the sender, not a live re-add.
        let remoteRemoteScriptURLs = Set(scripts.remote.compactMap { remote -> String? in
            let norm = CloudSyncRemoteUserScriptReconciler.normalizedURL(remote.url)
            guard !norm.isEmpty else { return nil }
            return (normalizedRemoteDeletedURLs.contains(norm) && !defaultRemoteScriptURLs.contains(norm)) ? nil : norm
        })
        let localRemoteScriptURLs = currentLocalRemoteUserScriptURLs()
        let locallyAddedURLs = CloudSyncRemoteUserScriptReconciler.activeLocallyAddedURLs(
            pendingAdditions: pendingRemoteScriptAdditions(),
            remoteDeletedTimes: scripts.deletedRemoteURLTimes,
            remoteUpdatedAt: remoteUpdatedAt,
            hasSyncBase: hasSyncBase
        )
        let localDeletionsSinceSnapshot = deletedRemoteUserScriptURLSet().subtracting(
            normalizedSet(from: baselineScripts.deletedRemoteURLs ?? [], normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL)
        )

        let deletedRemoteURLsToClear = CloudSyncRemoteUserScriptReconciler.deletedURLsToClearDuringReconciliation(
            existingDeletedURLs: deletedRemoteUserScriptURLSet(),
            remoteRemoteScriptURLs: remoteRemoteScriptURLs,
            localRemoteScriptURLs: localRemoteScriptURLs,
            locallyAddedURLs: locallyAddedURLs
        )
        if !deletedRemoteURLsToClear.isEmpty {
            clearDeletedRemoteUserScriptURLs(deletedRemoteURLsToClear.subtracting(localDeletionsSinceSnapshot))
        }

        let remoteDeletedURLsToMerge = CloudSyncRemoteUserScriptReconciler.deletedURLsToMergeDuringRemoteApply(
            remoteDeletedURLs: remoteDeletedURLs,
            remoteRemoteScriptURLs: remoteRemoteScriptURLs,
            localRemoteScriptURLs: localRemoteScriptURLs,
            locallyAddedURLs: locallyAddedURLs
        )
        if !remoteDeletedURLsToMerge.isEmpty {
            mergeDeletedRemoteUserScriptURLs(remoteDeletedURLsToMerge, timestamps: scripts.deletedRemoteURLTimes ?? [:])
        }
        var remoteURLsToDelete = deletedRemoteUserScriptURLSet()
        // After tombstone expiry (>90d), remove non-default URL scripts present in a real sync base
        // that are absent from iCloud and not re-added locally.
        if hasSyncBase && !isLegacyRemotePayload {
            let baselineRemoteURLs = normalizedSet(from: baselineScripts.remote.map(\.url), normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL)
            for url in baselineRemoteURLs where !remoteRemoteScriptURLs.contains(url) && !defaultRemoteScriptURLs.contains(url) && !locallyAddedURLs.contains(url) {
                remoteURLsToDelete.insert(url)
            }
        }
        await removeTombstonedRemoteScripts(remoteURLsToDelete, protectedAdditions: locallyAddedURLs)
        let deletedRemoteURLs = deletedRemoteUserScriptURLSet()

        let remoteLocalScripts = scripts.local
        await adoptRemoteLocalImportIdentities(from: remoteLocalScripts)
        let remoteDeletedLocalNames = Set(scripts.deletedLocalNames ?? [])
        let remoteDeletedLocalIdentities = Set(scripts.deletedLocalIdentities ?? [])
        let currentLocalScripts = await userScriptManager.cloudSyncLocalUserScripts()
        let currentLocalContentByID = Dictionary(uniqueKeysWithValues: currentLocalScripts.map { ($0.id, $0.content) })
        let localNames = currentLocalScripts.map(\.name)
        let currentLocalModels = currentLocalScripts.map(CloudSyncLocalUserScript.init)
        let localDeletedNamesSinceBase = deletedLocalUserScriptNameSet().subtracting(
            normalizedSet(from: baselineScripts.deletedLocalNames ?? [], normalize: CloudSyncLocalUserScriptReconciler.normalizedName)
        )
        let localDeletedIdentitiesSinceBase = deletedLocalUserScriptIdentitySet().subtracting(
            normalizedSet(from: baselineScripts.deletedLocalIdentities ?? [], normalize: Self.normScriptIdentity)
        )

        let deletedLocalNamesToClear = CloudSyncLocalUserScriptReconciler.deletedNamesToClearDuringReconciliation(
            existingDeletedNames: deletedLocalUserScriptNameSet(),
            remoteLocalScripts: remoteLocalScripts,
            localNames: localNames,
            remoteDeletedNames: remoteDeletedLocalNames
        ).subtracting(localDeletedNamesSinceBase)
        if !deletedLocalNamesToClear.isEmpty { clearDeletedLocalUserScriptNames(deletedLocalNamesToClear) }

        let deletedLocalIdentitiesToClear = CloudSyncLocalUserScriptReconciler.deletedIdentitiesToClearDuringReconciliation(
            existingDeletedIdentities: deletedLocalUserScriptIdentitySet(),
            remoteLocalScripts: remoteLocalScripts,
            localScripts: currentLocalModels,
            remoteDeletedIdentities: remoteDeletedLocalIdentities
        ).subtracting(localDeletedIdentitiesSinceBase)
        if !deletedLocalIdentitiesToClear.isEmpty { clearDeletedLocalUserScriptIdentities(deletedLocalIdentitiesToClear) }

        let remoteDeletedLocalNamesToMerge = CloudSyncLocalUserScriptReconciler.deletedNamesToMergeDuringRemoteApply(
            remoteDeletedNames: remoteDeletedLocalNames, remoteLocalScripts: remoteLocalScripts, localNames: localNames
        )
        if !remoteDeletedLocalNamesToMerge.isEmpty { mergeDeletedLocalUserScriptNames(remoteDeletedLocalNamesToMerge) }

        let remoteDeletedLocalIdentitiesToMerge = CloudSyncLocalUserScriptReconciler.deletedIdentitiesToMergeDuringRemoteApply(
            remoteDeletedIdentities: remoteDeletedLocalIdentities, remoteLocalScripts: remoteLocalScripts, localScripts: currentLocalModels
        )
        if !remoteDeletedLocalIdentitiesToMerge.isEmpty { mergeDeletedLocalUserScriptIdentities(remoteDeletedLocalIdentitiesToMerge) }

        let baselineRemoteByURL = Dictionary(
            baselineScripts.remote.compactMap { entry -> (String, SyncPayload.RemoteUserScript)? in
                let norm = CloudSyncRemoteUserScriptReconciler.normalizedURL(entry.url)
                return norm.isEmpty ? nil : (norm, entry)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        let desiredRemoteScripts = scripts.remote.filter { remote in
            let normalizedURL = CloudSyncRemoteUserScriptReconciler.normalizedURL(remote.url)
            guard !normalizedURL.isEmpty, !deletedRemoteURLs.contains(normalizedURL) else { return false }
            return CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) != nil
        }

        for remote in desiredRemoteScripts {
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { continue }
            if let existing = userScriptManager.userScripts.first(where: { $0.url == url }) {
                let normURL = CloudSyncRemoteUserScriptReconciler.normalizedURL(remote.url)
                let base = baselineRemoteByURL[normURL]
                let desiredEnabled = Self.mergeThreeWay(local: existing.isEnabled, baseline: base?.isEnabled, remote: remote.isEnabled)
                let desiredAuto = Self.mergeThreeWay(local: existing.updatesAutomatically, baseline: base?.resolvedUpdatesAutomatically, remote: remote.resolvedUpdatesAutomatically)
                let desiredOptIn = remoteHasAutoUpdateOptIn
                    ? Self.mergeThreeWay(local: existing.autoUpdateOptIn, baseline: base?.resolvedAutoUpdateOptIn, remote: remote.resolvedAutoUpdateOptIn)
                    : existing.autoUpdateOptIn
                let desiredCategory = remote.category.map {
                    Self.mergeThreeWay(local: existing.category.rawValue, baseline: base?.category ?? existing.category.rawValue, remote: $0)
                }
                let desiredName = remote.name.flatMap { remoteName in
                    (base == nil || existing.name == (base?.name ?? existing.name)) ? remoteName : nil
                }
                let desiredDesc = remote.description.flatMap { remoteDesc in
                    (base == nil || existing.description == (base?.description ?? existing.description)) ? remoteDesc : nil
                }
                await applyRemoteUserScriptState(
                    existing,
                    isEnabled: desiredEnabled,
                    updatesAutomatically: desiredAuto,
                    autoUpdateOptIn: desiredOptIn,
                    category: desiredCategory,
                    name: desiredName,
                    description: desiredDesc,
                    localMutationRevisionAtStart: localMutationRevisionAtStart
                )
            }
        }

        let missingRemoteScripts = desiredRemoteScripts.filter { remote in
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { return false }
            guard userScriptManager.isSupportedOnCurrentOS(url: url) else { return false }
            return userScriptManager.userScripts.first(where: { $0.url == url }) == nil
        }
        await importMissingRemoteScripts(
            missingRemoteScripts,
            localMutationRevisionAtStart: localMutationRevisionAtStart,
            remoteHasAutoUpdateOptIn: remoteHasAutoUpdateOptIn
        )

        let deletedLocalNames = deletedLocalUserScriptNameSet()
        let deletedLocalIdentities = deletedLocalUserScriptIdentitySet()
        let lastSyncedNames = lastSyncedLocalUserScriptNameSet()
        let lastSyncedIdentities = lastSyncedLocalUserScriptIdentitySet()
        let localScriptsToDelete = CloudSyncLocalUserScriptReconciler.localScriptsToDeleteDuringRemoteApply(
            localScripts: currentLocalModels,
            remoteScripts: remoteLocalScripts,
            deletedNames: deletedLocalNames,
            lastSyncedNames: lastSyncedNames,
            deletedIdentities: deletedLocalIdentities,
            lastSyncedIdentities: lastSyncedIdentities
        )
        let keptUnsyncedLocalScripts = CloudSyncLocalUserScriptReconciler.localScriptsNeverSyncedToUpload(
            localScripts: currentLocalModels,
            remoteScripts: remoteLocalScripts,
            deletedNames: deletedLocalNames,
            deletedIdentities: deletedLocalIdentities,
            lastSyncedNames: lastSyncedNames,
            lastSyncedIdentities: lastSyncedIdentities
        )
        // Never delete a never-synced identity-bearing import just because another script shared its display name.
        let keptUnsyncedIdentities = Set(keptUnsyncedLocalScripts.compactMap {
            CloudSyncLocalUserScriptReconciler.normalizedIdentity($0.localImportIdentity)
        })
        if !localScriptsToDelete.isEmpty {
            for script in currentLocalScripts where Self.matchesLocalScriptDeletion(
                script, deletedNames: localScriptsToDelete, deletedIdentities: localScriptsToDelete,
                excludingIdentities: keptUnsyncedIdentities
            ) {
                guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { continue }
                await userScriptManager.removeUserScript(script, origin: .remoteSync)
            }
        }

        let deletedIdentityNames = deletedIdentityNamesForLegacyMatch(
            baselineLocal: baselineScripts.local, deletedIdentities: deletedLocalIdentities
        )
        let restorableRemoteLocalScripts = CloudSyncLocalUserScriptReconciler.remoteScriptsAllowedAfterTombstones(
            remoteLocalScripts,
            deletedNames: deletedLocalNames,
            deletedIdentities: deletedLocalIdentities,
            deletedIdentityNames: deletedIdentityNames
        )
        var failedLocalImportError: Error?
        for local in restorableRemoteLocalScripts {
            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { continue }
            let existing = userScriptManager.userScripts.first(where: {
                CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local)
            })
            let base = baselineScripts.local.first(where: {
                CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local)
            })
            let existingContent = existing.map { currentLocalContentByID[$0.id] ?? $0.content }
            let shouldUpdateContent = existing == nil || (existingContent != local.content && (base == nil || existingContent == base?.content))
            if let existing, !shouldUpdateContent {
                let desiredEnabled = Self.mergeThreeWay(local: existing.isEnabled, baseline: base?.isEnabled, remote: local.isEnabled)
                let desiredAuto = Self.mergeThreeWay(local: existing.updatesAutomatically, baseline: base?.resolvedUpdatesAutomatically, remote: local.resolvedUpdatesAutomatically)
                let desiredCategory = local.category.map {
                    Self.mergeThreeWay(local: existing.category.rawValue, baseline: base?.category ?? existing.category.rawValue, remote: $0)
                }
                let metadata = CloudSyncLocalUserScriptReconciler.metadataOverrides(existing: existing, remote: local)
                let desiredName = Self.mergeThreeWay(local: existing.name, baseline: base?.name, remote: metadata.name)
                let desiredDesc = Self.mergeThreeWay(local: existing.description, baseline: base?.description ?? existing.description, remote: metadata.description)
                await applyRemoteUserScriptState(
                    existing,
                    isEnabled: desiredEnabled,
                    updatesAutomatically: desiredAuto,
                    category: desiredCategory,
                    name: desiredName,
                    description: desiredDesc,
                    author: metadata.author,
                    homepage: metadata.homepage,
                    applyAuthorAndHomepage: true,
                    localMutationRevisionAtStart: localMutationRevisionAtStart
                )
                continue
            }

            if let importError = await importRemoteLocalUserScript(
                local, existing: existing, base: base, localMutationRevisionAtStart: localMutationRevisionAtStart
            ) {
                logger.warning("Skipping sync convergence after failed local userscript import (\(local.name, privacy: .public)): \(importError.localizedDescription, privacy: .public)")
                if failedLocalImportError == nil { failedLocalImportError = importError }
            }
        }

        var desiredDisabledHostsByScriptID: [String: [String]] = [:]
        var desiredSiteAccessByScriptID: [String: UserScriptSiteAccess] = [:]
        func mergeScriptSiteSettings(
            scriptID: String,
            remoteDisabledHosts: [String]?,
            baseDisabledHosts: [String]?,
            remoteSiteAccess: UserScriptSiteAccess?,
            baseSiteAccess: UserScriptSiteAccess?,
            hasBaseline: Bool
        ) {
            if let remoteDisabledHosts {
                let localHosts = Self.normalizedDisabledHosts(disabledHostsBaseline[scriptID] ?? [])
                let remoteHosts = Self.normalizedDisabledHosts(remoteDisabledHosts)
                let mergedHosts = hasBaseline
                    ? CloudSyncMerge.strings(local: localHosts, baseline: Self.normalizedDisabledHosts(baseDisabledHosts ?? []), remote: remoteHosts)
                    : remoteHosts
                desiredDisabledHostsByScriptID[scriptID] = mergedHosts
            }
            if let remoteSiteAccess {
                let localAccess = allowedHostsBaseline[scriptID].map { UserScriptSiteAccess(onlySelectedSites: true, hosts: $0) } ?? UserScriptSiteAccess()
                desiredSiteAccessByScriptID[scriptID] = Self.mergeSiteAccess(
                    local: localAccess, baseline: baseSiteAccess, remote: remoteSiteAccess, hasBaselineRecord: hasBaseline
                )
            }
        }
        for remote in scripts.remote {
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url),
                  let script = userScriptManager.userScripts.first(where: { $0.url == url }) else { continue }
            let base = baselineRemoteByURL[CloudSyncRemoteUserScriptReconciler.normalizedURL(remote.url)]
            mergeScriptSiteSettings(
                scriptID: script.id.uuidString,
                remoteDisabledHosts: remote.disabledHosts, baseDisabledHosts: base?.disabledHosts,
                remoteSiteAccess: remote.siteAccess, baseSiteAccess: base?.siteAccess, hasBaseline: base != nil
            )
        }
        for local in scripts.local {
            guard restorableRemoteLocalScripts.contains(where: { CloudSyncLocalUserScriptReconciler.matches(existing: local, remote: $0) }),
                  let script = userScriptManager.userScripts.first(where: { CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local) })
            else { continue }
            let base = baselineScripts.local.first(where: { CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local) })
            mergeScriptSiteSettings(
                scriptID: script.id.uuidString,
                remoteDisabledHosts: local.disabledHosts, baseDisabledHosts: base?.disabledHosts,
                remoteSiteAccess: local.siteAccess, baseSiteAccess: base?.siteAccess, hasBaseline: base != nil
            )
        }
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else {
            return (!keptUnsyncedLocalScripts.isEmpty, true, failedLocalImportError)
        }
        await dataManager.applyCloudUserScriptDisabledHosts(desired: desiredDisabledHostsByScriptID, baseline: disabledHostsBaseline)
        await dataManager.applyCloudUserScriptSiteAccess(desired: desiredSiteAccessByScriptID, baseline: allowedHostsBaseline)

        return (!keptUnsyncedLocalScripts.isEmpty, false, failedLocalImportError)
    }

    /// Cosmetic site scope and generic rules each merge against their own baseline.
    /// A missing remote value leaves the local value alone.
    private func applyRemoteCosmeticSites(_ payload: SyncPayload, current: SyncPayload.Content, baseline: SyncPayload) {
        let local = CosmeticFilteringPreference.sites()
        var selected = local.selectedSites
        var excluded = local.excludedSites
        var onlySelected = local.onlySelectedSites
        var generic = local.includesGeneric
        if let remote = payload.cosmeticFilteringSites,
           current.cosmeticFilteringSites == baseline.cosmeticFilteringSites {
            selected = remote.selectedSites
            excluded = remote.excludedSites
            onlySelected = remote.onlySelectedSites
        }
        if let remoteGeneric = payload.genericCosmeticFilteringEnabled,
           current.genericCosmeticFilteringEnabled == baseline.genericCosmeticFilteringEnabled {
            generic = remoteGeneric
        }
        var merged = CosmeticFilteringPreference.Sites(
            selectedSites: selected, excludedSites: excluded, includesGeneric: generic
        )
        merged.onlySelectedSites = onlySelected
        CosmeticFilteringPreference.setSites(merged)
    }

    private func applyRemoteZapperRules(
        _ zapperRules: [String: [String]],
        disabledDomains: [String]?,
        disabledDomainsAtStart: Set<String> = []
    ) async {
        var normalizedRemoteRules = Self.normalizedZapperRules(zapperRules)
        // A host disabled with no selectors is in the disabled list only. It still exists
        // remotely, so it must neither be deleted nor skipped when the flag is applied.
        let disabledDomainSet = Set(Self.normalizedDisabledHosts(disabledDomains ?? []))
        for host in disabledDomainSet where normalizedRemoteRules[host] == nil {
            normalizedRemoteRules[host] = []
        }
        let currentDomains = Set(dataManager.getZapperDomains())
        let remoteDomains = Set(normalizedRemoteRules.keys)

        var disabledByHost: [String: Bool]? = nil
        if disabledDomains != nil {
            // Include hosts disabled at sync start so a rule-less host re-enabled by the merge
            // receives an explicit `false` without overwriting a switch flipped mid-apply.
            let hostsToUpdate = remoteDomains.union(currentDomains.intersection(disabledDomainsAtStart))
            disabledByHost = Dictionary(
                uniqueKeysWithValues: hostsToUpdate.map { ($0, disabledDomainSet.contains($0)) }
            )
        }
        await dataManager.applyZapperRulesBatch(
            hostsToDelete: currentDomains.subtracting(remoteDomains).sorted(),
            rulesByHost: normalizedRemoteRules,
            disabledByHost: disabledByHost
        )

        await ZapperRuleManager.shared.refreshNow()
    }

    // A pre-download snapshot protects edits made during a fetch. Only a previously
    // shared value can establish that a missing rule or disabled toggle is a deletion.
    private func mergePrivacySettings(_ remote: SyncPayload, base: SyncPayload?) async -> (redirects: Bool, gpc: Bool) {
        let local = RegexRedirectPreference.rules()
        let redirectBaseline: [RegexRedirectPreference.Rule]? = needsRegexRedirectMerge
            ? CloudSyncRegexRedirectPolicy.rejoinBaseline(
                savedBaseline: loadCodable(forKey: Keys.regexRedirectOptOutBaseline),
                local: local
            )
            : base?.regexRedirectRules
        let merged = CloudSyncRegexRedirectReconciler.merge(
            local: local, baseline: redirectBaseline,
            remote: syncRegexRedirects ? remote.regexRedirectRules : nil)
        if merged != local { RegexRedirectPreference.setRules(merged) }
        if syncRegexRedirects && needsRegexRedirectMerge {
            setNeedsRegexRedirectMerge(false)
            defaults.removeObject(forKey: Keys.regexRedirectOptOutBaseline)
        }

        let enabled = dataManager.isGlobalPrivacyControlEnabled
        let gpc = CloudSyncPrivacyPolicy.mergeGPC(
            local: enabled, baseline: base?.globalPrivacyControlEnabled, remote: remote.globalPrivacyControlEnabled)
        if gpc != enabled { await dataManager.setGlobalPrivacyControlEnabled(gpc) }
        return (merged != local, gpc != enabled)
    }

    private func reconcileMissingDefinitionsIfNeeded(from remotePayload: SyncPayload) async throws {
        refreshSharedUserScriptEnabledStates(from: remotePayload)
        refreshSharedRegexRedirectRules(from: remotePayload)
        let base = await loadSyncBaseAsync()
        let privacy = await mergePrivacySettings(remotePayload, base: base)
        if privacy.redirects { await filterManager?.refreshDNRRules() }

        let filterSelectionRevisionAtStart = filterManager?.selectionMutationRevision ?? 0
        let userScriptMutationRevisionAtStart = userScriptManager.localMutationRevision
        defer { adoptServerDisplayOrders(remotePayload) }

        let localCustomURLs = currentLocalCustomURLs()
        let remoteCustomURLs = Set(remotePayload.filters.customLists.map(\.url))
        clearDeletedCustomListURLs(CloudSyncCustomFilterReconciler.deletedURLsToClearDuringReconciliation(
            existingDeletedURLMarkers: loadDeletedCustomURLMarkers(), remoteCustomURLs: remoteCustomURLs,
            localCustomURLs: localCustomURLs, remoteUpdatedAt: remotePayload.updatedAt))
        mergeDeletedCustomListURLs(CloudSyncCustomFilterReconciler.deletedURLsToMergeDuringUploadReconciliation(
            remoteDeletedURLs: Set(remotePayload.filters.deletedCustomURLs ?? []), localCustomURLs: localCustomURLs.union(remoteCustomURLs)))

        await adoptRemoteLocalImportIdentities(from: remotePayload.userScripts.local)
        let remoteDeletedLocalNames = Set(remotePayload.userScripts.deletedLocalNames ?? [])
        let remoteDeletedLocalIdentities = Set(remotePayload.userScripts.deletedLocalIdentities ?? [])
        let localScripts = (await userScriptManager.cloudSyncLocalUserScripts()).map(CloudSyncLocalUserScript.init)
        let localNames = localScripts.map(\.name)
        clearDeletedLocalUserScriptNames(CloudSyncLocalUserScriptReconciler.deletedNamesToClearDuringUploadReconciliation(
            existingDeletedNames: deletedLocalUserScriptNameSet(), localNames: localNames))
        clearDeletedLocalUserScriptIdentities(CloudSyncLocalUserScriptReconciler.deletedIdentitiesToClearDuringUploadReconciliation(
            existingDeletedIdentities: deletedLocalUserScriptIdentitySet(), localScripts: localScripts))
        mergeDeletedLocalUserScriptNames(CloudSyncLocalUserScriptReconciler.deletedNamesToMergeDuringUploadReconciliation(
            remoteDeletedNames: remoteDeletedLocalNames, localNames: localNames))
        mergeDeletedLocalUserScriptIdentities(CloudSyncLocalUserScriptReconciler.deletedIdentitiesToMergeDuringUploadReconciliation(
            remoteDeletedIdentities: remoteDeletedLocalIdentities, localScripts: localScripts))

        let deletedCustomURLs = deletedCustomURLSet()
        if !deletedCustomURLs.isEmpty {
            let storage = CloudSyncFilterStorageAdapter(filterManager: filterManager, dataManager: dataManager)
            var filterLists = storage.filterLists
            if Self.removeTombstonedCustomLists(deletedCustomURLs, snapshotCustomURLs: localCustomURLs, from: &filterLists) {
                await storage.commit(filterLists, nonSelectionChanged: true)
            }
        }

        let deletedLocalNames = deletedLocalUserScriptNameSet()
        let deletedLocalIdentities = deletedLocalUserScriptIdentitySet()
        if !deletedLocalNames.isEmpty || !deletedLocalIdentities.isEmpty {
            for script in userScriptManager.userScripts where Self.matchesLocalScriptDeletion(
                script, deletedNames: deletedLocalNames, deletedIdentities: deletedLocalIdentities
            ) {
                guard userScriptManager.localMutationRevision == userScriptMutationRevisionAtStart else { break }
                await userScriptManager.removeUserScript(script, origin: .remoteSync)
            }
        }

        let missingCustoms = importableCustomLists(remotePayload.filters.customLists, builtIns: currentFilterLists()).filter {
            !deletedCustomURLs.contains($0.url) && !localCustomURLs.contains($0.url)
        }

        let localRemoteScriptURLs = currentLocalRemoteUserScriptURLs()
        let locallyAddedURLs = CloudSyncRemoteUserScriptReconciler.activeLocallyAddedURLs(
            pendingAdditions: pendingRemoteScriptAdditions(),
            remoteDeletedTimes: remotePayload.userScripts.deletedRemoteURLTimes,
            remoteUpdatedAt: remotePayload.updatedAt,
            hasSyncBase: base != nil
        )
        let remoteDeletedRemoteURLs = Set(remotePayload.userScripts.deletedRemoteURLs ?? [])
        clearDeletedRemoteUserScriptURLs(CloudSyncRemoteUserScriptReconciler.deletedURLsToClearDuringUploadReconciliation(
            existingDeletedURLs: deletedRemoteUserScriptURLSet(), localRemoteScriptURLs: localRemoteScriptURLs, locallyAddedURLs: locallyAddedURLs))
        mergeDeletedRemoteUserScriptURLs(CloudSyncRemoteUserScriptReconciler.deletedURLsToMergeDuringUploadReconciliation(
            remoteDeletedURLs: remoteDeletedRemoteURLs, localRemoteScriptURLs: localRemoteScriptURLs, locallyAddedURLs: locallyAddedURLs),
            timestamps: remotePayload.userScripts.deletedRemoteURLTimes ?? [:])

        let deletedRemoteURLs = deletedRemoteUserScriptURLSet()
        await removeTombstonedRemoteScripts(deletedRemoteURLs, protectedAdditions: locallyAddedURLs)

        let missingRemoteScripts = remotePayload.userScripts.remote.filter { remote in
            let normalizedURL = CloudSyncRemoteUserScriptReconciler.normalizedURL(remote.url)
            guard !normalizedURL.isEmpty,
                  !deletedRemoteURLs.contains(normalizedURL),
                  !localRemoteScriptURLs.contains(normalizedURL),
                  let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url)
            else { return false }
            return userScriptManager.isSupportedOnCurrentOS(url: url)
        }

        let currentLocalScripts = (await userScriptManager.cloudSyncLocalUserScripts()).map(CloudSyncLocalUserScript.init)
        let missingLocalScripts = CloudSyncLocalUserScriptReconciler.missingRemoteScriptsToRestore(
            remoteScripts: remotePayload.userScripts.local,
            localScripts: currentLocalScripts,
            deletedNames: deletedLocalNames,
            deletedIdentities: deletedLocalIdentities,
            deletedIdentityNames: deletedIdentityNamesForLegacyMatch(
                baselineLocal: base?.userScripts.local ?? [], deletedIdentities: deletedLocalIdentities
            )
        )
        guard !missingCustoms.isEmpty || !missingRemoteScripts.isEmpty || !missingLocalScripts.isEmpty else { return }

        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }

        if !missingCustoms.isEmpty {
            let storage = CloudSyncFilterStorageAdapter(filterManager: filterManager, dataManager: dataManager)
            var filterLists = storage.filterLists
            let mayApplyRemoteSelection = storage.selectionMutationRevision.map { $0 == filterSelectionRevisionAtStart } ?? true
            var existingCustomURLs = Set(filterLists.filter(\.isCustom).map { $0.url.absoluteString })
            var changed = false
            for remoteCustom in missingCustoms where !existingCustomURLs.contains(remoteCustom.url) {
                guard let url = URL(string: remoteCustom.url), url.scheme != "wblock-invalid-filter" else { continue }
                if let inlineID = Self.inlineUserListID(from: remoteCustom.url) {
                    guard let content = remoteCustom.content else { continue }
                    Self.writeInlineUserListContent(id: inlineID, content: content)
                }
                filterLists.append(remoteCustom.makeFilterList(
                    url: url,
                    isSelected: mayApplyRemoteSelection ? remoteCustom.isSelected : false,
                    updatesAutomatically: remoteCustom.resolvedUpdatesAutomatically,
                    autoUpdateOptIn: remoteCustom.resolvedAutoUpdateOptIn
                ))
                existingCustomURLs.insert(remoteCustom.url)
                changed = true
            }
            if changed { await storage.commit(filterLists, nonSelectionChanged: true) }
        }

        await importMissingRemoteScripts(
            missingRemoteScripts,
            localMutationRevisionAtStart: userScriptMutationRevisionAtStart,
            remoteHasAutoUpdateOptIn: remotePayload.settings.autoUpdateUserScriptsDisabled != nil
        )

        for local in missingLocalScripts {
            guard userScriptManager.localMutationRevision == userScriptMutationRevisionAtStart else { break }
            if let importError = await importRemoteLocalUserScript(
                local, localMutationRevisionAtStart: userScriptMutationRevisionAtStart
            ) {
                throw importError
            }
        }
    }

    // MARK: - Payload construction

    private func buildPayloadRefreshingSnapshot() async throws -> SyncPayload {
        let content = try await buildPayloadContent()
        let contentHash = await Task.detached(priority: .utility) { () -> String in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(content) else { return "" }
            return DigestSupport.sha256Hex(data)
        }.value

        if !contentHash.isEmpty, contentHash != defaults.string(forKey: Keys.lastLocalHash) {
            defaults.set(contentHash, forKey: Keys.lastLocalHash)
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastLocalUpdatedAt)
        }
        if defaults.double(forKey: Keys.lastLocalUpdatedAt) <= 0 {
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastLocalUpdatedAt)
        }

        let updatedAt = defaults.double(forKey: Keys.lastLocalUpdatedAt)
        return SyncPayload(
            schemaVersion: CloudSyncSchemaPolicy.currentSchemaVersion,
            writerGeneration: 4,
            updatedAt: max(0, updatedAt),
            contentHash: contentHash,
            settings: content.settings,
            filters: content.filters,
            userScripts: content.userScripts,
            whitelistDomains: content.whitelistDomains,
            filterDisabledDomains: content.filterDisabledDomains,
            noAutoplayEnabled: content.noAutoplayEnabled,
            noAutoplayAllowedSites: content.noAutoplayAllowedSites,
            globalPrivacyControlEnabled: content.globalPrivacyControlEnabled,
            zapperRules: content.zapperRules,
            zapperDisabledDomains: content.zapperDisabledDomains,
            noAutoplayBlockedSites: content.noAutoplayBlockedSites,
            userScriptsDisabledSites: content.userScriptsDisabledSites,
            cosmeticFilteringSites: content.cosmeticFilteringSites,
            genericCosmeticFilteringEnabled: content.genericCosmeticFilteringEnabled,
            regexRedirectRules: content.regexRedirectRules
        )
    }

    private func pendingHandoverDeferredCanonicalURLs(in filterLists: [FilterList]) -> Set<String> {
        guard let filterManager else { return [] }
        let pending = filterManager.adGuardHandoverPending
        guard !pending.isEmpty else { return [] }
        let catalogURLs = Set(FilterListLoader().getDefaultFilterLists().map(\.url))
        let candidates = FilterListLoader.adGuardHandoverCandidates(
            filterLists,
            pending: pending,
            catalogURLs: catalogURLs
        )
        guard !candidates.isEmpty else { return [] }
        let targetNames = Set(candidates.flatMap { FilterListLoader.listReplacements[$0.name] ?? [] })
        var deferred: Set<String> = []
        for list in filterLists where !list.isCustom {
            if candidates.contains(where: { $0.id == list.id }) || targetNames.contains(list.name) {
                deferred.insert(FilterListLoader.canonicalFilterURLString(list.url.absoluteString))
            }
        }
        return deferred
    }

    private func hasPendingAdGuardHandover() -> Bool {
        !pendingHandoverDeferredCanonicalURLs(in: currentFilterLists()).isEmpty
    }

    private func buildPayloadContent() async throws -> SyncPayload.Content {
        // A popup can persist site choices while the app is suspended. Flush
        // local edits through the atomic disk merge before reading the snapshot.
        await dataManager.saveDataImmediately()
        await dataManager.refreshFromDiskIfModified()
        let settings = SyncPayload.Settings(
            selectedBlockingLevel: dataManager.selectedBlockingLevel,
            isBadgeCounterEnabled: dataManager.isBadgeCounterEnabled,
            autoUpdateEnabled: dataManager.autoUpdateEnabled,
            autoUpdateIntervalHours: dataManager.autoUpdateIntervalHours,
            userScriptShowEnabledOnly: dataManager.getUserScriptShowEnabledOnly(),
            excludedDefaultUserScriptURLs: dataManager.getExcludedDefaultUserScriptURLs().sorted(),
            tubeCleanerFeatures: TubeCleanerDeArrowPreference.SyncFeatures(
                from: TubeCleanerDeArrowPreference.features(),
                omitDefaultNewKeys: true
            ),
            tubeCleanerDeArrow: TubeCleanerDeArrowPreference.settings(),
            playerCleanerFeatures: PlayerCleanerPreference.features(),
            isBlockedRequestCountEnabled: dataManager.isBlockedRequestCountEnabled,
            autoUpdateFiltersDisabled: dataManager.autoUpdateFiltersDisabled,
            autoUpdateUserScriptsDisabled: dataManager.autoUpdateUserScriptsDisabled
        )

        let filterLists = currentFilterLists()
        // While an AdGuard -> uBO handover is still pending on this device, omit
        // the pending AdGuard candidates and their replacement targets from what
        // this device asserts to iCloud so pre-handover state cannot revert an
        // already-migrated 4.0 peer (or turn off AdGuard Mobile on iPhone from iPad).
        let deferredHandoverURLs = pendingHandoverDeferredCanonicalURLs(in: filterLists)
        let localBuiltInCanonicalURLs = Set(
            filterLists.filter { !$0.isCustom }
                .map { FilterListLoader.canonicalFilterURLString($0.url.absoluteString) }
        )
        var knownURLSet = Set(
            filterLists
                .filter { !$0.isCustom && !deferredHandoverURLs.contains(FilterListLoader.canonicalFilterURLString($0.url.absoluteString)) }
                .map { FilterListLoader.syncAddress($0.url.absoluteString) }
        )
        var selectedURLSet = Set(
            filterLists
                .filter { $0.isSelected && !$0.isCustom && !deferredHandoverURLs.contains(FilterListLoader.canonicalFilterURLString($0.url.absoluteString)) }
                .map { FilterListLoader.syncAddress($0.url.absoluteString) }
        )
        var automaticUpdates = Self.builtInMap(filterLists) { $0.updatesAutomatically }
        var autoUpdateOptIns = Self.builtInMap(filterLists) { $0.updatesAutomatically && $0.autoUpdateOptIn }
        var siteScopes = Self.builtInMap(filterLists) { list -> SyncPayload.SiteScope? in
            let scope = SyncPayload.SiteScope.of(list)
            return scope == .unscoped ? nil : scope
        }

        // Preserve platform-only built-ins (e.g. AdGuard Mobile Filter on macOS) and
        // any temporarily deferred pending-handover entries from the last sync base.
        let preservedFromBaseURLs = FilterListLoader.otherPlatformBuiltInURLs
            .subtracting(localBuiltInCanonicalURLs)
            .union(deferredHandoverURLs)
        if !preservedFromBaseURLs.isEmpty, let baseFilters = loadSyncBase()?.filters {
            let baseKnown = Set((baseFilters.knownURLs ?? []).map(FilterListLoader.canonicalFilterURLString))
            let baseSelected = Set(baseFilters.selectedURLs.map(FilterListLoader.canonicalFilterURLString))
            let baseAutoUpdates = Self.canonicalKeyed(baseFilters.automaticUpdates) ?? [:]
            let baseAutoUpdateOptIns = Self.canonicalKeyed(baseFilters.autoUpdateOptIns) ?? [:]
            let baseSiteScopes = Self.canonicalKeyed(baseFilters.siteScopes) ?? [:]
            for url in preservedFromBaseURLs {
                if baseKnown.contains(url) { knownURLSet.insert(FilterListLoader.syncAddress(url)) }
                if baseSelected.contains(url) { selectedURLSet.insert(FilterListLoader.syncAddress(url)) }
                if !localBuiltInCanonicalURLs.contains(url) {
                    if let enabled = baseAutoUpdates[url] { automaticUpdates[url] = enabled }
                    if let optIn = baseAutoUpdateOptIns[url] { autoUpdateOptIns[url] = optIn }
                    if let scope = baseSiteScopes[url] { siteScopes[url] = scope }
                }
            }
        }
        let knownURLs = knownURLSet.sorted()
        let selectedURLs = selectedURLSet.sorted()

        let deletedCustom = deletedCustomURLSet()
        let liveCustomLists = filterLists.filter { $0.isCustom && !deletedCustom.contains($0.url.absoluteString) }
        let inlineContents = try await Self.readInlineUserListContents(for: liveCustomLists.map { $0.url.absoluteString })
        let customLists = liveCustomLists.map { list in
            SyncPayload.CustomFilterList(
                url: list.url.absoluteString, name: list.name,
                description: list.description.isEmpty ? nil : list.description,
                category: list.category.rawValue, isSelected: list.isSelected,
                updatesAutomatically: list.updatesAutomatically,
                userProvidedName: list.hasUserProvidedName,
                userProvidedDescription: list.hasUserProvidedDescription,
                content: inlineContents[list.url.absoluteString],
                languages: list.languages.isEmpty ? nil : list.languages,
                annoyanceTopic: list.category == .annoyances ? list.annoyanceTopic : nil,
                siteScope: SyncPayload.SiteScope.of(list),
                autoUpdateOptIn: (list.updatesAutomatically && list.autoUpdateOptIn) ? true : nil
            )
        }.sorted { $0.url < $1.url }

        let deletedCustomURLs = Array(deletedCustom).sorted()

        let filters = SyncPayload.Filters(
            knownURLs: knownURLs,
            selectedURLs: selectedURLs,
            customLists: customLists,
            deletedCustomURLs: deletedCustomURLs.isEmpty ? nil : deletedCustomURLs,
            automaticUpdates: automaticUpdates,
            order: ListDisplayOrder.exportedKeys(
                FilterListPresentation.ordered(filterLists, order: ListDisplayOrder.cleared),
                order: ListDisplayOrder.saved(ListDisplayOrder.filtersKey), key: Self.filterOrderKey),
            siteScopes: siteScopes,
            autoUpdateOptIns: autoUpdateOptIns
        )

        let userScriptDisabledHosts = dataManager.getUserScriptDisabledHosts()
        let currentLocalScripts = await userScriptManager.cloudSyncLocalUserScripts()
        var sharedEnabledStates = loadSharedUserScriptEnabledStates()
        let remoteScripts = userScriptManager.userScripts
            .filter { !$0.isLocal && $0.url != nil }
            .compactMap { script -> SyncPayload.RemoteUserScript? in
                guard let url = script.url else { return nil }
                let disabledHosts = Self.normalizedDisabledHosts(
                    userScriptDisabledHosts[script.id.uuidString] ?? [])
                return SyncPayload.RemoteUserScript(
                    url: url.absoluteString,
                    isEnabled: syncUserScriptEnabledStates ? script.isEnabled : CloudSyncUserScriptEnabledStatePolicy.projectedState(
                        localValue: script.isEnabled,
                        key: CloudSyncUserScriptEnabledStatePolicy.remoteKey(url.absoluteString) ?? "remote:\(url.absoluteString)",
                        sharedValues: &sharedEnabledStates
                    ),
                    updatesAutomatically: script.updatesAutomatically,
                    category: script.category.rawValue,
                    disabledHosts: disabledHosts,
                    siteAccess: dataManager.userScriptSiteAccess(forScriptID: script.id.uuidString),
                    name: userScriptManager.isDefaultUserScript(script) ? nil : script.name,
                    description: userScriptManager.isDefaultUserScript(script) ? nil : script.description,
                    autoUpdateOptIn: (script.updatesAutomatically && script.autoUpdateOptIn) ? true : nil
                )
            }
            .sorted { $0.url < $1.url }

        let deletedLocalNamesSet = deletedLocalUserScriptNameSet()
        let deletedLocalIdentitiesSet = deletedLocalUserScriptIdentitySet()
        let filteredLocalScripts = currentLocalScripts.filter {
            $0.isLocal && !Self.matchesLocalScriptDeletion(
                $0, deletedNames: deletedLocalNamesSet, deletedIdentities: deletedLocalIdentitiesSet
            )
        }
        let localNameCounts = Dictionary(
            filteredLocalScripts.map { (CloudSyncLocalUserScriptReconciler.normalizedName($0.name), 1) },
            uniquingKeysWith: +
        )
        let localScripts = filteredLocalScripts
            .map { script in
                let disabledHosts = Self.normalizedDisabledHosts(userScriptDisabledHosts[script.id.uuidString] ?? [])
                let hasIdentity = CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity) != nil
                let normName = CloudSyncLocalUserScriptReconciler.normalizedName(script.name)
                // When a pre-3.0 script gains an import identity while enabled-state sync is off,
                // inherit its frozen `local-name:` value if no duplicate shares that name.
                let fallbackKey = (hasIdentity && localNameCounts[normName] == 1)
                    ? CloudSyncUserScriptEnabledStatePolicy.localKey(identity: nil, name: script.name)
                    : nil
                return SyncPayload.LocalUserScript(
                    name: script.name,
                    content: script.content,
                    isEnabled: syncUserScriptEnabledStates ? script.isEnabled : CloudSyncUserScriptEnabledStatePolicy.projectedState(
                        localValue: script.isEnabled,
                        key: CloudSyncUserScriptEnabledStatePolicy.localKey(identity: script.localImportIdentity, name: script.name),
                        fallbackKey: fallbackKey,
                        sharedValues: &sharedEnabledStates
                    ),
                    description: script.description,
                    updatesAutomatically: script.updatesAutomatically,
                    category: script.category.rawValue,
                    localImportIdentity: script.localImportIdentity,
                    disabledHosts: disabledHosts,
                    siteAccess: dataManager.userScriptSiteAccess(forScriptID: script.id.uuidString)
                )
            }
            .sorted { $0.name < $1.name }

        if !syncUserScriptEnabledStates { saveSharedUserScriptEnabledStates(sharedEnabledStates) }
        let deletedLocalNames = Array(deletedLocalNamesSet).sorted()
        let deletedLocalIdentities = Array(deletedLocalIdentitiesSet).sorted()
        let deletedRemoteURLMarkers = loadDeletedMarkers(forKey: Keys.deletedRemoteUserScriptURLs, normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL)
        let deletedRemoteURLs = Array(deletedRemoteURLMarkers.keys).sorted()
        let deletedRemoteURLTimes = deletedRemoteURLMarkers.isEmpty ? nil : deletedRemoteURLMarkers.mapValues { floor($0) }
        let userScripts = SyncPayload.UserScripts(
            remote: remoteScripts,
            local: localScripts,
            deletedLocalNames: deletedLocalNames.isEmpty ? nil : deletedLocalNames,
            deletedLocalIdentities: deletedLocalIdentities.isEmpty ? nil : deletedLocalIdentities,
            deletedRemoteURLs: deletedRemoteURLs.isEmpty ? nil : deletedRemoteURLs,
            deletedRemoteURLTimes: deletedRemoteURLTimes,
            order: ListDisplayOrder.exportedKeys(
                orderableUserScripts, order: ListDisplayOrder.saved(ListDisplayOrder.scriptsKey),
                key: CloudSyncUserScriptEnabledStatePolicy.key(for:))
        )

        let cosmetic = CosmeticFilteringPreference.sites()
        return SyncPayload.Content(
            settings: settings, filters: filters, userScripts: userScripts,
            whitelistDomains: dataManager.getWhitelistedDomains().sorted(),
            filterDisabledDomains: dataManager.filterDisabledSites.sorted(),
            noAutoplayEnabled: dataManager.isNoAutoplayEnabled,
            noAutoplayAllowedSites: dataManager.noAutoplayAllowedSites.sorted(),
            globalPrivacyControlEnabled: dataManager.isGlobalPrivacyControlEnabled,
            zapperRules: Self.normalizedZapperRules(Dictionary(
                uniqueKeysWithValues: dataManager.getZapperDomains().map { ($0, dataManager.getZapperRules(forHost: $0)) }
            )),
            zapperDisabledDomains: dataManager.getDisabledZapperDomains(),
            noAutoplayBlockedSites: dataManager.noAutoplayBlockedSites.sorted(),
            userScriptsDisabledSites: dataManager.userScriptsDisabledSites.sorted(),
            cosmeticFilteringSites: SyncPayload.CosmeticSites(
                selectedSites: cosmetic.selectedSites, excludedSites: cosmetic.excludedSites, onlySelectedSites: cosmetic.onlySelectedSites
            ),
            genericCosmeticFilteringEnabled: cosmetic.includesGeneric,
            regexRedirectRules: CloudSyncRegexRedirectPolicy.projectedRules(
                syncEnabled: syncRegexRedirects, local: RegexRedirectPreference.rules(), shared: loadSharedRegexRedirectRules()
            )
        )
    }

    private func currentFilterLists() -> [FilterList] { filterManager?.filterLists ?? dataManager.getFilterLists() }
    private func currentLocalCustomURLs() -> Set<String> { Set(currentFilterLists().filter(\.isCustom).map { $0.url.absoluteString }) }
    private func currentLocalRemoteUserScriptURLs() -> Set<String> {
        Set(userScriptManager.userScripts.compactMap { script in
            guard !script.isLocal, let url = script.url else { return nil }
            let normalized = CloudSyncRemoteUserScriptReconciler.normalizedURL(url.absoluteString)
            return normalized.isEmpty ? nil : normalized
        })
    }

    private static func normalizedZapperRules(_ rulesByDomain: [String: [String]]) -> [String: [String]] {
        var normalized: [String: [String]] = [:]
        for (domain, rules) in rulesByDomain {
            let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedDomain.isEmpty else { continue }
            let cleanedRules = Array(Set(rules.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
            if !cleanedRules.isEmpty { normalized[trimmedDomain] = cleanedRules }
        }
        return normalized
    }

    private static func normalizedDisabledHosts(_ hosts: [String]) -> [String] {
        Array(Set(hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })).sorted()
    }

    // MARK: - CloudKit I/O

    private func fetchRecord(desiredKeys: [CKRecord.FieldKey]? = nil) async throws -> CKRecord? {
        guard isCloudKitAvailable, let database else { throw CloudSyncError.cloudKitUnavailable }
        do {
            guard let desiredKeys else { return try await CloudSyncErrorPolicy.perform { try await database.record(for: recordID) } }
            return try await CloudSyncErrorPolicy.perform {
                try await withCheckedThrowingContinuation { continuation in
                    let operation = CKFetchRecordsOperation(recordIDs: [self.recordID])
                    operation.desiredKeys = desiredKeys
                    var fetchedRecord: CKRecord?
                    var recordError: Error?
                    operation.perRecordResultBlock = { _, result in
                        if case .success(let record) = result { fetchedRecord = record }
                        else if case .failure(let error) = result { recordError = error }
                    }
                    operation.fetchRecordsResultBlock = { result in
                        switch result {
                        case .success:
                            if let recordError { continuation.resume(throwing: recordError) }
                            else { continuation.resume(returning: fetchedRecord) }
                        case .failure(let error):
                            continuation.resume(throwing: recordError ?? error)
                        }
                    }
                    database.add(operation)
                }
            }
        } catch let error as CKError where error.code == .unknownItem { return nil }
    }

    /// Low-level save with bounded retry for transient errors only (network, quota, etc.).
    /// `.serverRecordChanged` is intentionally re-thrown so the caller can reconcile the
    /// server record's definitions before retrying, rather than silently overwriting it.
    private func saveRecord(_ record: CKRecord) async throws -> CKRecord {
        guard isCloudKitAvailable, let database else { throw CloudSyncError.cloudKitUnavailable }
        return try await CloudSyncErrorPolicy.perform { try await database.save(record) }
    }

    /// Saves the record, resolving `.serverRecordChanged` conflicts by three-way merging the
    /// server's payload against the sync base (or reconciling definitions on Start Fresh) before retrying.
    private func saveRecordWithConflictResolution(
        _ record: CKRecord,
        payload: SyncPayload,
        encodedData: Data,
        trigger: String,
        replacingRemote: Bool,
        maxConflictRetries: Int = 2
    ) async throws -> (payload: SyncPayload, encodedData: Data) {
        var tempURLs: [URL] = []
        defer { tempURLs.forEach { try? FileManager.default.removeItem(at: $0) } }

        var currentRecord = record
        var currentPayload = payload
        var currentEncodedData = encodedData
        var conflictRetries = 0

        while true {
            do {
                _ = try await saveRecord(currentRecord)
                return (currentPayload, currentEncodedData)
            } catch let ckError as CKError where ckError.code == .serverRecordChanged {
                guard conflictRetries < maxConflictRetries,
                      let serverRecord = ckError.serverRecord else {
                    throw ckError
                }
                try ensureRemoteSchemaCompatible(serverRecord)
                conflictRetries += 1
                logger.info("Server record changed; merging and retrying save (attempt \(conflictRetries, privacy: .public) of \(maxConflictRetries, privacy: .public))")
                var mutableRecord = serverRecord
                let serverPayload: SyncPayload
                do {
                    serverPayload = try await decodePayload(from: serverRecord)
                } catch let assetError as CKError where assetError.code == .assetFileNotFound && !replacingRemote {
                    // CloudKit may omit the CKAsset on the conflict error's serverRecord; fetch in full before merging.
                    guard let fetchedRecord = try await fetchRecord() else { throw assetError }
                    try ensureRemoteSchemaCompatible(fetchedRecord)
                    mutableRecord = fetchedRecord
                    serverPayload = try await decodePayload(from: fetchedRecord)
                }
                try ensureSchemaCompatible(schemaVersion: serverPayload.schemaVersion)
                if !replacingRemote {
                    let base = await loadSyncBaseAsync()
                    if base == nil || serverPayload.contentHash != base?.contentHash || needsRegexRedirectMerge {
                        setSyncPhase(.downloading)
                        try await applyRemotePayload(
                            serverPayload, trigger: "\(trigger)-SaveConflict",
                            localPayloadBaseline: base ?? currentPayload,
                            localMutationBaseline: localMutationRevisionSnapshot(),
                            adoptingLegacyPayload: base == nil && (serverPayload.writerGeneration ?? 0) < 4,
                            hasSyncBase: base != nil
                        )
                        // Abort the overwrite if the merge was incomplete (failed local import or mid-apply skip).
                        guard loadSyncBase()?.contentHash == serverPayload.contentHash else { throw ckError }
                        setSyncPhase(.uploading)
                    } else {
                        try await reconcileMissingDefinitionsIfNeeded(from: serverPayload)
                    }
                } else {
                    try await reconcileMissingDefinitionsIfNeeded(from: serverPayload)
                }
                currentPayload = try await buildPayloadRefreshingSnapshot()
                let encoded = try await applyPayloadFields(currentPayload, to: &mutableRecord)
                tempURLs.append(encoded.url)
                currentEncodedData = encoded.data
                currentRecord = mutableRecord
            }
        }
    }

    private nonisolated static func encodePayloadOffMain(_ payload: SyncPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(payload)
    }

    private func applyPayloadFields(_ payload: SyncPayload, to record: inout CKRecord) async throws -> (url: URL, data: Data) {
        let (tempURL, data) = try await Task.detached(priority: .utility) { () throws -> (URL, Data) in
            let data = try Self.encodePayloadOffMain(payload)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("wblock-sync-\(UUID().uuidString).json")
            try data.write(to: tempURL, options: .atomic)
            return (tempURL, data)
        }.value

        record["schemaVersion"] = payload.schemaVersion as CKRecordValue
        record["updatedAt"] = Date(timeIntervalSince1970: payload.updatedAt) as CKRecordValue
        record["contentHash"] = payload.contentHash as CKRecordValue
        record["payload"] = CKAsset(fileURL: tempURL)
        return (tempURL, data)
    }

    private func decodePayload(from record: CKRecord) async throws -> SyncPayload {
        guard let asset = record["payload"] as? CKAsset, let url = asset.fileURL else { throw CKError(.assetFileNotFound) }
        return try await Task.detached(priority: .utility) {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(SyncPayload.self, from: data)
        }.value
    }

    // MARK: - Status

    private func applyStatusState() {
        let nextStatus = statusState.status
        if status != nextStatus {
            let state = String(describing: nextStatus)
            Task { await ConcurrentLogManager.shared.operation("icloud-state", fields: ["state": state]) }
        }
        isSyncing = statusState.isSyncing
        status = nextStatus
        statusLine = LocalizedStrings.text(nextStatus.rawValue, comment: "iCloud sync status")
        if statusState.isActive {
            let lastSyncAt = defaults.double(forKey: Keys.lastSyncAt)
            lastSyncDate = lastSyncAt > 0 ? Date(timeIntervalSince1970: lastSyncAt) : nil
        } else {
            lastSyncDate = nil
        }
    }

    private func beginSyncCycle(phase: CloudSyncStatus) -> Bool {
        guard statusState.beginSync(phase: phase) else { return false }
        lastErrorMessage = nil
        applyStatusState()
        return true
    }

    private func setSyncPhase(_ phase: CloudSyncStatus) {
        statusState.setPhase(phase)
        applyStatusState()
    }

    private func markSyncCompleted() {
        lastErrorMessage = nil
        statusState.markUpToDate()
        applyStatusState()
    }

    private func markSyncFailed(_ error: Error) {
        setLastSyncError(error)
        statusState.markError()
        applyStatusState()
    }

    private func refreshStatusFromDefaults() {
        statusState.refreshFromDefaults(isCloudKitAvailable: isCloudKitAvailable, isEnabled: isEnabled)
        if !isCloudKitAvailable { lastErrorMessage = nil }
        applyStatusState()
    }

    private func finalizeSyncedPayload(_ payload: SyncPayload, acknowledging additions: [String: String]) {
        acknowledgeRemoteScriptAdditions(additions, syncedPayload: payload)
        markDisplayOrdersSynced(payload)
        setLastSyncedLocalUserScriptNames(localUserScriptNames(in: payload))
        setLastSyncedLocalUserScriptIdentities(localUserScriptIdentities(in: payload))
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastSyncAt)
        markSyncCompleted()
    }

    private func markUpToDate(from localPayload: SyncPayload, acknowledging additions: [String: String] = [:]) {
        saveSyncBase(localPayload)
        setNeedsRegexRedirectMerge(false)
        defaults.removeObject(forKey: Keys.regexRedirectOptOutBaseline)
        lastSyncedTriggerFingerprint = localSyncTriggerFingerprint()
        finalizeSyncedPayload(localPayload, acknowledging: additions)
    }

    // MARK: - Helpers

    private func finishSyncCycle() {
        statusState.finishSyncCycle()
        applyStatusState()

        if let syncTrigger = deferredInFlightSyncTrigger {
            deferredInFlightSyncTrigger = nil
            logger.info("Scheduling deferred sync (\(syncTrigger, privacy: .public))")
            Task { [weak self] in
                guard let self else { return }
                await self.syncNow(trigger: syncTrigger)
                // If the replayed sync was throttled away (or otherwise didn't run a full
                // cycle), it never reached its own finishSyncCycle, so drain any upload that
                // was deferred during the previous cycle here. No-op if already drained.
                if let deferred = self.uploadCoordinator.takeDeferredTrigger() {
                    self.scheduleUpload(trigger: deferred)
                }
            }
            return
        }

        guard let deferredTrigger = uploadCoordinator.takeDeferredTrigger() else { return }
        logger.info("Scheduling deferred upload (\(deferredTrigger, privacy: .public))")
        scheduleUpload(trigger: deferredTrigger)
    }

    private enum Keys {
        static let enabled = "cloudSyncEnabled"
        static let sharedUserScriptEnabledStates = "cloudSyncSharedUserScriptEnabledStates"
        static let sharedRegexRedirectRules = "cloudSyncSharedRegexRedirectRules"
        static let regexRedirectOptOutBaseline = "cloudSyncRegexRedirectOptOutBaseline"
        static let needsRegexRedirectMerge = "cloudSyncNeedsRegexRedirectMerge"
        static let pendingReplaceRemote = "cloudSyncPendingReplaceRemote"
        static let lastLocalHash = "cloudSyncLastLocalHash"
        static let lastLocalUpdatedAt = "cloudSyncLastLocalUpdatedAt"
        static let lastUploadedAt = "cloudSyncLastUploadedAt"
        static let lastDownloadedHash = "cloudSyncLastDownloadedHash"
        static let lastDownloadedAt = "cloudSyncLastDownloadedAt"
        static let lastSyncAt = "cloudSyncLastSyncAt"
        static let deletedCustomURLs = "cloudSyncDeletedCustomURLs"
        static let deletedLocalUserScriptNames = "cloudSyncDeletedLocalUserScriptNames"
        static let deletedLocalUserScriptIdentities = "cloudSyncDeletedLocalUserScriptIdentities"
        static let lastSyncedLocalUserScriptNames = "cloudSyncLastSyncedLocalUserScriptNames"
        static let lastSyncedLocalUserScriptIdentities = "cloudSyncLastSyncedLocalUserScriptIdentities"
        static let deletedRemoteUserScriptURLs = "cloudSyncDeletedRemoteUserScriptURLs"
        static let pendingRemoteScriptAdditions = "cloudSyncPendingRemoteScriptAdditions"
        static let lastAccountRecordID = "cloudSyncLastAccountRecordID"
    }

    // MARK: - Sync base

    /// The payload this device and iCloud last agreed on. It is the common ancestor that
    /// tells a local edit apart from a device that is only behind.
    private nonisolated static var syncBaseURL: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = base.appendingPathComponent("wBlock", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("cloud-sync-base.json")
    }

    private nonisolated static func readSyncBaseFromDisk() -> SyncPayload? {
        syncBaseURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(SyncPayload.self, from: $0) }
    }

    private func loadSyncBase() -> SyncPayload? {
        if hasLoadedSyncBase { return cachedSyncBase }
        cachedSyncBase = Self.readSyncBaseFromDisk()
        hasLoadedSyncBase = true
        return cachedSyncBase
    }

    private func loadSyncBaseAsync() async -> SyncPayload? {
        if hasLoadedSyncBase { return cachedSyncBase }
        cachedSyncBase = await Task.detached(priority: .utility) { Self.readSyncBaseFromDisk() }.value
        hasLoadedSyncBase = true
        return cachedSyncBase
    }

    private func updateSyncBaseCache(_ payload: SyncPayload?, preencodedData: Data?) -> (@Sendable () -> Void)? {
        hasLoadedSyncBase = true
        guard let payload, !payload.contentHash.isEmpty else {
            cachedSyncBase = nil
            lastSyncedTriggerFingerprint = nil
            return { Self.syncBaseURL.map { try? FileManager.default.removeItem(at: $0) } }
        }
        if cachedSyncBase?.contentHash == payload.contentHash, preencodedData == nil {
            cachedSyncBase = payload
            return nil
        }
        cachedSyncBase = payload
        return {
            guard let url = Self.syncBaseURL,
                  let data = preencodedData ?? (try? Self.encodePayloadOffMain(payload)) else { return }
            if (try? Data(contentsOf: url)) == data { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    private func saveSyncBase(_ payload: SyncPayload?, preencodedData: Data? = nil) {
        guard let write = updateSyncBaseCache(payload, preencodedData: preencodedData) else { return }
        Task.detached(priority: .utility) { write() }
    }

    private func saveSyncBaseAsync(_ payload: SyncPayload?, preencodedData: Data? = nil) async {
        guard let write = updateSyncBaseCache(payload, preencodedData: preencodedData) else { return }
        await Task.detached(priority: .utility) { write() }.value
    }

    private func loadSharedUserScriptEnabledStates() -> [String: Bool] {
        defaults.dictionary(forKey: Keys.sharedUserScriptEnabledStates) as? [String: Bool] ?? [:]
    }
    private func saveSharedUserScriptEnabledStates(_ states: [String: Bool]) {
        defaults.set(states, forKey: Keys.sharedUserScriptEnabledStates)
    }
    private func freezeCurrentUserScriptEnabledStates() {
        var states = loadSharedUserScriptEnabledStates()
        for script in userScriptManager.userScripts {
            if let key = CloudSyncUserScriptEnabledStatePolicy.key(for: script) { states[key] = script.isEnabled }
        }
        saveSharedUserScriptEnabledStates(states)
    }
    private func refreshSharedUserScriptEnabledStates(from payload: SyncPayload) {
        var states = loadSharedUserScriptEnabledStates()
        for script in payload.userScripts.remote {
            if let key = CloudSyncUserScriptEnabledStatePolicy.remoteKey(script.url) { states[key] = script.isEnabled }
        }
        let localScripts = userScriptManager.userScripts.filter(\.isLocal)
        for script in payload.userScripts.local {
            states[CloudSyncUserScriptEnabledStatePolicy.localKey(identity: script.localImportIdentity, name: script.name)] = script.isEnabled
            // If a legacy identity-less record arrives for a unique local script that already has an identity,
            // keep its identity-keyed shared state in sync too so device-local projection doesn't go stale.
            if CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity) == nil {
                let normName = CloudSyncLocalUserScriptReconciler.normalizedName(script.name)
                let matches = localScripts.filter { CloudSyncLocalUserScriptReconciler.normalizedName($0.name) == normName }
                if matches.count == 1, let id = CloudSyncLocalUserScriptReconciler.normalizedIdentity(matches[0].localImportIdentity) {
                    states[CloudSyncUserScriptEnabledStatePolicy.localKey(identity: id, name: script.name)] = script.isEnabled
                }
            }
        }
        saveSharedUserScriptEnabledStates(states)
    }
    private var needsRegexRedirectMerge: Bool { defaults.bool(forKey: Keys.needsRegexRedirectMerge) }
    private func setNeedsRegexRedirectMerge(_ needed: Bool) {
        if needed { defaults.set(true, forKey: Keys.needsRegexRedirectMerge) }
        else { defaults.removeObject(forKey: Keys.needsRegexRedirectMerge) }
    }
    private func loadCodable<T: Decodable>(forKey key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func saveCodable<T: Encodable>(_ value: T?, forKey key: String) {
        guard let value else { defaults.removeObject(forKey: key); return }
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
    private func loadSharedRegexRedirectRules() -> [RegexRedirectPreference.Rule]? {
        loadCodable(forKey: Keys.sharedRegexRedirectRules)
    }
    private func freezeCurrentRegexRedirectRules() {
        // Freeze only rules previously known to iCloud; never snapshot local-only rules as shared.
        if let synced = loadSyncBase()?.regexRedirectRules {
            saveCodable(synced, forKey: Keys.sharedRegexRedirectRules)
        }
    }
    private func refreshSharedRegexRedirectRules(from payload: SyncPayload) {
        if let remote = payload.regexRedirectRules { saveCodable(remote, forKey: Keys.sharedRegexRedirectRules) }
    }
    private func pendingRemoteScriptAdditions() -> [String: String] {
        defaults.dictionary(forKey: Keys.pendingRemoteScriptAdditions) as? [String: String] ?? [:]
    }
    private func acknowledgeRemoteScriptAdditions(_ snapshot: [String: String], syncedPayload: SyncPayload) {
        defaults.set(CloudSyncRemoteUserScriptReconciler.additionsAfterAcknowledging(
            current: pendingRemoteScriptAdditions(), snapshot: snapshot,
            syncedURLs: Set(syncedPayload.userScripts.remote.map(\.url))
        ), forKey: Keys.pendingRemoteScriptAdditions)
    }

    private static func inlineUserListID(from urlString: String) -> UUID? {
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "wblock",
              url.host?.lowercased() == "userlist",
              let idString = url.pathComponents.dropFirst().first else { return nil }
        return UUID(uuidString: idString)
    }

    private static func inlineUserListFileURL(id: UUID) -> URL? {
        GroupIdentifier.shared.sharedContainerURL?
            .appendingPathComponent("custom-\(id.uuidString).txt")
    }

    private static func readInlineUserListContents(for urlStringList: [String]) async throws -> [String: String] {
        let pairs: [(String, UUID)] = urlStringList.compactMap { url in inlineUserListID(from: url).map { (url, $0) } }
        guard !pairs.isEmpty else { return [:] }
        let fileURLs: [(String, URL)] = try pairs.map { url, id in
            guard let fileURL = inlineUserListFileURL(id: id) else { throw CocoaError(.fileReadNoSuchFile) }
            return (url, fileURL)
        }
        return try await CloudSyncInlineFilterContents.read(fileURLs)
    }

    private static func writeInlineUserListContent(id: UUID, content: String) {
        guard let fileURL = inlineUserListFileURL(id: id) else { return }
        do { try content.write(to: fileURL, atomically: true, encoding: .utf8) }
        catch { Logger(subsystem: "skula.wBlock", category: "CloudSync").error("Failed writing inline user list content: \(error.localizedDescription, privacy: .public)") }
    }

    private static func deleteInlineUserListContentIfNeeded(urlString: String) {
        guard let id = inlineUserListID(from: urlString), let fileURL = inlineUserListFileURL(id: id) else { return }
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static let normScriptIdentity: (String) -> String = { CloudSyncLocalUserScriptReconciler.normalizedIdentity($0) ?? "" }

    private func deletedCustomURLSet() -> Set<String> { Set(loadDeletedCustomURLMarkers().keys) }
    private func loadDeletedCustomURLMarkers() -> [String: TimeInterval] { loadDeletedMarkers(forKey: Keys.deletedCustomURLs) }
    private func clearDeletedCustomListURLs(_ urls: Set<String>) { clearNormalizedMarkers(urls, key: Keys.deletedCustomURLs, normalize: CloudSyncCustomFilterReconciler.normalizedURL) }
    private func mergeDeletedCustomListURLs(_ urls: Set<String>) { mergeNormalizedMarkers(urls, key: Keys.deletedCustomURLs) }

    // MARK: - Deleted Marker Helpers (shared across custom lists, local scripts, remote scripts)

    private func loadDeletedMarkers(forKey key: String, normalize: (String) -> String = { $0 }) -> [String: TimeInterval] {
        var result: [String: TimeInterval] = [:]
        for (rawKey, value) in defaults.dictionary(forKey: key) ?? [:] {
            let normalizedKey = normalize(rawKey)
            if !normalizedKey.isEmpty, let t = (value as? TimeInterval) ?? (value as? NSNumber)?.doubleValue { result[normalizedKey] = t }
        }
        let pruned = pruneDeletedMarkers(result)
        if pruned.count != result.count { saveDeletedMarkers(pruned, forKey: key) }
        return pruned
    }

    private func pruneDeletedMarkers(_ markers: [String: TimeInterval]) -> [String: TimeInterval] {
        let ttl = deletedMarkerTTLDays * 24 * 60 * 60, now = Date().timeIntervalSince1970
        return markers.filter { $0.value > 0 && (now - $0.value) <= ttl }
    }

    private func saveDeletedMarkers(_ markers: [String: TimeInterval], forKey key: String) {
        defaults.set(pruneDeletedMarkers(markers), forKey: key)
    }

    private func mergeNormalizedMarkers(
        _ entries: Set<String>,
        key: String,
        normalize: (String) -> String = { $0 },
        timestamps: [String: TimeInterval] = [:]
    ) {
        let normalized = Set(entries.map(normalize).filter { !$0.isEmpty })
        guard !normalized.isEmpty else { return }
        let normalizedTimestamps: [String: TimeInterval] = Dictionary(
            timestamps.compactMap { raw, ts in
                let k = normalize(raw)
                return (!k.isEmpty && ts > 0) ? (k, floor(ts)) : nil
            },
            uniquingKeysWith: max
        )
        var updated = loadDeletedMarkers(forKey: key, normalize: normalize)
        let now = floor(Date().timeIntervalSince1970)
        for entry in normalized {
            if let remoteTS = normalizedTimestamps[entry] {
                updated[entry] = max(updated[entry] ?? 0, remoteTS)
            } else if updated[entry] == nil {
                updated[entry] = now
            }
        }
        saveDeletedMarkers(updated, forKey: key)
    }

    private func clearNormalizedMarkers(_ entries: Set<String>, key: String, normalize: (String) -> String) {
        let normalized = Set(entries.map(normalize).filter { !$0.isEmpty })
        guard !normalized.isEmpty else { return }
        var updated = loadDeletedMarkers(forKey: key, normalize: normalize)
        var changed = false
        for entry in normalized where updated.removeValue(forKey: entry) != nil { changed = true }
        if changed { saveDeletedMarkers(updated, forKey: key) }
    }

    private func normalizedSet(from strings: [String], normalize: (String) -> String) -> Set<String> {
        Set(strings.map(normalize).filter { !$0.isEmpty })
    }

    /// Only identity-less pre-3.0 scripts participate in `lastSyncedLocalUserScriptNames` so a
    /// new stable import that reuses an older synced display name is never deleted by name.
    private func localUserScriptNames(in payload: SyncPayload) -> Set<String> {
        normalizedSet(
            from: payload.userScripts.local
                .filter { CloudSyncLocalUserScriptReconciler.normalizedIdentity($0.localImportIdentity) == nil }
                .map(\.name),
            normalize: CloudSyncLocalUserScriptReconciler.normalizedName
        )
    }
    private func localUserScriptIdentities(in payload: SyncPayload) -> Set<String> {
        normalizedSet(from: payload.userScripts.local.compactMap(\.localImportIdentity), normalize: Self.normScriptIdentity)
    }
    /// Unions remote local scripts that are now present locally into the known-synced sets
    /// immediately after apply so subsequent removals are recognized even before convergence.
    private func recordSyncedLocalUserScripts(from payload: SyncPayload) {
        let installedLocal = userScriptManager.userScripts.filter(\.isLocal)
        let syncedRemote = payload.userScripts.local.filter { remote in
            installedLocal.contains { CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: remote) }
        }
        let addedIdentities = normalizedSet(from: syncedRemote.compactMap(\.localImportIdentity), normalize: Self.normScriptIdentity)
        if !addedIdentities.isEmpty {
            setLastSyncedLocalUserScriptIdentities(lastSyncedLocalUserScriptIdentitySet().union(addedIdentities))
        }
        let addedNames = normalizedSet(
            from: syncedRemote.filter { CloudSyncLocalUserScriptReconciler.normalizedIdentity($0.localImportIdentity) == nil }.map(\.name),
            normalize: CloudSyncLocalUserScriptReconciler.normalizedName
        )
        if !addedNames.isEmpty {
            setLastSyncedLocalUserScriptNames(lastSyncedLocalUserScriptNameSet().union(addedNames))
        }
    }
    private func lastSyncedLocalUserScriptNameSet() -> Set<String> { normalizedSet(from: defaults.array(forKey: Keys.lastSyncedLocalUserScriptNames) as? [String] ?? [], normalize: CloudSyncLocalUserScriptReconciler.normalizedName) }
    private func lastSyncedLocalUserScriptIdentitySet() -> Set<String> { normalizedSet(from: defaults.array(forKey: Keys.lastSyncedLocalUserScriptIdentities) as? [String] ?? [], normalize: Self.normScriptIdentity) }
    private func setLastSyncedLocalUserScriptNames(_ names: Set<String>) { defaults.set(normalizedSet(from: Array(names), normalize: CloudSyncLocalUserScriptReconciler.normalizedName).sorted(), forKey: Keys.lastSyncedLocalUserScriptNames) }
    private func setLastSyncedLocalUserScriptIdentities(_ identities: Set<String>) { defaults.set(normalizedSet(from: Array(identities), normalize: Self.normScriptIdentity).sorted(), forKey: Keys.lastSyncedLocalUserScriptIdentities) }
    private func deletedLocalUserScriptNameSet() -> Set<String> { Set(loadDeletedMarkers(forKey: Keys.deletedLocalUserScriptNames, normalize: CloudSyncLocalUserScriptReconciler.normalizedName).keys) }
    private func deletedLocalUserScriptIdentitySet() -> Set<String> { Set(loadDeletedMarkers(forKey: Keys.deletedLocalUserScriptIdentities, normalize: Self.normScriptIdentity).keys) }
    private func mergeDeletedLocalUserScriptNames(_ names: Set<String>) { mergeNormalizedMarkers(names, key: Keys.deletedLocalUserScriptNames, normalize: CloudSyncLocalUserScriptReconciler.normalizedName) }
    private func mergeDeletedLocalUserScriptIdentities(_ identities: Set<String>) { mergeNormalizedMarkers(identities, key: Keys.deletedLocalUserScriptIdentities, normalize: Self.normScriptIdentity) }
    private func deletedRemoteUserScriptURLSet() -> Set<String> { Set(loadDeletedMarkers(forKey: Keys.deletedRemoteUserScriptURLs, normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL).keys) }
    private func clearDeletedRemoteUserScriptURLs(_ urls: Set<String>) { clearNormalizedMarkers(urls, key: Keys.deletedRemoteUserScriptURLs, normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL) }
    private func mergeDeletedRemoteUserScriptURLs(_ urls: Set<String>, timestamps: [String: TimeInterval] = [:]) {
        mergeNormalizedMarkers(urls, key: Keys.deletedRemoteUserScriptURLs, normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL, timestamps: timestamps)
    }
}

private struct SyncPayload: Codable, Sendable {
    /// Where a list applies: every site except `excludedSites`, or only `selectedSites`.
    struct SiteScope: Codable, Equatable, Sendable {
        var excludedSites: [String]
        var selectedSites: [String]
        var onlySelectedSites: Bool

        static let unscoped = SiteScope(excludedSites: [], selectedSites: [], onlySelectedSites: false)

        static func of(_ list: FilterList) -> SiteScope {
            SiteScope(excludedSites: list.excludedSites, selectedSites: list.selectedSites,
                      onlySelectedSites: list.onlySelectedSites)
        }

        func apply(to list: inout FilterList) {
            list.excludedSites = excludedSites
            list.selectedSites = selectedSites
            list.onlySelectedSites = onlySelectedSites
        }
    }

    /// Cosmetic site scope in the shape of `CosmeticFilteringPreference.Sites`. Generic
    /// rules travel as `genericCosmeticFilteringEnabled`.
    struct CosmeticSites: Codable, Equatable, Sendable {
        var selectedSites: [String]?
        var excludedSites: [String]
        var onlySelectedSites: Bool
    }

    struct Settings: Codable, Sendable {
        let selectedBlockingLevel: String
        let isBadgeCounterEnabled: Bool
        let autoUpdateEnabled: Bool
        let autoUpdateIntervalHours: Double
        let userScriptShowEnabledOnly: Bool
        let excludedDefaultUserScriptURLs: [String]
        var tubeCleanerFeatures: TubeCleanerDeArrowPreference.SyncFeatures? = nil
        var tubeCleanerDeArrow: TubeCleanerDeArrowPreference.Settings? = nil
        var playerCleanerFeatures: PlayerCleanerPreference.Features? = nil
        var isBlockedRequestCountEnabled: Bool? = nil
        var autoUpdateFiltersDisabled: Bool? = nil
        var autoUpdateUserScriptsDisabled: Bool? = nil

        var resolvedAutoUpdateFiltersDisabled: Bool { autoUpdateFiltersDisabled ?? false }
        var resolvedAutoUpdateUserScriptsDisabled: Bool { autoUpdateUserScriptsDisabled ?? false }
    }

    struct CustomFilterList: Codable, Sendable {
        let url: String
        let name: String
        let description: String?
        let category: String?
        let isSelected: Bool
        let updatesAutomatically: Bool?
        let userProvidedName: Bool?
        let userProvidedDescription: Bool?
        /// Inline user list content (for wblock://userlist/<uuid> lists). Nil for URL-hosted lists.
        let content: String?
        /// Languages a custom regional list covers; nil from older clients.
        var languages: [String]? = nil
        /// Subcategory a custom Annoyances list sits under; nil means Other.
        var annoyanceTopic: String? = nil
        /// Nil from older clients, which leaves the local scope alone.
        var siteScope: SiteScope? = nil
        var autoUpdateOptIn: Bool? = nil

        var resolvedUpdatesAutomatically: Bool { updatesAutomatically ?? true }
        var resolvedAutoUpdateOptIn: Bool { resolvedUpdatesAutomatically && (autoUpdateOptIn ?? false) }
        var resolvedUserProvidedName: Bool { userProvidedName ?? true }
        /// Empty descriptions are sent as nil; a user-provided one is intentionally blank.
        var resolvedDescription: String? { description ?? (userProvidedDescription == true ? "" : nil) }
        var resolvedUserProvidedDescription: Bool {
            if let userProvidedDescription { return userProvidedDescription }
            let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !trimmed.isEmpty && trimmed != "User-added filter list."
        }
    }

    struct Filters: Codable, Sendable {
        var knownURLs: [String]?
        var selectedURLs: [String]
        let customLists: [CustomFilterList]
        let deletedCustomURLs: [String]?
        var automaticUpdates: [String: Bool]? = nil
        var order: [String]? = nil
        var siteScopes: [String: SiteScope]? = nil
        var autoUpdateOptIns: [String: Bool]? = nil
    }

    struct RemoteUserScript: Codable, Sendable {
        let url: String
        let isEnabled: Bool
        let updatesAutomatically: Bool?
        let category: String?
        let disabledHosts: [String]?
        var siteAccess: UserScriptSiteAccess? = nil
        var name: String? = nil
        var description: String? = nil
        var autoUpdateOptIn: Bool? = nil

        var resolvedUpdatesAutomatically: Bool { updatesAutomatically ?? true }
        var resolvedAutoUpdateOptIn: Bool { resolvedUpdatesAutomatically && (autoUpdateOptIn ?? false) }
    }

    typealias LocalUserScript = CloudSyncLocalUserScript

    struct UserScripts: Codable, Sendable {
        let remote: [RemoteUserScript]
        let local: [LocalUserScript]
        /// Optional additive identity tombstones; absent in legacy payloads.
        let deletedLocalNames: [String]?
        let deletedLocalIdentities: [String]?
        let deletedRemoteURLs: [String]?
        /// Optional deletion timestamps for remote URL tombstones so pre-deletion offline additions don't override them.
        var deletedRemoteURLTimes: [String: TimeInterval]? = nil
        /// Script keys in the user's display order; nil until they reorder.
        var order: [String]? = nil
    }

    struct Content: Codable, Sendable {
        let settings: Settings
        let filters: Filters
        let userScripts: UserScripts
        let whitelistDomains: [String]
        let filterDisabledDomains: [String]?
        let noAutoplayEnabled: Bool?
        let noAutoplayAllowedSites: [String]?
        let globalPrivacyControlEnabled: Bool?
        let zapperRules: [String: [String]]?
        let zapperDisabledDomains: [String]?
        var noAutoplayBlockedSites: [String]? = nil
        var userScriptsDisabledSites: [String]? = nil
        var cosmeticFilteringSites: CosmeticSites? = nil
        var genericCosmeticFilteringEnabled: Bool? = nil
        var regexRedirectRules: [RegexRedirectPreference.Rule]? = nil
    }

    let schemaVersion: Int
    /// Additive major-generation marker (4 for wBlock 4.x; absent in 3.x payloads)
    /// outside `Content` so it distinguishes 3.x vs 4.x writers without altering hashes.
    var writerGeneration: Int? = nil
    let updatedAt: TimeInterval
    var contentHash: String
    var settings: Settings
    var filters: Filters
    let userScripts: UserScripts
    let whitelistDomains: [String]
    let filterDisabledDomains: [String]?
    let noAutoplayEnabled: Bool?
    let noAutoplayAllowedSites: [String]?
    var globalPrivacyControlEnabled: Bool?
    let zapperRules: [String: [String]]?
    let zapperDisabledDomains: [String]?
    var noAutoplayBlockedSites: [String]? = nil
    var userScriptsDisabledSites: [String]? = nil
    var cosmeticFilteringSites: CosmeticSites? = nil
    var genericCosmeticFilteringEnabled: Bool? = nil
    var regexRedirectRules: [RegexRedirectPreference.Rule]? = nil
}

private extension SyncPayload.CustomFilterList {
    var resolvedCategory: FilterListCategory { FilterListCategory(rawValue: category ?? "")?.userListCategory ?? .custom }

    @MainActor func makeFilterList(url: URL, isSelected: Bool, updatesAutomatically: Bool, autoUpdateOptIn: Bool = false) -> FilterList {
        let id = (url.scheme?.lowercased() == "wblock" && url.host?.lowercased() == "userlist")
            ? (url.pathComponents.dropFirst().first.flatMap(UUID.init(uuidString:)) ?? UUID()) : UUID()
        var list = FilterList(
            id: id, name: name, url: url, category: resolvedCategory, isCustom: true, isSelected: isSelected,
            updatesAutomatically: updatesAutomatically, autoUpdateOptIn: autoUpdateOptIn,
            description: resolvedDescription ?? "", sourceRuleCount: nil,
            languages: languages ?? [], annoyanceTopic: resolvedCategory == .annoyances ? annoyanceTopic : nil,
            hasUserProvidedName: resolvedUserProvidedName, hasUserProvidedDescription: resolvedUserProvidedDescription
        )
        siteScope?.apply(to: &list)
        return list
    }
}
