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
        pendingUploadTask?.cancel()
        pendingUploadTask = nil
        pendingSyncTask?.cancel()
        pendingSyncTask = nil
        hasPendingLocalSave = false
        deferredSyncTrigger = nil
        deferredInFlightSyncTrigger = nil
        _ = uploadCoordinator.takeDeferredTrigger()
        saveSyncBase(nil)
        defaults.removeObject(forKey: Keys.lastAccountRecordID)
        defaults.removeObject(forKey: Keys.needsRegexRedirectMerge)
        defaults.removeObject(forKey: Keys.sharedRegexRedirectRules)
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
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.syncNow(trigger: trigger)
        }
    }

    private func waitUntilLaunchSetupComplete() async {
        if hasCompletedLaunchSetup { return }
        await withCheckedContinuation { continuation in
            Task { @MainActor [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                if self.hasCompletedLaunchSetup {
                    continuation.resume()
                } else {
                    self.launchSetupWaiters.append(continuation)
                }
            }
        }
    }

    func recordDeletedCustomListURL(_ urlString: String) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mergeDeletedCustomListURLs([trimmed])
    }

    func clearDeletedCustomListURL(_ urlString: String) {
        clearDeletedCustomListURLs([urlString])
    }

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
        additions[normalized] = UUID().uuidString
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
            setNeedsRegexRedirectMerge(false)
            return
        }
        setNeedsRegexRedirectMerge(true)
        defaults.removeObject(forKey: Keys.lastUploadedHash)
        Task { await syncNow(trigger: "RegexRedirects") }
    }

    func syncNow(trigger: String) async {
        guard isCloudKitAvailable else { return }
        guard isEnabled else { return }
        guard hasCompletedLaunchSetup else {
            deferredSyncTrigger = trigger
            return
        }
        // A sync is already in flight: CloudKit calls don't honour task cancellation, so
        // cancelling the running task wouldn't stop it. Remember the latest trigger and run
        // it once the current cycle finishes instead of letting performTwoWaySync's isSyncing
        // guard silently drop it. The AppActive throttle is applied *after* this so a
        // deferred AppActive replay (see finishSyncCycle) isn't prematurely stamped/dropped.
        if isSyncing {
            deferredInFlightSyncTrigger = trigger
            return
        }
        // Automatic AppActive syncs are throttled so rapid foreground transitions
        // (e.g. switching between apps) don't each trigger a full CloudKit fetch.
        if trigger == "AppActive" {
            // systemUptime is monotonic and unaffected by system-clock/NTP changes,
            // unlike Date().timeIntervalSince1970.
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastAutomaticSyncAt >= minimumAutomaticSyncInterval else { return }
            lastAutomaticSyncAt = now
        }

        pendingSyncTask?.cancel()
        var task: Task<Void, Never>?
        task = Task { @MainActor [weak self] in
            defer {
                if let self, let task, self.pendingSyncTask == task {
                    self.pendingSyncTask = nil
                }
            }
            guard let self else { return }
            await self.performTwoWaySync(trigger: trigger)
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
        guard isCloudKitAvailable else {
            return RemoteConfigProbe(exists: false, updatedAt: nil, schemaVersion: nil)
        }
        do {
            guard let record = try await fetchRecord(desiredKeys: ["updatedAt", "schemaVersion"]) else {
                return RemoteConfigProbe(exists: false, updatedAt: nil, schemaVersion: nil)
            }
            // updatedAt and schemaVersion are stored as top-level record fields, so the
            // probe can answer without downloading the payload asset.
            let updatedAt = (record["updatedAt"] as? Date)?.timeIntervalSince1970
            let schemaVersion = record["schemaVersion"] as? Int
            return RemoteConfigProbe(
                exists: true,
                updatedAt: (updatedAt ?? 0) > 0 ? updatedAt : nil,
                schemaVersion: schemaVersion
            )
        } catch {
            return RemoteConfigProbe(exists: false, updatedAt: nil, schemaVersion: nil,
                                     error: userFacingErrorMessage(for: error))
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

        do {
            // Capture the actual local payload and revisions before CloudKit suspends us.
            let stableLocal = try await stableLocalPayloadAndMutationBaseline()
            let localPayloadBaseline = stableLocal.payload
            let localMutationBaseline = stableLocal.baseline
            guard let record = try await fetchRecord() else { return false }
            try ensureRemoteSchemaCompatible(record)
            guard let payload = try await decodePayload(from: record) else { return false }
            try ensureRemotePayloadSchemaCompatible(payload)

            guard beginSyncCycle(phase: .downloading) else { return false }
            defer { finishSyncCycle() }

            let baseBeforeDownload = await loadSyncBaseAsync()
            try await applyRemotePayload(
                payload,
                trigger: trigger,
                localPayloadBaseline: localPayloadBaseline,
                localMutationBaseline: localMutationBaseline,
                adoptingLegacyPayload: baseBeforeDownload == nil && (payload.writerGeneration ?? 0) < 4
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
            .sink { [weak self] in
                guard let self else { return }
                self.handleLocalSave()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .regexRedirectRulesDidChange)
            .filter { ($0.object as? String).map { $0 == GroupIdentifier.shared.value } ?? true }
            .receive(on: RunLoop.main)
            .handleEvents(receiveOutput: { [weak self] _ in
                guard let self, self.isCloudKitAvailable, self.isEnabled, self.syncRegexRedirects, !self.isApplyingRemoteChanges else { return }
                self.hasPendingLocalSave = true
            })
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.syncRegexRedirects else { return }
                self.handleLocalSave()
            }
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
            .sink { [weak self] notification in
                guard let self,
                      UserScriptManagerNotificationKey.identifiesLocalAddition(notification.userInfo) else { return }

                let isLocal =
                    notification.userInfo?[UserScriptManagerNotificationKey.isLocal] as? Bool
                    ?? false

                if isLocal {
                    guard
                        let name = notification.userInfo?[UserScriptManagerNotificationKey.name]
                            as? String
                    else { return }
                    let identity = notification.userInfo?[UserScriptManagerNotificationKey.localImportIdentity] as? String
                    self.clearDeletedLocalUserScriptName(name, identity: identity)
                    return
                }

                guard
                    let urlString = notification.userInfo?[UserScriptManagerNotificationKey.url]
                        as? String
                else { return }
                self.clearDeletedRemoteUserScriptURL(urlString)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .userScriptManagerDidRemoveUserScript)
            .sink { [weak self] notification in
                guard let self,
                      notification.userInfo?[UserScriptManagerNotificationKey.isRemoteSync] as? Bool != true else { return }

                let isLocal =
                    notification.userInfo?[UserScriptManagerNotificationKey.isLocal] as? Bool
                    ?? false

                if isLocal {
                    guard
                        let name = notification.userInfo?[UserScriptManagerNotificationKey.name]
                            as? String
                    else { return }
                    let identity = notification.userInfo?[UserScriptManagerNotificationKey.localImportIdentity] as? String
                    self.recordDeletedLocalUserScriptName(name, identity: identity)
                    return
                }

                guard
                    let urlString = notification.userInfo?[UserScriptManagerNotificationKey.url]
                        as? String
                else { return }
                self.recordDeletedRemoteUserScriptURL(urlString)
            }
            .store(in: &cancellables)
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
                        }
                        self.defaults.set(currentRecordID, forKey: Keys.lastAccountRecordID)
                    }
                    await self.syncNow(trigger: "AccountChanged")
                }
            }
            .store(in: &cancellables)
    }

    private func handleLocalSave() {
        guard isCloudKitAvailable else { return }
        guard isEnabled else { return }
        guard !isApplyingRemoteChanges else { return }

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
               let container = GroupIdentifier.shared.sharedContainerURL {
                let path = container.appendingPathComponent("custom_\(inlineID.uuidString).txt").path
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

    private func ensureRemoteSchemaCompatible(_ record: CKRecord) throws {
        let compatibility = CloudSyncSchemaPolicy.evaluate(
            remoteSchemaVersion: record["schemaVersion"] as? Int,
            remoteMinReaderSchema: record["minReaderSchema"] as? Int
        )
        if case .requiresAppUpdate(let remoteVersion) = compatibility {
            throw CloudSyncError.unsupportedSchemaVersion(remoteVersion)
        }
    }

    private func ensureRemotePayloadSchemaCompatible(_ payload: SyncPayload) throws {
        let compatibility = CloudSyncSchemaPolicy.evaluate(remoteSchemaVersion: payload.schemaVersion)
        if case .requiresAppUpdate(let remoteVersion) = compatibility {
            throw CloudSyncError.unsupportedSchemaVersion(remoteVersion)
        }
    }

    private func scheduleUpload(trigger: String) {
        switch uploadCoordinator.actionForUploadRequest(trigger: trigger, isSyncing: isSyncing) {
        case .deferUntilIdle:
            logger.info("Deferring upload until current sync finishes (\(trigger, privacy: .public))")
            return
        case let .startNow(immediateTrigger):
            pendingUploadTask?.cancel()
            var task: Task<Void, Never>?
            task = Task { @MainActor [weak self] in
                defer {
                    if let self, let task, self.pendingUploadTask == task {
                        self.pendingUploadTask = nil
                    }
                }
                guard let self else { return }
                try? await TaskSleep.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await self.uploadLatestPayload(trigger: immediateTrigger)
            }
            pendingUploadTask = task
        @unknown default:
            logger.error("Unknown CloudSync upload action; deferring upload")
            return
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
        guard isCloudKitAvailable else { return }
        guard isEnabled else { return }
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

        defer {
            if !withinSyncSession {
                finishSyncCycle()
            }
        }

        await dataManager.waitUntilLoaded()
        await userScriptManager.waitUntilReady()

        do {
            // If local state hasn't changed since the last successful upload, there is nothing
            // to push. Checking before the fetch avoids a CloudKit round trip for the routine
            // save notifications fired by non-sync-visible state (e.g. filter version/count
            // refreshes). Remote-newer changes are still converged by two-way sync.
            let preCheckPayload: SyncPayload
            if let prefetchedLocalPayload {
                preCheckPayload = prefetchedLocalPayload
            } else {
                preCheckPayload = try await stableLocalPayloadAndMutationBaseline().payload
            }
            if !replacingRemote, !needsRegexRedirectMerge, pendingRemoteScriptAdditions().isEmpty,
               preCheckPayload.contentHash == defaults.string(forKey: Keys.lastUploadedHash) {
                markUpToDate(from: preCheckPayload)
                return
            }

            var record: CKRecord
            if remoteConfirmedUnchanged {
                if let prefetchedRemoteRecord { try ensureRemoteSchemaCompatible(prefetchedRemoteRecord) }
                record = prefetchedRemoteRecord ?? CKRecord(recordType: recordType, recordID: recordID)
            } else {
                // Check metadata first so we skip downloading the payload asset when remote
                // still matches our sync base.
                let metadata = try await fetchRecord(desiredKeys: ["contentHash", "updatedAt", "schemaVersion", "minReaderSchema"])
                if let metadata { try ensureRemoteSchemaCompatible(metadata) }
                let base = await loadSyncBaseAsync()
                let remoteHash = metadata?["contentHash"] as? String
                if !replacingRemote, let metadata, base == nil || remoteHash != base?.contentHash || needsRegexRedirectMerge {
                    let fullRecord = try await fetchRecord() ?? metadata
                    try ensureRemoteSchemaCompatible(fullRecord)
                    record = fullRecord
                    if let remotePayload = try? await decodePayload(from: fullRecord) {
                        try ensureRemotePayloadSchemaCompatible(remotePayload)
                        if let base, remotePayload.contentHash != base.contentHash || needsRegexRedirectMerge {
                            setSyncPhase(.downloading)
                            try await applyRemotePayload(
                                remotePayload,
                                trigger: "\(trigger)-RemoteChanged",
                                localPayloadBaseline: base,
                                localMutationBaseline: localMutationRevisionSnapshot()
                            )
                            return
                        }
                        refreshSharedUserScriptEnabledStates(from: remotePayload)
                        refreshSharedRegexRedirectRules(from: remotePayload)
                        await reconcileMissingDefinitionsIfNeeded(from: remotePayload)
                    }
                } else {
                    record = metadata ?? CKRecord(recordType: recordType, recordID: recordID)
                }
            }

            let additionsForUpload = pendingRemoteScriptAdditions()
            let payload: SyncPayload
            if remoteConfirmedUnchanged, let prefetchedLocalPayload {
                payload = prefetchedLocalPayload
            } else {
                payload = try await stableLocalPayloadAndMutationBaseline().payload
            }

            let encoded = try await applyPayloadFields(payload, to: &record)
            defer { try? FileManager.default.removeItem(at: encoded.url) }

            let saved = try await saveRecordWithConflictResolution(record, payload: payload, encodedData: encoded.data)
            let savedPayload = saved.payload
            acknowledgeRemoteScriptAdditions(additionsForUpload, syncedPayload: savedPayload)
            markDisplayOrdersSynced(savedPayload)

            saveSyncBase(savedPayload, preencodedData: saved.encodedData)
            setNeedsRegexRedirectMerge(false)
            lastSyncedTriggerFingerprint = localSyncTriggerFingerprint()
            defaults.set(savedPayload.contentHash, forKey: Keys.lastUploadedHash)
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastUploadedAt)
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastSyncAt)
            // The uploaded payload's local script identities/names are now known-synced.
            setLastSyncedLocalUserScriptNames(localUserScriptNames(in: savedPayload))
            setLastSyncedLocalUserScriptIdentities(localUserScriptIdentities(in: savedPayload))
            markSyncCompleted()

            await ConcurrentLogManager.shared.operation("icloud-upload", fields: ["result": "succeeded", "trigger": trigger])
            logger.info("✅ Uploaded sync payload (\(trigger, privacy: .public))")
        } catch {
            markSyncFailed(error)
            logger.error("❌ Upload failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Two-way sync

    private func performTwoWaySync(trigger: String) async {
        guard isCloudKitAvailable else { return }
        guard isEnabled else { return }
        await dataManager.waitUntilLoaded()
        await userScriptManager.waitUntilReady()

        guard beginSyncCycle(phase: .checking) else { return }
        defer {
            if trigger == "Manual" {
                Haptics.play(lastErrorMessage == nil ? .success : .failure)
            }
            finishSyncCycle()
        }

        do {
            let additionsAtStart = pendingRemoteScriptAdditions()
            let stableLocal = try await stableLocalPayloadAndMutationBaseline()
            let localPayload = stableLocal.payload
            let localMutationBaseline = stableLocal.baseline

            guard let remoteMetadata = try await fetchRecord(desiredKeys: ["contentHash", "updatedAt", "schemaVersion", "minReaderSchema"]) else {
                setSyncPhase(.uploading)
                await uploadLatestPayload(
                    trigger: "\(trigger)-NoRemote",
                    withinSyncSession: true,
                    prefetchedLocalPayload: localPayload,
                    prefetchedRemoteRecord: nil,
                    remoteConfirmedUnchanged: true
                )
                return
            }
            try ensureRemoteSchemaCompatible(remoteMetadata)

            let remoteContentHash = remoteMetadata["contentHash"] as? String
            if let remoteContentHash, remoteContentHash == localPayload.contentHash {
                markUpToDate(from: localPayload, acknowledging: additionsAtStart)
                return
            }

            // Direction follows what changed since this device last agreed with iCloud, never
            // wall-clock stamps: a device that only drifted while idle (an expired tombstone,
            // an app update) stamps its stale snapshot as newest (#995). Without a base there
            // is no telling a local edit from staleness, so iCloud wins.
            let base = await loadSyncBaseAsync()
            if !needsRegexRedirectMerge, let base, let remoteContentHash, remoteContentHash == base.contentHash {
                if hasPendingAdGuardHandover() {
                    logger.info("⏳ Deferring pre-handover LocalNewer sync upload until AdGuard → uBO handover settles")
                    return
                }
                setSyncPhase(.uploading)
                await uploadLatestPayload(
                    trigger: "\(trigger)-LocalNewer",
                    withinSyncSession: true,
                    prefetchedLocalPayload: localPayload,
                    prefetchedRemoteRecord: remoteMetadata,
                    remoteConfirmedUnchanged: true
                )
                return
            }

            guard let remoteRecord = try await fetchRecord() else {
                setSyncPhase(.uploading)
                await uploadLatestPayload(
                    trigger: "\(trigger)-BadRemote",
                    withinSyncSession: true,
                    prefetchedLocalPayload: localPayload,
                    prefetchedRemoteRecord: remoteMetadata,
                    remoteConfirmedUnchanged: true
                )
                return
            }
            try ensureRemoteSchemaCompatible(remoteRecord)
            guard let remotePayload = try await decodePayload(from: remoteRecord) else {
                setSyncPhase(.uploading)
                await uploadLatestPayload(
                    trigger: "\(trigger)-BadRemote",
                    withinSyncSession: true,
                    prefetchedLocalPayload: localPayload,
                    prefetchedRemoteRecord: remoteMetadata,
                    remoteConfirmedUnchanged: true
                )
                return
            }
            try ensureRemotePayloadSchemaCompatible(remotePayload)
            if remotePayload.contentHash == localPayload.contentHash {
                markUpToDate(from: localPayload, acknowledging: additionsAtStart)
                return
            }
            if !needsRegexRedirectMerge, let base, remotePayload.contentHash == base.contentHash {
                if hasPendingAdGuardHandover() {
                    logger.info("⏳ Deferring pre-handover LocalNewer sync upload until AdGuard → uBO handover settles")
                    return
                }
                setSyncPhase(.uploading)
                await uploadLatestPayload(
                    trigger: "\(trigger)-LocalNewer",
                    withinSyncSession: true,
                    prefetchedLocalPayload: localPayload,
                    prefetchedRemoteRecord: remoteRecord,
                    remoteConfirmedUnchanged: true
                )
                return
            }
            setSyncPhase(.downloading)
            try await applyRemotePayload(
                remotePayload,
                trigger: trigger,
                localPayloadBaseline: base ?? localPayload,
                localMutationBaseline: localMutationBaseline,
                adoptingLegacyPayload: base == nil && (remotePayload.writerGeneration ?? 0) < 4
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
        adoptingLegacyPayload: Bool = false
    ) async throws {
        let isLegacyRemotePayload = (payload.writerGeneration ?? 0) < 4
        var didMutateBlockingState = false
        var didMutateRegexRedirects = false
        let currentContent = try await buildPayloadContent()
        logger.info("⬇️ Applying remote payload (\(trigger, privacy: .public))")
        let additionsAtStart = pendingRemoteScriptAdditions()
        refreshSharedUserScriptEnabledStates(from: payload)
        refreshSharedRegexRedirectRules(from: payload)
        let filterSelectionRevisionAtStart = localMutationBaseline.filterSelection
        let userScriptMutationRevisionAtStart = localMutationBaseline.userScripts
        let settingsBaseline = localPayloadBaseline.settings
        let filtersBaseline = localPayloadBaseline.filters
        let whitelistBaseline = localPayloadBaseline.whitelistDomains
        let filterDisabledBaseline = localPayloadBaseline.filterDisabledDomains
        let noAutoplayEnabledBaseline = localPayloadBaseline.noAutoplayEnabled
        let noAutoplayAllowedBaseline = localPayloadBaseline.noAutoplayAllowedSites
        let gpcEnabledBaseline = localPayloadBaseline.globalPrivacyControlEnabled
        let zapperBaseline = localPayloadBaseline.zapperRules
        let zapperDisabledBaseline = localPayloadBaseline.zapperDisabledDomains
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
            currentSettings.resolvedAutoUpdateFiltersDisabled,
            settingsBaseline.resolvedAutoUpdateFiltersDisabled,
            payload.settings.autoUpdateFiltersDisabled ?? currentSettings.resolvedAutoUpdateFiltersDisabled
        ) { await dataManager.setAutoUpdateFiltersDisabled($0) }
        let autoScriptsDisabledChanged = await applySetting(
            currentSettings.resolvedAutoUpdateUserScriptsDisabled,
            settingsBaseline.resolvedAutoUpdateUserScriptsDisabled,
            payload.settings.autoUpdateUserScriptsDisabled ?? currentSettings.resolvedAutoUpdateUserScriptsDisabled
        ) { await dataManager.setAutoUpdateUserScriptsDisabled($0) }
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
            local: currentSettings.excludedDefaultUserScriptURLs,
            baseline: settingsBaseline.excludedDefaultUserScriptURLs,
            remote: payload.settings.excludedDefaultUserScriptURLs
        ))
        let currentExcluded = Set(dataManager.getExcludedDefaultUserScriptURLs())
        desiredExcluded.subtracting(currentExcluded).forEach { dataManager.addExcludedDefaultUserScriptURL($0) }
        currentExcluded.subtracting(desiredExcluded).forEach { dataManager.removeExcludedDefaultUserScriptURL($0) }


        func mergeList(_ local: [String], _ baseline: [String], _ remote: [String], apply: ([String]) async -> Void) async {
            let merged = CloudSyncMerge.strings(local: local, baseline: baseline, remote: remote)
            if merged != local { await apply(merged); didMutateBlockingState = true }
        }
        await mergeList(currentContent.whitelistDomains, whitelistBaseline, payload.whitelistDomains) { await dataManager.setWhitelistedDomains($0) }
        if let remote = payload.filterDisabledDomains {
            await mergeList(currentContent.filterDisabledDomains ?? [], filterDisabledBaseline ?? [], remote) { await dataManager.setFilterDisabledDomains($0) }
        }
        if (currentContent.noAutoplayEnabled ?? false) == (noAutoplayEnabledBaseline ?? false),
           let remote = payload.noAutoplayEnabled, (currentContent.noAutoplayEnabled ?? false) != remote {
            await dataManager.setNoAutoplayEnabled(remote); didMutateBlockingState = true
        }
        if (currentContent.globalPrivacyControlEnabled ?? false) == (gpcEnabledBaseline ?? false),
           let remote = payload.globalPrivacyControlEnabled, (currentContent.globalPrivacyControlEnabled ?? false) != remote {
            await dataManager.setGlobalPrivacyControlEnabled(remote); didMutateBlockingState = true
        }
        if let remote = payload.noAutoplayAllowedSites {
            await mergeList(currentContent.noAutoplayAllowedSites ?? [], noAutoplayAllowedBaseline ?? [], remote) { await dataManager.setNoAutoplayAllowedSites($0) }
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
        if syncRegexRedirects, let remoteRedirects = payload.regexRedirectRules {
            let redirectBaseline = needsRegexRedirectMerge ? [] : (localPayloadBaseline.regexRedirectRules ?? [])
            let currentRedirects = RegexRedirectPreference.rules()
            let mergedRedirects = CloudSyncRegexRedirectReconciler.merge(
                local: currentRedirects,
                baseline: redirectBaseline,
                remote: remoteRedirects
            )
            if mergedRedirects != currentRedirects {
                RegexRedirectPreference.setRules(mergedRedirects)
                didMutateRegexRedirects = true
            }
            if needsRegexRedirectMerge {
                setNeedsRegexRedirectMerge(false)
            }
        } else if syncRegexRedirects && needsRegexRedirectMerge {
            setNeedsRegexRedirectMerge(false)
        }
        if currentSettings.isBlockedRequestCountEnabled == settingsBaseline.isBlockedRequestCountEnabled,
           let remote = payload.settings.isBlockedRequestCountEnabled,
           currentSettings.isBlockedRequestCountEnabled != remote {
            await dataManager.setBlockedRequestCountEnabled(remote); didMutateBlockingState = true
        }

        // Merge each host's zapper selectors and the disabled hosts as sets.
        let mergedZapperRules: [String: [String]]
        if let remoteZapperRules = payload.zapperRules {
            mergedZapperRules = Self.mergeZapperRules(
                local: currentContent.zapperRules ?? [:],
                baseline: zapperBaseline ?? [:],
                remote: remoteZapperRules
            )
        } else {
            mergedZapperRules = currentContent.zapperRules ?? [:]
        }
        var mergedZapperDisabled: [String]
        if let remoteZapperDisabledDomains = payload.zapperDisabledDomains {
            mergedZapperDisabled = CloudSyncMerge.strings(
                local: currentContent.zapperDisabledDomains ?? [],
                baseline: zapperDisabledBaseline ?? [],
                remote: remoteZapperDisabledDomains
            )
            // 3.2.3 omits switch-only disabled Zapper hosts (hosts with no saved
            // rules). Keep local rule-less disabled hosts when a 3.x peer uploads.
            if isLegacyRemotePayload {
                let localDisabled = Set(currentContent.zapperDisabledDomains ?? [])
                let hostsWithRules = Set((currentContent.zapperRules ?? [:]).keys).union(Set((payload.zapperRules ?? [:]).keys))
                let switchOnlyDisabled = localDisabled.subtracting(hostsWithRules)
                if !switchOnlyDisabled.isEmpty {
                    mergedZapperDisabled = Array(Set(mergedZapperDisabled).union(switchOnlyDisabled)).sorted()
                }
            }
        } else {
            mergedZapperDisabled = currentContent.zapperDisabledDomains ?? []
        }
        if mergedZapperRules != (currentContent.zapperRules ?? [:])
            || mergedZapperDisabled != (currentContent.zapperDisabledDomains ?? []) {
            didMutateBlockingState = true
        }
        await applyRemoteZapperRules(mergedZapperRules, disabledDomains: mergedZapperDisabled)

        let filtersMutated = try await applyRemoteFilters(
            payload.filters,
            baselineFilters: filtersBaseline,
            localSelectionRevisionAtStart: filterSelectionRevisionAtStart,
            isLegacyRemotePayload: isLegacyRemotePayload,
            adoptLegacyAddresses: adoptingLegacyPayload
        )
        if filtersMutated { didMutateBlockingState = true }

        // User scripts (remote URLs + local imports)
        let keptUnsyncedLocalScripts = await applyRemoteUserScripts(
            payload.userScripts,
            baselineScripts: localPayloadBaseline.userScripts,
            disabledHostsBaseline: localMutationBaseline.userScriptDisabledHosts,
            allowedHostsBaseline: localMutationBaseline.userScriptAllowedHosts,
            localMutationRevisionAtStart: userScriptMutationRevisionAtStart
        )
        applyRemoteDisplayOrders(payload, filters: localMutationBaseline.filterOrder, scripts: localMutationBaseline.scriptOrder)

        if let filterManager,
           filterManager.selectionMutationRevision != filterSelectionRevisionAtStart
        {
            await filterManager.saveFilterLists()
        }

        await ConcurrentLogManager.shared.operation("icloud-download", fields: ["result": "received", "trigger": trigger])

        // Rebuild blockers only when synced blocking/filter state actually changed
        // (or pending changes already existed), so a 3.x peer cannot force redundant
        // full rebuilds on every sync cycle.
        if let filterManager, (didMutateBlockingState || filterManager.hasUnappliedChanges) {
            await filterManager.applyChanges(allowUserInteraction: true)
        } else if let filterManager, didMutateRegexRedirects {
            await filterManager.refreshDNRRules()
        }

        // Save the sync base before building the post-apply local payload so
        // other-platform built-in entries (e.g. AdGuard Mobile Filter on iOS)
        // carried in the base are reflected in finalLocalPayload's hash.
        // Built-in lists it can't name keep their previous baseline
        // (CloudSyncCustomFilterReconciler.baselineSelection), and any 4.0-only
        // field omitted by a 3.x peer carries the previous baseline forward.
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
        base.noAutoplayBlockedSites = base.noAutoplayBlockedSites ?? localPayloadBaseline.noAutoplayBlockedSites
        base.userScriptsDisabledSites = base.userScriptsDisabledSites ?? localPayloadBaseline.userScriptsDisabledSites
        base.cosmeticFilteringSites = base.cosmeticFilteringSites ?? localPayloadBaseline.cosmeticFilteringSites
        base.genericCosmeticFilteringEnabled = base.genericCosmeticFilteringEnabled ?? localPayloadBaseline.genericCosmeticFilteringEnabled
        base.regexRedirectRules = base.regexRedirectRules ?? localPayloadBaseline.regexRedirectRules
        base.settings.isBlockedRequestCountEnabled = base.settings.isBlockedRequestCountEnabled ?? settingsBaseline.isBlockedRequestCountEnabled
        if isLegacyRemotePayload {
            base.settings.tubeCleanerFeatures = base.settings.tubeCleanerFeatures?.carryingForwardMissingNewKeys(
                from: settingsBaseline.tubeCleanerFeatures) ?? settingsBaseline.tubeCleanerFeatures
        }
        saveSyncBase(base)

        // Finalize from a payload that no mutation slipped past: drags made during its awaits are
        // suppressed by isApplyingRemoteChanges, so only the rebuilt payload's hash can reveal them.
        let (finalLocalPayload, finalMutations) = try await stableLocalPayloadAndMutationBaseline()
        let localMutationDuringApply = finalMutations.filterSelection != filterSelectionRevisionAtStart
            || finalMutations.userScripts != userScriptMutationRevisionAtStart
        let localPayloadDiffersFromRemote = finalLocalPayload.contentHash != payload.contentHash

        // Only a fully converged apply can advance the known-synced script baseline.
        if !localMutationDuringApply && !localPayloadDiffersFromRemote {
            acknowledgeRemoteScriptAdditions(additionsAtStart, syncedPayload: payload)
            markDisplayOrdersSynced(payload)
            setLastSyncedLocalUserScriptNames(localUserScriptNames(in: payload))
            setLastSyncedLocalUserScriptIdentities(localUserScriptIdentities(in: payload))
        }

        // A local edit or a guarded section means the remote hash is not current locally.
        if !localMutationDuringApply && !localPayloadDiffersFromRemote {
            defaults.set(payload.contentHash, forKey: Keys.lastLocalHash)
            defaults.set(payload.updatedAt, forKey: Keys.lastLocalUpdatedAt)
            defaults.set(payload.contentHash, forKey: Keys.lastDownloadedHash)
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastDownloadedAt)
            defaults.set(payload.contentHash, forKey: Keys.lastUploadedHash)
            defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastSyncAt)
            markSyncCompleted()
        } else if localPayloadDiffersFromRemote && isLegacyRemotePayload {
            // A 3.x peer overwrote iCloud after our earlier upload. Clear lastUploadedHash
            // so the scheduled upload re-asserts 4.0 state instead of skipping on a stale hash match.
            defaults.removeObject(forKey: Keys.lastUploadedHash)
        }

        // A local userscript that was never synced, or a local toggle made during apply, needs
        // a follow-up upload after the current sync becomes idle.
        if keptUnsyncedLocalScripts {
            scheduleUpload(trigger: "\(trigger)-KeepUnsyncedLocal")
        }
        if (localMutationDuringApply || localPayloadDiffersFromRemote) && !keptUnsyncedLocalScripts {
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
            return left.url == right.url
                && left.name == right.name
                && left.description == right.description
                && left.category == right.category
                && left.isSelected == right.isSelected
                && left.resolvedUpdatesAutomatically == right.resolvedUpdatesAutomatically
                && left.content == right.content
                && (left.languages ?? []) == (right.languages ?? [])
                && left.annoyanceTopic == right.annoyanceTopic
                && left.resolvedUserProvidedName == right.resolvedUserProvidedName
                && left.resolvedUserProvidedDescription == right.resolvedUserProvidedDescription
                && left.siteScope == right.siteScope
        default: return false
        }
    }

    private static func mergeDictionary<Key: Hashable, Value: Equatable>(
        local: [Key: Value],
        baseline: [Key: Value],
        remote: [Key: Value]
    ) -> [Key: Value] {
        var merged = remote
        let keys = Set(baseline.keys).union(local.keys)
        for key in keys where local[key] != baseline[key] {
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

    @discardableResult
    private func applyRemoteFilters(
        _ filters: SyncPayload.Filters,
        baselineFilters: SyncPayload.Filters,
        localSelectionRevisionAtStart: UInt64,
        isLegacyRemotePayload: Bool = false,
        adoptLegacyAddresses: Bool = false
    ) async throws -> Bool {
        // Inline-content reads suspend after capturing filter metadata. Retry if
        // a category edit would otherwise be invisible to conflict detection.
        let currentFilters = try await StableSnapshot.build(
            state: { self.currentFilterLists() },
            value: { try await self.buildPayloadContent().filters }
        ).value
        let baselineCustomByURL = Dictionary(
            baselineFilters.customLists.map { ($0.url, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let currentCustomByURL = Dictionary(
            currentFilters.customLists.map { ($0.url, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let customURLs = Set(baselineCustomByURL.keys).union(currentCustomByURL.keys)
        let locallyChangedCustomURLs = Set(customURLs.filter { url in
            !Self.customFilterEqualForSync(currentCustomByURL[url], baselineCustomByURL[url])
        })

        let currentDeleted = Set(currentFilters.deletedCustomURLs ?? [])
        var mergedDeleted = Set(CloudSyncMerge.strings(
            local: Array(currentDeleted),
            baseline: baselineFilters.deletedCustomURLs ?? [],
            remote: filters.deletedCustomURLs ?? []
        ))
        for url in locallyChangedCustomURLs where currentCustomByURL[url] != nil {
            mergedDeleted.remove(url)
        }
        clearDeletedCustomListURLs(currentDeleted.subtracting(mergedDeleted))
        mergeDeletedCustomListURLs(mergedDeleted.subtracting(currentDeleted))

        let (desiredSelected, knownURLs) = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
            local: currentFilters.selectedURLs,
            baseline: baselineFilters.selectedURLs,
            remote: filters.selectedURLs,
            remoteKnown: filters.knownURLs,
            remoteCustomURLs: Set(filters.customLists.map(\.url)),
            canonicalize: FilterListLoader.canonicalFilterURLString,
            olderVersionsReconcile: { FilterListLoader.threeXAddresses[$0] != nil },
            adoptLegacyAddresses: adoptLegacyAddresses
        )
        let storage = CloudSyncFilterStorageAdapter(filterManager: filterManager, dataManager: dataManager)
        var filterLists = storage.filterLists
        let mayApplyRemoteSelection =
            storage.selectionMutationRevision.map { $0 == localSelectionRevisionAtStart } ?? true
        var selectionChanged = false
        var nonSelectionChanged = false
        var updateSettingsChanged = false
        let liveAutomaticUpdates = Self.builtInAutomaticUpdates(filterLists)
        let automaticUpdates = Self.mergeDictionary(
            local: liveAutomaticUpdates,
            baseline: baselineFilters.automaticUpdates ?? [:],
            remote: filters.automaticUpdates ?? liveAutomaticUpdates
        )
        let liveAutoUpdateOptIns = Self.builtInAutoUpdateOptIns(filterLists)
        let autoUpdateOptIns = Self.mergeDictionary(
            local: liveAutoUpdateOptIns,
            baseline: baselineFilters.autoUpdateOptIns ?? [:],
            remote: filters.autoUpdateOptIns ?? liveAutoUpdateOptIns
        )
        let liveSiteScopes = Self.builtInSiteScopes(filterLists)
        let siteScopes = Self.mergeDictionary(
            local: liveSiteScopes,
            baseline: Self.canonicalSiteScopes(baselineFilters.siteScopes) ?? [:],
            remote: Self.canonicalSiteScopes(filters.siteScopes) ?? liveSiteScopes
        )

        let liveCustomURLs = Set(filterLists.filter(\.isCustom).map { $0.url.absoluteString })
        let urlsToDelete = CloudSyncCustomFilterReconciler.tombstonedURLsToDelete(
            tombstonedURLs: mergedDeleted.subtracting(locallyChangedCustomURLs),
            snapshotCustomURLs: Set(currentCustomByURL.keys),
            liveCustomURLs: liveCustomURLs
        )
        let removed = filterLists.filter { $0.isCustom && urlsToDelete.contains($0.url.absoluteString) }
        if !removed.isEmpty {
            removed.forEach { Self.deleteInlineUserListContentIfNeeded(urlString: $0.url.absoluteString) }
            filterLists.removeAll { $0.isCustom && urlsToDelete.contains($0.url.absoluteString) }
            nonSelectionChanged = true
        }

        var adoptedHandoverIDs: Set<UUID> = []
        for index in filterLists.indices where !filterLists[index].isCustom {
            let url = FilterListLoader.canonicalFilterURLString(filterLists[index].url.absoluteString)
            if let enabled = automaticUpdates[url], filterLists[index].updatesAutomatically != enabled {
                filterLists[index].updatesAutomatically = enabled
                updateSettingsChanged = true
            }
            let optIn = filterLists[index].updatesAutomatically && (autoUpdateOptIns[url] ?? false)
            if filterLists[index].autoUpdateOptIn != optIn {
                filterLists[index].autoUpdateOptIn = optIn
                updateSettingsChanged = true
            }
            let scope = siteScopes[url] ?? .unscoped
            if SyncPayload.SiteScope.of(filterLists[index]) != scope {
                scope.apply(to: &filterLists[index])
                updateSettingsChanged = true
            }
            guard knownURLs.contains(url), mayApplyRemoteSelection else { continue }
            let selected = desiredSelected.contains(url)
            if filterLists[index].isSelected != selected {
                filterLists[index].isSelected = selected
                selectionChanged = true
            }
            if adoptLegacyAddresses && selected && FilterListLoader.isReplacedList(filterLists[index]) {
                adoptedHandoverIDs.insert(filterLists[index].id)
            }
        }
        // When adopting a 3.x iCloud payload on a fresh 4.0 device, map withdrawn
        // selected AdGuard lists (Tracking Protection, Russian, Ukrainian, macOS Mobile)
        // to their 4.0 catalog replacements instead of dropping them.
        if adoptLegacyAddresses && mayApplyRemoteSelection {
            var adoptedReplacementNames: Set<String> = []
            for selectedURL in filters.selectedURLs {
                if let replacements = FilterListLoader.withdrawnReplacementNames(forURL: selectedURL) {
                    adoptedReplacementNames.formUnion(replacements)
                }
            }
            for index in filterLists.indices where !filterLists[index].isCustom && adoptedReplacementNames.contains(filterLists[index].name) {
                if !filterLists[index].isSelected {
                    filterLists[index].isSelected = true
                    selectionChanged = true
                }
            }
            if !adoptedHandoverIDs.isEmpty, let filterManager {
                filterManager.adGuardHandoverPending.formUnion(adoptedHandoverIDs)
            }
        }

        for remoteCustom in importableCustomLists(filters.customLists, builtIns: filterLists) {
            guard !locallyChangedCustomURLs.contains(remoteCustom.url),
                  !mergedDeleted.contains(remoteCustom.url),
                  let url = URL(string: remoteCustom.url),
                  url.scheme != "wblock-invalid-filter" else { continue }
            if let inlineID = Self.inlineUserListID(from: remoteCustom.url) {
                guard let content = remoteCustom.content else { continue }
                Self.writeInlineUserListContent(id: inlineID, content: content)
            }
            let category = remoteCustom.resolvedCategory
            var existingUpdatesAutomatically: Bool?
            var existingAutoUpdateOptIn: Bool?
            if var index = filterLists.firstIndex(where: {
                $0.isCustom && $0.url.absoluteString == remoteCustom.url
            }) {
                existingUpdatesAutomatically = filterLists[index].updatesAutomatically
                existingAutoUpdateOptIn = filterLists[index].autoUpdateOptIn
                if let inlineID = Self.inlineUserListID(from: remoteCustom.url),
                   filterLists[index].id != inlineID
                {
                    let oldID = filterLists[index].id
                    filterLists.removeAll { $0.id == oldID }
                    nonSelectionChanged = true
                    index = filterLists.endIndex
                }
                if index < filterLists.endIndex {
                    if let enabled = remoteCustom.updatesAutomatically,
                       filterLists[index].updatesAutomatically == (baselineCustomByURL[remoteCustom.url]?.resolvedUpdatesAutomatically ?? true),
                       filterLists[index].updatesAutomatically != enabled {
                        filterLists[index].updatesAutomatically = enabled
                        updateSettingsChanged = true
                    }
                    if let optIn = remoteCustom.autoUpdateOptIn {
                        let baselineOptIn = baselineCustomByURL[remoteCustom.url]?.resolvedAutoUpdateOptIn ?? false
                        let desiredOptIn = filterLists[index].updatesAutomatically && optIn
                        if filterLists[index].autoUpdateOptIn == baselineOptIn,
                           filterLists[index].autoUpdateOptIn != desiredOptIn {
                            filterLists[index].autoUpdateOptIn = desiredOptIn
                            updateSettingsChanged = true
                        }
                    } else if !filterLists[index].updatesAutomatically && filterLists[index].autoUpdateOptIn {
                        filterLists[index].autoUpdateOptIn = false
                        updateSettingsChanged = true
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
                    if let scope = remoteCustom.siteScope, scope != SyncPayload.SiteScope.of(filterLists[index]) {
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

        guard selectionChanged || nonSelectionChanged || updateSettingsChanged else { return false }
        await storage.commit(
            filterLists,
            selectionChanged: selectionChanged,
            nonSelectionChanged: nonSelectionChanged
        )
        return true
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

    private static func builtInAutomaticUpdates(_ filters: [FilterList]) -> [String: Bool] {
        Dictionary(
            filters.filter { !$0.isCustom }.map { (filterOrderKey($0), $0.updatesAutomatically) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    private static func builtInAutoUpdateOptIns(_ filters: [FilterList]) -> [String: Bool] {
        Dictionary(
            filters.filter { !$0.isCustom }.map { (filterOrderKey($0), $0.updatesAutomatically && $0.autoUpdateOptIn) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    /// Non-default site scopes of the built-in lists, keyed like `builtInAutomaticUpdates`.
    private static func builtInSiteScopes(_ filters: [FilterList]) -> [String: SyncPayload.SiteScope] {
        Dictionary(
            filters.filter { !$0.isCustom }.compactMap { list -> (String, SyncPayload.SiteScope)? in
                let scope = SyncPayload.SiteScope.of(list)
                return scope == .unscoped ? nil : (filterOrderKey(list), scope)
            },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    /// Re-keys scopes by canonical URL so a 3.x address and its 4.0 successor match.
    private static func canonicalSiteScopes(
        _ scopes: [String: SyncPayload.SiteScope]?
    ) -> [String: SyncPayload.SiteScope]? {
        scopes.map { scopes in
            Dictionary(
                scopes.map { (FilterListLoader.canonicalFilterURLString($0.key), $0.value) },
                uniquingKeysWith: { _, latest in latest }
            )
        }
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
        localMutationRevisionAtStart: UInt64
    ) async {
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return }
        if let name, let current = userScriptManager.userScripts.first(where: { $0.id == script.id }),
           current.name != name || current.description != (description ?? current.description) {
            // Custom URL scripts carry user-edited display metadata (#869).
            await userScriptManager.setUserScriptMetadataOverrides(
                for: script.id,
                name: name,
                description: description ?? current.description,
                author: current.metadataAuthorOverride,
                homepage: current.metadataHomepageOverride,
                origin: .remoteSync
            )
            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return }
        }
        await userScriptManager.setUserScript(
            script,
            isEnabled: syncUserScriptEnabledStates ? isEnabled : script.isEnabled,
            origin: .remoteSync
        )
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return }
        await userScriptManager.setUserScript(
            script,
            updatesAutomatically: updatesAutomatically,
            autoUpdateOptIn: autoUpdateOptIn,
            origin: .remoteSync
        )
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { return }
        if let category,
           let resolvedCategory = FilterListCategory(rawValue: category) {
            await userScriptManager.setUserScript(script, category: resolvedCategory, origin: .remoteSync)
        }
    }

    @discardableResult
    private func applyRemoteUserScripts(
        _ scripts: SyncPayload.UserScripts,
        baselineScripts: SyncPayload.UserScripts,
        disabledHostsBaseline: [String: [String]],
        allowedHostsBaseline: [String: [String]],
        localMutationRevisionAtStart: UInt64
    ) async -> Bool {
        let remoteDeletedURLs = Set(scripts.deletedRemoteURLs ?? [])
        let remoteRemoteScriptURLs = Set(scripts.remote.map(\.url))
        let localRemoteScriptURLs = currentLocalRemoteUserScriptURLs()
        let locallyAddedURLs = Set(pendingRemoteScriptAdditions().keys)
        let localDeletionsSinceSnapshot = deletedRemoteUserScriptURLSet().subtracting(
            Set((baselineScripts.deletedRemoteURLs ?? []).map(CloudSyncRemoteUserScriptReconciler.normalizedURL))
        )

        let deletedRemoteURLsToClear =
            CloudSyncRemoteUserScriptReconciler.deletedURLsToClearDuringReconciliation(
                existingDeletedURLs: deletedRemoteUserScriptURLSet(),
                remoteRemoteScriptURLs: remoteRemoteScriptURLs,
                localRemoteScriptURLs: localRemoteScriptURLs,
                locallyAddedURLs: locallyAddedURLs
            )
        if !deletedRemoteURLsToClear.isEmpty {
            clearDeletedRemoteUserScriptURLs(deletedRemoteURLsToClear.subtracting(localDeletionsSinceSnapshot))
        }

        let remoteDeletedURLsToMerge =
            CloudSyncRemoteUserScriptReconciler.deletedURLsToMergeDuringRemoteApply(
                remoteDeletedURLs: remoteDeletedURLs,
                remoteRemoteScriptURLs: remoteRemoteScriptURLs,
                localRemoteScriptURLs: localRemoteScriptURLs,
                locallyAddedURLs: locallyAddedURLs
            )
        if !remoteDeletedURLsToMerge.isEmpty {
            mergeDeletedRemoteUserScriptURLs(remoteDeletedURLsToMerge)
        }
        let deletedRemoteURLs = deletedRemoteUserScriptURLSet()

        if !deletedRemoteURLs.isEmpty {
            let scriptsToDelete = userScriptManager.userScripts.filter { script in
                guard !script.isLocal, let urlString = script.url?.absoluteString else {
                    return false
                }
                return deletedRemoteURLs.contains(
                    CloudSyncRemoteUserScriptReconciler.normalizedURL(urlString))
            }
            for script in scriptsToDelete {
                guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { continue }
                await userScriptManager.removeUserScript(script, origin: .remoteSync)
            }
        }

        let remoteDeletedLocalNames = Set(scripts.deletedLocalNames ?? [])
        let remoteDeletedLocalIdentities = Set(scripts.deletedLocalIdentities ?? [])
        let currentLocalScripts = await userScriptManager.cloudSyncLocalUserScripts()
        let localNames = currentLocalScripts.map(\.name)
        let currentLocalModels = currentLocalScripts.map(CloudSyncLocalUserScript.init)
        let remoteLocalScripts = scripts.local

        let deletedLocalNamesToClear =
            CloudSyncLocalUserScriptReconciler.deletedNamesToClearDuringReconciliation(
                existingDeletedNames: deletedLocalUserScriptNameSet(),
                remoteLocalScripts: remoteLocalScripts,
                localNames: localNames,
                remoteDeletedNames: remoteDeletedLocalNames
            )
        if !deletedLocalNamesToClear.isEmpty {
            clearDeletedLocalUserScriptNames(deletedLocalNamesToClear)
        }

        let deletedLocalIdentitiesToClear =
            CloudSyncLocalUserScriptReconciler.deletedIdentitiesToClearDuringReconciliation(
                existingDeletedIdentities: deletedLocalUserScriptIdentitySet(),
                remoteLocalScripts: remoteLocalScripts,
                localScripts: currentLocalModels,
                remoteDeletedIdentities: remoteDeletedLocalIdentities
            )
        if !deletedLocalIdentitiesToClear.isEmpty {
            clearDeletedLocalUserScriptIdentities(deletedLocalIdentitiesToClear)
        }

        let remoteDeletedLocalNamesToMerge =
            CloudSyncLocalUserScriptReconciler.deletedNamesToMergeDuringRemoteApply(
                remoteDeletedNames: remoteDeletedLocalNames,
                remoteLocalScripts: remoteLocalScripts,
                localNames: localNames
            )
        if !remoteDeletedLocalNamesToMerge.isEmpty {
            mergeDeletedLocalUserScriptNames(remoteDeletedLocalNamesToMerge)
        }

        let remoteDeletedLocalIdentitiesToMerge =
            CloudSyncLocalUserScriptReconciler.deletedIdentitiesToMergeDuringRemoteApply(
                remoteDeletedIdentities: remoteDeletedLocalIdentities,
                remoteLocalScripts: remoteLocalScripts,
                localScripts: currentLocalModels
            )
        if !remoteDeletedLocalIdentitiesToMerge.isEmpty {
            mergeDeletedLocalUserScriptIdentities(remoteDeletedLocalIdentitiesToMerge)
        }

        let desiredRemoteScripts = scripts.remote.filter { remote in
            let normalizedURL = CloudSyncRemoteUserScriptReconciler.normalizedURL(remote.url)
            guard !normalizedURL.isEmpty, !deletedRemoteURLs.contains(normalizedURL) else {
                return false
            }
            return CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) != nil
        }

        for remote in desiredRemoteScripts {
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { continue }
            if let existing = userScriptManager.userScripts.first(where: { $0.url == url }) {
                await applyRemoteUserScriptState(
                    existing,
                    isEnabled: remote.isEnabled,
                    updatesAutomatically: remote.resolvedUpdatesAutomatically,
                    autoUpdateOptIn: remote.resolvedAutoUpdateOptIn,
                    category: remote.category,
                    name: remote.name,
                    description: remote.description,
                    localMutationRevisionAtStart: localMutationRevisionAtStart
                )
            }
        }

        let missingRemoteScripts = desiredRemoteScripts.filter { remote in
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { return false }
            guard userScriptManager.isSupportedOnCurrentOS(url: url) else { return false }
            return userScriptManager.userScripts.first(where: { $0.url == url }) == nil
        }

        if !missingRemoteScripts.isEmpty {
            let manager = userScriptManager
            await boundedConcurrentForEach(missingRemoteScripts, operation: { remote in
                guard await manager.currentLocalSyncMutationRevision() == localMutationRevisionAtStart else { return }
                guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { return }
                await manager.addUserScript(from: url, origin: .remoteSync)
            }, onResult: { _ in })

            for remote in missingRemoteScripts {
                guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { continue }
                if let added = userScriptManager.userScripts.first(where: { $0.url == url }) {
                    await applyRemoteUserScriptState(
                        added,
                        isEnabled: remote.isEnabled,
                        updatesAutomatically: remote.resolvedUpdatesAutomatically,
                        autoUpdateOptIn: remote.resolvedAutoUpdateOptIn,
                        category: remote.category,
                        name: remote.name,
                        description: remote.description,
                        localMutationRevisionAtStart: localMutationRevisionAtStart
                    )
                }
            }
        }

        let deletedLocalNames = deletedLocalUserScriptNameSet()
        let deletedLocalIdentities = deletedLocalUserScriptIdentitySet()
        let lastSyncedNames = lastSyncedLocalUserScriptNameSet()
        let lastSyncedIdentities = lastSyncedLocalUserScriptIdentitySet()
        let localScriptsToDelete = CloudSyncLocalUserScriptReconciler.localScriptsToDeleteDuringRemoteApply(
            localScripts: currentLocalScripts.map(CloudSyncLocalUserScript.init),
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

        if !localScriptsToDelete.isEmpty {
            let scriptsToDelete = currentLocalScripts.filter { script in
                let identity = CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity)
                return localScriptsToDelete.contains(
                    identity ?? CloudSyncLocalUserScriptReconciler.normalizedName(script.name))
            }
            for script in scriptsToDelete {
                guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { continue }
                await userScriptManager.removeUserScript(script, origin: .remoteSync)
            }
        }

        let restorableRemoteLocalScripts = CloudSyncLocalUserScriptReconciler.remoteScriptsAllowedAfterTombstones(
            remoteLocalScripts,
            deletedNames: deletedLocalNames,
            deletedIdentities: deletedLocalIdentities
        )
        for local in restorableRemoteLocalScripts {
            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { continue }
            let existing = userScriptManager.userScripts.first(where: {
                CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local)
            })
            if let existing, existing.content == local.content {
                await applyRemoteUserScriptState(
                    existing,
                    isEnabled: local.isEnabled,
                    updatesAutomatically: local.resolvedUpdatesAutomatically,
                    category: local.category,
                    localMutationRevisionAtStart: localMutationRevisionAtStart
                )
                if userScriptManager.localMutationRevision == localMutationRevisionAtStart {
                    let metadata = CloudSyncLocalUserScriptReconciler.metadataOverrides(existing: existing, remote: local)
                    _ = await userScriptManager.setUserScriptMetadataOverrides(
                        for: existing.id,
                        name: metadata.name,
                        description: metadata.description,
                        author: metadata.author,
                        homepage: metadata.homepage,
                        origin: .remoteSync
                    )
                }
                continue
            }

            guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else { continue }
            _ = await userScriptManager.addUserScript(
                fromSourceContent: local.content,
                nameOverride: local.name,
                descriptionOverride: local.description ?? existing?.description,
                category: local.category.flatMap(FilterListCategory.init(rawValue:)),
                localImportIdentity: local.localImportIdentity,
                legacyLocalImportMatching: local.localImportIdentity == nil,
                origin: .remoteSync
            )

            if let imported = userScriptManager.userScripts.first(where: {
                CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local)
            }) {
                await applyRemoteUserScriptState(
                    imported,
                    isEnabled: local.isEnabled,
                    updatesAutomatically: local.resolvedUpdatesAutomatically,
                    category: local.category,
                    localMutationRevisionAtStart: localMutationRevisionAtStart
                )
            }
        }

        var desiredDisabledHostsByScriptID: [String: [String]] = [:]
        var desiredSiteAccessByScriptID: [String: UserScriptSiteAccess] = [:]
        for remote in scripts.remote {
            let disabledHosts = remote.disabledHosts
            guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { continue }
            guard let script = userScriptManager.userScripts.first(where: { $0.url == url }) else { continue }
            desiredDisabledHostsByScriptID[script.id.uuidString] = disabledHosts
            desiredSiteAccessByScriptID[script.id.uuidString] = remote.siteAccess
        }

        for local in scripts.local {
            let disabledHosts = local.disabledHosts
            let localModel = local
            guard restorableRemoteLocalScripts.contains(where: {
                CloudSyncLocalUserScriptReconciler.matches(existing: localModel, remote: $0)
            }),
            let script = userScriptManager.userScripts.first(where: {
                CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: localModel)
            }) else {
                continue
            }
            desiredDisabledHostsByScriptID[script.id.uuidString] = disabledHosts
            desiredSiteAccessByScriptID[script.id.uuidString] = local.siteAccess
        }
        guard userScriptManager.localMutationRevision == localMutationRevisionAtStart else {
            return true
        }
        await dataManager.applyCloudUserScriptDisabledHosts(
            desired: desiredDisabledHostsByScriptID,
            baseline: disabledHostsBaseline
        )
        await dataManager.applyCloudUserScriptSiteAccess(
            desired: desiredSiteAccessByScriptID, baseline: allowedHostsBaseline
        )

        // Report whether any never-synced local scripts were kept so the caller can schedule an
        // upload to propagate them to the cloud (#437).
        return !keptUnsyncedLocalScripts.isEmpty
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

    private func applyRemoteZapperRules(_ zapperRules: [String: [String]], disabledDomains: [String]?) async {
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
            disabledByHost = Dictionary(
                uniqueKeysWithValues: normalizedRemoteRules.keys.map { ($0, disabledDomainSet.contains($0)) }
            )
        }
        await dataManager.applyZapperRulesBatch(
            hostsToDelete: currentDomains.subtracting(remoteDomains).sorted(),
            rulesByHost: normalizedRemoteRules,
            disabledByHost: disabledByHost
        )

        await ZapperRuleManager.shared.refreshNow()
    }

    private func reconcileMissingDefinitionsIfNeeded(from remotePayload: SyncPayload) async {
        // Import missing custom filter lists and userscripts before uploading so we don't
        // accidentally drop them from the single shared CloudKit payload.
        let filterSelectionRevisionAtStart = filterManager?.selectionMutationRevision ?? 0
        let userScriptMutationRevisionAtStart = userScriptManager.localMutationRevision
        // After the imports below, so newly imported items are ordered too.
        defer { adoptServerDisplayOrders(remotePayload) }

        let localCustomURLs = currentLocalCustomURLs()
        let remoteCustomURLs = Set(remotePayload.filters.customLists.map(\.url))
        clearDeletedCustomListURLs(CloudSyncCustomFilterReconciler.deletedURLsToClearDuringReconciliation(
            existingDeletedURLMarkers: loadDeletedCustomURLMarkers(), remoteCustomURLs: remoteCustomURLs,
            localCustomURLs: localCustomURLs, remoteUpdatedAt: remotePayload.updatedAt))
        mergeDeletedCustomListURLs(CloudSyncCustomFilterReconciler.deletedURLsToMergeDuringUploadReconciliation(
            remoteDeletedURLs: Set(remotePayload.filters.deletedCustomURLs ?? []), localCustomURLs: localCustomURLs.union(remoteCustomURLs)))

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
            let liveCustomURLs = Set(filterLists.filter(\.isCustom).map { $0.url.absoluteString })
            let urlsToDelete = CloudSyncCustomFilterReconciler.tombstonedURLsToDelete(
                tombstonedURLs: deletedCustomURLs,
                snapshotCustomURLs: localCustomURLs,
                liveCustomURLs: liveCustomURLs
            )
            let removed = filterLists.filter { $0.isCustom && urlsToDelete.contains($0.url.absoluteString) }
            if !removed.isEmpty {
                removed.forEach { Self.deleteInlineUserListContentIfNeeded(urlString: $0.url.absoluteString) }
                filterLists.removeAll { $0.isCustom && urlsToDelete.contains($0.url.absoluteString) }
                await storage.commit(filterLists, nonSelectionChanged: true)
            }
        }

        let deletedLocalNames = deletedLocalUserScriptNameSet()
        let deletedLocalIdentities = deletedLocalUserScriptIdentitySet()
        if !deletedLocalNames.isEmpty || !deletedLocalIdentities.isEmpty {
            let scriptsToDelete = userScriptManager.userScripts.filter { script in
                guard script.isLocal else { return false }
                if let identity = CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity) {
                    return deletedLocalIdentities.contains(identity)
                }
                return deletedLocalNames.contains(
                    CloudSyncLocalUserScriptReconciler.normalizedName(script.name))
            }
            for script in scriptsToDelete {
                guard userScriptManager.localMutationRevision == userScriptMutationRevisionAtStart else { break }
                await userScriptManager.removeUserScript(script, origin: .remoteSync)
            }
        }

        let remoteCustoms = importableCustomLists(remotePayload.filters.customLists, builtIns: currentFilterLists())
        let missingCustoms = remoteCustoms.filter {
            !deletedCustomURLs.contains($0.url) && !localCustomURLs.contains($0.url)
        }

        let localRemoteScriptURLs = currentLocalRemoteUserScriptURLs()
        let locallyAddedURLs = Set(pendingRemoteScriptAdditions().keys)
        let remoteRemoteScripts = remotePayload.userScripts.remote
        let remoteDeletedRemoteURLs = Set(remotePayload.userScripts.deletedRemoteURLs ?? [])

        clearDeletedRemoteUserScriptURLs(CloudSyncRemoteUserScriptReconciler.deletedURLsToClearDuringUploadReconciliation(
            existingDeletedURLs: deletedRemoteUserScriptURLSet(), localRemoteScriptURLs: localRemoteScriptURLs, locallyAddedURLs: locallyAddedURLs))
        mergeDeletedRemoteUserScriptURLs(CloudSyncRemoteUserScriptReconciler.deletedURLsToMergeDuringUploadReconciliation(
            remoteDeletedURLs: remoteDeletedRemoteURLs, localRemoteScriptURLs: localRemoteScriptURLs, locallyAddedURLs: locallyAddedURLs))

        let deletedRemoteURLs = deletedRemoteUserScriptURLSet()
        if !deletedRemoteURLs.isEmpty {
            for script in userScriptManager.userScripts where !script.isLocal {
                guard userScriptManager.localMutationRevision == userScriptMutationRevisionAtStart else { break }
                if let urlString = script.url?.absoluteString,
                   deletedRemoteURLs.contains(CloudSyncRemoteUserScriptReconciler.normalizedURL(urlString)) {
                    await userScriptManager.removeUserScript(script, origin: .remoteSync)
                }
            }
        }

        let missingRemoteScripts = remoteRemoteScripts.filter { remote in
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
            remoteScripts: remotePayload.userScripts.local, localScripts: currentLocalScripts,
            deletedNames: deletedLocalNames, deletedIdentities: deletedLocalIdentities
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

        if !missingRemoteScripts.isEmpty {
            let manager = userScriptManager
            await boundedConcurrentForEach(missingRemoteScripts, operation: { remote in
                guard await manager.currentLocalSyncMutationRevision() == userScriptMutationRevisionAtStart else { return }
                guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { return }
                await manager.addUserScript(from: url, origin: .remoteSync)
            }, onResult: { _ in })

            for remote in missingRemoteScripts {
                guard userScriptManager.localMutationRevision == userScriptMutationRevisionAtStart else { break }
                guard let url = CloudSyncRemoteUserScriptReconciler.canonicalURL(remote.url) else { continue }
                if let added = userScriptManager.userScripts.first(where: { $0.url == url }) {
                    await applyRemoteUserScriptState(
                        added,
                        isEnabled: remote.isEnabled,
                        updatesAutomatically: remote.resolvedUpdatesAutomatically,
                        autoUpdateOptIn: remote.resolvedAutoUpdateOptIn,
                        category: remote.category,
                        name: remote.name,
                        description: remote.description,
                        localMutationRevisionAtStart: userScriptMutationRevisionAtStart
                    )
                }
            }
        }

        for local in missingLocalScripts {
            guard userScriptManager.localMutationRevision == userScriptMutationRevisionAtStart else { break }
            _ = await userScriptManager.addUserScript(
                fromSourceContent: local.content,
                nameOverride: local.name,
                descriptionOverride: local.description,
                category: local.category.flatMap(FilterListCategory.init(rawValue:)),
                localImportIdentity: local.localImportIdentity,
                legacyLocalImportMatching: local.localImportIdentity == nil,
                origin: .remoteSync
            )
            guard userScriptManager.localMutationRevision == userScriptMutationRevisionAtStart else { break }
            if let imported = userScriptManager.userScripts.first(where: {
                CloudSyncLocalUserScriptReconciler.matches(existing: $0, remote: local)
            }) {
                await applyRemoteUserScriptState(
                    imported,
                    isEnabled: local.isEnabled,
                    updatesAutomatically: local.resolvedUpdatesAutomatically,
                    category: local.category,
                    localMutationRevisionAtStart: userScriptMutationRevisionAtStart
                )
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
        var automaticUpdates = Self.builtInAutomaticUpdates(filterLists)
        var autoUpdateOptIns = Self.builtInAutoUpdateOptIns(filterLists)
        var siteScopes = Self.builtInSiteScopes(filterLists)

        // Preserve platform-only built-ins (e.g. AdGuard Mobile Filter on macOS) and
        // any temporarily deferred pending-handover entries from the last sync base.
        let preservedFromBaseURLs = FilterListLoader.otherPlatformBuiltInURLs
            .subtracting(localBuiltInCanonicalURLs)
            .union(deferredHandoverURLs)
        if !preservedFromBaseURLs.isEmpty, let baseFilters = loadSyncBase()?.filters {
            let baseKnown = Set((baseFilters.knownURLs ?? []).map(FilterListLoader.canonicalFilterURLString))
            let baseSelected = Set(baseFilters.selectedURLs.map(FilterListLoader.canonicalFilterURLString))
            let baseAutoUpdates = baseFilters.automaticUpdates.map {
                Dictionary($0.map { (FilterListLoader.canonicalFilterURLString($0.key), $0.value) },
                           uniquingKeysWith: { _, latest in latest })
            } ?? [:]
            let baseAutoUpdateOptIns = baseFilters.autoUpdateOptIns.map {
                Dictionary($0.map { (FilterListLoader.canonicalFilterURLString($0.key), $0.value) },
                           uniquingKeysWith: { _, latest in latest })
            } ?? [:]
            let baseSiteScopes = Self.canonicalSiteScopes(baseFilters.siteScopes) ?? [:]
            for url in preservedFromBaseURLs {
                if baseKnown.contains(url) {
                    knownURLSet.insert(FilterListLoader.syncAddress(url))
                }
                if baseSelected.contains(url) {
                    selectedURLSet.insert(FilterListLoader.syncAddress(url))
                }
                if !localBuiltInCanonicalURLs.contains(url) {
                    if let enabled = baseAutoUpdates[url] {
                        automaticUpdates[url] = enabled
                    }
                    if let optIn = baseAutoUpdateOptIns[url] {
                        autoUpdateOptIns[url] = optIn
                    }
                    if let scope = baseSiteScopes[url] {
                        siteScopes[url] = scope
                    }
                }
            }
        }
        let knownURLs = knownURLSet.sorted()
        let selectedURLs = selectedURLSet.sorted()

        let customListURLs = filterLists
            .filter(\.isCustom)
            .filter { !deletedCustomURLSet().contains($0.url.absoluteString) }
            .map { $0.url.absoluteString }

        // Inline list contents are read from disk; fetch them off the main actor so
        // large lists don't block the UI while the payload is assembled.
        let inlineContents = try await Self.readInlineUserListContents(for: customListURLs)

        let customLists = filterLists
            .filter(\.isCustom)
            .filter { !deletedCustomURLSet().contains($0.url.absoluteString) }
            .map { list in
                SyncPayload.CustomFilterList(
                    url: list.url.absoluteString,
                    name: list.name,
                    description: list.description.isEmpty ? nil : list.description,
                    category: list.category.rawValue,
                    isSelected: list.isSelected,
                    updatesAutomatically: list.updatesAutomatically,
                    userProvidedName: list.hasUserProvidedName,
                    userProvidedDescription: list.hasUserProvidedDescription,
                    content: inlineContents[list.url.absoluteString],
                    languages: list.languages.isEmpty ? nil : list.languages,
                    annoyanceTopic: list.category == .annoyances ? list.annoyanceTopic : nil,
                    siteScope: SyncPayload.SiteScope.of(list),
                    autoUpdateOptIn: (list.updatesAutomatically && list.autoUpdateOptIn) ? true : nil
                )
            }
            .sorted { $0.url < $1.url }

        let deletedCustomURLs = Array(deletedCustomURLSet()).sorted()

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
        let localScripts = currentLocalScripts
            .filter { script in
                guard script.isLocal else { return false }
                if let identity = CloudSyncLocalUserScriptReconciler.normalizedIdentity(script.localImportIdentity) {
                    return !deletedLocalIdentitiesSet.contains(identity)
                }
                return !deletedLocalNamesSet.contains(
                    CloudSyncLocalUserScriptReconciler.normalizedName(script.name)
                )
            }
            .map { script in
                let disabledHosts = Self.normalizedDisabledHosts(
                    userScriptDisabledHosts[script.id.uuidString] ?? [])
                return SyncPayload.LocalUserScript(
                    name: script.name,
                    content: script.content,
                    isEnabled: syncUserScriptEnabledStates ? script.isEnabled : CloudSyncUserScriptEnabledStatePolicy.projectedState(
                        localValue: script.isEnabled,
                        key: CloudSyncUserScriptEnabledStatePolicy.localKey(identity: script.localImportIdentity, name: script.name),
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
        let deletedRemoteURLs = Array(deletedRemoteUserScriptURLSet()).sorted()
        let userScripts = SyncPayload.UserScripts(
            remote: remoteScripts,
            local: localScripts,
            deletedLocalNames: deletedLocalNames.isEmpty ? nil : deletedLocalNames,
            deletedLocalIdentities: deletedLocalIdentities.isEmpty ? nil : deletedLocalIdentities,
            deletedRemoteURLs: deletedRemoteURLs.isEmpty ? nil : deletedRemoteURLs,
            order: ListDisplayOrder.exportedKeys(
                orderableUserScripts, order: ListDisplayOrder.saved(ListDisplayOrder.scriptsKey),
                key: CloudSyncUserScriptEnabledStatePolicy.key(for:))
        )

        let whitelistDomains = dataManager.getWhitelistedDomains().sorted()
        let filterDisabledDomains = dataManager.filterDisabledSites.sorted()
        let noAutoplayEnabled = dataManager.isNoAutoplayEnabled
        let noAutoplayAllowedSites = dataManager.noAutoplayAllowedSites.sorted()
        let zapperRules = Self.normalizedZapperRules(
            Dictionary(
                uniqueKeysWithValues: dataManager.getZapperDomains().map { domain in
                    (domain, dataManager.getZapperRules(forHost: domain))
                }
            )
        )
        let zapperDisabledDomains = dataManager.getDisabledZapperDomains()
        let cosmetic = CosmeticFilteringPreference.sites()
        let regexRedirectRules = CloudSyncRegexRedirectPolicy.projectedRules(
            syncEnabled: syncRegexRedirects,
            local: RegexRedirectPreference.rules(),
            shared: loadSharedRegexRedirectRules()
        )

        return SyncPayload.Content(
            settings: settings,
            filters: filters,
            userScripts: userScripts,
            whitelistDomains: whitelistDomains,
            filterDisabledDomains: filterDisabledDomains,
            noAutoplayEnabled: noAutoplayEnabled,
            noAutoplayAllowedSites: noAutoplayAllowedSites,
            globalPrivacyControlEnabled: dataManager.isGlobalPrivacyControlEnabled,
            zapperRules: zapperRules,
            zapperDisabledDomains: zapperDisabledDomains,
            noAutoplayBlockedSites: dataManager.noAutoplayBlockedSites.sorted(),
            userScriptsDisabledSites: dataManager.userScriptsDisabledSites.sorted(),
            cosmeticFilteringSites: SyncPayload.CosmeticSites(
                selectedSites: cosmetic.selectedSites,
                excludedSites: cosmetic.excludedSites,
                onlySelectedSites: cosmetic.onlySelectedSites
            ),
            genericCosmeticFilteringEnabled: cosmetic.includesGeneric,
            regexRedirectRules: regexRedirectRules
        )
    }

    private func currentFilterLists() -> [FilterList] {
        if let filterManager {
            return filterManager.filterLists
        }
        return dataManager.getFilterLists()
    }

    private func currentLocalCustomURLs() -> Set<String> {
        Set(currentFilterLists().filter(\.isCustom).map { $0.url.absoluteString })
    }

    private func currentLocalRemoteUserScriptURLs() -> Set<String> {
        Set(
            userScriptManager.userScripts.compactMap { script in
                guard !script.isLocal, let url = script.url else { return nil }
                let normalized = CloudSyncRemoteUserScriptReconciler.normalizedURL(
                    url.absoluteString)
                return normalized.isEmpty ? nil : normalized
            }
        )
    }

    private static func normalizedZapperRules(_ rulesByDomain: [String: [String]]) -> [String: [String]] {
        var normalized: [String: [String]] = [:]

        for (domain, rules) in rulesByDomain {
            let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedDomain.isEmpty else { continue }

            let cleanedRules = Array(
                Set(
                    rules.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                )
            ).sorted()

            if !cleanedRules.isEmpty {
                normalized[trimmedDomain] = cleanedRules
            }
        }

        return normalized
    }

    private static func normalizedDisabledHosts(_ hosts: [String]) -> [String] {
        Array(Set(hosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }))
            .sorted()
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

    /// Saves the record, resolving `.serverRecordChanged` conflicts by reconciling the
    /// server's definitions into local state and rebuilding the payload before retrying.
    /// Returns the payload that was actually saved, which may differ from the input when a
    /// conflict was merged. Bounding the retries prevents the unbounded recursion that the
    /// old retry-without-increment path could enter. Reconciling before the retry keeps a
    /// concurrently-updated remote record's definitions from being dropped by the
    /// single-payload overwrite.
    private func saveRecordWithConflictResolution(
        _ record: CKRecord,
        payload: SyncPayload,
        encodedData: Data,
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
                logger.info("Server record changed; reconciling definitions and retrying save (attempt \(conflictRetries, privacy: .public) of \(maxConflictRetries, privacy: .public))")
                if let serverPayload = try? await decodePayload(from: serverRecord) {
                    try ensureRemotePayloadSchemaCompatible(serverPayload)
                    refreshSharedUserScriptEnabledStates(from: serverPayload)
                    refreshSharedRegexRedirectRules(from: serverPayload)
                    await reconcileMissingDefinitionsIfNeeded(from: serverPayload)
                }
                currentPayload = try await buildPayloadRefreshingSnapshot()
                var mutableRecord = serverRecord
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

    private func decodePayload(from record: CKRecord) async throws -> SyncPayload? {
        guard let asset = record["payload"] as? CKAsset, let url = asset.fileURL else { return nil }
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
    }

    private func refreshLastSyncDateFromDefaults() {
        let lastSyncAt = defaults.double(forKey: Keys.lastSyncAt)
        lastSyncDate = lastSyncAt > 0 ? Date(timeIntervalSince1970: lastSyncAt) : nil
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
        if statusState.isActive {
            refreshLastSyncDateFromDefaults()
        } else {
            lastSyncDate = nil
        }
        applyStatusState()
    }

    private func markSyncFailed(_ error: Error) {
        setLastSyncError(error)
        statusState.markError()
        applyStatusState()
    }

    private func refreshStatusFromDefaults() {
        statusState.refreshFromDefaults(isCloudKitAvailable: isCloudKitAvailable, isEnabled: isEnabled)
        if !isCloudKitAvailable {
            lastErrorMessage = nil
            lastSyncDate = nil
        } else if !isEnabled {
            lastSyncDate = nil
        } else {
            refreshLastSyncDateFromDefaults()
        }
        applyStatusState()
    }

    /// Records that local and remote match: stamps lastSyncAt, marks every current local
    /// userscript name as known-synced, and surfaces the up-to-date status.
    private func markUpToDate(from localPayload: SyncPayload, acknowledging additions: [String: String] = [:]) {
        saveSyncBase(localPayload)
        setNeedsRegexRedirectMerge(false)
        lastSyncedTriggerFingerprint = localSyncTriggerFingerprint()
        acknowledgeRemoteScriptAdditions(additions, syncedPayload: localPayload)
        markDisplayOrdersSynced(localPayload)
        setLastSyncedLocalUserScriptNames(localUserScriptNames(in: localPayload))
        setLastSyncedLocalUserScriptIdentities(localUserScriptIdentities(in: localPayload))
        defaults.set(Date().timeIntervalSince1970, forKey: Keys.lastSyncAt)
        markSyncCompleted()
    }

    // MARK: - Helpers

    private func finishSyncCycle() {
        statusState.finishSyncCycle()
        if statusState.isActive {
            refreshLastSyncDateFromDefaults()
        } else {
            lastSyncDate = nil
        }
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
        static let needsRegexRedirectMerge = "cloudSyncNeedsRegexRedirectMerge"
        static let lastLocalHash = "cloudSyncLastLocalHash"
        static let lastLocalUpdatedAt = "cloudSyncLastLocalUpdatedAt"
        static let lastUploadedHash = "cloudSyncLastUploadedHash"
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

    private func loadSyncBase() -> SyncPayload? {
        if hasLoadedSyncBase { return cachedSyncBase }
        let decoded = Self.syncBaseURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(SyncPayload.self, from: $0) }
        hasLoadedSyncBase = true
        cachedSyncBase = decoded
        return decoded
    }

    private func loadSyncBaseAsync() async -> SyncPayload? {
        if hasLoadedSyncBase { return cachedSyncBase }
        let decoded = await Task.detached(priority: .utility) { () -> SyncPayload? in
            Self.syncBaseURL.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(SyncPayload.self, from: $0) }
        }.value
        hasLoadedSyncBase = true
        cachedSyncBase = decoded
        return decoded
    }

    private func saveSyncBase(_ payload: SyncPayload?, preencodedData: Data? = nil) {
        hasLoadedSyncBase = true
        guard let payload, !payload.contentHash.isEmpty else {
            cachedSyncBase = nil
            lastSyncedTriggerFingerprint = nil
            Task.detached(priority: .utility) { Self.syncBaseURL.map { try? FileManager.default.removeItem(at: $0) } }
            return
        }
        if cachedSyncBase?.contentHash == payload.contentHash, preencodedData == nil {
            cachedSyncBase = payload
            return
        }
        cachedSyncBase = payload
        Task.detached(priority: .utility) {
            guard let url = Self.syncBaseURL,
                  let data = preencodedData ?? (try? Self.encodePayloadOffMain(payload)) else { return }
            if (try? Data(contentsOf: url)) == data { return }
            try? data.write(to: url, options: .atomic)
        }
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
        for script in payload.userScripts.local {
            states[CloudSyncUserScriptEnabledStatePolicy.localKey(identity: script.localImportIdentity, name: script.name)] = script.isEnabled
        }
        saveSharedUserScriptEnabledStates(states)
    }
    private var needsRegexRedirectMerge: Bool {
        defaults.bool(forKey: Keys.needsRegexRedirectMerge)
    }
    private func setNeedsRegexRedirectMerge(_ needed: Bool) {
        if needed { defaults.set(true, forKey: Keys.needsRegexRedirectMerge) }
        else { defaults.removeObject(forKey: Keys.needsRegexRedirectMerge) }
    }
    private func loadSharedRegexRedirectRules() -> [RegexRedirectPreference.Rule]? {
        guard let data = defaults.data(forKey: Keys.sharedRegexRedirectRules) else { return nil }
        return try? JSONDecoder().decode([RegexRedirectPreference.Rule].self, from: data)
    }
    private func saveSharedRegexRedirectRules(_ rules: [RegexRedirectPreference.Rule]?) {
        guard let rules else {
            defaults.removeObject(forKey: Keys.sharedRegexRedirectRules)
            return
        }
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Keys.sharedRegexRedirectRules)
        }
    }
    private func freezeCurrentRegexRedirectRules() {
        if let synced = loadSyncBase()?.regexRedirectRules {
            saveSharedRegexRedirectRules(synced)
        } else if loadSharedRegexRedirectRules() == nil {
            saveSharedRegexRedirectRules(RegexRedirectPreference.rules())
        }
    }
    private func refreshSharedRegexRedirectRules(from payload: SyncPayload) {
        if let remote = payload.regexRedirectRules {
            saveSharedRegexRedirectRules(remote)
        }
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

    private func mergeNormalizedMarkers(_ entries: Set<String>, key: String, normalize: (String) -> String = { $0 }) {
        let normalized = Set(entries.map(normalize).filter { !$0.isEmpty })
        guard !normalized.isEmpty else { return }
        var updated = loadDeletedMarkers(forKey: key, normalize: normalize)
        let now = Date().timeIntervalSince1970
        for entry in normalized where updated[entry] == nil { updated[entry] = now }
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

    private func localUserScriptNames(in payload: SyncPayload) -> Set<String> { normalizedSet(from: payload.userScripts.local.map(\.name), normalize: CloudSyncLocalUserScriptReconciler.normalizedName) }
    private func localUserScriptIdentities(in payload: SyncPayload) -> Set<String> { normalizedSet(from: payload.userScripts.local.compactMap(\.localImportIdentity), normalize: Self.normScriptIdentity) }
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
    private func mergeDeletedRemoteUserScriptURLs(_ urls: Set<String>) { mergeNormalizedMarkers(urls, key: Keys.deletedRemoteUserScriptURLs, normalize: CloudSyncRemoteUserScriptReconciler.normalizedURL) }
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

        var resolvedUserProvidedName: Bool {
            userProvidedName ?? true
        }

        /// Empty descriptions are sent as nil; a user-provided one is intentionally blank.
        var resolvedDescription: String? {
            description ?? (userProvidedDescription == true ? "" : nil)
        }

        var resolvedUserProvidedDescription: Bool {
            if let userProvidedDescription { return userProvidedDescription }
            let trimmed = description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !trimmed.isEmpty && trimmed != "User-added filter list."
        }
    }

    struct Filters: Codable, Sendable {
        /// All non-custom filters known on the uploading device. Used to avoid cross-platform
        /// state overrides for platform-only filters when syncing.
        var knownURLs: [String]?
        var selectedURLs: [String]
        let customLists: [CustomFilterList]
        /// Custom list URLs deleted by the user. Used to prevent resurrection during sync.
        let deletedCustomURLs: [String]?
        /// Per-built-in-list update settings keyed by canonical URL.
        var automaticUpdates: [String: Bool]? = nil
        /// Canonical URLs in the user's display order; nil until they reorder.
        var order: [String]? = nil
        /// Site scope of each built-in list keyed by canonical URL. Only non-default
        /// scopes appear; nil from older clients, an empty map clears them.
        var siteScopes: [String: SiteScope]? = nil
        /// Per-built-in-list explicit auto-update opt-ins keyed by canonical URL.
        var autoUpdateOptIns: [String: Bool]? = nil
    }

    struct RemoteUserScript: Codable, Sendable {
        let url: String
        let isEnabled: Bool
        let updatesAutomatically: Bool?
        /// Optional for compatibility with older CloudKit payloads.
        let category: String?
        let disabledHosts: [String]?
        var siteAccess: UserScriptSiteAccess? = nil
        /// Display metadata for custom URL scripts; nil in legacy payloads and for built-ins.
        var name: String? = nil
        var description: String? = nil
        var autoUpdateOptIn: Bool? = nil

        var resolvedUpdatesAutomatically: Bool {
            updatesAutomatically ?? true
        }

        var resolvedAutoUpdateOptIn: Bool {
            resolvedUpdatesAutomatically && (autoUpdateOptIn ?? false)
        }

        var resolvedCategory: FilterListCategory {
            FilterListCategory(rawValue: category ?? "") ?? .scripts
        }
    }

    typealias LocalUserScript = CloudSyncLocalUserScript

    struct UserScripts: Codable, Sendable {
        let remote: [RemoteUserScript]
        let local: [LocalUserScript]
        /// Optional additive identity tombstones; absent in legacy payloads.
        let deletedLocalNames: [String]?
        let deletedLocalIdentities: [String]?
        let deletedRemoteURLs: [String]?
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
    let contentHash: String
    var settings: Settings
    var filters: Filters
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

private extension SyncPayload.CustomFilterList {
    var resolvedCategory: FilterListCategory { FilterListCategory(rawValue: category ?? "") ?? .custom }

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
