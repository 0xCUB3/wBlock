//
//  SharedAutoUpdateManager.swift
//  wBlockCoreService
//
//  Created by Alexander Skula on 8/22/25.
//
//  This manager coordinates auto-update checks and rebuilds using the shared
//  App Group state. Heavy conversion/reload work is intentionally run from the
//  app / background task contexts (not extension processes) to avoid
//  RunningBoard termination while extensions are being suspended.
//  It is heavily throttled (default every 6 hours) and designed to minimize
//  data & energy usage:
//    * Conditional requests via If-None-Match / If-Modified-Since when possible
//    * Parallel network checks with TaskGroup
//    * Only performs full conversion if at least one filter actually changed
//
//  NOTE: This intentionally duplicates a subset of logic from AppFilterManager /
//  FilterListUpdater to avoid pulling SwiftUI / app-layer dependencies into the
//  shared service layer. Keep this file pure Foundation + wBlockCoreService.

import Foundation
import CryptoKit
import os.log
import SafariServices

/// File-backed store for one-time migration flags, the 4.0 upgrade notice, and
/// the last applied/failed upgrade signature. Persisted atomically alongside
/// `ProtobufData` instead of relying on app-group `UserDefaults`, which can
/// lose writes across relaunches when `cfprefsd` rejects or detaches from an
/// app-group suite.
public enum UpgradeStateStore {
    public enum StartupPendingAction: String, Equatable, Sendable {
        case none
        case rebuild
        case keepPending
        case scheduleBasicAutoApply
    }

    public static func startupPendingAction(
        hasCompletedOnboarding: Bool,
        needsRebuild: Bool,
        hasPersistedPendingChanges: Bool,
        isAdvancedMode: Bool,
        isHeadless: Bool
    ) -> StartupPendingAction {
        guard hasCompletedOnboarding else { return .none }
        if needsRebuild { return .rebuild }
        guard hasPersistedPendingChanges else { return .none }
        if !isAdvancedMode && !isHeadless { return .scheduleBasicAutoApply }
        return .keepPending
    }

    public struct State: Codable, Equatable, Sendable {
        public var upgradeNoticeSeen: Bool?
        public var lastAppliedUpgradeSignature: String?
        public var lastFailedUpgradeSignature: String?
        public var adGuardHandoverPending: [String]?
        public var completedMigrations: [String: Bool] = [:]
        public var unappliedFilterChangesToken: String?

        public init(
            upgradeNoticeSeen: Bool? = nil,
            lastAppliedUpgradeSignature: String? = nil,
            lastFailedUpgradeSignature: String? = nil,
            adGuardHandoverPending: [String]? = nil,
            completedMigrations: [String: Bool] = [:],
            unappliedFilterChangesToken: String? = nil
        ) {
            self.upgradeNoticeSeen = upgradeNoticeSeen
            self.lastAppliedUpgradeSignature = lastAppliedUpgradeSignature
            self.lastFailedUpgradeSignature = lastFailedUpgradeSignature
            self.adGuardHandoverPending = adGuardHandoverPending
            self.completedMigrations = completedMigrations
            self.unappliedFilterChangesToken = unappliedFilterChangesToken
        }
    }

    public static let filename = "upgrade-state.json"
    private static let lock = NSLock()
    private static let fileLockTimeout: TimeInterval = 5.0
    private static let legacyNoticeKey = "wBlock.upgradeNotice.4.0"
    private static let legacyFailedSignatureKey = "wBlock.lastFailedUpgradeSignature"

    private enum LoadResult { case missing, loaded(State), corrupt, ioError }

    public static func defaultStoreURL(groupIdentifier: String = GroupIdentifier.shared.value) -> URL {
        let fm = FileManager.default
        let baseDir = fm.containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)?
            .appendingPathComponent("ProtobufData", isDirectory: true)
            ?? (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)
                .appendingPathComponent("wBlock", isDirectory: true)
                .appendingPathComponent("ProtobufData", isDirectory: true)
        return baseDir.appendingPathComponent(filename)
    }

    private static func defaultLegacyDefaults(groupIdentifier: String = GroupIdentifier.shared.value) -> UserDefaults? {
        UserDefaults(suiteName: groupIdentifier)
    }

    private static func withStoreLock<T>(url: URL, _ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? FileLock.withLock(at: url.appendingPathExtension("lock"), timeout: fileLockTimeout, body)) ?? body()
    }

    private static func loadUnlocked(from url: URL) -> LoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .ioError }
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return .corrupt }
        return .loaded(state)
    }

    private static func quarantineCorruptFile(at url: URL) {
        let corruptURL = url.appendingPathExtension("corrupt")
        try? FileManager.default.removeItem(at: corruptURL)
        try? FileManager.default.moveItem(at: url, to: corruptURL)
    }

    @discardableResult
    private static func saveUnlocked(_ state: State, to url: URL) -> Bool {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return false }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    private static func read<T>(
        storeURL: URL?,
        legacyDefaults: UserDefaults?,
        legacyKey: String,
        get: (State) -> T?,
        set: (inout State, T) -> Void,
        readLegacy: (UserDefaults, String) -> T?
    ) -> T? {
        let url = storeURL ?? defaultStoreURL()
        return withStoreLock(url: url) {
            let loaded = loadUnlocked(from: url)
            if case .loaded(let state) = loaded, let value = get(state) { return value }
            let defaults = legacyDefaults ?? (storeURL == nil ? defaultLegacyDefaults() : nil)
            guard let defaults, let legacy = readLegacy(defaults, legacyKey) else { return nil }
            if case .ioError = loaded { return legacy }
            if case .corrupt = loaded { quarantineCorruptFile(at: url) }
            var state = { if case .loaded(let s) = loaded { return s } else { return State() } }()
            set(&state, legacy)
            if saveUnlocked(state, to: url) { defaults.removeObject(forKey: legacyKey) }
            return legacy
        }
    }

    private static func write(
        storeURL: URL?,
        legacyKey: String? = nil,
        clearLegacyAlways: Bool = false,
        mutate: (inout State) -> Bool
    ) {
        let url = storeURL ?? defaultStoreURL()
        withStoreLock(url: url) {
            let loaded = loadUnlocked(from: url)
            if case .ioError = loaded { return }
            if case .corrupt = loaded { quarantineCorruptFile(at: url) }
            var state = { if case .loaded(let s) = loaded { return s } else { return State() } }()
            if mutate(&state) {
                if saveUnlocked(state, to: url), storeURL == nil, let legacyKey {
                    defaultLegacyDefaults()?.removeObject(forKey: legacyKey)
                }
            } else if clearLegacyAlways, storeURL == nil, let legacyKey {
                defaultLegacyDefaults()?.removeObject(forKey: legacyKey)
            }
        }
    }

    public static func hasSeenUpgradeNotice(storeURL: URL? = nil, legacyDefaults: UserDefaults? = nil) -> Bool {
        read(storeURL: storeURL, legacyDefaults: legacyDefaults, legacyKey: legacyNoticeKey,
             get: \.upgradeNoticeSeen, set: { $0.upgradeNoticeSeen = $1 },
             readLegacy: { $0.bool(forKey: $1) ? true : nil }) ?? false
    }

    public static func markUpgradeNoticeSeen(storeURL: URL? = nil) {
        write(storeURL: storeURL, legacyKey: legacyNoticeKey) {
            guard $0.upgradeNoticeSeen != true else { return false }
            $0.upgradeNoticeSeen = true; return true
        }
    }

    public static func lastAppliedUpgradeSignature(storeURL: URL? = nil, legacyDefaults: UserDefaults? = nil) -> String? {
        read(storeURL: storeURL, legacyDefaults: legacyDefaults, legacyKey: SharedAutoUpdateManager.lastAppliedUpgradeSignatureKey,
             get: \.lastAppliedUpgradeSignature, set: { $0.lastAppliedUpgradeSignature = $1 },
             readLegacy: { $0.string(forKey: $1) })
    }

    public static func setLastAppliedUpgradeSignature(_ signature: String?, storeURL: URL? = nil) {
        write(storeURL: storeURL, legacyKey: SharedAutoUpdateManager.lastAppliedUpgradeSignatureKey, clearLegacyAlways: signature == nil) {
            guard $0.lastAppliedUpgradeSignature != signature else { return false }
            $0.lastAppliedUpgradeSignature = signature; return true
        }
    }

    public static func lastFailedUpgradeSignature(storeURL: URL? = nil, legacyDefaults: UserDefaults? = nil) -> String? {
        read(storeURL: storeURL, legacyDefaults: legacyDefaults, legacyKey: legacyFailedSignatureKey,
             get: \.lastFailedUpgradeSignature, set: { $0.lastFailedUpgradeSignature = $1 },
             readLegacy: { $0.string(forKey: $1) })
    }

    public static func setLastFailedUpgradeSignature(_ signature: String?, storeURL: URL? = nil) {
        write(storeURL: storeURL, legacyKey: legacyFailedSignatureKey, clearLegacyAlways: signature == nil) {
            guard $0.lastFailedUpgradeSignature != signature else { return false }
            $0.lastFailedUpgradeSignature = signature; return true
        }
    }

    /// Returns nil only before the device has recorded its handover list.
    public static func adGuardHandoverPending(legacyKey: String, storeURL: URL? = nil, legacyDefaults: UserDefaults? = nil) -> Set<UUID>? {
        read(storeURL: storeURL, legacyDefaults: legacyDefaults, legacyKey: legacyKey,
             get: \.adGuardHandoverPending, set: { $0.adGuardHandoverPending = $1 },
             readLegacy: { $0.stringArray(forKey: $1) })
            .map { Set($0.compactMap(UUID.init)) }
    }

    public static func setAdGuardHandoverPending(_ ids: Set<UUID>, storeURL: URL? = nil) {
        let sorted = ids.map(\.uuidString).sorted()
        write(storeURL: storeURL) {
            guard $0.adGuardHandoverPending != sorted else { return false }
            $0.adGuardHandoverPending = sorted; return true
        }
    }

    public static func hasCompletedMigration(_ key: String, storeURL: URL? = nil, legacyDefaults: UserDefaults? = nil) -> Bool {
        read(storeURL: storeURL, legacyDefaults: legacyDefaults, legacyKey: key,
             get: { $0.completedMigrations[key] == true ? true : nil },
             set: { $0.completedMigrations[key] = $1 },
             readLegacy: { $0.bool(forKey: $1) ? true : nil }) ?? false
    }

    public static func markMigrationCompleted(_ key: String, storeURL: URL? = nil) {
        write(storeURL: storeURL, legacyKey: key) {
            guard $0.completedMigrations[key] != true else { return false }
            $0.completedMigrations[key] = true; return true
        }
    }

    public static func unappliedFilterChangesToken(storeURL: URL? = nil) -> String? {
        let url = storeURL ?? defaultStoreURL()
        return withStoreLock(url: url) {
            if case .loaded(let state) = loadUnlocked(from: url) {
                return state.unappliedFilterChangesToken
            }
            return nil
        }
    }

    public static func hasUnappliedFilterChanges(storeURL: URL? = nil) -> Bool {
        unappliedFilterChangesToken(storeURL: storeURL) != nil
    }

    @discardableResult
    public static func markUnappliedFilterChanges(
        token: String = UUID().uuidString,
        storeURL: URL? = nil
    ) -> String {
        write(storeURL: storeURL) {
            guard $0.unappliedFilterChangesToken != token else { return false }
            $0.unappliedFilterChangesToken = token
            return true
        }
        return token
    }

    public static func clearUnappliedFilterChanges(storeURL: URL? = nil) {
        write(storeURL: storeURL) {
            guard $0.unappliedFilterChangesToken != nil else { return false }
            $0.unappliedFilterChangesToken = nil
            return true
        }
    }

    public static func clearUnappliedFilterChanges(ifMatching token: String, storeURL: URL? = nil) {
        write(storeURL: storeURL) {
            guard $0.unappliedFilterChangesToken == token else { return false }
            $0.unappliedFilterChangesToken = nil
            return true
        }
    }

    public static func reset(storeURL: URL? = nil) {
        let url = storeURL ?? defaultStoreURL()
        withStoreLock(url: url) { try? FileManager.default.removeItem(at: url) }
    }
}
#if canImport(UIKit)
import UIKit
#endif

/// A blocker came out over Safari's size or rule limit.
public struct ContentBlockerLimitError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// Actor to ensure we don't run overlapping auto-updates from multiple extension
/// entry points concurrently.
/// Moving average of what a blocker costs to compile and reload, measured on each real rebuild.
/// A background run without a full rebuild uses it to judge whether one blocker fits the time left.
private enum BlockerRebuildCost {
    private static var defaults: UserDefaults? { UserDefaults(suiteName: GroupIdentifier.shared.value) }

    private static func key(_ bundleIdentifier: String) -> String {
        "rebuildCostSeconds.\(bundleIdentifier)"
    }

    static func expected(for bundleIdentifier: String) -> TimeInterval? {
        defaults?.object(forKey: key(bundleIdentifier)) as? TimeInterval
    }

    static func record(seconds: TimeInterval, for bundleIdentifier: String) {
        guard let defaults else { return }
        let previous = expected(for: bundleIdentifier)
        defaults.set(previous.map { $0 * 0.7 + seconds * 0.3 } ?? seconds, forKey: key(bundleIdentifier))
    }
}

public actor SharedAutoUpdateManager {
    public static let shared = SharedAutoUpdateManager()

    // MARK: - Cached Status for Performance
    /// Public struct to hold auto-update status with named properties for clarity and safety.
    public struct AutoUpdateStatus {
        public let scheduledAt: Date?
        public let remaining: TimeInterval?
        public let intervalHours: Double
        public let lastCheckTime: Date?
        public let lastSuccessful: Date?
        public let isRunning: Bool
        public let isOverdue: Bool

        public init(scheduledAt: Date?, remaining: TimeInterval?, intervalHours: Double, lastCheckTime: Date?, lastSuccessful: Date?, isRunning: Bool, isOverdue: Bool) {
            self.scheduledAt = scheduledAt
            self.remaining = remaining
            self.intervalHours = intervalHours
            self.lastCheckTime = lastCheckTime
            self.lastSuccessful = lastSuccessful
            self.isRunning = isRunning
            self.isOverdue = isOverdue
        }
    }

    public struct AutoUpdateExecutionPolicy: Sendable {
        public let trigger: String
        public let isBackground: Bool
        public let deadline: Date?
        public let minimumTimeForNetwork: TimeInterval
        public let minimumTimeForConversionTarget: TimeInterval
        public let minimumTimeForReloadRetry: TimeInterval
        public let minimumTimeForAdvancedEngine: TimeInterval
        public let minimumTimeForUserScripts: TimeInterval
        public let minimumTimeForFinalSave: TimeInterval
        public let allowsFullRebuild: Bool

        public init(
            trigger: String,
            isBackground: Bool = false,
            deadline: Date? = nil,
            minimumTimeForNetwork: TimeInterval = 0,
            minimumTimeForConversionTarget: TimeInterval = 0,
            minimumTimeForReloadRetry: TimeInterval = 0,
            minimumTimeForAdvancedEngine: TimeInterval = 0,
            minimumTimeForUserScripts: TimeInterval = 0,
            minimumTimeForFinalSave: TimeInterval = 0,
            allowsFullRebuild: Bool = true
        ) {
            self.trigger = trigger
            self.isBackground = isBackground
            self.deadline = deadline
            self.minimumTimeForNetwork = minimumTimeForNetwork
            self.minimumTimeForConversionTarget = minimumTimeForConversionTarget
            self.minimumTimeForReloadRetry = minimumTimeForReloadRetry
            self.minimumTimeForAdvancedEngine = minimumTimeForAdvancedEngine
            self.minimumTimeForUserScripts = minimumTimeForUserScripts
            self.minimumTimeForFinalSave = minimumTimeForFinalSave
            self.allowsFullRebuild = allowsFullRebuild
        }

        public static func foreground(trigger: String) -> Self {
            Self(trigger: trigger)
        }

        public static func background(
            trigger: String,
            deadline: Date?,
            allowsFullRebuild: Bool
        ) -> Self {
            Self(
                trigger: trigger,
                isBackground: true,
                deadline: deadline,
                minimumTimeForNetwork: 15,
                minimumTimeForConversionTarget: 12,
                minimumTimeForReloadRetry: 8,
                minimumTimeForAdvancedEngine: 10,
                minimumTimeForUserScripts: 8,
                minimumTimeForFinalSave: 3,
                allowsFullRebuild: allowsFullRebuild
            )
        }
    }

    public enum AutoUpdateCompletionResult: Sendable, Equatable {
        case appliedUpdates
        case stagedUpdates
        case noFilterUpdates
        case noSelectedFilters
    }

    public struct AutoUpdateCompletion: Sendable, Equatable {
        public let result: AutoUpdateCompletionResult
        public let checkedFilters: Int
        public let updatedFilters: Int
        public let failedFilters: Int
        public let updatedScripts: Int
        public let failedScripts: Int

        public init(
            result: AutoUpdateCompletionResult,
            checkedFilters: Int,
            updatedFilters: Int,
            failedFilters: Int = 0,
            updatedScripts: Int,
            failedScripts: Int
        ) {
            self.result = result
            self.checkedFilters = checkedFilters
            self.updatedFilters = updatedFilters
            self.failedFilters = failedFilters
            self.updatedScripts = updatedScripts
            self.failedScripts = failedScripts
        }
    }

    public enum AutoUpdateRunOutcome: Sendable, Equatable {
        case completed(AutoUpdateCompletion)
        case skipped(reason: String)
        case cancelled
        case deferred(phase: String)
        case failed(message: String)
        /// A blocker came out over Safari's size or rule limit, so nothing
        /// was applied until the user turns lists off.
        case overLimit(message: String)

        /// A deferral is the planned result of a background budget that ran short. Its work
        /// waits in PendingFilterUpdateRevisions, so iOS should not count it as a failure.
        public var isSuccessfulForBackgroundTask: Bool {
            switch self {
            case .completed(_), .skipped(_), .deferred(_):
                return true
            case .cancelled, .failed(_), .overLimit(_):
                return false
            }
        }
    }

    private var cachedStatus: AutoUpdateStatus?
    private var lastStatusCheck: Date?
    private let statusCacheTTL: TimeInterval = 5.0 // 5 seconds cache
    private var runInProgress = false
    /// Forced requests that arrived during a run; that run's outcome answers them.
    private var joinedRuns: [CheckedContinuation<AutoUpdateRunOutcome, Never>] = []
    /// Held by the app around its own update check and apply so an in-process
    /// run does not rebuild the same targets concurrently (#821), and the app
    /// does not check or apply on top of a run that has started.
    private var foregroundGate = ForegroundRunGate()

    /// Claims app work, first waiting out a run that has started.
    public func beginForegroundWork() async {
        while await withCheckedContinuation({ (claimed: CheckedContinuation<Bool, Never>) in
            if foregroundGate.beginForegroundWork(orWait: { claimed.resume(returning: false) }) {
                claimed.resume(returning: true)
            }
        }) == false {}
    }

    public func endForegroundWork() {
        foregroundGate.endForegroundWork()
    }

    private func finishForegroundRun() {
        foregroundGate.finishRun().forEach { $0() }
    }

    /// Stage of a run in this process, so the app can show a run it did not start.
    public enum RunProgress: Sendable, Equatable {
        case checking(done: Int, total: Int)
        case converting(done: Int, total: Int)
        case reloading(done: Int, total: Int)
        /// Engine publish, userscript updates, and the final save.
        case saving
        case finished(AutoUpdateCompletion?)
    }

    /// Set by the app; helper processes leave it nil.
    @MainActor public static var runProgressHandler: ((RunProgress) -> Void)?

    private func reportRunProgress(_ progress: RunProgress) async {
        await MainActor.run { Self.runProgressHandler?(progress) }
    }

    private let sharedAutoUpdateLogFilename = "auto_update.log"

    // Default interval (6 hours) — conservative to limit energy usage
    private let defaultIntervalHours: Double = 6

    private let log = OSLog(subsystem: "wBlockCoreService", category: "SharedAutoUpdate")
    private static let isAppExtensionProcess: Bool = {
        let mainBundle = Bundle.main
        if mainBundle.bundleURL.pathExtension == "appex" {
            return true
        }
        return mainBundle.object(forInfoDictionaryKey: "NSExtension") != nil
    }()
    private var hasLoggedExtensionSafeModeNotice = false
    private var stagingInProgress = false

    // Configured URLSession for better resource management
    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        // Update checks must see a fresh push; filters send their own validators.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private init() {}

    @inline(__always)
    private func throwIfCancelled() throws {
        if Task.isCancelled {
            throw CancellationError()
        }
    }

    private enum AutoUpdateError: LocalizedError {
        case sharedContainerUnavailable
        /// Each entry names the blocker and Safari's reason.
        case contentBlockerReloadFailed(failures: [String])
        case advancedEngineOperationFailed(phase: String, underlying: Error)
        case backgroundBudgetExpired(phase: String, remainingSeconds: Int)
        case backgroundFullRebuildDeferred(phase: String)
        case selectedFilterStateUnavailable
        case statePersistenceFailed(context: String)

        var failurePhase: String? {
            switch self {
            case .sharedContainerUnavailable:
                return "shared_container"
            case .contentBlockerReloadFailed:
                return "content_blocker_reload"
            case let .advancedEngineOperationFailed(phase, _):
                return phase
            case let .backgroundBudgetExpired(phase, _):
                return phase
            case let .backgroundFullRebuildDeferred(phase):
                return phase
            case .selectedFilterStateUnavailable:
                return "selected_filter_state"
            case let .statePersistenceFailed(context):
                return context
            }
        }

        var isDeferred: Bool {
            switch self {
            case .backgroundBudgetExpired, .backgroundFullRebuildDeferred:
                return true
            default:
                return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .sharedContainerUnavailable:
                return "Shared app group container unavailable."
            case let .contentBlockerReloadFailed(failures):
                return "Failed to reload \(failures.joined(separator: ", "))."
            case let .advancedEngineOperationFailed(_, underlying):
                return LogErrorDescriber.describe(underlying)
            case let .backgroundBudgetExpired(phase, remainingSeconds):
                return "Background budget expired before \(phase) with \(remainingSeconds)s remaining."
            case let .backgroundFullRebuildDeferred(phase):
                return "Background policy deferred \(phase)."
            case .selectedFilterStateUnavailable:
                return "Selected filter state is unavailable while existing blocker output is present."
            case let .statePersistenceFailed(context):
                return "Failed to persist auto-update state during \(context)."
            }
        }
    }

    private enum AutoUpdateBudgetPhase {
        static let existingOutputReload = "existing_output_reload"
        static let networkFetch = "network_fetch"
        static let fullRebuild = "full_rebuild"
        static let conversionTarget = "conversion_target"
        static let reloadRetry = "reload_retry"
        static let advancedEngineBuild = "advanced_engine_build"
        static let advancedEngineClear = "advanced_engine_clear"
        static let userScripts = "userscripts"
        static let finalStateSave = "final_state_save"
        static let runStartSave = "run_start_save"
        static let runCleanupSave = "run_cleanup_save"
    }

    private func checkBudget(
        _ policy: AutoUpdateExecutionPolicy,
        phase: String,
        requiredTime: TimeInterval
    ) throws {
        guard policy.isBackground, let deadline = policy.deadline else { return }

        let remaining = deadline.timeIntervalSinceNow
        guard remaining >= requiredTime else {
            throw AutoUpdateError.backgroundBudgetExpired(
                phase: phase,
                remainingSeconds: max(0, Int(remaining.rounded(.down)))
            )
        }
    }

    private func requireFullRebuildAllowed(
        _ policy: AutoUpdateExecutionPolicy,
        phase: String
    ) throws {
        guard policy.isBackground, !policy.allowsFullRebuild else { return }
        throw AutoUpdateError.backgroundFullRebuildDeferred(phase: phase)
    }

    private func saveAutoUpdateStateImmediately(context: String) async throws {
        guard await ProtobufDataManager.shared.saveDataImmediately() else {
            throw AutoUpdateError.statePersistenceFailed(context: context)
        }
    }

    private func publishAdvancedEngine(
        advancedRulesSnippets: [String],
        policy: AutoUpdateExecutionPolicy,
        failureLogPrefix: String
    ) throws {
        let phase = advancedRulesSnippets.isEmpty
            ? AutoUpdateBudgetPhase.advancedEngineClear
            : AutoUpdateBudgetPhase.advancedEngineBuild
        try checkBudget(
            policy,
            phase: phase,
            requiredTime: policy.minimumTimeForAdvancedEngine
        )

        do {
            try ContentBlockerService.publishCombinedFilterEngine(
                combinedAdvancedRules: advancedRulesSnippets.joined(separator: "\n"),
                groupIdentifier: GroupIdentifier.shared.value
            )
        } catch {
            appendSharedLog("\(failureLogPrefix): \(error.localizedDescription)")
            throw AutoUpdateError.advancedEngineOperationFailed(
                phase: phase,
                underlying: error
            )
        }
    }

    private func clearPersistedRunningFlag(
        clearedMessage: String,
        persistFailureMessage: String
    ) async {
        await ProtobufDataManager.shared.setAutoUpdateIsRunning(false)
        let didPersist = await ProtobufDataManager.shared.saveDataImmediately()
        appendSharedLog(clearedMessage)
        if !didPersist {
            appendSharedLog(persistFailureMessage)
        }
    }

    private struct RebuildTargetMetrics {
        let targetName: String
        let cacheHit: Bool
        let inputWriteMs: Int
        let inputBytes: Int64
        let conversionMs: Int
        let reloadMs: Int
        let reloadAttempts: Int
        let safariRules: Int
    }

    private struct RebuildAndReloadSummary {
        let targetCount: Int
        let cacheHits: Int
        let cacheMisses: Int
        let safariRulesTotal: Int
        let inputWriteDurationMs: Int
        let inputBytesTotal: Int64
        let conversionDurationMs: Int
        let reloadDurationMs: Int
        let totalReloadAttempts: Int
        let slowestWriteTarget: String
        let slowestTarget: String
        let admittedSourceRuleCountsByFilterID: [UUID: Int]
    }

    // MARK: - Protobuf Data Access Helpers

    private func getDataManager() async -> ProtobufDataManager {
        await MainActor.run { ProtobufDataManager.shared }
    }

    private func getAutoUpdateEnabled() async -> Bool {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateEnabled }
    }

    private func getAutoUpdateFiltersEnabled() async -> Bool {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateFiltersEnabled }
    }

    private func getHasEffectiveFilterAutoUpdate() async -> Bool {
        let manager = await getDataManager()
        return await MainActor.run { manager.hasEffectiveFilterAutoUpdate }
    }

    private func getIsAutoUpdateScheduleActive() async -> Bool {
        let manager = await getDataManager()
        return await MainActor.run { manager.isAutoUpdateScheduleActive }
    }

    private func getAutoUpdateIntervalHours() async -> Double {
        let manager = await getDataManager()
        let interval = await MainActor.run { manager.autoUpdateIntervalHours }
        guard interval.isFinite else { return defaultIntervalHours }
        guard interval > 0 else { return defaultIntervalHours }
        return min(max(interval, 1.0), 24.0 * 7.0)
    }

    private func getAutoUpdateLastCheckTime() async -> Int64 {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateLastCheckTime }
    }

    private func getAutoUpdateRunningSinceTime() async -> Int64 {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateRunningSinceTimestamp }
    }

    private func getAutoUpdateLastSuccessfulTime() async -> Int64 {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateLastSuccessfulTime }
    }

    /// How long a run that hit errors waits before trying again.
    static func retryDelaySeconds(intervalHours: Double) -> TimeInterval {
        min(3600.0, max(900.0, intervalHours * 3600 * 0.25))
    }

    private func getAutoUpdateNextEligibleTime() async -> Int64 {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateNextEligibleTime }
    }

    private func getAutoUpdateForceNext() async -> Bool {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateForceNext }
    }

    private func getAutoUpdateIsRunning() async -> Bool {
        let manager = await getDataManager()
        return await MainActor.run { manager.autoUpdateIsRunning }
    }

    private func getFilterEtag(_ uuid: String) async -> String? {
        let manager = await getDataManager()
        return await MainActor.run { manager.getFilterEtag(uuid) }
    }

    private func getFilterLastModified(_ uuid: String) async -> String? {
        let manager = await getDataManager()
        return await MainActor.run { manager.getFilterLastModified(uuid) }
    }

    /// Filtering exceptions for background rebuilds. Includes filter-only sites so an
    /// auto-update does not silently re-enable filtering on them (issue #652).
    private func getDisabledSites() async -> [String] {
        let manager = await getDataManager()
        return await MainActor.run {
            DisabledSitesNormalizer.effectiveFilterDisabledDomains(
                master: manager.disabledSites,
                filterOnly: manager.filterDisabledSites
            )
        }
    }

    private func autoUpdateUserScriptsIfNeeded() async -> (updated: Int, failed: Int) {
        let manager = await MainActor.run { UserScriptManager.shared }
        await reportRunProgress(.saving)
        guard !BlockingPauseStore.isPaused(.userScripts) else { return (0, 0) }
        let result = await manager.autoUpdateEnabledUserScripts()
        return (result.updated, result.failed)
    }

    // Public entry point invoked by extensions.
    @discardableResult
    public func maybeRunAutoUpdate(trigger: String, force: Bool = false) async -> AutoUpdateRunOutcome {
        await maybeRunAutoUpdate(
            trigger: trigger,
            force: force,
            policy: AutoUpdateExecutionPolicy.foreground(trigger: trigger)
        )
    }

    @discardableResult
    public func maybeRunAutoUpdate(
        trigger: String,
        force: Bool = false,
        policy: AutoUpdateExecutionPolicy
    ) async -> AutoUpdateRunOutcome {
        #if os(iOS)
        // A started run holds an exclusive kernel flock on the app group's
        // auto-update lease (and, during rebuilds, the engine file lock) for
        // its entire duration. iOS kills any app that suspends while holding
        // a file lock in a shared container (0xDEAD10CC), so in the app
        // process every run is shielded by an expiring-activity assertion
        // that defers suspension and cancels the run when suspension becomes
        // imminent; the cancellation unwind releases the locks first.
        // Extensions never start runs (safe mode) and macOS apps do not get
        // suspended, so those paths run unshielded.
        if !Self.isAppExtensionProcess {
            let runTask = Task {
                await self.runIfNeeded(trigger: trigger, force: force, policy: policy)
            }
            let shield = SuspensionShield(reason: "wBlock auto-update: \(trigger)") {
                runTask.cancel()
            }
            defer { shield.release() }
            return await withTaskCancellationHandler {
                await runTask.value
            } onCancel: {
                runTask.cancel()
            }
        }
        #endif
        return await runIfNeeded(trigger: trigger, force: force, policy: policy)
    }

    /// Returns status about the next eligible auto-update time for UI/logging.
    /// - Returns: AutoUpdateStatus struct containing all scheduling information
    /// Uses 5-second cache to reduce protobuf reads in hot paths (extension triggers)
    public func nextScheduleStatus() async -> AutoUpdateStatus {
        let now = Date()

        await ProtobufDataManager.shared.waitUntilLoaded()

        // Check cache validity
        if let lastCheck = lastStatusCheck,
           now.timeIntervalSince(lastCheck) < statusCacheTTL,
           let cached = cachedStatus {
            return cached
        }

        // Cache miss - pick up any cross-process updates (e.g. extension staging) before reading.
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        let interval = await getAutoUpdateIntervalHours()
        let nowTimestamp = now.timeIntervalSince1970

        // Get last check time timestamp (when we last attempted an update check)
        let lastCheckTimeInt64 = await getAutoUpdateLastCheckTime()
        let lastCheckTime: Date? = lastCheckTimeInt64 > 0 ? Date(timeIntervalSince1970: TimeInterval(lastCheckTimeInt64)) : nil

        // A killed background task can leave the persisted running flag set on disk.
        // On iOS only the main app runs full updates, so `runInProgress` is authoritative there;
        // extensions and macOS also treat a persisted flag older than `staleRunInterval` as dead.
        let isRunning: Bool
        #if os(iOS)
        if !Self.isAppExtensionProcess {
            isRunning = runInProgress
        } else {
            isRunning = Self.isPersistedRunActive(
                persistedIsRunning: await getAutoUpdateIsRunning(),
                runningSince: await getAutoUpdateRunningSinceTime(),
                lastCheck: lastCheckTimeInt64,
                now: nowTimestamp
            )
        }
        #else
        if runInProgress {
            isRunning = true
        } else {
            isRunning = Self.isPersistedRunActive(
                persistedIsRunning: await getAutoUpdateIsRunning(),
                runningSince: await getAutoUpdateRunningSinceTime(),
                lastCheck: lastCheckTimeInt64,
                now: nowTimestamp
            )
        }
        #endif

        // Get last successful update timestamp (when filters actually changed)
        let lastSuccessfulInt64 = await getAutoUpdateLastSuccessfulTime()
        let lastSuccessful: Date? = lastSuccessfulInt64 > 0 ? Date(timeIntervalSince1970: TimeInterval(lastSuccessfulInt64)) : nil

        let result: AutoUpdateStatus

        let nextEligibleInt64 = await getAutoUpdateNextEligibleTime()
        if nextEligibleInt64 > 0 {
            let nextEligible = TimeInterval(nextEligibleInt64)
            let remaining = max(0, nextEligible - nowTimestamp)
            let isOverdue = remaining == 0 && !isRunning
            result = AutoUpdateStatus(
                scheduledAt: Date(timeIntervalSince1970: nextEligible),
                remaining: remaining,
                intervalHours: interval,
                lastCheckTime: lastCheckTime,
                lastSuccessful: lastSuccessful,
                isRunning: isRunning,
                isOverdue: isOverdue
            )
        } else if let lastCheckTime = lastCheckTime {
            // Fallback: derive from lastCheck if present, but no scheduled time yet
            let lastCheck = lastCheckTime.timeIntervalSince1970
            let theoretical = lastCheck + interval * 3600
            if theoretical <= nowTimestamp { // already due, but no trigger yet
                let isOverdue = !isRunning
                result = AutoUpdateStatus(
                    scheduledAt: Date(timeIntervalSince1970: nowTimestamp),
                    remaining: 0,
                    intervalHours: interval,
                    lastCheckTime: lastCheckTime,
                    lastSuccessful: lastSuccessful,
                    isRunning: isRunning,
                    isOverdue: isOverdue
                )
            } else {
                result = AutoUpdateStatus(
                    scheduledAt: Date(timeIntervalSince1970: theoretical),
                    remaining: theoretical - nowTimestamp,
                    intervalHours: interval,
                    lastCheckTime: lastCheckTime,
                    lastSuccessful: lastSuccessful,
                    isRunning: isRunning,
                    isOverdue: false
                )
            }
        } else {
            // No prior run – return nil schedule
            result = AutoUpdateStatus(
                scheduledAt: nil,
                remaining: nil,
                intervalHours: interval,
                lastCheckTime: lastCheckTime,
                lastSuccessful: lastSuccessful,
                isRunning: isRunning,
                isOverdue: false
            )
        }

        // Update cache
        cachedStatus = result
        lastStatusCheck = now

        return result
    }

    /// Invalidates the status cache (call after state changes)
    private func invalidateStatusCache() {
        cachedStatus = nil
        lastStatusCheck = nil
    }

    /// Clears the cached auto-update window so future runs re-evaluate scheduling.
    public func resetScheduleAfterConfigurationChange() async {
        await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(0)
        invalidateStatusCache()
    }

    // MARK: - State Management Helpers

    // MARK: - Core Logic
    /// Legacy UserDefaults key migrated into `UpgradeStateStore`.
    public static let lastAppliedUpgradeSignatureKey = "wBlock.lastAppliedUpgradeSignature"

    public static func appHasAppliedCurrentVersion() -> Bool {
        UpgradeStateStore.lastAppliedUpgradeSignature() == ContentBlockerService.upgradeSignature
    }

    /// Per-request timeout for update checks. Background runs use a shorter one so a dead
    /// primary host cannot use up most of the background budget.
    private static let foregroundCheckTimeout: TimeInterval = 30
    private static let backgroundCheckTimeout: TimeInterval = 10
    /// Validators and check times are saved every this many lists, so a run that expires
    /// keeps the checks it finished.
    private static let checkPersistBatchSize = 4
    /// An app run that started longer ago than this is treated as killed, not running.
    public static let staleRunInterval: TimeInterval = 15 * 60

    /// Whether a persisted `isRunning` flag represents a live run rather than a process
    /// the system killed before cleanup could clear it.
    public static func isPersistedRunActive(
        persistedIsRunning: Bool,
        runningSince: Int64,
        lastCheck: Int64,
        now: TimeInterval,
        staleInterval: TimeInterval = staleRunInterval
    ) -> Bool {
        guard persistedIsRunning else { return false }
        let runStarted = TimeInterval(runningSince > 0 ? runningSince : lastCheck)
        return now - runStarted <= staleInterval
    }

    /// Computes the next eligible auto-update timestamp after a run completes.
    /// Runs with errors schedule a shorter retry delay. Non-forced partial runs
    /// (for example, applying staged updates while other lists were not due) keep
    /// an earlier upcoming schedule instead of pushing those skipped lists out by
    /// another full interval.
    public static func nextEligibleTimestamp(
        existingNextEligible: Int64,
        now: TimeInterval,
        intervalSeconds: TimeInterval,
        retryDelaySeconds: TimeInterval,
        hadErrors: Bool,
        hasSkippedFilters: Bool,
        forced: Bool
    ) -> Int64 {
        let fullNext = Int64(now + intervalSeconds)
        if hadErrors {
            return Int64(now + min(intervalSeconds, retryDelaySeconds))
        }
        if !forced && hasSkippedFilters && TimeInterval(existingNextEligible) > now {
            return min(existingNextEligible, fullNext)
        }
        return fullNext
    }

    /// Whether a single filter list is due to be checked in a non-forced run.
    /// Lists checked within both their advertised expiry and the user's configured
    /// auto-update interval are skipped (for example, when resuming after a background
    /// task expired partway through), while no list is skipped past the configured interval.
    public static func isFilterDueForCheck(
        force: Bool,
        hasPendingRevision: Bool,
        lastChecked: Int64?,
        expirySeconds: TimeInterval?,
        intervalSeconds: TimeInterval,
        now: TimeInterval
    ) -> Bool {
        if force || hasPendingRevision { return true }
        guard let checkedAt = lastChecked, checkedAt > 0 else { return true }
        guard let expires = expirySeconds else { return true }
        let effectiveExpiry = intervalSeconds > 0 ? min(expires, intervalSeconds) : expires
        return now - TimeInterval(checkedAt) >= effectiveExpiry
    }

    private func runIfNeeded(
        trigger: String,
        force: Bool = false,
        policy: AutoUpdateExecutionPolicy
    ) async -> AutoUpdateRunOutcome {
        guard !runInProgress else {
            // A forced request, such as the popup's Update Filters, wants a run
            // now and one is under way, so that run's outcome answers it.
            // Skipping showed "already_running" in the popup as a failure.
            if force {
                appendTelemetry("run_join", fields: ["trigger": trigger])
                let outcome = await withCheckedContinuation { joinedRuns.append($0) }
                // The run never started (throttled, say), so start one now.
                if case .skipped = outcome {
                    return await runIfNeeded(trigger: trigger, force: force, policy: policy)
                }
                return outcome
            }
            os_log("Auto-update already running, skipping trigger: %{public}@", log: log, type: .info, trigger)
            appendSkipTelemetry(trigger: trigger, reason: "already_running")
            return .skipped(reason: "already_running")
        }
        runInProgress = true
        let outcome = await runOnce(trigger: trigger, force: force, policy: policy)
        runInProgress = false
        finishForegroundRun()
        let joined = joinedRuns
        joinedRuns = []
        joined.forEach { $0.resume(returning: outcome) }
        return outcome
    }

    private func runOnce(
        trigger: String,
        force: Bool,
        policy: AutoUpdateExecutionPolicy
    ) async -> AutoUpdateRunOutcome {
        await ProtobufDataManager.shared.waitUntilLoaded()
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()

        // Onboarding owns the first download and apply; a rebuild racing it
        // compiles half-written lists. The app's own apply likewise owns the
        // targets while it runs.
        let onboardingDone = await MainActor.run { ProtobufDataManager.shared.hasCompletedOnboarding }
        if !onboardingDone {
            appendSkipTelemetry(trigger: trigger, reason: "onboarding_incomplete")
            return .skipped(reason: "onboarding_incomplete")
        }
        if foregroundGate.foregroundWork > 0 {
            appendSkipTelemetry(trigger: trigger, reason: "foreground_apply")
            return .skipped(reason: "foreground_apply")
        }
        // A version's first rebuild belongs to the app: it migrates the list
        // catalog and writes the first generation of every output (wBlock 4
        // switched engines). Until then a background rebuild would compile the
        // old catalog with the new engine.
        if !Self.appHasAppliedCurrentVersion() {
            appendSkipTelemetry(trigger: trigger, reason: "awaiting_app_upgrade")
            return .skipped(reason: "awaiting_app_upgrade")
        }
        #if os(macOS)
        // Helpers cannot reload Safari; while the app runs, its own schedule
        // applies updates end to end (#879).
        if isExternalHelperTrigger(trigger) && !force && HeadlessLaunch.isContainingAppRunning() {
            appendSkipTelemetry(trigger: trigger, reason: "app_running")
            return .skipped(reason: "app_running")
        }
        #endif

        if Self.isAppExtensionProcess {
            if !hasLoggedExtensionSafeModeNotice {
                os_log(
                    "Skipping auto-update run in app extension process (trigger: %{public}@)",
                    log: log,
                    type: .info,
                    trigger
                )
                appendSharedLog(
                    "Auto-update safe mode: skipped work inside extension. Updates run when the app is active or via background tasks."
                )
                hasLoggedExtensionSafeModeNotice = true
                appendSkipTelemetry(trigger: trigger, reason: "extension_safe_mode")
            }
            return .skipped(reason: "extension_safe_mode")
        }

        if Task.isCancelled {
            appendSkipTelemetry(trigger: trigger, reason: "task_cancelled_preflight")
            return .cancelled
        }

        let now = Date().timeIntervalSince1970

        let scheduleActive = await getIsAutoUpdateScheduleActive()
        if !scheduleActive {
            appendSkipTelemetry(trigger: trigger, reason: "auto_update_disabled")
            return .skipped(reason: "auto_update_disabled")
        }
        let filtersAutoUpdateEnabled = await getAutoUpdateFiltersEnabled()

        // The persisted flag is only informational. On macOS the kernel lease is
        // the cross-process ownership check against FilterUpdateAgent and is
        // released automatically on crash. iOS has one process that can run
        // updates (extensions bail out above) and `runInProgress` already owns
        // the run there; a flock held on the app group for the whole run is the
        // lock iOS kills the app over (0xDEAD10CC) when it suspends mid-run and
        // the unwind cannot finish in time.
        #if !os(iOS)
        guard let lease = SharedAutoUpdateLease.acquire(
            groupIdentifier: GroupIdentifier.shared.value
        ) else {
            os_log("Auto-update already running, skipping trigger: %{public}@", log: log, type: .info, trigger)
            appendSkipTelemetry(trigger: trigger, reason: "already_running")
            return .skipped(reason: "already_running")
        }
        // Keep the descriptor alive across every early return as well as a started run.
        defer { withExtendedLifetime(lease) {} }
        #endif
        let isRunning = await getAutoUpdateIsRunning()
        if isRunning {
            await clearPersistedRunningFlag(
                clearedMessage: "Cleared previous auto-update marker after acquiring kernel lease",
                persistFailureMessage: "Failed to persist cleared auto-update marker"
            )
            invalidateStatusCache()
        }

        if BlockingPauseStore.isPaused(.filters) {
            // A filter-only pause must preserve generated zapper rules; the full inert
            // output repair is reserved for the legacy/all-content-blocking pause.
            guard BlockingPauseStore.isContentBlockingPaused() else {
                appendSharedLog("Auto-update skipped: filters are paused; zapper output remains active")
                appendSkipTelemetry(trigger: trigger, reason: "filters_paused")
                return .skipped(reason: "filters_paused")
            }
            let persistedOutputsContainRules = contentBlockerOutputsContainRules()
            let helperStagedOutputs = persistedOutputsContainRules && isExternalHelperTrigger(trigger)
            let repairedOutputs = persistedOutputsContainRules
                ? await clearPersistedBlockingOutputsForPause(reloadContentBlockers: !helperStagedOutputs)
                : false
            if helperStagedOutputs && repairedOutputs {
                await ProtobufDataManager.shared.setAutoUpdateForceNext(true)
            }
            appendSharedLog(
                repairedOutputs
                    ? "Auto-update skipped: blocking is paused; cleared persisted blocker outputs"
                    : "Auto-update skipped: blocking is paused"
            )
            appendSkipTelemetry(
                trigger: trigger,
                reason: "blocking_paused",
                extra: ["repaired_outputs": repairedOutputs ? "true" : "false"]
            )
            return .skipped(reason: "blocking_paused")
        }

        let interval = await getAutoUpdateIntervalHours()
        // forceNext asks the app to apply staged work; a helper cannot, so it
        // must not re-stage the same lists on every launch (#879).
        let forceFlag = await getAutoUpdateForceNext() && !isExternalHelperTrigger(trigger)
        let shouldForce = force || forceFlag

        // A downloaded revision the app has not applied yet runs even inside the throttle
        // window, so a background download does not wait out the whole interval.
        if !shouldForce {
            let nextEligibleInt64 = await getAutoUpdateNextEligibleTime()
            if nextEligibleInt64 > 0 {
                let nextEligible = TimeInterval(nextEligibleInt64)
                if now < nextEligible, !(await hasPendingFilterRevisions(trigger: trigger)) {
                    let remainingSeconds = Int(max(0, nextEligible - now))
                    appendSkipTelemetry(
                        trigger: trigger,
                        reason: "throttled_not_eligible",
                        extra: ["remaining_seconds": "\(remainingSeconds)"]
                    )
                    return .skipped(reason: "throttled_not_eligible")
                }
            } else {
                let lastCheckInt64 = await getAutoUpdateLastCheckTime()
                if lastCheckInt64 > 0 {
                    let lastCheck = TimeInterval(lastCheckInt64)
                    if now - lastCheck < interval * 3600, !(await hasPendingFilterRevisions(trigger: trigger)) {
                        let remainingSeconds = Int(max(0, interval * 3600 - (now - lastCheck)))
                        appendSkipTelemetry(
                            trigger: trigger,
                            reason: "throttled_legacy_interval",
                            extra: ["remaining_seconds": "\(remainingSeconds)"]
                        )
                        return .skipped(reason: "throttled_legacy_interval")
                    }
                }
            }
        }

        // The checks above await, so app work may have begun since the first
        // look; claiming here leaves no suspension between check and start.
        guard foregroundGate.startRun() else {
            appendSkipTelemetry(trigger: trigger, reason: "foreground_apply")
            return .skipped(reason: "foreground_apply")
        }

        if forceFlag {
            await ProtobufDataManager.shared.setAutoUpdateForceNext(false)
        }

        let startTimestamp = Date().timeIntervalSince1970
        await ProtobufDataManager.shared.setAutoUpdateIsRunning(true)
        await reportRunProgress(.checking(done: 0, total: 0))
        invalidateStatusCache()
        os_log("Auto-update started at %.0f (trigger: %{public}@, forced: %d)", log: log, type: .info, startTimestamp, trigger, shouldForce)

        /// A failed run moves the due time forward too. Left in the past, the
        /// schedule stayed overdue and every activation rebuilt every blocker
        /// again; an over-limit selection did that on each launch and froze an
        /// iPad 6 (1558). Over the limit stays over until the selection changes,
        /// and that change applies on its own, so it waits a full interval.
        func scheduleAfterFailure(overLimit: Bool) async {
            let delay = overLimit ? interval * 3600 : Self.retryDelaySeconds(intervalHours: interval)
            await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(Date().timeIntervalSince1970 + delay))
            invalidateStatusCache()
        }

        func finishStartedRun(_ outcome: AutoUpdateRunOutcome) async -> AutoUpdateRunOutcome {
            await ProtobufDataManager.shared.setAutoUpdateIsRunning(false)
            let didPersistCleanup = await ProtobufDataManager.shared.saveDataImmediately()
            invalidateStatusCache()
            // Release the gate and notify the app after saving, so metadata adoption
            // and any follow-up apply read the updated store immediately.
            finishForegroundRun()
            let completion: AutoUpdateCompletion? = if case .completed(let summary) = outcome { summary } else { nil }
            await reportRunProgress(.finished(completion))
            let endTimestamp = Date().timeIntervalSince1970
            let duration = endTimestamp - startTimestamp
            os_log("Auto-update completed at %.0f (duration: %.1fs)", log: log, type: .info, endTimestamp, duration)

            guard didPersistCleanup else {
                appendSharedLog("Auto-update cleanup save failed: context=\(AutoUpdateBudgetPhase.runCleanupSave)")
                return .failed(
                    message: AutoUpdateError.statePersistenceFailed(
                        context: AutoUpdateBudgetPhase.runCleanupSave
                    ).localizedDescription
                )
            }

            return outcome
        }

        func currentDurationMs() -> String {
            "\(Int((Date().timeIntervalSince1970 - startTimestamp) * 1000))"
        }

        func requireBudget(_ phase: String, _ requiredTime: TimeInterval) throws {
            try checkBudget(policy, phase: phase, requiredTime: requiredTime)
        }

        func requireFinalSaveBudget() throws {
            try requireBudget(
                AutoUpdateBudgetPhase.finalStateSave,
                policy.minimumTimeForFinalSave
            )
        }

        func requireRunStartSaveBudget() throws {
            try requireBudget(
                AutoUpdateBudgetPhase.runStartSave,
                policy.minimumTimeForFinalSave
            )
        }

        func requireUserScriptsBudget() throws {
            try requireBudget(
                AutoUpdateBudgetPhase.userScripts,
                policy.minimumTimeForUserScripts
            )
        }

        do {
            await ProtobufDataManager.shared.setAutoUpdateLastCheckTime(Int64(now))
            try requireRunStartSaveBudget()
            try await saveAutoUpdateStateImmediately(context: AutoUpdateBudgetPhase.runStartSave)
            appendSharedLog(
                "Auto-update started: trigger=\(trigger), forced=\(shouldForce), intervalHours=\(String(format: "%.1f", interval))"
            )
            appendTelemetry(
                "run_start",
                fields: [
                    "trigger": trigger,
                    "forced": shouldForce ? "true" : "false",
                    "interval_hours": String(format: "%.1f", interval)
                ]
            )

            try throwIfCancelled()
            let (allFilters, selectedFilters) = await loadFilterListsFromProtobuf()
            try throwIfCancelled()

            guard !selectedFilters.isEmpty else {
                // An empty selection is a valid first-run state, but never silently
                // preserves output from a previous selection. Helpers stage the
                // inert files for the app; app-owned triggers can reload them now.
                // A staged marker has no selected lists left to apply.
                if !isExternalHelperTrigger(trigger) { StagedFilterDownloads.clear() }
                let hasPersistedOutput = contentBlockerOutputsContainRules()
                var outputStatus = "clean"
                if hasPersistedOutput {
                    let helperStaged = isExternalHelperTrigger(trigger)
                    do {
                        _ = try await rebuildAndReload(
                            selectedFilters: [],
                            policy: policy,
                            reloadContentBlockers: !helperStaged
                        )
                    } catch {
                        throw NSError(
                            domain: "SharedAutoUpdateManager.EmptySelection",
                            code: 1,
                            userInfo: [
                                NSUnderlyingErrorKey: error,
                                NSLocalizedDescriptionKey:
                                    "Failed to rebuild blocker output after selection became empty."
                            ]
                        )
                    }
                    if helperStaged {
                        await ProtobufDataManager.shared.setAutoUpdateForceNext(true)
                        outputStatus = "pending app launch"
                    } else {
                        outputStatus = "cleared"
                    }
                }

                try requireUserScriptsBudget()
                let scriptsResult = await autoUpdateUserScriptsIfNeeded()
                if scriptsResult.updated > 0 {
                    await ProtobufDataManager.shared.setAutoUpdateLastSuccessfulTime(Int64(Date().timeIntervalSince1970))
                }

                let completionTime = Date().timeIntervalSince1970
                let nextEligibleTime = completionTime + interval * 3600
                try requireFinalSaveBudget()
                await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(nextEligibleTime))
                invalidateStatusCache()

                appendSharedLog(
                    "Auto-update skipped: no selected filters, output=\(outputStatus), userscripts +\(scriptsResult.updated)/-\(scriptsResult.failed), nextCheckIn=\(formatDurationSeconds(Int(interval * 3600)))"
                )
                let durationMs = currentDurationMs()
                appendTelemetry(
                    "run_result",
                    fields: [
                        "trigger": trigger,
                        "result": "no_selected_filters",
                        "forced": shouldForce ? "true" : "false",
                        "checked_filters": "0",
                        "updated_filters": "0",
                        "error_count": "0",
                        "scripts_updated": "\(scriptsResult.updated)",
                        "scripts_failed": "\(scriptsResult.failed)",
                        "next_check_seconds": "\(Int(interval * 3600))",
                        "duration_ms": durationMs
                    ]
                )

                return await finishStartedRun(.completed(
                    AutoUpdateCompletion(
                        result: .noSelectedFilters,
                        checkedFilters: 0,
                        updatedFilters: 0,
                        updatedScripts: scriptsResult.updated,
                        failedScripts: scriptsResult.failed
                    )
                ))
            }

            try checkBudget(
                policy,
                phase: AutoUpdateBudgetPhase.networkFetch,
                requiredTime: policy.minimumTimeForNetwork
            )
            try throwIfCancelled()
            let updateResult = try await checkAndFetchUpdates(
                filters: selectedFilters, force: shouldForce, isBackground: policy.isBackground,
                intervalSeconds: interval * 3600,
                categoryEnabled: filtersAutoUpdateEnabled
            )
            try throwIfCancelled()
            var updatedFilterSet = updateResult.updatedFilters
            let hadErrors = updateResult.hadErrors

            // Filter files the Safari extension downloaded while browsing (#528)
            // are already on disk, so the servers report nothing new here. The
            // marker tells this run to rebuild from them anyway.
            let stagedDownloadMarker = isExternalHelperTrigger(trigger) ? nil : StagedFilterDownloads.load()
            if let staged = stagedDownloadMarker {
                let stagedIDs = Set(staged.filterIDs)
                let alreadyIncluded = Set(updatedFilterSet.map { $0.id.uuidString })
                let fromMarker = stagedIDs.isEmpty
                    ? selectedFilters
                    : selectedFilters.filter { stagedIDs.contains($0.id.uuidString) }
                updatedFilterSet.append(contentsOf: fromMarker.filter { !alreadyIncluded.contains($0.id.uuidString) })
                appendSharedLog("Applying \(fromMarker.count) filter update(s) staged by the Safari extension.")
            }

            guard !updatedFilterSet.isEmpty else {
                // A marker here names no selected list that changed, so nothing in it applies.
                if let stagedDownloadMarker { _ = StagedFilterDownloads.clear(ifMatches: stagedDownloadMarker) }
                // Only outputs a helper staged, or broken ones, need a reload.
                // A run forced just because it was overdue has nothing new to
                // load, and reloading every blocker took minutes on older iPads.
                var reloadStatus = "skipped"
                let outputsNeedRepair = contentBlockerOutputsNeedRepair()
                if forceFlag || outputsNeedRepair {
                    if isExternalHelperTrigger(trigger) {
                        await ProtobufDataManager.shared.setAutoUpdateForceNext(true)
                        reloadStatus = "pending app launch"
                    } else {
                        try checkBudget(
                            policy,
                            phase: AutoUpdateBudgetPhase.existingOutputReload,
                            requiredTime: max(policy.minimumTimeForReloadRetry, policy.minimumTimeForAdvancedEngine)
                        )
                        try throwIfCancelled()
                        // Only a missing output is forced to reload. Otherwise a blocker
                        // Safari already loaded is skipped by its reload marker.
                        try await reloadExistingContentBlockers(policy: policy, force: outputsNeedRepair)
                        reloadStatus = "ok"
                    }
                }

                let completionTime = Date().timeIntervalSince1970
                let existingNextEligible = await getAutoUpdateNextEligibleTime()
                let nextEligible = Self.nextEligibleTimestamp(
                    existingNextEligible: existingNextEligible,
                    now: completionTime,
                    intervalSeconds: interval * 3600,
                    retryDelaySeconds: Self.retryDelaySeconds(intervalHours: interval),
                    hadErrors: hadErrors,
                    hasSkippedFilters: updateResult.skippedCount > 0,
                    forced: shouldForce
                )
                let nextCheckInSeconds = max(0, Int(TimeInterval(nextEligible) - completionTime))
                try requireFinalSaveBudget()
                await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(nextEligible)
                invalidateStatusCache()

                try requireUserScriptsBudget()
                let scriptsResult = await autoUpdateUserScriptsIfNeeded()
                if reloadStatus == "ok" || scriptsResult.updated > 0 {
                    await ProtobufDataManager.shared.setAutoUpdateLastSuccessfulTime(Int64(Date().timeIntervalSince1970))
                }
                appendSharedLog(
                    "No filter updates: checkErrors=\(hadErrors), skipped=\(updateResult.skippedCount), reload=\(reloadStatus), userscripts +\(scriptsResult.updated)/-\(scriptsResult.failed), nextCheckIn=\(formatDurationSeconds(nextCheckInSeconds))"
                )
                let durationMs = currentDurationMs()
                appendTelemetry(
                    "run_result",
                    fields: [
                        "trigger": trigger,
                        "result": "no_filter_updates",
                        "forced": shouldForce ? "true" : "false",
                        "checked_filters": "\(updateResult.checkedCount)",
                        "skipped_filters": "\(updateResult.skippedCount)",
                        "updated_filters": "0",
                        "error_count": "\(updateResult.errorCount)",
                        "reload_status": reloadStatus,
                        "scripts_updated": "\(scriptsResult.updated)",
                        "scripts_failed": "\(scriptsResult.failed)",
                        "next_check_seconds": "\(nextCheckInSeconds)",
                        "duration_ms": durationMs
                    ]
                )

                return await finishStartedRun(.completed(
                    AutoUpdateCompletion(
                        result: .noFilterUpdates,
                        checkedFilters: updateResult.checkedCount,
                        updatedFilters: 0,
                        failedFilters: updateResult.errorCount,
                        updatedScripts: scriptsResult.updated,
                        failedScripts: scriptsResult.failed
                    )
                ))
            }

            let updatedPreview = updatedFilterSet.prefix(3).map(\.name).joined(separator: ", ")

            var merged = allFilters
            for updated in updatedFilterSet {
                if let idx = merged.firstIndex(where: { $0.id == updated.id }) {
                    merged[idx] = updated
                }
            }

            // Metadata fetches may have suspended while a user changed selection. Rebase
            // immediately before both the persisted save and the rebuild snapshot.
            let latestPersistedFilters = await ProtobufDataManager.shared.getFilterLists()
            merged = FilterSelectionRebaser.rebaseSelection(
                snapshot: merged,
                latestPersisted: latestPersistedFilters
            )
            let helperStagedUpdates = isExternalHelperTrigger(trigger)
            // A background run without a full rebuild still brings up to date the one blocker
            // the downloads changed, when its measured cost fits the time left.
            let soleBlocker: SoleBlocker?
            if policy.isBackground && !policy.allowsFullRebuild && !helperStagedUpdates {
                soleBlocker = await soleBlockerForBackgroundRun(
                    selectedFilters: merged.filter { $0.isSelected }, policy: policy
                )
            } else {
                soleBlocker = nil
            }
            if soleBlocker == nil {
                try requireFullRebuildAllowed(policy, phase: AutoUpdateBudgetPhase.fullRebuild)
                try checkBudget(
                    policy,
                    phase: AutoUpdateBudgetPhase.fullRebuild,
                    requiredTime: policy.minimumTimeForConversionTarget
                        + policy.minimumTimeForReloadRetry
                        + policy.minimumTimeForAdvancedEngine
                )
            }
            os_log("Found %d filter updates — applying", log: log, type: .info, updatedFilterSet.count)
            try requireFinalSaveBudget()
            await saveFilterListsToProtobuf(updateResult.updatedFilters, baseline: allFilters)
            let admissionBaseline = merged
            try await saveAutoUpdateStateImmediately(context: AutoUpdateBudgetPhase.finalStateSave)
            try throwIfCancelled()
            let pendingRevisionSnapshot = PendingFilterUpdateRevisions.snapshotPublished(
                filterIDs: Set(merged.filter { $0.isSelected }.map { $0.id.uuidString })
            )
            let unappliedChangesToken = UpgradeStateStore.unappliedFilterChangesToken()
            let rebuildSummary: RebuildAndReloadSummary?
            var soleCovered = false
            if let soleBlocker {
                let assignedIDs = try await rebuildSoleBlocker(
                    soleBlocker, selectedFilters: merged.filter { $0.isSelected }, policy: policy
                )
                // Acknowledge only when every pending or updated list feeds the blocker that was rebuilt.
                let covered = Set(pendingRevisionSnapshot.tokensByFilterID.keys)
                    .union(updatedFilterSet.map { $0.id.uuidString })
                soleCovered = covered.isSubset(of: assignedIDs)
                rebuildSummary = nil
            } else {
                let summary = try await rebuildAndReload(
                    selectedFilters: merged.filter { $0.isSelected },
                    policy: policy,
                    reloadContentBlockers: !helperStagedUpdates
                )
                merged = merged.map { filter in
                    var updated = filter
                    if filter.isSelected {
                        updated.uniqueRuleCount = summary.admittedSourceRuleCountsByFilterID[filter.id]
                    } else {
                        updated.uniqueRuleCount = nil
                    }
                    return updated
                }
                rebuildSummary = summary
            }
            try throwIfCancelled()
            if !helperStagedUpdates && (rebuildSummary != nil || soleCovered) {
                PendingFilterUpdateRevisions.acknowledge(pendingRevisionSnapshot)
                if let stagedDownloadMarker {
                    _ = StagedFilterDownloads.clear(ifMatches: stagedDownloadMarker)
                }
            }

            try requireUserScriptsBudget()
            let scriptsResult = await autoUpdateUserScriptsIfNeeded()

            let successTime = Date().timeIntervalSince1970
            try requireFinalSaveBudget()
            await saveFilterListsToProtobuf(merged, baseline: admissionBaseline)
            let fullyApplied = !helperStagedUpdates && (rebuildSummary != nil || soleCovered)
            let nextCheckInSeconds: Int
            if helperStagedUpdates {
                await ProtobufDataManager.shared.setAutoUpdateForceNext(true)
            } else if fullyApplied {
                if rebuildSummary != nil {
                    CosmeticFilteringPreference.recordCompiledSites(CosmeticFilteringPreference.effectiveSites())
                    if let unappliedChangesToken {
                        UpgradeStateStore.clearUnappliedFilterChanges(ifMatching: unappliedChangesToken)
                    }
                }
                await ProtobufDataManager.shared.setAutoUpdateLastSuccessfulTime(Int64(successTime))
            }
            if helperStagedUpdates || fullyApplied {
                let existingNextEligible = await getAutoUpdateNextEligibleTime()
                let nextEligible = Self.nextEligibleTimestamp(
                    existingNextEligible: existingNextEligible,
                    now: successTime,
                    intervalSeconds: interval * 3600,
                    retryDelaySeconds: Self.retryDelaySeconds(intervalHours: interval),
                    hadErrors: hadErrors,
                    hasSkippedFilters: updateResult.skippedCount > 0,
                    forced: shouldForce
                )
                nextCheckInSeconds = max(0, Int(TimeInterval(nextEligible) - successTime))
                await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(nextEligible)
            } else {
                // A single-blocker background rebuild left other pending downloads unapplied;
                // keep the schedule due so foreground catch-up finishes them.
                nextCheckInSeconds = 0
            }
            invalidateStatusCache()

            appendSharedLog(
                "Applied \(updatedFilterSet.count) filter update(s): \(updatedPreview)\(updatedFilterSet.count > 3 ? ", ..." : "")."
            )
            if let rebuildSummary {
                appendSharedLog(
                    "Rebuild summary: targets \(rebuildSummary.targetCount), cache \(rebuildSummary.cacheHits)/\(rebuildSummary.cacheMisses), rules \(rebuildSummary.safariRulesTotal), input \(formatBytes(rebuildSummary.inputBytesTotal)) written in \(formatDurationMs(rebuildSummary.inputWriteDurationMs)), conversion \(formatDurationMs(rebuildSummary.conversionDurationMs)), reload \(formatDurationMs(rebuildSummary.reloadDurationMs)), slowest write \(rebuildSummary.slowestWriteTarget), slowest rebuild \(rebuildSummary.slowestTarget), userscripts +\(scriptsResult.updated)/-\(scriptsResult.failed), next check in \(formatDurationSeconds(nextCheckInSeconds))."
                )
            } else {
                appendSharedLog("Rebuilt one blocker in the background; userscripts +\(scriptsResult.updated)/-\(scriptsResult.failed), next check in \(formatDurationSeconds(nextCheckInSeconds)), covered=\(soleCovered).")
            }
            if hadErrors {
                appendSharedLog("Some filter checks failed; using a shorter retry interval.")
            }
            let durationMs = currentDurationMs()
            appendTelemetry(
                "run_result",
                fields: [
                    "trigger": trigger,
                    "result": helperStagedUpdates ? "staged_updates" : "applied_updates",
                    "forced": shouldForce ? "true" : "false",
                    "checked_filters": "\(updateResult.checkedCount)",
                    "skipped_filters": "\(updateResult.skippedCount)",
                    "updated_filters": "\(updatedFilterSet.count)",
                    "error_count": "\(updateResult.errorCount)",
                    "scripts_updated": "\(scriptsResult.updated)",
                    "scripts_failed": "\(scriptsResult.failed)",
                    "next_check_seconds": "\(nextCheckInSeconds)",
                    "duration_ms": durationMs
                ]
            )

            return await finishStartedRun(.completed(
                AutoUpdateCompletion(
                    result: helperStagedUpdates ? .stagedUpdates : .appliedUpdates,
                    checkedFilters: updateResult.checkedCount,
                    updatedFilters: updatedFilterSet.count,
                    failedFilters: updateResult.errorCount,
                    updatedScripts: scriptsResult.updated,
                    failedScripts: scriptsResult.failed
                )
            ))
        } catch is CancellationError {
            os_log("Auto-update cancelled (trigger: %{public}@)", log: log, type: .info, trigger)
            appendSharedLog("Auto-update cancelled: trigger=\(trigger)")
            let durationMs = currentDurationMs()
            appendTelemetry(
                "run_result",
                fields: [
                    "trigger": trigger,
                    "result": "cancelled",
                    "forced": shouldForce ? "true" : "false",
                    "duration_ms": durationMs
                ]
            )
            return await finishStartedRun(.cancelled)
        } catch let autoUpdateError as AutoUpdateError {
            let isDeferred = autoUpdateError.isDeferred
            let phase = autoUpdateError.failurePhase ?? "unknown"
            // A deferred run sets no force flag. Its downloads stay pending until an apply
            // acknowledges them, and the throttle check runs it again without a full sweep.
            let result = isDeferred ? "deferred" : "failed"

            if isDeferred {
                os_log("Auto-update deferred: %{public}@", log: log, type: .info, autoUpdateError.localizedDescription)
            } else {
                os_log("Auto-update failed: %{public}@", log: log, type: .error, autoUpdateError.localizedDescription)
            }

            appendSharedLog(
                "Auto-update \(result): trigger=\(trigger), phase=\(phase), reason=\(autoUpdateError.localizedDescription)"
            )
            let durationMs = currentDurationMs()
            appendTelemetry(
                "run_result",
                fields: [
                    "trigger": trigger,
                    "result": result,
                    "forced": shouldForce ? "true" : "false",
                    "phase": phase,
                    "error": autoUpdateError.localizedDescription,
                    "duration_ms": durationMs
                ]
            )
            let outcome: AutoUpdateRunOutcome = isDeferred
                ? .deferred(phase: phase)
                : .failed(message: autoUpdateError.localizedDescription)
            // A deferred run stays due so the foreground can finish it.
            if !isDeferred { await scheduleAfterFailure(overLimit: false) }
            return await finishStartedRun(outcome)
        } catch {
            os_log("Auto-update failed: %{public}@", log: log, type: .error, String(describing: error))
            appendSharedLog("Auto-update failed: trigger=\(trigger), phase=unknown, reason=\(error.localizedDescription)")
            let durationMs = currentDurationMs()
            appendTelemetry(
                "run_result",
                fields: [
                    "trigger": trigger,
                    "result": "failed",
                    "forced": shouldForce ? "true" : "false",
                    "phase": "unknown",
                    "error": String(describing: error),
                    "duration_ms": durationMs
                ]
            )
            await scheduleAfterFailure(overLimit: error is ContentBlockerLimitError)
            return await finishStartedRun(error is ContentBlockerLimitError
                ? .overLimit(message: error.localizedDescription)
                : .failed(message: LogErrorDescriber.describe(error)))
        }
    }

    // MARK: - Extension staging (#528)

    public enum StagingOutcome: Sendable, Equatable {
        case staged(updatedFilters: Int, checkedFilters: Int, hadErrors: Bool)
        case noUpdates(checkedFilters: Int, hadErrors: Bool)
        case skipped(reason: String)
    }

    /// Downloads changed filter lists from the Safari extension without
    /// touching the engine (#528). The run above takes an exclusive lock for
    /// its whole duration and rebuilds under the engine lock, both of which
    /// iOS kills a suspended extension for. This path only performs the
    /// conditional GETs, writes the per-list files atomically, saves the
    /// list metadata, and leaves a marker plus `forceNext` so the next app
    /// run rebuilds from the staged files even though the servers then
    /// report nothing new. It follows the same interval as the app.
    public func stageFilterDownloadsFromExtension(trigger: String) async -> StagingOutcome {
        #if os(iOS)
        let stagingTask = Task { () -> StagingOutcome in
            do {
                return try await stageFilterDownloadsFromExtensionImpl(trigger: trigger)
            } catch is CancellationError {
                return .skipped(reason: "cancelled")
            } catch {
                return .skipped(reason: "failed")
            }
        }
        let shield = SuspensionShield(reason: "wBlock extension filter staging") {
            stagingTask.cancel()
        }
        defer { shield.release() }
        return await withTaskCancellationHandler {
            await stagingTask.value
        } onCancel: {
            stagingTask.cancel()
        }
        #else
        do {
            return try await stageFilterDownloadsFromExtensionImpl(trigger: trigger)
        } catch is CancellationError {
            return .skipped(reason: "cancelled")
        } catch {
            return .skipped(reason: "failed")
        }
        #endif
    }

    private func stageFilterDownloadsFromExtensionImpl(trigger: String) async throws -> StagingOutcome {
        try Task.checkCancellation()
        guard Self.isAppExtensionProcess else { return .skipped(reason: "not_extension") }
        guard Self.appHasAppliedCurrentVersion() else { return .skipped(reason: "awaiting_app_upgrade") }
        guard !stagingInProgress else { return .skipped(reason: "already_running") }
        stagingInProgress = true
        defer { stagingInProgress = false }

        try Task.checkCancellation()
        await ProtobufDataManager.shared.waitUntilLoaded()
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        try Task.checkCancellation()
        guard await getHasEffectiveFilterAutoUpdate() else { return .skipped(reason: "auto_update_disabled") }
        let filtersAutoUpdateEnabled = await getAutoUpdateFiltersEnabled()
        try Task.checkCancellation()
        guard !BlockingPauseStore.isPaused(.filters) else { return .skipped(reason: "filters_paused") }
        try Task.checkCancellation()

        #if os(iOS)
        // The running flag is trusted only while its run is recent. A run the system killed
        // leaves the flag set, and that would stop staging for good.
        let isActiveRun = Self.isPersistedRunActive(
            persistedIsRunning: await getAutoUpdateIsRunning(),
            runningSince: await getAutoUpdateRunningSinceTime(),
            lastCheck: await getAutoUpdateLastCheckTime(),
            now: Date().timeIntervalSince1970
        )
        guard !isActiveRun else { return .skipped(reason: "app_run_in_progress") }
        #else
        // On macOS the app or its agent may be updating right now; the lease
        // is the cross-process check. Release it at once: RunningBoard also
        // suspends idle Safari extensions on macOS and kills one that holds a
        // flock in the app group (0xDEAD10CC, #867). Staging writes atomically,
        // like the unlocked iOS path. A lease held by a killed run is released
        // by the system, so it cannot block staging forever.
        guard SharedAutoUpdateLease.acquire(groupIdentifier: GroupIdentifier.shared.value) != nil else {
            return .skipped(reason: "already_running")
        }
        #endif

        try Task.checkCancellation()
        let now = Date().timeIntervalSince1970
        let interval = await getAutoUpdateIntervalHours()
        try Task.checkCancellation()
        let nextEligible = await getAutoUpdateNextEligibleTime()
        try Task.checkCancellation()
        if nextEligible > 0, now < TimeInterval(nextEligible) {
            return .skipped(reason: "throttled_not_eligible")
        }
        if nextEligible <= 0 {
            let lastCheck = await getAutoUpdateLastCheckTime()
            try Task.checkCancellation()
            if lastCheck > 0, now - TimeInterval(lastCheck) < interval * 3600 {
                return .skipped(reason: "throttled_legacy_interval")
            }
        }

        try Task.checkCancellation()
        let (allFilters, selectedFilters) = await loadFilterListsFromProtobuf()
        try Task.checkCancellation()
        guard !selectedFilters.isEmpty else { return .skipped(reason: "no_selected_filters") }

        // Marker first: if this process dies between writing a list file and
        // saving metadata, the app still rebuilds from whatever landed.
        try Task.checkCancellation()
        guard let stagingMarker = StagedFilterDownloads.save(filterIDs: []) else {
            return .skipped(reason: "staging_marker_unavailable")
        }
        try Task.checkCancellation()
        await ProtobufDataManager.shared.setAutoUpdateLastCheckTime(Int64(now))
        try Task.checkCancellation()
        appendSharedLog("Extension staging started: trigger=\(trigger), intervalHours=\(String(format: "%.1f", interval))")

        let updateResult: UpdateFetchResult
        do {
            updateResult = try await checkAndFetchUpdates(
                filters: selectedFilters, force: false, isBackground: true, deferIncludeExpansion: true,
                intervalSeconds: interval * 3600,
                categoryEnabled: filtersAutoUpdateEnabled
            )
            try Task.checkCancellation()
        } catch is CancellationError {
            // A download that finished before cancellation left a pending revision, which
            // the next app run applies. The marker has nothing more to say, so clear it
            // rather than leave a rebuild-everything marker behind.
            _ = StagedFilterDownloads.clear(ifMatches: stagingMarker)
            return .skipped(reason: "cancelled")
        } catch {
            if Task.isCancelled {
                _ = StagedFilterDownloads.clear(ifMatches: stagingMarker)
                return .skipped(reason: "cancelled")
            }
            _ = StagedFilterDownloads.clear(ifMatches: stagingMarker)
            appendSharedLog("Extension staging failed: \(error.localizedDescription)")
            // Back off, or every page load retries the full download while the network is down.
            let retryDelay = Self.retryDelaySeconds(intervalHours: interval)
            await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(Date().timeIntervalSince1970 + retryDelay))
            _ = await ProtobufDataManager.shared.saveDataImmediately()
            invalidateStatusCache()
            return .skipped(reason: "fetch_failed")
        }

        // Lists left for the app, and failed checks, come back on the shorter retry schedule.
        let retryDelay = Self.retryDelaySeconds(intervalHours: interval)
        let completion = Date().timeIntervalSince1970
        let needsAppRun = updateResult.hadErrors || updateResult.deferredToAppCount > 0
        let nextCheck = completion + (needsAppRun ? retryDelay : interval * 3600)

        guard !updateResult.updatedFilters.isEmpty else {
            try Task.checkCancellation()
            _ = StagedFilterDownloads.clear(ifMatches: stagingMarker)
            try Task.checkCancellation()
            await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(nextCheck))
            try Task.checkCancellation()
            _ = await ProtobufDataManager.shared.saveDataImmediately()
            try Task.checkCancellation()
            invalidateStatusCache()
            appendSharedLog("Extension staging: no filter updates, checkErrors=\(updateResult.hadErrors), nextCheckIn=\(formatDurationSeconds(Int(nextCheck - completion)))")
            appendTelemetry("run_result", fields: [
                "trigger": trigger, "result": "staged_no_updates",
                "checked_filters": "\(updateResult.checkedCount)", "updated_filters": "0",
                "error_count": "\(updateResult.errorCount)"
            ])
            return .noUpdates(checkedFilters: updateResult.checkedCount, hadErrors: updateResult.hadErrors)
        }

        try Task.checkCancellation()
        await saveFilterListsToProtobuf(updateResult.updatedFilters, baseline: allFilters)
        try Task.checkCancellation()
        // Without this marker the app applies nothing from the staged copies until its own rebuild runs.
        guard StagedFilterDownloads.save(filterIDs: updateResult.updatedFilters.map { $0.id.uuidString }) != nil else {
            appendSharedLog("Extension staging failed: could not save the staged-download marker")
            invalidateStatusCache()
            return .skipped(reason: "staging_marker_unavailable")
        }
        try Task.checkCancellation()
        await ProtobufDataManager.shared.setAutoUpdateForceNext(true)
        try Task.checkCancellation()
        await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(nextCheck))
        try Task.checkCancellation()
        _ = await ProtobufDataManager.shared.saveDataImmediately()
        try Task.checkCancellation()
        invalidateStatusCache()

        let preview = updateResult.updatedFilters.prefix(3).map(\.name).joined(separator: ", ")
        appendSharedLog("Extension staged \(updateResult.updatedFilters.count) filter update(s): \(preview)\(updateResult.updatedFilters.count > 3 ? ", ..." : ""). They apply when the app next opens.")
        appendTelemetry("run_result", fields: [
            "trigger": trigger, "result": "staged_updates",
            "checked_filters": "\(updateResult.checkedCount)",
            "updated_filters": "\(updateResult.updatedFilters.count)",
            "error_count": "\(updateResult.errorCount)"
        ])
        return .staged(
            updatedFilters: updateResult.updatedFilters.count,
            checkedFilters: updateResult.checkedCount,
            hadErrors: updateResult.hadErrors
        )
    }

    // MARK: - Loading / Saving
    private func loadFilterListsFromProtobuf() async -> ([FilterList], [FilterList]) {
        await ProtobufDataManager.shared.waitUntilLoaded()
        let allFilters = await hydrateMissingSourceRuleCountsIfNeeded(
            await ProtobufDataManager.shared.getFilterLists()
        )
        let selectedFilters = allFilters.filter { $0.isSelected }

        return (allFilters, selectedFilters)
    }

    private func saveFilterListsToProtobuf(_ lists: [FilterList], baseline: [FilterList]) async {
        await ProtobufDataManager.shared.updateFilterMetadata(lists, baseline: baseline)
    }

    private func hydrateMissingSourceRuleCountsIfNeeded(_ filters: [FilterList]) async -> [FilterList] {
        let filters = ContentBlockerMappingService.refreshingCompilationMetadata(snapshot: filters, latest: filters)
        guard filters.contains(where: { $0.isSelected && $0.sourceRuleCount == nil }) else {
            return filters
        }

        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value
        ) else {
            return filters
        }

        var hydratedFilters = filters
        var didHydrate = false

        for index in hydratedFilters.indices
        where hydratedFilters[index].isSelected && hydratedFilters[index].sourceRuleCount == nil {
            guard let localData = localDataForComparison(
                filter: hydratedFilters[index],
                containerURL: containerURL
            ) else {
                continue
            }

            hydratedFilters[index].sourceRuleCount = countRulesInData(data: localData)
            didHydrate = true
        }

        if didHydrate {
            let latestPersistedFilters = await ProtobufDataManager.shared.getFilterLists()
            let rebasedFilters = FilterSelectionRebaser.rebaseSelection(
                snapshot: hydratedFilters,
                latestPersisted: latestPersistedFilters
            )
            await saveFilterListsToProtobuf(hydratedFilters, baseline: filters)
            return rebasedFilters
        }

        return hydratedFilters
    }

    // MARK: - Update Detection & Fetch
    private struct UpdateFetchResult {
        var updatedFilters: [FilterList]
        var hadErrors: Bool
        var errorCount: Int
        var checkedCount: Int
        var skippedCount: Int
        /// Lists the extension left for the app to fetch, since they need `!#include` expansion.
        var deferredToAppCount: Int
    }

    private enum FilterFetchOutcome {
        case noChange(uuid: String)
        case noChangeWithValidators(uuid: String, etag: String?, lastModified: String?)
        case updated(filter: FilterList, validators: (etag: String?, lastModified: String?))
        /// A revision waiting to be applied stands in for a list whose check failed. The
        /// staged copy is used, and the failed check still counts as an error.
        case staleCopy(filter: FilterList, validators: (etag: String?, lastModified: String?), filterName: String, error: Error)
        /// The list needs `!#include` expansion, which the extension does not run. The app's run fetches it.
        case deferredToApp
        case error(filterName: String, error: Error)
        case cancelled
    }

    /// Lists due for a check, least recently checked first, so a run that expires partway
    /// through does not check the same head of the list every time. A list is due when the
    /// run is forced, a revision of it is waiting to be applied, it was never checked, or
    /// the shorter of its advertised expiry and `intervalSeconds` has passed.
    private func checkAndFetchUpdates(
        filters: [FilterList],
        force: Bool,
        isBackground: Bool,
        deferIncludeExpansion: Bool = false,
        intervalSeconds: TimeInterval = 0,
        categoryEnabled: Bool = true
    ) async throws -> UpdateFetchResult {
        try Task.checkCancellation()
        let remoteFilters = filters.filter { $0.effectivelyUpdatesAutomatically(categoryEnabled: categoryEnabled) }

        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) else {
            throw AutoUpdateError.sharedContainerUnavailable
        }

        let manager = await getDataManager()
        let lastCheckedByID: [String: Int64] = await MainActor.run {
            remoteFilters.reduce(into: [:]) { result, filter in
                result[filter.id.uuidString] = manager.getFilterLastChecked(filter.id.uuidString) ?? 0
            }
        }
        let pendingIDs = PendingFilterUpdateRevisions.pendingFilterIDs(
            selectedFilterIDs: Set(remoteFilters.map { $0.id.uuidString })
        )
        let now = Date().timeIntervalSince1970
        let due = remoteFilters.filter { filter in
            let id = filter.id.uuidString
            return Self.isFilterDueForCheck(
                force: force,
                hasPendingRevision: pendingIDs.contains(id),
                lastChecked: lastCheckedByID[id],
                expirySeconds: expirySeconds(for: filter, containerURL: containerURL),
                intervalSeconds: intervalSeconds,
                now: now
            )
        }
        .sorted { (lastCheckedByID[$0.id.uuidString] ?? 0) < (lastCheckedByID[$1.id.uuidString] ?? 0) }

        let timeout = isBackground ? Self.backgroundCheckTimeout : Self.foregroundCheckTimeout
        var updatedFilters: [FilterList] = []
        var hadErrors = false
        var errorCount = 0
        var validatorUpdates: [String: (etag: String?, lastModified: String?)] = [:]
        var checkedTimes: [String: Int64] = [:]
        var checkedCount = 0
        var deferredToAppCount = 0
        var failures: [String] = []
        await reportRunProgress(.checking(done: 0, total: due.count))

        // Saves what the finished checks learned. Runs between lists and before the run
        // returns, so an expired background run keeps the 304s it already received.
        func persistCheckProgress() async {
            guard !validatorUpdates.isEmpty || !checkedTimes.isEmpty else { return }
            await ProtobufDataManager.shared.recordFilterCheckProgress(
                validators: validatorUpdates,
                checkedTimes: checkedTimes
            )
            validatorUpdates = [:]
            checkedTimes = [:]
        }

        func recordFailure(filterName: String, error: Error) {
            hadErrors = true
            errorCount += 1
            let described = LogErrorDescriber.describe(error)
            failures.append("\(filterName): \(described)")
            os_log(
                "Update fetch error for %{public}@ – %{public}@",
                log: log,
                type: .error,
                filterName,
                described
            )
        }

        let patches = FilterPatchCache()
        await boundedConcurrentForEach(due, operation: { filter in
            await self.fetchIfUpdated(
                filter, containerURL: containerURL, patches: patches,
                timeout: timeout, deferIncludeExpansion: deferIncludeExpansion, hedgedFallback: isBackground
            )
        }, onResult: { outcome in
            checkedCount += 1
            await self.reportRunProgress(.checking(done: checkedCount, total: due.count))
            switch outcome {
            case .noChange(let uuid):
                checkedTimes[uuid] = Int64(Date().timeIntervalSince1970)
            case .noChangeWithValidators(let uuid, let etag, let lastModified):
                validatorUpdates[uuid] = (etag: etag, lastModified: lastModified)
                checkedTimes[uuid] = Int64(Date().timeIntervalSince1970)
            case .updated(let filter, let validators):
                updatedFilters.append(filter)
                validatorUpdates[filter.id.uuidString] = validators
                checkedTimes[filter.id.uuidString] = Int64(Date().timeIntervalSince1970)
            case let .staleCopy(filter, validators, filterName, error):
                updatedFilters.append(filter)
                validatorUpdates[filter.id.uuidString] = validators
                recordFailure(filterName: filterName, error: error)
            case .deferredToApp:
                deferredToAppCount += 1
            case .cancelled:
                break
            case .error(let filterName, let error):
                recordFailure(filterName: filterName, error: error)
            }
            if validatorUpdates.count + checkedTimes.count >= Self.checkPersistBatchSize {
                await persistCheckProgress()
            }
        })

        // Keep per-list failures in the shared log so a log export shows which lists failed.
        if !failures.isEmpty {
            let noun = failures.count == 1 ? "filter" : "filters"
            appendSharedLog("\(failures.count) \(noun) could not check for updates: " + failures.joined(separator: "; "))
        }

        await persistCheckProgress()
        try Task.checkCancellation()

        return UpdateFetchResult(
            updatedFilters: updatedFilters,
            hadErrors: hadErrors,
            errorCount: errorCount,
            checkedCount: checkedCount,
            skippedCount: max(0, remoteFilters.count - due.count),
            deferredToAppCount: deferredToAppCount
        )
    }

    /// The shorter of a list's `! Diff-Expires:` and `! Expires:` intervals, or nil when it advertises neither.
    private func expirySeconds(for filter: FilterList, containerURL: URL) -> TimeInterval? {
        [diffExpirySeconds(for: filter, containerURL: containerURL), listExpiresSeconds(for: filter, containerURL: containerURL)]
            .compactMap { $0 }
            .min()
    }

    /// The `! Expires:` interval in the saved list's header, or nil when it has none.
    private func listExpiresSeconds(for filter: FilterList, containerURL: URL) -> TimeInterval? {
        guard let url = ContentBlockerIncrementalCache.existingLocalFileURL(for: filter, containerURL: containerURL),
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4096) else { return nil }
        return FilterListFetchChain.parseExpiresInterval(from: String(decoding: head, as: UTF8.self))
    }

    /// The `! Diff-Expires:` interval of a list's last full download, or nil when it advertises none.
    private func diffExpirySeconds(for filter: FilterList, containerURL: URL) -> TimeInterval? {
        let baselineURL = FilterListFetchChain.diffBaselineURL(for: filter, containerURL: containerURL)
        guard let handle = try? FileHandle(forReadingFrom: baselineURL) else { return nil }
        defer { try? handle.close() }
        // The directives sit in the first kilobyte, so the rest of the list is never read.
        guard let head = try? handle.read(upToCount: 1024),
              let text = String(data: head, encoding: .utf8),
              let seconds = FilterDiffUpdater.parseMetadata(from: text)?.diffExpiresSeconds,
              seconds > 0
        else { return nil }
        return TimeInterval(seconds)
    }

    /// A list a helper downloaded but could not apply is still checked against
    /// the server, so the app never installs a copy that is already stale. The
    /// staged copy is used only when nothing newer can be fetched.
    private func fetchIfUpdated(
        _ filter: FilterList, containerURL: URL, patches: FilterPatchCache,
        timeout: TimeInterval, deferIncludeExpansion: Bool, hedgedFallback: Bool
    ) async -> FilterFetchOutcome {
        let pending = PendingFilterUpdateRevisions.publishedRevision(filterID: filter.id.uuidString)
        let fetched = await fetchFromServer(
            filter, containerURL: containerURL, patches: patches,
            timeout: timeout, deferIncludeExpansion: deferIncludeExpansion, hedgedFallback: hedgedFallback
        )
        if case .updated = fetched { return fetched }
        if case .cancelled = fetched { return fetched }
        guard let pending else { return fetched }
        var updated = filter
        if let data = localDataForComparison(filter: filter, containerURL: containerURL) {
            updated.sourceRuleCount = countRulesInData(data: data)
            updated.sourceSizeBytes = data.count
        }
        if let version = pending.version, !version.isEmpty {
            updated.version = version
        }
        updated.lastUpdated = Date(timeIntervalSince1970: pending.downloadedAt)
        updated.etag = pending.etag
        updated.serverLastModified = pending.lastModified
        let validators = (etag: pending.etag, lastModified: pending.lastModified)
        if case let .error(filterName, error) = fetched {
            return .staleCopy(filter: updated, validators: validators, filterName: filterName, error: error)
        }
        return .updated(filter: updated, validators: validators)
    }

    private func fetchFromServer(
        _ filter: FilterList, containerURL: URL, patches: FilterPatchCache,
        timeout: TimeInterval, deferIncludeExpansion: Bool, hedgedFallback: Bool
    ) async -> FilterFetchOutcome {
        let uuid = filter.id.uuidString
        let etag = await getFilterEtag(uuid)
        let lastModified = await getFilterLastModified(uuid)
        do {
            let result = try await FilterListFetchChain.fetch(
                session: urlSession, primaryURL: filter.url,
                fallbackURLs: FilterListURLMirror.fallbackURLs(for: filter.url),
                etag: etag, lastModified: lastModified, timeout: timeout,
                diffBaselineURL: FilterListFetchChain.diffBaselineURL(for: filter, containerURL: containerURL),
                patches: patches, hedgedFallback: hedgedFallback,
                log: { await self.appendSharedLog("Diff update: \(filter.name) \($0)") })
            let data = result.data
            let http = result.response
            let responseEtag = result.servedFallback ? nil : http.value(forHTTPHeaderField: "ETag")
            let responseLastModified = result.servedFallback ? nil : http.value(forHTTPHeaderField: "Last-Modified")
            let hasValidatorUpdates = responseEtag != nil || responseLastModified != nil

            if result.servedFallback {
                await ProtobufDataManager.shared.setFilterValidators(uuid, etag: nil, lastModified: nil)
            }
            let responseStatus = FilterUpdateResponseClassifier.classify(
                statusCode: http.statusCode, responseData: data,
                localData: self.localDataForComparison(filter: filter, containerURL: containerURL),
                usedFallbackMirror: result.servedFallback,
                localNormalizedDigest: FilterListNormalizedDigest.load(for: filter, containerURL: containerURL))

            switch responseStatus {
            case .notModified:
                return .noChange(uuid: uuid)
            case .unchangedContent:
                return hasValidatorUpdates
                    ? .noChangeWithValidators(
                        uuid: uuid,
                        etag: responseEtag,
                        lastModified: responseLastModified
                    )
                    : .noChange(uuid: uuid)
            case .invalidContent:
                // Don't overwrite the on-disk list with HTML challenge pages or other garbage.
                return .error(filterName: filter.name, error: URLError(.cannotParseResponse))
            case .unexpectedStatus:
                return .error(filterName: filter.name, error: URLError(.badServerResponse))
            case .updatedContent:
                break
            }

            // Expanding !#include / %include reads sub-lists over the network, which the extension does not do.
            if deferIncludeExpansion,
               data.range(of: Data("!#include".utf8)) != nil
                || data.range(of: Data("%include ".utf8)) != nil
            {
                return .deferredToApp
            }

            let processed = try await FilterDownloadProcessor.processAndPublish(
                data: data,
                sourceURL: result.sourceURL,
                filter: filter,
                containerURL: containerURL,
                etag: responseEtag,
                lastModified: responseLastModified,
                urlSession: urlSession,
                onIncludeFetchError: { subURL, statusCode in
                    let statusStr = statusCode.map { "\($0)" } ?? "network error"
                    await self.appendSharedLog(
                        "!#include fetch failed: filter=\(filter.name), subURL=\(subURL.absoluteString), status=\(statusStr)"
                    )
                }
            )
            FilterListNormalizedDigest.record(body: data, for: filter, containerURL: containerURL)
            if !processed.strippedDirectives.isEmpty {
                appendSharedLog(
                    "Stripped unknown directives: filter=\(filter.name), directives=\(processed.strippedDirectives.joined(separator: ", "))"
                )
            }
            return .updated(
                filter: processed.filter,
                validators: (etag: responseEtag, lastModified: responseLastModified)
            )
        } catch {
            if Task.isCancelled { return .cancelled }
            return .error(filterName: filter.name, error: error)
        }
    }

    private func localDataForComparison(filter: FilterList, containerURL: URL) -> Data? {
        FilterListContentProcessing.localDataForComparison(
            filter: filter,
            containerURL: containerURL
        )
    }




    private var currentPlatform: Platform {
        #if os(iOS)
        .iOS
        #else
        .macOS
        #endif
    }

    private func contentBlockerOutputsNeedRepair() -> Bool {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) else {
            return false
        }

        for target in ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform) {
            let rulesURL = containerURL.appendingPathComponent(target.rulesFilename)
            if !FileManager.default.fileExists(atPath: rulesURL.path) {
                return true
            }
        }

        return false
    }

    private func isExternalHelperTrigger(_ trigger: String) -> Bool {
        switch trigger {
        case "XPCService", "LaunchAgent", "LegacyLoginItem":
            return true
        default:
            return false
        }
    }

    /// Whether a blocker's persisted rules file holds rules rather than the inert placeholder.
    /// The file size decides first: a real output is megabytes, so it is never read. Only a file
    /// the size of the inert placeholder is read and compared with it.
    public static func outputFileContainsRules(at rulesURL: URL) -> Bool {
        let size = (try? rulesURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0 else { return false }
        let inertBytes = Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8)
        guard size == inertBytes.count else { return true }
        guard let data = try? Data(contentsOf: rulesURL) else { return false }
        return data != inertBytes
    }

    private func contentBlockerOutputsContainRules() -> Bool {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) else {
            return false
        }

        return ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform).contains { target in
            Self.outputFileContainsRules(at: containerURL.appendingPathComponent(target.rulesFilename))
        }
    }

    /// Whether an app run should bypass the throttle for a downloaded revision it has not applied.
    /// A helper cannot apply one, so helpers keep the throttle, or they would restage on every launch.
    private func hasPendingFilterRevisions(trigger: String) async -> Bool {
        guard !isExternalHelperTrigger(trigger) else { return false }
        let selectedIDs = Set(
            await ProtobufDataManager.shared.getFilterLists().filter(\.isSelected).map { $0.id.uuidString }
        )
        return !PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: selectedIDs).isEmpty
    }

    private func clearPersistedBlockingOutputsForPause(reloadContentBlockers: Bool) async -> Bool {
        var failedTargets: [String] = []
        let groupIdentifier = GroupIdentifier.shared.value

        do {
            try ContentBlockerService.publishCombinedFilterEngine(
                combinedAdvancedRules: "",
                groupIdentifier: groupIdentifier
            )
        } catch {
            appendSharedLog("Failed to clear paused advanced engine during auto-update: \(error.localizedDescription)")
            return false
        }

        do {
            _ = try RemoveParamDNRRuleGenerator.clearSavedRules(groupIdentifier: groupIdentifier)
        } catch {
            appendSharedLog("Failed to clear paused removeparam rules during auto-update: \(error.localizedDescription)")
            return false
        }

        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        var uncleared: Set<String> = []
        for target in targets {
            let saveResult = try? ContentBlockerService.saveContentBlockerIfChanged(
                jsonRules: Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8),
                groupIdentifier: groupIdentifier,
                targetRulesFilename: target.rulesFilename
            )
            if saveResult?.ruleCount != ContentBlockerService.inertContentBlockerRuleCount {
                failedTargets.append(target.displayName)
                uncleared.insert(target.bundleIdentifier)
                continue
            }

            if reloadContentBlockers {
                let reloadResult = await ContentBlockerService.reloadWithRetry(
                    identifier: target.bundleIdentifier,
                    groupIdentifier: groupIdentifier,
                    targetRulesFilename: target.rulesFilename
                )
                if !reloadResult.success {
                    failedTargets.append(target.displayName)
                    uncleared.insert(target.bundleIdentifier)
                }
            }
        }

        // Only a blocker whose inert output was written and reloaded is recorded as zero. A blocker
        // that failed keeps its stored count, since Safari may still hold its previous rules. Staged
        // outputs (no reload) leave the counts alone.
        if reloadContentBlockers {
            let dataManager = await getDataManager()
            if !(await Self.recordClearedRuleCounts(targets: targets, keepingStored: uncleared, dataManager: dataManager)) {
                appendSharedLog("Failed to record cleared rule counts while paused")
            }
        }

        if failedTargets.isEmpty {
            return true
        }

        appendSharedLog(
            "Failed to clear paused blocker outputs for: \(failedTargets.prefix(3).joined(separator: ", "))"
        )
        return false
    }

    /// Re-publishes the engine and reloads every blocker. `force` reloads even a blocker Safari
    /// already holds, which only a repair needs. Otherwise the reload marker decides.
    private func reloadExistingContentBlockers(
        policy: AutoUpdateExecutionPolicy,
        force: Bool
    ) async throws {
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        var advancedRulesSnippets: [String] = []

        let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value)

        for target in targets {
            if let containerURL,
               let adv = ContentBlockerIncrementalCache.loadCachedAdvancedRules(
                   targetRulesFilename: target.rulesFilename, groupIdentifier: "", containerURL: containerURL
               ),
               !adv.isEmpty {
                advancedRulesSnippets.append(adv)
            }
        }
        // Engine before reloads, as in rebuildAndReload.
        try publishAdvancedEngine(
            advancedRulesSnippets: advancedRulesSnippets,
            policy: policy,
            failureLogPrefix: "Advanced engine publish failed while reusing existing outputs"
        )

        let counts = await MainActor.run { ProtobufDataManager.shared.ruleCountsByCategory.mapValues { Int($0) } }
        let reloadResults = try await reloadTargets(targets, ruleCounts: counts, policy: policy, force: force)
        let failures = targets.compactMap { target in
            reloadResults[target.bundleIdentifier].flatMap { Self.reloadFailure(target, $0) }
        }
        if !failures.isEmpty {
            appendSharedLog("Reload failures while reusing existing outputs: \(failures.joined(separator: ", "))")
            throw AutoUpdateError.contentBlockerReloadFailed(failures: failures)
        }
    }

    /// Commits the Safari counts of a rebuild whose blocker outputs Safari has loaded. Writes
    /// nothing unless every blocker has an outcome. Blockers in `keepingStored` failed to reload,
    /// so they keep their stored count and flag instead of claiming the un-reloaded count.
    /// Returns `false` when the commit was not confirmed (see `updateAppliedRuleCounts`).
    @discardableResult
    public static func recordRebuiltRuleCounts(
        targets: [ContentBlockerTargetInfo],
        outcomes: [String: ContentBlockerService.ContentBlockerTargetOutcome],
        keepingStored: Set<String> = [],
        dataManager: ProtobufDataManager
    ) async -> Bool {
        let counts = outcomes.mapValues(\.safariRulesCount)
        guard targets.allSatisfy({ counts[$0.bundleIdentifier] != nil }) else { return false }
        let approaching = Set(counts.filter { $0.value >= ContentBlockerService.approachingRuleLimitThreshold }.keys)
        return await dataManager.updateAppliedRuleCounts(
            countsByBundleIdentifier: counts,
            approachingIdentifiers: approaching,
            targets: targets,
            keepingStored: keepingStored
        )
    }

    /// Commits zero counts for every blocker that Safari holds only inert placeholder rules for, as
    /// after a pause or an empty selection. Blockers in `keepingStored` were not cleared, so they keep
    /// their stored count and flag instead of a zero claim.
    @discardableResult
    public static func recordClearedRuleCounts(
        targets: [ContentBlockerTargetInfo],
        keepingStored: Set<String> = [],
        dataManager: ProtobufDataManager
    ) async -> Bool {
        await dataManager.updateAppliedRuleCounts(
            countsByBundleIdentifier: [:], approachingIdentifiers: [], targets: targets, keepingStored: keepingStored
        )
    }

    /// "wBlock 1 (reason)" for a failed reload, nil for a successful one.
    private static func reloadFailure(
        _ target: ContentBlockerTargetInfo, _ reload: ContentBlockerService.ReloadAttemptResult
    ) -> String? {
        reload.success ? nil : "\(target.displayName) (\(reload.failureReason ?? "no reason given"))"
    }

    /// Reloads each blocker in order, reporting progress. Work still follows the
    /// last reload, so it reports `.saving` rather than letting the sheet read as done.
    /// Unless `force`, a blocker whose reload marker shows Safari already has its
    /// rules is skipped, as in the app's apply.
    private func reloadTargets(
        _ targets: [ContentBlockerTargetInfo],
        ruleCounts: [String: Int],
        policy: AutoUpdateExecutionPolicy,
        force: Bool
    ) async throws -> [String: ContentBlockerService.ReloadAttemptResult] {
        var results: [String: ContentBlockerService.ReloadAttemptResult] = [:]
        await reportRunProgress(.reloading(done: 0, total: targets.count))
        for target in ContentBlockerReloadPolicy.orderedTargets(targets, ruleCounts: ruleCounts) {
            try Task.checkCancellation()
            try checkBudget(
                policy, phase: AutoUpdateBudgetPhase.reloadRetry,
                requiredTime: ContentBlockerReloadPolicy.needsRecovery(
                    identifier: target.bundleIdentifier, groupIdentifier: GroupIdentifier.shared.value
                ) ? max(policy.minimumTimeForReloadRetry, ContentBlockerReloadPolicy.recoveryTimeout)
                  : policy.minimumTimeForReloadRetry
            )
            results[target.bundleIdentifier] = force
                ? await ContentBlockerService.reloadWithRetry(
                    identifier: target.bundleIdentifier, maxRetries: 6,
                    groupIdentifier: GroupIdentifier.shared.value, targetRulesFilename: target.rulesFilename
                )
                : await ContentBlockerService.reloadIfNeeded(
                    identifier: target.bundleIdentifier, targetRulesFilename: target.rulesFilename,
                    groupIdentifier: GroupIdentifier.shared.value, maxRetries: 6
                )
            await reportRunProgress(.reloading(done: results.count, total: targets.count))
        }
        await reportRunProgress(.saving)
        return results
    }

    public struct TargetCompilationRequest: Sendable {
        public let target: ContentBlockerTargetInfo
        public let filters: [FilterList]
        public let allTargets: [ContentBlockerTargetInfo]
        public let disabledSites: [String]
        public let orderedFilters: [FilterList]
        public let extraRulesText: String?
        public let deadline: Date?
        public let minimumTime: TimeInterval
        public let isCancelled: @Sendable () -> Bool

        public init(
            target: ContentBlockerTargetInfo,
            filters: [FilterList],
            allTargets: [ContentBlockerTargetInfo],
            disabledSites: [String],
            orderedFilters: [FilterList],
            extraRulesText: String?,
            deadline: Date?,
            minimumTime: TimeInterval,
            isCancelled: @escaping @Sendable () -> Bool
        ) {
            self.target = target
            self.filters = filters
            self.allTargets = allTargets
            self.disabledSites = disabledSites
            self.orderedFilters = orderedFilters
            self.extraRulesText = extraRulesText
            self.deadline = deadline
            self.minimumTime = minimumTime
            self.isCancelled = isCancelled
        }
    }

    public struct TargetCompilationResult: Sendable {
        public let target: ContentBlockerTargetInfo
        public let outcome: ContentBlockerService.ContentBlockerTargetOutcome?
        public let failureDescription: String?
        public let sizeLimitError: ContentBlockerService.ContentBlockerSizeLimitError?
        public let budgetExpired: Int?
        public let durationMs: Int
    }

    /// Compiles independent targets with bounded concurrency and serial result
    /// delivery. `interactive` marks a foreground Apply the user is waiting on.
    public nonisolated static func compileTargets(
        _ requests: [TargetCompilationRequest],
        interactive: Bool = false,
        onResult: ((TargetCompilationResult) async -> Void)? = nil
    ) async -> [TargetCompilationResult] {
        var results: [TargetCompilationResult] = []
        let scope = CompilationScope()
        let earliestDeadline = requests.compactMap { req -> Date? in
            req.deadline.map { $0.addingTimeInterval(-req.minimumTime) }
        }.min()
        let watcher = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                if let earliestDeadline, Date() >= earliestDeadline {
                    scope.cancel()
                    return
                }
                if requests.contains(where: { $0.isCancelled() }) {
                    scope.cancel()
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { watcher.cancel() }
        await withTaskCancellationHandler {
            await CompilationScope.$current.withValue(scope) {
                await boundedConcurrentForEach(requests, maxConcurrent: CompilationScope.targetCapacity(interactive: interactive), operation: { request in
                    let started = Date()
                    func result(
                        outcome: ContentBlockerService.ContentBlockerTargetOutcome? = nil,
                        failureDescription: String? = nil,
                        sizeLimitError: ContentBlockerService.ContentBlockerSizeLimitError? = nil,
                        budgetExpired: Int? = nil
                    ) -> TargetCompilationResult {
                        TargetCompilationResult(
                            target: request.target, outcome: outcome,
                            failureDescription: failureDescription, sizeLimitError: sizeLimitError, budgetExpired: budgetExpired,
                            durationMs: Int(Date().timeIntervalSince(started) * 1000)
                        )
                    }
                    if let deadline = request.deadline, deadline.timeIntervalSinceNow < request.minimumTime {
                        return result(budgetExpired: max(0, Int(deadline.timeIntervalSinceNow.rounded(.down))))
                    }
                    if request.isCancelled() || Task.isCancelled { return result() }
                    do {
                        let outcome = try ContentBlockerService.compileTargetRules(
                            filters: request.filters,
                            orderedSelectedFilters: request.orderedFilters,
                            targetInfo: request.target,
                            allTargets: request.allTargets,
                            disabledSites: request.disabledSites,
                            extraRulesText: request.extraRulesText,
                            groupIdentifier: GroupIdentifier.shared.value,
                            isCancelled: { request.isCancelled() || Task.isCancelled }
                        )
                        // A conversion frees tens of megabytes in small allocations that
                        // malloc keeps dirty; hand the empty pages back before the next.
                        malloc_zone_pressure_relief(nil, 0)
                        return result(outcome: outcome)
                    } catch is CancellationError {
                        if let deadline = request.deadline, deadline.timeIntervalSinceNow < request.minimumTime {
                            return result(budgetExpired: max(0, Int(deadline.timeIntervalSinceNow.rounded(.down))))
                        }
                        return result()
                    } catch {
                        return result(
                            failureDescription: LogErrorDescriber.describe(error),
                            sizeLimitError: error as? ContentBlockerService.ContentBlockerSizeLimitError
                        )
                    }
                }, onResult: { result in
                    results.append(result)
                    await onResult?(result)
                })
            }
        } onCancel: {
            scope.cancel()
        }
        return results
    }

    // MARK: - Single blocker (background)

    /// The one blocker a background run without a full rebuild compiles, with the scope its scan ran in.
    private struct SoleBlocker {
        let target: ContentBlockerTargetInfo
        let scope: CompilationScope
    }

    /// Above this many rules a blocker is too heavy to compile in the background unless it is not the widest.
    private static let soleBlockerRuleCeiling = 120_000

    /// The one blocker a background run can bring up to date, or nil when the run must defer:
    /// several blockers changed, the selection exceeds a limit, the blocker is the widest and
    /// too large, its cost is unmeasured, or the time left does not cover it.
    private func soleBlockerForBackgroundRun(
        selectedFilters: [FilterList],
        policy: AutoUpdateExecutionPolicy
    ) async -> SoleBlocker? {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value
        ) else { return nil }
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        let disabledSites = await getDisabledSites()
        let zapper = await zapperRulesForCompilation()
        let scope = CompilationScope()
        let scan = try? CompilationScope.$current.withValue(scope) {
            try ContentBlockerService.targetRebuildScan(
                orderedSelectedFilters: selectedFilters, allTargets: targets, disabledSites: disabledSites,
                extraRulesText: { $0.slot == 5 ? zapper : nil },
                groupIdentifier: GroupIdentifier.shared.value, containerURL: containerURL
            )
        }
        guard let scan, scan.fitsLimits, scan.dirtyIndices.count == 1, let index = scan.dirtyIndices.first,
              let rules = scan.savedRuleCounts[index]
        else { return nil }
        let widest = scan.savedRuleCounts.indices.max { (scan.savedRuleCounts[$0] ?? -1) < (scan.savedRuleCounts[$1] ?? -1) }
        if widest == index && rules >= Self.soleBlockerRuleCeiling { return nil }
        let target = targets[index]
        guard let expected = BlockerRebuildCost.expected(for: target.bundleIdentifier),
              let deadline = policy.deadline,
              deadline.timeIntervalSinceNow >= max(expected * 1.5, 4.0)
        else { return nil }
        return SoleBlocker(target: target, scope: scope)
    }

    /// Compiles and reloads one blocker, and publishes the advanced engine from every blocker's
    /// output. Returns the lists that feed the blocker, so the caller can tell whether the
    /// pending downloads are all covered.
    private func rebuildSoleBlocker(
        _ blocker: SoleBlocker,
        selectedFilters: [FilterList],
        policy: AutoUpdateExecutionPolicy
    ) async throws -> Set<String> {
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        let disabledSites = await getDisabledSites()
        let dataManager = await getDataManager()
        let zapper = await zapperRulesForCompilation()
        let distribution = ContentBlockerMappingService.plan(selectedFilters: selectedFilters, across: targets)
        let ordered = ContentBlockerMappingService.orderedForCompilation(selectedFilters)
        let target = blocker.target
        let compileStarted = Date()
        let outcome = try CompilationScope.$current.withValue(blocker.scope) {
            try ContentBlockerService.compileTargetRules(
                filters: distribution.filtersByTarget[target] ?? [],
                orderedSelectedFilters: ordered, targetInfo: target, allTargets: targets,
                disabledSites: disabledSites, extraRulesText: target.slot == 5 ? zapper : nil,
                groupIdentifier: GroupIdentifier.shared.value,
                isCancelled: { Task.isCancelled }
            )
        }
        malloc_zone_pressure_relief(nil, 0)
        let compileSeconds = Date().timeIntervalSince(compileStarted)
        if outcome.truncatedRuleCount > 0 {
            throw Self.truncationError(target, dropped: outcome.truncatedRuleCount)
        }

        var snippets: [String] = []
        for other in targets {
            let text = other == target
                ? outcome.advancedRulesText
                : ContentBlockerIncrementalCache.loadCachedAdvancedRules(
                    targetRulesFilename: other.rulesFilename, groupIdentifier: GroupIdentifier.shared.value)
            if let snippet = text?.trimmingCharacters(in: .whitespacesAndNewlines), !snippet.isEmpty {
                snippets.append(snippet)
            }
        }
        try publishAdvancedEngine(
            advancedRulesSnippets: snippets, policy: policy,
            failureLogPrefix: "Advanced engine publish failed after rebuilding a content blocker"
        )

        let reloads = try await reloadTargets(
            [target], ruleCounts: [target.bundleIdentifier: outcome.safariRulesCount], policy: policy, force: false
        )
        let reload = reloads[target.bundleIdentifier]
        guard reload?.success == true else {
            let failure = reload.flatMap { Self.reloadFailure(target, $0) } ?? "\(target.displayName) (no reload result)"
            appendSharedLog("Rebuild reload failures: \(failure)")
            throw AutoUpdateError.contentBlockerReloadFailed(failures: [failure])
        }
        if !outcome.reusedCachedBase, let reload {
            BlockerRebuildCost.record(seconds: compileSeconds + Double(reload.durationMs) / 1000, for: target.bundleIdentifier)
        }
        let recorded = await Self.recordRebuiltRuleCounts(
            targets: [target], outcomes: [target.bundleIdentifier: outcome], dataManager: dataManager
        )
        if !recorded { appendSharedLog("Failed to record rule counts for rebuilt blocker output") }
        appendSharedLog("Rebuilt \(target.displayName) alone in the background: \(outcome.safariRulesCount) rules, compile \(formatDurationMs(Int(compileSeconds * 1000))), reload \(formatDurationMs(reload?.durationMs ?? 0)).")
        return Set(distribution.filtersByTarget[target]?.map { $0.id.uuidString } ?? [])
    }

    /// The zapper rules the zapper blocker compiles. Nil while the zapper is paused.
    private func zapperRulesForCompilation() async -> String? {
        await MainActor.run {
            BlockingPauseStore.isPaused(.elementZapper)
                ? nil
                : ZapperContentBlockerRuleGenerator.generatedRulesText(
                    from: ProtobufDataManager.shared.getActiveZapperRulesByHost()
                )
        }
    }

    private static func truncationError(_ target: ContentBlockerTargetInfo, dropped: Int) -> ContentBlockerLimitError {
        ContentBlockerLimitError(message: String.localizedStringWithFormat(
            NSLocalizedString("%@ dropped %d rules at Safari's per-extension limit.", comment: "Truncated Safari rule count"),
            target.displayName, dropped))
    }

    // MARK: - Conversion & Reload
    private func rebuildAndReload(
        selectedFilters: [FilterList],
        policy: AutoUpdateExecutionPolicy,
        reloadContentBlockers: Bool
    ) async throws -> RebuildAndReloadSummary {
        try Task.checkCancellation()
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) != nil else {
            throw AutoUpdateError.sharedContainerUnavailable
        }
        let disabledSites = await getDisabledSites()
        let dataManager = await getDataManager()
        let blockedCount = await MainActor.run { dataManager.isBlockedRequestCountEnabled }
        do {
            let summary = try RemoveParamDNRRuleGenerator.saveRules(for: selectedFilters, disabledSites: disabledSites, blockedCount: blockedCount, groupIdentifier: GroupIdentifier.shared.value)
            appendSharedLog("Prepared removeparam DNR rules: generated=\(summary.generatedRules) source=\(summary.removeParamRules) exceptions=\(summary.exceptionRules) skipped=\(summary.skippedRules) truncated=\(summary.truncatedRules)")
        } catch { appendSharedLog("Failed to prepare removeparam DNR rules: \(error.localizedDescription)") }
        let ordered = ContentBlockerMappingService.orderedForCompilation(selectedFilters)
        let byTarget = ContentBlockerMappingService.distribute(selectedFilters: selectedFilters, across: targets)
        let zapper = await zapperRulesForCompilation()
        let requests = targets.map { target in
            TargetCompilationRequest(
                target: target,
                filters: byTarget[target] ?? [],
                allTargets: targets,
                disabledSites: disabledSites,
                orderedFilters: ordered,
                extraRulesText: target.slot == 5 ? zapper : nil,
                deadline: policy.isBackground ? policy.deadline : nil,
                minimumTime: policy.minimumTimeForConversionTarget,
                isCancelled: { Task.isCancelled }
            )
        }
        var convertedCount = 0
        await reportRunProgress(.converting(done: 0, total: requests.count))
        let compiled = await Self.compileTargets(requests) { _ in
            convertedCount += 1
            await self.reportRunProgress(.converting(done: convertedCount, total: requests.count))
        }
        let results = Dictionary(uniqueKeysWithValues: compiled.map { ($0.target.bundleIdentifier, $0) })

        for target in targets {
            guard let result = results[target.bundleIdentifier] else { throw CancellationError() }
            if let remaining = result.budgetExpired {
                throw AutoUpdateError.backgroundBudgetExpired(phase: AutoUpdateBudgetPhase.conversionTarget, remainingSeconds: remaining)
            }
            if let description = result.failureDescription {
                if result.sizeLimitError != nil { throw ContentBlockerLimitError(message: description) }
                throw NSError(domain: "SharedAutoUpdateManager.Conversion", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
            }
            guard result.outcome != nil else { throw CancellationError() }
        }

        for target in targets {
            guard let conversion = results[target.bundleIdentifier]?.outcome else { throw CancellationError() }
            if conversion.truncatedRuleCount > 0 {
                throw Self.truncationError(target, dropped: conversion.truncatedRuleCount)
            }
        }
        // The per-page engine goes first, as in the app's apply: a Scripts
        // extension that sees the new native rules then finds the matching engine.
        var advanced: [String] = []
        for target in targets {
            guard let conversion = results[target.bundleIdentifier]?.outcome else { throw CancellationError() }
            // A compile saves the advanced rules it returns, and a reuse returns the saved ones,
            // so the outcome is what the cache holds; reading the cache again only cost time.
            if let snippet = conversion.advancedRulesText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !snippet.isEmpty {
                advanced.append(snippet)
            }
        }
        try publishAdvancedEngine(advancedRulesSnippets: advanced, policy: policy, failureLogPrefix: "Advanced engine publish failed after rebuilding content blockers")
        var reloadResults: [String: ContentBlockerService.ReloadAttemptResult] = [:]
        if reloadContentBlockers {
            let counts = results.mapValues { $0.outcome?.safariRulesCount ?? 0 }
            reloadResults = try await reloadTargets(targets, ruleCounts: counts, policy: policy, force: false)
        }
        // Counts describe what Safari has loaded: targets whose reload failed keep their
        // previously stored count instead of overwriting it with un-reloaded output.
        if reloadContentBlockers {
            try Task.checkCancellation()
            let failedTargetIDs = Set(targets.compactMap { target -> String? in
                guard let reload = reloadResults[target.bundleIdentifier] else { return target.bundleIdentifier }
                return reload.success ? nil : target.bundleIdentifier
            })
            let recorded = selectedFilters.isEmpty
                ? await Self.recordClearedRuleCounts(targets: targets, keepingStored: failedTargetIDs, dataManager: dataManager)
                : await Self.recordRebuiltRuleCounts(
                    targets: targets,
                    outcomes: results.compactMapValues(\.outcome),
                    keepingStored: failedTargetIDs,
                    dataManager: dataManager
                )
            if !recorded { appendSharedLog("Failed to record rule counts for rebuilt blocker outputs") }
        }
        var metrics: [RebuildTargetMetrics] = []
        var appliedSourceRuleCountsByFilterID: [UUID: Int] = [:]
        var failures: [String] = []
        for target in targets {
            try Task.checkCancellation()
            guard let result = results[target.bundleIdentifier],
                  let conversion = result.outcome else {
                throw CancellationError()
            }

            var reloadMs = 0
            var reloadAttempts = 0
            if let reload = reloadResults[target.bundleIdentifier] {
                reloadMs = reload.durationMs
                reloadAttempts = reload.attempts
                if let failure = Self.reloadFailure(target, reload) { failures.append(failure) }
                if reload.success && !conversion.reusedCachedBase {
                    BlockerRebuildCost.record(
                        seconds: Double(result.durationMs + reload.durationMs) / 1000, for: target.bundleIdentifier)
                }
            }
            for (filterID, count) in conversion.admittedSourceRuleCountsByFilterID {
                appliedSourceRuleCountsByFilterID[filterID, default: 0] += count
            }
            metrics.append(
                RebuildTargetMetrics(
                    targetName: target.displayName,
                    cacheHit: conversion.reusedCachedBase,
                    inputWriteMs: 0,
                    inputBytes: 0,
                    conversionMs: result.durationMs,
                    reloadMs: reloadMs,
                    reloadAttempts: reloadAttempts,
                    safariRules: conversion.safariRulesCount
                )
            )
        }
        if !failures.isEmpty {
            appendSharedLog("Rebuild reload failures: \(failures.joined(separator: ", "))")
            throw AutoUpdateError.contentBlockerReloadFailed(failures: failures)
        }
        let hits = metrics.filter(\.cacheHit).count
        let writes = metrics.reduce(0) { $0 + $1.inputWriteMs }
        let bytes = metrics.reduce(Int64(0)) { $0 + $1.inputBytes }
        let conversions = metrics.reduce(0) { $0 + $1.conversionMs }
        let reloads = metrics.reduce(0) { $0 + $1.reloadMs }
        let attempts = metrics.reduce(0) { $0 + $1.reloadAttempts }
        let safari = metrics.reduce(0) { $0 + $1.safariRules }
        let slowWrite = metrics.filter { $0.inputWriteMs > 0 }.max(by: { $0.inputWriteMs < $1.inputWriteMs }).map { "\($0.targetName)@\(formatDurationMs($0.inputWriteMs))" } ?? "n/a"
        let slow = metrics.max(by: { ($0.conversionMs + $0.reloadMs) < ($1.conversionMs + $1.reloadMs) }).map { "\($0.targetName)@\(formatDurationMs($0.conversionMs + $0.reloadMs))" } ?? "n/a"
        return RebuildAndReloadSummary(
            targetCount: metrics.count,
            cacheHits: hits,
            cacheMisses: max(0, metrics.count - hits),
            safariRulesTotal: safari,
            inputWriteDurationMs: writes,
            inputBytesTotal: bytes,
            conversionDurationMs: conversions,
            reloadDurationMs: reloads,
            totalReloadAttempts: attempts,
            slowestWriteTarget: slowWrite,
            slowestTarget: slow,
            admittedSourceRuleCountsByFilterID: appliedSourceRuleCountsByFilterID
        )
    }

    // MARK: - Helpers
    private func countRulesInData(data: Data) -> Int {
        guard !data.isEmpty else { return 0 }

        return data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            var count = 0
            var firstNonWhitespace: UInt8?
            var skipLF = false

            @inline(__always)
            func finishLine() {
                guard let first = firstNonWhitespace else { return }
                if first != UInt8(ascii: "!") && first != UInt8(ascii: "[") && first != UInt8(ascii: "#") {
                    count += 1
                }
                firstNonWhitespace = nil
            }

            for byte in bytes {
                if skipLF {
                    skipLF = false
                    if byte == UInt8(ascii: "\n") {
                        continue
                    }
                }

                if byte == UInt8(ascii: "\n") {
                    finishLine()
                    continue
                }

                if byte == UInt8(ascii: "\r") {
                    finishLine()
                    skipLF = true
                    continue
                }

                if firstNonWhitespace == nil {
                    // Trim leading ASCII whitespace (space/tab + vertical tab/form feed).
                    if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == 0x0B || byte == 0x0C {
                        continue
                    }
                    firstNonWhitespace = byte
                }
            }

            // Account for the last line when the file doesn't end with a newline.
            finishLine()
            return count
        }
    }


    private func formatDurationMs(_ ms: Int) -> String {
        if ms < 1000 {
            return "\(ms)ms"
        }
        return String(format: "%.2fs", Double(ms) / 1000.0)
    }

    private func formatDurationSeconds(_ seconds: Int) -> String {
        if seconds < 60 {
            return "\(seconds)s"
        }
        if seconds < 3600 {
            return String(format: "%.1fm", Double(seconds) / 60.0)
        }
        return String(format: "%.1fh", Double(seconds) / 3600.0)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }
        if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }


    // MARK: - Shared Log (File-Based for Extensions)
    private func appendSharedLog(_ line: String) {
        SharedLogFile.append(line, to: sharedAutoUpdateLogFilename)
    }

    public func recordOperation(_ operation: String, fields: [String: String] = [:]) {
        appendTelemetry("operation", fields: fields.merging(["operation": operation]) { _, new in new })
    }

    private func appendTelemetry(_ event: String, fields: [String: String]) {
        let merged = fields.merging(["event": event]) { current, _ in current }
        let payload = merged
            .map { key, value in
                let normalized = value.replacingOccurrences(of: " ", with: "_")
                return "\(key)=\(normalized)"
            }
            .sorted()
            .joined(separator: " ")
        appendSharedLog("telemetry \(payload)")
    }

    private func appendSkipTelemetry(trigger: String, reason: String, extra: [String: String] = [:]) {
        var fields = extra
        fields["trigger"] = trigger
        fields["reason"] = reason
        appendTelemetry("run_skip", fields: fields)
    }

    // Removed runtime heuristic; compile-time selection is sufficient.
}
