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

public enum UpgradeStateStore {
    public enum StartupPendingAction: String, Equatable, Sendable {
        case none, rebuild, keepPending, scheduleBasicAutoApply
    }

    public static func startupPendingAction(
        hasCompletedOnboarding: Bool, needsRebuild: Bool, hasPersistedPendingChanges: Bool, isAdvancedMode: Bool, isHeadless: Bool
    ) -> StartupPendingAction {
        guard hasCompletedOnboarding else { return .none }
        if needsRebuild { return .rebuild }
        guard hasPersistedPendingChanges else { return .none }
        return (!isAdvancedMode && !isHeadless) ? .scheduleBasicAutoApply : .keepPending
    }

    public struct State: Codable, Equatable, Sendable {
        public var upgradeNoticeSeen: Bool?
        public var lastAppliedUpgradeSignature: String?
        public var lastFailedUpgradeSignature: String?
        public var adGuardHandoverPending: [String]?
        public var completedMigrations: [String: Bool] = [:]
        public var unappliedFilterChangesToken: String?

        public init(
            upgradeNoticeSeen: Bool? = nil, lastAppliedUpgradeSignature: String? = nil,
            lastFailedUpgradeSignature: String? = nil, adGuardHandoverPending: [String]? = nil,
            completedMigrations: [String: Bool] = [:], unappliedFilterChangesToken: String? = nil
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
    nonisolated(unsafe) private static var cachedStates: [String: (stamp: FileStamp?, state: State?)] = [:]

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

    private static func withStoreLock<T>(url: URL, _ body: () -> T) -> T? {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try? FileLock.withLock(at: url.appendingPathExtension("lock"), timeout: fileLockTimeout, body)
    }

    private static func loadUnlocked(from url: URL) -> LoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .ioError }
        guard let state = try? JSONDecoder().decode(State.self, from: data) else { return .corrupt }
        return .loaded(state)
    }

    private static func loadCachedState(from url: URL) -> State? {
        let path = url.path
        lock.lock()
        let currentStamp = FileStamp.capture(at: url)
        if let entry = cachedStates[path], entry.stamp == currentStamp {
            lock.unlock()
            return entry.state
        }
        lock.unlock()

        guard let currentStamp else {
            lock.lock(); cachedStates[path] = (nil, nil); lock.unlock()
            return nil
        }
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return nil }
        if FileStamp.capture(at: url) == currentStamp {
            lock.lock(); cachedStates[path] = (currentStamp, state); lock.unlock()
        }
        return state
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
            cachedStates[url.path] = (FileStamp.capture(at: url), state)
            return true
        } catch { return false }
    }

    private static func read<T>(
        storeURL: URL?, legacyDefaults: UserDefaults?, legacyKey: String,
        get: (State) -> T?, set: (inout State, T) -> Void, readLegacy: (UserDefaults, String) -> T?
    ) -> T? {
        let url = storeURL ?? defaultStoreURL()
        if let cached = loadCachedState(from: url), let value = get(cached) { return value }
        let defaults = legacyDefaults ?? (storeURL == nil ? defaultLegacyDefaults() : nil)
        guard let defaults, readLegacy(defaults, legacyKey) != nil else { return nil }
        if let result = withStoreLock(url: url, { () -> T? in
            let loaded = loadUnlocked(from: url)
            if case .loaded(let state) = loaded {
                cachedStates[url.path] = (FileStamp.capture(at: url), state)
                if let value = get(state) { return value }
            }
            guard let legacy = readLegacy(defaults, legacyKey) else { return nil }
            if case .ioError = loaded { return legacy }
            if case .corrupt = loaded { quarantineCorruptFile(at: url) }
            var state = { if case .loaded(let s) = loaded { return s } else { return State() } }()
            set(&state, legacy)
            if saveUnlocked(state, to: url) { defaults.removeObject(forKey: legacyKey) }
            return legacy
        }) {
            return result
        }
        return readLegacy(defaults, legacyKey)
    }

    private static func write(storeURL: URL?, legacyKey: String? = nil, clearLegacyAlways: Bool = false, mutate: (inout State) -> Bool) {
        let url = storeURL ?? defaultStoreURL()
        _ = withStoreLock(url: url) {
            let loaded = loadUnlocked(from: url)
            if case .ioError = loaded { return }
            if case .corrupt = loaded { quarantineCorruptFile(at: url) }
            var state = { if case .loaded(let s) = loaded { return s } else { return State() } }()
            let didMutate = mutate(&state)
            let shouldClearLegacy = didMutate ? saveUnlocked(state, to: url) : clearLegacyAlways
            if shouldClearLegacy, storeURL == nil, let legacyKey {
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

    public static func adGuardHandoverPending(legacyKey: String, storeURL: URL? = nil, legacyDefaults: UserDefaults? = nil) -> Set<UUID>? {
        read(storeURL: storeURL, legacyDefaults: legacyDefaults, legacyKey: legacyKey,
             get: \.adGuardHandoverPending, set: { $0.adGuardHandoverPending = $1 },
             readLegacy: { $0.stringArray(forKey: $1) }).map { Set($0.compactMap(UUID.init)) }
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
             get: { $0.completedMigrations[key] == true ? true : nil }, set: { $0.completedMigrations[key] = $1 },
             readLegacy: { $0.bool(forKey: $1) ? true : nil }) ?? false
    }

    public static func markMigrationCompleted(_ key: String, storeURL: URL? = nil) {
        write(storeURL: storeURL, legacyKey: key) {
            guard $0.completedMigrations[key] != true else { return false }
            $0.completedMigrations[key] = true; return true
        }
    }

    public static func unappliedFilterChangesToken(storeURL: URL? = nil) -> String? {
        loadCachedState(from: storeURL ?? defaultStoreURL())?.unappliedFilterChangesToken
    }

    public static func hasUnappliedFilterChanges(storeURL: URL? = nil) -> Bool {
        unappliedFilterChangesToken(storeURL: storeURL) != nil
    }

    @discardableResult
    public static func markUnappliedFilterChanges(token: String = UUID().uuidString, storeURL: URL? = nil) -> String {
        write(storeURL: storeURL) {
            guard $0.unappliedFilterChangesToken != token else { return false }
            $0.unappliedFilterChangesToken = token; return true
        }
        return token
    }

    public static func clearUnappliedFilterChanges(storeURL: URL? = nil) {
        write(storeURL: storeURL) {
            guard $0.unappliedFilterChangesToken != nil else { return false }
            $0.unappliedFilterChangesToken = nil; return true
        }
    }

    public static func clearUnappliedFilterChanges(ifMatching token: String, storeURL: URL? = nil) {
        write(storeURL: storeURL) {
            guard $0.unappliedFilterChangesToken == token else { return false }
            $0.unappliedFilterChangesToken = nil; return true
        }
    }

    public static func reset(storeURL: URL? = nil) {
        let url = storeURL ?? defaultStoreURL()
        _ = withStoreLock(url: url) {
            try? FileManager.default.removeItem(at: url)
            cachedStates.removeValue(forKey: url.path)
        }
    }
}
#if canImport(UIKit)
import UIKit
#endif

public struct ContentBlockerLimitError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

private enum BlockerRebuildCost {
    private static var defaults: UserDefaults? { UserDefaults(suiteName: GroupIdentifier.shared.value) }
    private static func key(_ bundleIdentifier: String) -> String { "rebuildCostSeconds.\(bundleIdentifier)" }
    static func expected(for bundleIdentifier: String) -> TimeInterval? { defaults?.object(forKey: key(bundleIdentifier)) as? TimeInterval }
    static func record(seconds: TimeInterval, for bundleIdentifier: String) {
        guard let defaults else { return }
        defaults.set(expected(for: bundleIdentifier).map { $0 * 0.7 + seconds * 0.3 } ?? seconds, forKey: key(bundleIdentifier))
    }
}

public actor SharedAutoUpdateManager {
    public static let shared = SharedAutoUpdateManager()

    public struct AutoUpdateStatus {
        public let scheduledAt: Date?
        public let remaining: TimeInterval?
        public let intervalHours: Double
        public let lastCheckTime: Date?
        public let lastSuccessful: Date?
        public let isRunning: Bool
        public let isOverdue: Bool

        public init(scheduledAt: Date?, remaining: TimeInterval?, intervalHours: Double, lastCheckTime: Date?, lastSuccessful: Date?, isRunning: Bool, isOverdue: Bool) {
            self.scheduledAt = scheduledAt; self.remaining = remaining; self.intervalHours = intervalHours
            self.lastCheckTime = lastCheckTime; self.lastSuccessful = lastSuccessful
            self.isRunning = isRunning; self.isOverdue = isOverdue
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
            trigger: String, isBackground: Bool = false, deadline: Date? = nil,
            minimumTimeForNetwork: TimeInterval = 0, minimumTimeForConversionTarget: TimeInterval = 0,
            minimumTimeForReloadRetry: TimeInterval = 0, minimumTimeForAdvancedEngine: TimeInterval = 0,
            minimumTimeForUserScripts: TimeInterval = 0, minimumTimeForFinalSave: TimeInterval = 0,
            allowsFullRebuild: Bool = true
        ) {
            self.trigger = trigger; self.isBackground = isBackground; self.deadline = deadline
            self.minimumTimeForNetwork = minimumTimeForNetwork; self.minimumTimeForConversionTarget = minimumTimeForConversionTarget
            self.minimumTimeForReloadRetry = minimumTimeForReloadRetry; self.minimumTimeForAdvancedEngine = minimumTimeForAdvancedEngine
            self.minimumTimeForUserScripts = minimumTimeForUserScripts; self.minimumTimeForFinalSave = minimumTimeForFinalSave
            self.allowsFullRebuild = allowsFullRebuild
        }

        public static func foreground(trigger: String) -> Self { Self(trigger: trigger) }

        public static func background(trigger: String, deadline: Date?, allowsFullRebuild: Bool) -> Self {
            Self(
                trigger: trigger, isBackground: true, deadline: deadline,
                minimumTimeForNetwork: 15, minimumTimeForConversionTarget: 12, minimumTimeForReloadRetry: 8,
                minimumTimeForAdvancedEngine: 10, minimumTimeForUserScripts: 8, minimumTimeForFinalSave: 3,
                allowsFullRebuild: allowsFullRebuild
            )
        }
    }

    public enum AutoUpdateCompletionResult: Sendable, Equatable {
        case appliedUpdates, stagedUpdates, noFilterUpdates, noSelectedFilters
    }

    public struct AutoUpdateCompletion: Sendable, Equatable {
        public let result: AutoUpdateCompletionResult
        public let checkedFilters: Int
        public let updatedFilters: Int
        public let failedFilters: Int
        public let updatedScripts: Int
        public let failedScripts: Int

        public init(
            result: AutoUpdateCompletionResult, checkedFilters: Int, updatedFilters: Int,
            failedFilters: Int = 0, updatedScripts: Int, failedScripts: Int
        ) {
            self.result = result; self.checkedFilters = checkedFilters; self.updatedFilters = updatedFilters
            self.failedFilters = failedFilters; self.updatedScripts = updatedScripts; self.failedScripts = failedScripts
        }
    }

    public enum AutoUpdateRunOutcome: Sendable, Equatable {
        case completed(AutoUpdateCompletion), skipped(reason: String), cancelled
        case deferred(phase: String), failed(message: String), overLimit(message: String)

        public var isSuccessfulForBackgroundTask: Bool {
            switch self {
            case .completed, .skipped, .deferred: return true
            case .cancelled, .failed, .overLimit: return false
            }
        }
    }

    private var cachedStatus: AutoUpdateStatus?
    private var lastStatusCheck: Date?
    private let statusCacheTTL: TimeInterval = 5.0
    private var runInProgress = false
    private var joinedRuns: [CheckedContinuation<AutoUpdateRunOutcome, Never>] = []
    private var foregroundGate = ForegroundRunGate()

    public func beginForegroundWork() async {
        while await withCheckedContinuation({ (claimed: CheckedContinuation<Bool, Never>) in
            if foregroundGate.beginForegroundWork(orWait: { claimed.resume(returning: false) }) {
                claimed.resume(returning: true)
            }
        }) == false {}
    }

    public func endForegroundWork() { foregroundGate.endForegroundWork() }
    private func finishForegroundRun() { foregroundGate.finishRun().forEach { $0() } }

    public enum RunProgress: Sendable, Equatable {
        case checking(done: Int, total: Int), converting(done: Int, total: Int), reloading(done: Int, total: Int)
        case saving, finished(AutoUpdateCompletion?)
    }

    @MainActor public static var runProgressHandler: ((RunProgress) -> Void)?
    private func reportRunProgress(_ progress: RunProgress) async { await MainActor.run { Self.runProgressHandler?(progress) } }

    private let sharedAutoUpdateLogFilename = "auto_update.log"
    private let log = OSLog(subsystem: "wBlockCoreService", category: "SharedAutoUpdate")
    private static let isAppExtensionProcess: Bool =
        Bundle.main.bundleURL.pathExtension == "appex" || Bundle.main.object(forInfoDictionaryKey: "NSExtension") != nil
    private var hasLoggedExtensionSafeModeNotice = false
    private var stagingInProgress = false

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private init() {}

    @inline(__always)
    private func throwIfCancelled() throws { if Task.isCancelled { throw CancellationError() } }

    private enum AutoUpdateError: LocalizedError {
        case sharedContainerUnavailable
        case contentBlockerReloadFailed(failures: [String])
        case advancedEngineOperationFailed(phase: String, underlying: Error)
        case backgroundBudgetExpired(phase: String, remainingSeconds: Int)
        case backgroundFullRebuildDeferred(phase: String)
        case selectedFilterStateUnavailable
        case statePersistenceFailed(context: String)

        var failurePhase: String? {
            switch self {
            case .sharedContainerUnavailable: return "shared_container"
            case .contentBlockerReloadFailed: return "content_blocker_reload"
            case .advancedEngineOperationFailed(let phase, _),
                 .backgroundBudgetExpired(let phase, _),
                 .backgroundFullRebuildDeferred(let phase): return phase
            case .selectedFilterStateUnavailable: return "selected_filter_state"
            case .statePersistenceFailed(let context): return context
            }
        }

        var isDeferred: Bool {
            switch self {
            case .backgroundBudgetExpired, .backgroundFullRebuildDeferred: return true
            default: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .sharedContainerUnavailable: return "Shared app group container unavailable."
            case let .contentBlockerReloadFailed(failures): return "Failed to reload \(failures.joined(separator: ", "))."
            case let .advancedEngineOperationFailed(_, underlying): return LogErrorDescriber.describe(underlying)
            case let .backgroundBudgetExpired(phase, remainingSeconds): return "Background budget expired before \(phase) with \(remainingSeconds)s remaining."
            case let .backgroundFullRebuildDeferred(phase): return "Background policy deferred \(phase)."
            case .selectedFilterStateUnavailable: return "Selected filter state is unavailable while existing blocker output is present."
            case let .statePersistenceFailed(context): return "Failed to persist auto-update state during \(context)."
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

    private func checkBudget(_ policy: AutoUpdateExecutionPolicy, phase: String, requiredTime: TimeInterval) throws {
        guard policy.isBackground, let deadline = policy.deadline else { return }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining >= requiredTime else {
            throw AutoUpdateError.backgroundBudgetExpired(phase: phase, remainingSeconds: max(0, Int(remaining.rounded(.down))))
        }
    }

    private func requireFullRebuildAllowed(_ policy: AutoUpdateExecutionPolicy, phase: String) throws {
        guard policy.isBackground, !policy.allowsFullRebuild else { return }
        throw AutoUpdateError.backgroundFullRebuildDeferred(phase: phase)
    }

    private func saveAutoUpdateStateImmediately(context: String) async throws {
        guard await ProtobufDataManager.shared.saveDataImmediately() else {
            throw AutoUpdateError.statePersistenceFailed(context: context)
        }
    }

    private func publishAdvancedEngine(advancedRulesSnippets: [String], policy: AutoUpdateExecutionPolicy, failureLogPrefix: String) throws {
        let phase = advancedRulesSnippets.isEmpty ? AutoUpdateBudgetPhase.advancedEngineClear : AutoUpdateBudgetPhase.advancedEngineBuild
        try checkBudget(policy, phase: phase, requiredTime: policy.minimumTimeForAdvancedEngine)
        do {
            try ContentBlockerService.publishCombinedFilterEngine(
                combinedAdvancedRules: advancedRulesSnippets.joined(separator: "\n"),
                groupIdentifier: GroupIdentifier.shared.value
            )
        } catch {
            appendSharedLog("\(failureLogPrefix): \(error.localizedDescription)")
            throw AutoUpdateError.advancedEngineOperationFailed(phase: phase, underlying: error)
        }
    }

    private func clearPersistedRunningFlag(clearedMessage: String, persistFailureMessage: String) async {
        await ProtobufDataManager.shared.setAutoUpdateIsRunning(false)
        let didPersist = await ProtobufDataManager.shared.saveDataImmediately()
        appendSharedLog(clearedMessage)
        if !didPersist { appendSharedLog(persistFailureMessage) }
    }

    private struct RebuildTargetMetrics {
        let targetName: String; let cacheHit: Bool; let conversionMs: Int
        let reloadMs: Int; let reloadAttempts: Int; let safariRules: Int
    }

    private struct RebuildAndReloadSummary {
        let targetCount: Int; let cacheHits: Int; let cacheMisses: Int
        let safariRulesTotal: Int; let conversionDurationMs: Int; let reloadDurationMs: Int
        let totalReloadAttempts: Int; let slowestTarget: String
        let admittedSourceRuleCountsByFilterID: [UUID: Int]
    }

    private struct AutoUpdateSettingsSnapshot: Sendable {
        let hasCompletedOnboarding: Bool; let isScheduleActive: Bool
        let filtersEnabled: Bool; let hasEffectiveFilterAutoUpdate: Bool
        let intervalHours: Double; let lastCheckTime: Int64; let runningSinceTime: Int64
        let lastSuccessfulTime: Int64; let nextEligibleTime: Int64
        let forceNext: Bool; let isRunning: Bool

        func dueTime(now: TimeInterval) -> TimeInterval? {
            BackgroundUpdateSchedule.dueTime(now: now, intervalHours: intervalHours, nextEligibleTime: nextEligibleTime, lastCheckTime: lastCheckTime)
        }
    }

    private func readAutoUpdateSettings() async -> AutoUpdateSettingsSnapshot {
        await MainActor.run {
            let m = ProtobufDataManager.shared
            return AutoUpdateSettingsSnapshot(
                hasCompletedOnboarding: m.hasCompletedOnboarding, isScheduleActive: m.isAutoUpdateScheduleActive,
                filtersEnabled: m.autoUpdateFiltersEnabled, hasEffectiveFilterAutoUpdate: m.hasEffectiveFilterAutoUpdate,
                intervalHours: BackgroundUpdateSchedule.intervalHours(m.autoUpdateIntervalHours),
                lastCheckTime: m.autoUpdateLastCheckTime, runningSinceTime: m.autoUpdateRunningSinceTimestamp,
                lastSuccessfulTime: m.autoUpdateLastSuccessfulTime, nextEligibleTime: m.autoUpdateNextEligibleTime,
                forceNext: m.autoUpdateForceNext, isRunning: m.autoUpdateIsRunning
            )
        }
    }

    static func retryDelaySeconds(intervalHours: Double) -> TimeInterval {
        min(3600.0, max(900.0, intervalHours * 3600 * 0.25))
    }

    private func getFilterValidators(_ uuid: String) async -> (etag: String?, lastModified: String?) {
        await MainActor.run {
            let manager = ProtobufDataManager.shared
            return (manager.getFilterEtag(uuid), manager.getFilterLastModified(uuid))
        }
    }

    /// Filtering exceptions for background rebuilds. Refreshes from disk first and
    /// includes filter-only sites so an auto-update does not revert Safari site switches (#652).
    private func getDisabledSites() async -> [String] {
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        return await MainActor.run {
            let manager = ProtobufDataManager.shared
            return DisabledSitesNormalizer.effectiveFilterDisabledDomains(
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
        // iOS kills any app that suspends while holding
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
           (0..<statusCacheTTL).contains(now.timeIntervalSince(lastCheck)),
           let cached = cachedStatus {
            return cached
        }

        // Cache miss - pick up any cross-process updates (e.g. extension staging) before reading.
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        let settings = await readAutoUpdateSettings()
        let interval = settings.intervalHours
        let nowTimestamp = now.timeIntervalSince1970

        // Get last check time timestamp (when we last attempted an update check)
        let lastCheckTimeInt64 = settings.lastCheckTime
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
                persistedIsRunning: settings.isRunning,
                runningSince: settings.runningSinceTime,
                lastCheck: lastCheckTimeInt64,
                now: nowTimestamp
            )
        }
        #else
        if runInProgress {
            isRunning = true
        } else {
            isRunning = Self.isPersistedRunActive(
                persistedIsRunning: settings.isRunning,
                runningSince: settings.runningSinceTime,
                lastCheck: lastCheckTimeInt64,
                now: nowTimestamp
            )
        }
        #endif

        // Get last successful update timestamp (when filters actually changed)
        let lastSuccessfulInt64 = settings.lastSuccessfulTime
        let lastSuccessful: Date? = lastSuccessfulInt64 > 0 ? Date(timeIntervalSince1970: TimeInterval(lastSuccessfulInt64)) : nil

        var due = settings.dueTime(now: nowTimestamp)
        // If a prior run died leaving `isRunning` set and has hit the interrupted-run
        // back-off threshold, report its retry due time so activation doesn't force-loop.
        if settings.isRunning && !isRunning {
            let threshold = Self.interruptedRunBackoffThreshold
            if Self.consecutiveInterruptedRuns() + 1 >= threshold {
                let runStarted = settings.runningSinceTime > 0
                    ? TimeInterval(settings.runningSinceTime)
                    : TimeInterval(settings.lastCheckTime)
                let retryDue = (runStarted > 0 ? runStarted : nowTimestamp) + Self.retryDelaySeconds(intervalHours: interval)
                due = max(due ?? 0, retryDue)
            }
        }
        let remaining = due.map { max(0, $0 - nowTimestamp) }
        let result = AutoUpdateStatus(
            scheduledAt: due.map { Date(timeIntervalSince1970: $0) },
            remaining: remaining,
            intervalHours: interval,
            lastCheckTime: lastCheckTime,
            lastSuccessful: lastSuccessful,
            isRunning: isRunning,
            isOverdue: remaining == 0 && !isRunning
        )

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

    /// Runs the popover asks for also apply waiting settings, such as a site fix (#1289), when no list has an update.
    static func appliesPendingChanges(trigger: String) -> Bool {
        trigger == "Popup" || trigger == "Headless-\(HeadlessLaunch.Reason.popupUpdate.rawValue)"
    }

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
        return runStarted <= now && now - runStarted <= staleInterval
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
        expirySeconds: @autoclosure () -> TimeInterval?,
        intervalSeconds: TimeInterval,
        now: TimeInterval
    ) -> Bool {
        if force || hasPendingRevision { return true }
        guard let checkedAt = lastChecked, checkedAt > 0, TimeInterval(checkedAt) <= now else { return true }
        guard let expires = expirySeconds() else { return true }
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
        let settings = await readAutoUpdateSettings()
        if !settings.hasCompletedOnboarding {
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

        if !settings.isScheduleActive {
            appendSkipTelemetry(trigger: trigger, reason: "auto_update_disabled")
            return .skipped(reason: "auto_update_disabled")
        }
        let filtersAutoUpdateEnabled = settings.filtersEnabled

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
        let interval = settings.intervalHours
        // forceNext asks the app to apply staged work; a helper cannot, so it
        // must not re-stage the same lists on every launch (#879).
        let forceFlag = settings.forceNext && !isExternalHelperTrigger(trigger)
        let shouldForce = force || forceFlag

        if settings.isRunning {
            let killedCount = Self.recordInterruptedRun()
            let runStarted = settings.runningSinceTime > 0
                ? TimeInterval(settings.runningSinceTime)
                : TimeInterval(settings.lastCheckTime)
            let retryDue = (runStarted > 0 ? runStarted : now) + Self.retryDelaySeconds(intervalHours: interval)
            await clearPersistedRunningFlag(
                clearedMessage: "Cleared previous auto-update marker after acquiring kernel lease",
                persistFailureMessage: "Failed to persist cleared auto-update marker"
            )
            if killedCount >= Self.interruptedRunBackoffThreshold {
                let backoffTarget = Int64(max(TimeInterval(settings.nextEligibleTime), retryDue))
                await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(backoffTarget)
                _ = await ProtobufDataManager.shared.saveDataImmediately()
                invalidateStatusCache()
                if !shouldForce && now < TimeInterval(backoffTarget) {
                    appendSkipTelemetry(
                        trigger: trigger,
                        reason: "interrupted_run_backoff",
                        extra: ["remaining_seconds": "\(Int(TimeInterval(backoffTarget) - now))"]
                    )
                    return .skipped(reason: "interrupted_run_backoff")
                }
            } else {
                invalidateStatusCache()
            }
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

        // A downloaded revision the app has not applied yet runs even inside the throttle
        // window, so a background download does not wait out the whole interval.
        if !shouldForce, let due = settings.dueTime(now: now), now < due,
           !(await hasPendingFilterRevisions(trigger: trigger)) {
            let reason = settings.nextEligibleTime > 0 ? "throttled_not_eligible" : "throttled_legacy_interval"
            appendSkipTelemetry(trigger: trigger, reason: reason, extra: ["remaining_seconds": "\(Int(due - now))"])
            return .skipped(reason: reason)
        }

        // The checks above await, so app work may have begun since the first
        // look; claiming here leaves no suspension between check and start.
        guard foregroundGate.startRun() else {
            appendSkipTelemetry(trigger: trigger, reason: "foreground_apply")
            return .skipped(reason: "foreground_apply")
        }

        let startTimestamp = Date().timeIntervalSince1970
        await ProtobufDataManager.shared.recordAutoUpdateAttempt(at: Int64(startTimestamp), staging: false, consumeForce: forceFlag)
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
            Self.resetInterruptedRunCount()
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

        func scheduleNextCheck(hadErrors: Bool, skipped: Bool = false) async -> Int {
            let completion = Date().timeIntervalSince1970
            let next = Self.nextEligibleTimestamp(
                existingNextEligible: await ProtobufDataManager.shared.autoUpdateNextEligibleTime,
                now: completion, intervalSeconds: interval * 3600,
                retryDelaySeconds: Self.retryDelaySeconds(intervalHours: interval),
                hadErrors: hadErrors, hasSkippedFilters: skipped, forced: shouldForce
            )
            await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(next)
            invalidateStatusCache()
            return max(0, Int(TimeInterval(next) - completion))
        }

        func requireUserScriptsBudget() throws {
            try requireBudget(
                AutoUpdateBudgetPhase.userScripts,
                policy.minimumTimeForUserScripts
            )
        }

        do {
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
            // Read before the snapshot, as Apply does, so edits made during downloads keep their marker.
            let unappliedChangesToken = UpgradeStateStore.unappliedFilterChangesToken()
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

                try requireFinalSaveBudget()
                let nextCheckInSeconds = await scheduleNextCheck(hadErrors: scriptsResult.failed > 0)

                appendSharedLog(
                    "Auto-update skipped: no selected filters, output=\(outputStatus), userscripts +\(scriptsResult.updated)/-\(scriptsResult.failed), nextCheckIn=\(formatDurationSeconds(nextCheckInSeconds))"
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
                        "next_check_seconds": "\(nextCheckInSeconds)",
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
            // Foreground runs that pass the schedule/staged gate check every
            // auto-updatable list so an immediate manual Check for Updates does
            // not surface updates the foreground auto-update just skipped.
            let updateResult = try await checkAndFetchUpdates(
                filters: selectedFilters, force: shouldForce || !policy.isBackground, isBackground: policy.isBackground,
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

            if updatedFilterSet.isEmpty, unappliedChangesToken != nil, Self.appliesPendingChanges(trigger: trigger) {
                updatedFilterSet = selectedFilters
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

                try requireUserScriptsBudget()
                let scriptsResult = await autoUpdateUserScriptsIfNeeded()
                try requireFinalSaveBudget()
                let nextCheckInSeconds = await scheduleNextCheck(
                    hadErrors: hadErrors || scriptsResult.failed > 0, skipped: updateResult.skippedCount > 0)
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
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            let latestPersistedFilters = await ProtobufDataManager.shared.getFilterLists()
            let persistedIDs = Set(latestPersistedFilters.map(\.id))
            merged = FilterSelectionRebaser.rebaseSelection(
                snapshot: merged.filter { persistedIDs.contains($0.id) },
                latestPersisted: latestPersistedFilters
            )
            let helperStagedUpdates = isExternalHelperTrigger(trigger)
            // Snapshot pending revisions before scanning/reading lists so downloads published
            // after the scan stay pending instead of being acknowledged uncompiled.
            let pendingRevisionSnapshot = PendingFilterUpdateRevisions.snapshotPublished(
                filterIDs: Set(merged.filter { $0.isSelected }.map { $0.id.uuidString })
            )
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
            let rebuildSummary: RebuildAndReloadSummary?
            var soleCovered = false
            do {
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
            } catch {
                // Record failed-rebuild revision tokens so over-limit or failing updates obey
                // scheduleAfterFailure back-off instead of re-triggering on every activation.
                if !(error is CancellationError), !((error as? AutoUpdateError)?.isDeferred == true) {
                    Self.markFailedPendingRebuild(pendingRevisionSnapshot)
                }
                throw error
            }
            try throwIfCancelled()
            if !helperStagedUpdates && (rebuildSummary != nil || soleCovered) {
                PendingFilterUpdateRevisions.acknowledge(pendingRevisionSnapshot)
                Self.clearFailedPendingRebuild(filterIDs: Set(pendingRevisionSnapshot.tokensByFilterID.keys))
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
                nextCheckInSeconds = await scheduleNextCheck(
                    hadErrors: hadErrors || scriptsResult.failed > 0, skipped: updateResult.skippedCount > 0)
            } else {
                // A single-blocker background rebuild left other pending downloads unapplied;
                // keep the schedule due so foreground catch-up finishes them.
                nextCheckInSeconds = 0
                invalidateStatusCache()
            }

            appendSharedLog("Applied \(updatedFilterSet.count) filter update(s): \(updatedPreview)\(updatedFilterSet.count > 3 ? ", ..." : "").")
            if let rebuildSummary {
                appendSharedLog("Rebuild summary: targets \(rebuildSummary.targetCount), cache \(rebuildSummary.cacheHits)/\(rebuildSummary.cacheMisses), rules \(rebuildSummary.safariRulesTotal), conversion \(formatDurationMs(rebuildSummary.conversionDurationMs)), reload \(formatDurationMs(rebuildSummary.reloadDurationMs)), slowest rebuild \(rebuildSummary.slowestTarget), userscripts +\(scriptsResult.updated)/-\(scriptsResult.failed), next check in \(formatDurationSeconds(nextCheckInSeconds)).")
            } else {
                appendSharedLog("Rebuilt one blocker in the background; userscripts +\(scriptsResult.updated)/-\(scriptsResult.failed), next check in \(formatDurationSeconds(nextCheckInSeconds)), covered=\(soleCovered).")
            }
            if hadErrors { appendSharedLog("Some filter checks failed; using a shorter retry interval.") }
            appendTelemetry("run_result", fields: [
                "trigger": trigger, "result": helperStagedUpdates ? "staged_updates" : "applied_updates",
                "forced": shouldForce ? "true" : "false", "checked_filters": "\(updateResult.checkedCount)",
                "skipped_filters": "\(updateResult.skippedCount)", "updated_filters": "\(updatedFilterSet.count)",
                "error_count": "\(updateResult.errorCount)", "scripts_updated": "\(scriptsResult.updated)",
                "scripts_failed": "\(scriptsResult.failed)", "next_check_seconds": "\(nextCheckInSeconds)",
                "duration_ms": currentDurationMs()
            ])
            return await finishStartedRun(.completed(AutoUpdateCompletion(
                result: helperStagedUpdates ? .stagedUpdates : .appliedUpdates,
                checkedFilters: updateResult.checkedCount, updatedFilters: updatedFilterSet.count,
                failedFilters: updateResult.errorCount, updatedScripts: scriptsResult.updated, failedScripts: scriptsResult.failed
            )))
        } catch is CancellationError {
            os_log("Auto-update cancelled (trigger: %{public}@)", log: log, type: .info, trigger)
            appendSharedLog("Auto-update cancelled: trigger=\(trigger)")
            appendTelemetry("run_result", fields: ["trigger": trigger, "result": "cancelled", "forced": shouldForce ? "true" : "false", "duration_ms": currentDurationMs()])
            return await finishStartedRun(.cancelled)
        } catch let autoUpdateError as AutoUpdateError {
            let isDeferred = autoUpdateError.isDeferred
            let phase = autoUpdateError.failurePhase ?? "unknown"
            let result = isDeferred ? "deferred" : "failed"
            os_log("Auto-update %{public}@: %{public}@", log: log, type: isDeferred ? .info : .error, result, autoUpdateError.localizedDescription)
            appendSharedLog("Auto-update \(result): trigger=\(trigger), phase=\(phase), reason=\(autoUpdateError.localizedDescription)")
            appendTelemetry("run_result", fields: [
                "trigger": trigger, "result": result, "forced": shouldForce ? "true" : "false",
                "phase": phase, "error": autoUpdateError.localizedDescription, "duration_ms": currentDurationMs()
            ])
            if !isDeferred { await scheduleAfterFailure(overLimit: false) }
            return await finishStartedRun(isDeferred ? .deferred(phase: phase) : .failed(message: autoUpdateError.localizedDescription))
        } catch {
            os_log("Auto-update failed: %{public}@", log: log, type: .error, String(describing: error))
            appendSharedLog("Auto-update failed: trigger=\(trigger), phase=unknown, reason=\(error.localizedDescription)")
            appendTelemetry("run_result", fields: [
                "trigger": trigger, "result": "failed", "forced": shouldForce ? "true" : "false",
                "phase": "unknown", "error": String(describing: error), "duration_ms": currentDurationMs()
            ])
            await scheduleAfterFailure(overLimit: error is ContentBlockerLimitError)
            return await finishStartedRun(error is ContentBlockerLimitError
                ? .overLimit(message: error.localizedDescription)
                : .failed(message: LogErrorDescriber.describe(error)))
        }
    }

    public enum StagingOutcome: Sendable, Equatable {
        case staged(updatedFilters: Int, checkedFilters: Int, hadErrors: Bool)
        case noUpdates(checkedFilters: Int, hadErrors: Bool)
        case skipped(reason: String)
    }

    public func stageFilterDownloadsFromExtension(trigger: String) async -> StagingOutcome {
        let run: @Sendable () async -> StagingOutcome = {
            do { return try await self.stageFilterDownloadsFromExtensionImpl(trigger: trigger) }
            catch is CancellationError { return .skipped(reason: "cancelled") }
            catch { return .skipped(reason: "failed") }
        }
        #if os(iOS)
        let stagingTask = Task { await run() }
        let shield = SuspensionShield(reason: "wBlock extension filter staging") { stagingTask.cancel() }
        defer { shield.release() }
        return await withTaskCancellationHandler { await stagingTask.value } onCancel: { stagingTask.cancel() }
        #else
        return await run()
        #endif
    }

    private func stageFilterDownloadsFromExtensionImpl(trigger: String) async throws -> StagingOutcome {
        try Task.checkCancellation()
        guard Self.isAppExtensionProcess else { return .skipped(reason: "not_extension") }
        guard Self.appHasAppliedCurrentVersion() else { return .skipped(reason: "awaiting_app_upgrade") }
        guard !stagingInProgress else { return .skipped(reason: "already_running") }
        stagingInProgress = true
        defer { stagingInProgress = false }

        await ProtobufDataManager.shared.waitUntilLoaded()
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        try Task.checkCancellation()
        let settings = await readAutoUpdateSettings()
        guard settings.hasEffectiveFilterAutoUpdate else { return .skipped(reason: "auto_update_disabled") }
        guard !BlockingPauseStore.isPaused(.filters) else { return .skipped(reason: "filters_paused") }
        try Task.checkCancellation()

        #if os(iOS)
        guard !Self.isPersistedRunActive(
            persistedIsRunning: settings.isRunning, runningSince: settings.runningSinceTime,
            lastCheck: settings.lastCheckTime, now: Date().timeIntervalSince1970
        ) else { return .skipped(reason: "app_run_in_progress") }
        #else
        guard let lease = SharedAutoUpdateLease.acquire(groupIdentifier: GroupIdentifier.shared.value) else {
            return .skipped(reason: "already_running")
        }
        defer { withExtendedLifetime(lease) {} }
        #endif

        let now = Date().timeIntervalSince1970
        let interval = settings.intervalHours
        if let due = settings.dueTime(now: now), now < due {
            return .skipped(reason: settings.nextEligibleTime > 0 ? "throttled_not_eligible" : "throttled_legacy_interval")
        }

        let (allFilters, selectedFilters) = await loadFilterListsFromProtobuf()
        try Task.checkCancellation()
        guard !selectedFilters.isEmpty else { return .skipped(reason: "no_selected_filters") }
        guard let stagingMarker = StagedFilterDownloads.save(filterIDs: []) else {
            return .skipped(reason: "staging_marker_unavailable")
        }
        await ProtobufDataManager.shared.recordAutoUpdateAttempt(at: Int64(now), staging: true)
        try Task.checkCancellation()
        appendSharedLog("Extension staging started: trigger=\(trigger), intervalHours=\(String(format: "%.1f", interval))")

        let updateResult: UpdateFetchResult
        do {
            updateResult = try await checkAndFetchUpdates(
                filters: selectedFilters, force: false, isBackground: true, deferIncludeExpansion: true,
                intervalSeconds: interval * 3600, categoryEnabled: settings.filtersEnabled
            )
            try Task.checkCancellation()
        } catch is CancellationError {
            _ = StagedFilterDownloads.clear(ifMatches: stagingMarker)
            return .skipped(reason: "cancelled")
        } catch {
            _ = StagedFilterDownloads.clear(ifMatches: stagingMarker)
            if Task.isCancelled { return .skipped(reason: "cancelled") }
            appendSharedLog("Extension staging failed: \(error.localizedDescription)")
            await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(Date().timeIntervalSince1970 + Self.retryDelaySeconds(intervalHours: interval)))
            _ = await ProtobufDataManager.shared.saveDataImmediately()
            invalidateStatusCache()
            return .skipped(reason: "fetch_failed")
        }

        let completion = Date().timeIntervalSince1970
        let needsAppRun = updateResult.hadErrors || updateResult.deferredToAppCount > 0
        let nextCheck = completion + (needsAppRun ? Self.retryDelaySeconds(intervalHours: interval) : interval * 3600)

        guard !updateResult.updatedFilters.isEmpty else {
            _ = StagedFilterDownloads.clear(ifMatches: stagingMarker)
            await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(nextCheck))
            _ = await ProtobufDataManager.shared.saveDataImmediately()
            try Task.checkCancellation()
            invalidateStatusCache()
            appendSharedLog("Extension staging: no filter updates, checkErrors=\(updateResult.hadErrors), nextCheckIn=\(formatDurationSeconds(Int(nextCheck - completion)))")
            appendTelemetry("run_result", fields: [
                "trigger": trigger, "result": "staged_no_updates", "checked_filters": "\(updateResult.checkedCount)",
                "updated_filters": "0", "error_count": "\(updateResult.errorCount)"
            ])
            return .noUpdates(checkedFilters: updateResult.checkedCount, hadErrors: updateResult.hadErrors)
        }

        await saveFilterListsToProtobuf(updateResult.updatedFilters, baseline: allFilters)
        try Task.checkCancellation()
        guard StagedFilterDownloads.save(filterIDs: updateResult.updatedFilters.map { $0.id.uuidString }) != nil else {
            appendSharedLog("Extension staging failed: could not save the staged-download marker")
            invalidateStatusCache()
            return .skipped(reason: "staging_marker_unavailable")
        }
        await ProtobufDataManager.shared.setAutoUpdateForceNext(true)
        await ProtobufDataManager.shared.setAutoUpdateNextEligibleTime(Int64(nextCheck))
        _ = await ProtobufDataManager.shared.saveDataImmediately()
        try Task.checkCancellation()
        invalidateStatusCache()

        let preview = updateResult.updatedFilters.prefix(3).map(\.name).joined(separator: ", ")
        appendSharedLog("Extension staged \(updateResult.updatedFilters.count) filter update(s): \(preview)\(updateResult.updatedFilters.count > 3 ? ", ..." : ""). They apply when the app next opens.")
        appendTelemetry("run_result", fields: [
            "trigger": trigger, "result": "staged_updates", "checked_filters": "\(updateResult.checkedCount)",
            "updated_filters": "\(updateResult.updatedFilters.count)", "error_count": "\(updateResult.errorCount)"
        ])
        return .staged(updatedFilters: updateResult.updatedFilters.count, checkedFilters: updateResult.checkedCount, hadErrors: updateResult.hadErrors)
    }

    private func loadFilterListsFromProtobuf() async -> ([FilterList], [FilterList]) {
        await ProtobufDataManager.shared.waitUntilLoaded()
        let allFilters = await hydrateMissingSourceRuleCountsIfNeeded(await ProtobufDataManager.shared.getFilterLists())
        return (allFilters, allFilters.filter(\.isSelected))
    }

    private func saveFilterListsToProtobuf(_ lists: [FilterList], baseline: [FilterList]) async {
        await ProtobufDataManager.shared.updateFilterMetadata(lists, baseline: baseline)
    }

    private func hydrateMissingSourceRuleCountsIfNeeded(_ filters: [FilterList]) async -> [FilterList] {
        let filters = ContentBlockerMappingService.refreshingCompilationMetadata(snapshot: filters, latest: filters)
        guard filters.contains(where: { $0.isSelected && $0.sourceRuleCount == nil }),
              let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) else {
            return filters
        }
        var hydratedFilters = filters
        var didHydrate = false
        for index in hydratedFilters.indices where hydratedFilters[index].isSelected && hydratedFilters[index].sourceRuleCount == nil {
            guard let localData = FilterListContentProcessing.localDataForComparison(filter: hydratedFilters[index], containerURL: containerURL) else { continue }
            hydratedFilters[index].sourceRuleCount = FilterList.countRules(in: String(decoding: localData, as: UTF8.self))
            didHydrate = true
        }
        guard didHydrate else { return hydratedFilters }
        let rebased = FilterSelectionRebaser.rebaseSelection(snapshot: hydratedFilters, latestPersisted: await ProtobufDataManager.shared.getFilterLists())
        await saveFilterListsToProtobuf(hydratedFilters, baseline: filters)
        return rebased
    }

    private struct UpdateFetchResult {
        var updatedFilters: [FilterList]; var hadErrors: Bool; var errorCount: Int
        var checkedCount: Int; var skippedCount: Int; var deferredToAppCount: Int
    }

    private enum FilterFetchOutcome {
        case noChange(uuid: String)
        case noChangeWithValidators(uuid: String, etag: String?, lastModified: String?)
        case updated(filter: FilterList, validators: (etag: String?, lastModified: String?))
        case staleCopy(filter: FilterList, validators: (etag: String?, lastModified: String?), filterName: String, error: Error)
        case deferredToApp, cancelled
        case error(filterName: String, error: Error)
    }

    private func checkAndFetchUpdates(
        filters: [FilterList], force: Bool, isBackground: Bool,
        deferIncludeExpansion: Bool = false, intervalSeconds: TimeInterval = 0, categoryEnabled: Bool = true
    ) async throws -> UpdateFetchResult {
        try Task.checkCancellation()
        let remoteFilters = filters.filter { $0.effectivelyUpdatesAutomatically(categoryEnabled: categoryEnabled) }
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) else {
            throw AutoUpdateError.sharedContainerUnavailable
        }

        let lastCheckedByID: [String: Int64] = await MainActor.run {
            let manager = ProtobufDataManager.shared
            return Dictionary(uniqueKeysWithValues: remoteFilters.map { ($0.id.uuidString, manager.getFilterLastChecked($0.id.uuidString) ?? 0) })
        }
        let pendingIDs = PendingFilterUpdateRevisions.pendingFilterIDs(selectedFilterIDs: Set(remoteFilters.map { $0.id.uuidString }))
        let now = Date().timeIntervalSince1970
        let due = remoteFilters.filter {
            let id = $0.id.uuidString
            return Self.isFilterDueForCheck(
                force: force, hasPendingRevision: pendingIDs.contains(id), lastChecked: lastCheckedByID[id],
                expirySeconds: expirySeconds(for: $0, containerURL: containerURL), intervalSeconds: intervalSeconds, now: now
            )
        }.sorted { (lastCheckedByID[$0.id.uuidString] ?? 0) < (lastCheckedByID[$1.id.uuidString] ?? 0) }

        let timeout = isBackground ? Self.backgroundCheckTimeout : Self.foregroundCheckTimeout
        var updatedFilters: [FilterList] = [], failures: [String] = []
        var hadErrors = false, errorCount = 0, checkedCount = 0, deferredToAppCount = 0
        var validatorUpdates: [String: (etag: String?, lastModified: String?)] = [:]
        var checkedTimes: [String: Int64] = [:]
        await reportRunProgress(.checking(done: 0, total: due.count))

        func persistCheckProgress() async {
            guard !validatorUpdates.isEmpty || !checkedTimes.isEmpty else { return }
            await ProtobufDataManager.shared.recordFilterCheckProgress(validators: validatorUpdates, checkedTimes: checkedTimes)
            validatorUpdates = [:]; checkedTimes = [:]
        }

        func recordFailure(filterName: String, error: Error) {
            hadErrors = true; errorCount += 1
            let described = LogErrorDescriber.describe(error)
            failures.append("\(filterName): \(described)")
            os_log("Update fetch error for %{public}@ – %{public}@", log: log, type: .error, filterName, described)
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
            let ts = Int64(Date().timeIntervalSince1970)
            switch outcome {
            case .noChange(let uuid): checkedTimes[uuid] = ts
            case .noChangeWithValidators(let uuid, let etag, let lastModified):
                validatorUpdates[uuid] = (etag, lastModified); checkedTimes[uuid] = ts
            case .updated(let filter, let validators):
                updatedFilters.append(filter); validatorUpdates[filter.id.uuidString] = validators; checkedTimes[filter.id.uuidString] = ts
            case let .staleCopy(filter, validators, filterName, error):
                updatedFilters.append(filter); validatorUpdates[filter.id.uuidString] = validators
                recordFailure(filterName: filterName, error: error)
            case .deferredToApp: deferredToAppCount += 1
            case .cancelled: break
            case .error(let filterName, let error): recordFailure(filterName: filterName, error: error)
            }
            if validatorUpdates.count + checkedTimes.count >= Self.checkPersistBatchSize { await persistCheckProgress() }
        })

        if !failures.isEmpty {
            appendSharedLog("\(failures.count) \(failures.count == 1 ? "filter" : "filters") could not check for updates: " + failures.joined(separator: "; "))
        }
        await persistCheckProgress()
        try Task.checkCancellation()
        return UpdateFetchResult(
            updatedFilters: updatedFilters, hadErrors: hadErrors, errorCount: errorCount,
            checkedCount: checkedCount, skippedCount: max(0, remoteFilters.count - due.count), deferredToAppCount: deferredToAppCount
        )
    }

    private func readFileHead(at url: URL, maxBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxBytes)
    }

    private func expirySeconds(for filter: FilterList, containerURL: URL) -> TimeInterval? {
        guard FilterListFetchChain.hasLocalSource(filter, in: containerURL) else { return nil }
        let listExpiry = ContentBlockerIncrementalCache.existingLocalFileURL(for: filter, containerURL: containerURL)
            .flatMap { readFileHead(at: $0, maxBytes: 4096) }
            .flatMap { FilterListFetchChain.parseExpiresInterval(from: String(decoding: $0, as: UTF8.self)) }
        let diffExpiry = readFileHead(at: FilterListFetchChain.diffBaselineURL(for: filter, containerURL: containerURL), maxBytes: 1024)
            .flatMap { String(data: $0, encoding: .utf8) }
            .flatMap { FilterDiffUpdater.parseMetadata(from: $0)?.diffExpiresSeconds }
            .flatMap { $0 > 0 ? TimeInterval($0) : nil }
        return [diffExpiry, listExpiry].compactMap { $0 }.min()
    }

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
        guard let pending, FilterListFetchChain.hasLocalSource(filter, in: containerURL) else { return fetched }
        var updated = filter
        if let data = FilterListContentProcessing.localDataForComparison(filter: filter, containerURL: containerURL) {
            updated.sourceRuleCount = FilterList.countRules(in: String(decoding: data, as: UTF8.self))
            updated.sourceSizeBytes = data.count
        }
        if let version = pending.version, !version.isEmpty { updated.version = version }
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
        let (etag, lastModified) = await getFilterValidators(uuid)
        do {
            let result = try await FilterListFetchChain.fetchList(
                session: urlSession, filter: filter, containerURL: containerURL,
                etag: etag, lastModified: lastModified, timeout: timeout, patches: patches, hedgedFallback: hedgedFallback,
                log: { await self.appendSharedLog("Diff update: \(filter.name) \($0)") }
            )
            let data = result.data, http = result.response
            let responseEtag = result.servedFallback ? nil : http.value(forHTTPHeaderField: "ETag")
            let responseLastModified = result.servedFallback ? nil : http.value(forHTTPHeaderField: "Last-Modified")
            if result.servedFallback { await ProtobufDataManager.shared.setFilterValidators(uuid, etag: nil, lastModified: nil) }
            switch FilterUpdateResponseClassifier.classify(
                statusCode: http.statusCode, responseData: data,
                localData: FilterListContentProcessing.localDataForComparison(filter: filter, containerURL: containerURL),
                usedFallbackMirror: result.servedFallback,
                localNormalizedDigest: FilterListNormalizedDigest.load(for: filter, containerURL: containerURL)
            ) {
            case .notModified: return .noChange(uuid: uuid)
            case .unchangedContent:
                return (responseEtag != nil || responseLastModified != nil)
                    ? .noChangeWithValidators(uuid: uuid, etag: responseEtag, lastModified: responseLastModified)
                    : .noChange(uuid: uuid)
            case .invalidContent: return .error(filterName: filter.name, error: URLError(.cannotParseResponse))
            case .unexpectedStatus: return .error(filterName: filter.name, error: URLError(.badServerResponse))
            case .updatedContent: break
            }

            if deferIncludeExpansion, data.range(of: Data("!#include".utf8)) != nil || data.range(of: Data("%include ".utf8)) != nil {
                return .deferredToApp
            }

            let processed = try await FilterDownloadProcessor.processAndPublish(
                data: data, sourceURL: result.sourceURL, filter: filter, containerURL: containerURL,
                etag: responseEtag, lastModified: responseLastModified, urlSession: urlSession,
                onIncludeFetchError: { subURL, statusCode in
                    await self.appendSharedLog("!#include fetch failed: filter=\(filter.name), subURL=\(subURL.absoluteString), status=\(statusCode.map { "\($0)" } ?? "network error")")
                }
            )
            if !processed.strippedDirectives.isEmpty {
                appendSharedLog("Stripped unknown directives: filter=\(filter.name), directives=\(processed.strippedDirectives.joined(separator: ", "))")
            }
            return .updated(filter: processed.filter, validators: (responseEtag, responseLastModified))
        } catch {
            return Task.isCancelled ? .cancelled : .error(filterName: filter.name, error: error)
        }
    }

    private var currentPlatform: Platform {
        #if os(iOS)
        .iOS
        #else
        .macOS
        #endif
    }

    private func contentBlockerOutputsNeedRepair() -> Bool {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) else { return false }
        return ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform).contains {
            !FileManager.default.fileExists(atPath: containerURL.appendingPathComponent($0.rulesFilename).path)
        }
    }

    private func isExternalHelperTrigger(_ trigger: String) -> Bool {
        trigger == "XPCService" || trigger == "LaunchAgent" || trigger == "LegacyLoginItem"
    }

    public static func outputFileContainsRules(at rulesURL: URL) -> Bool {
        let size = (try? rulesURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0 else { return false }
        let inertBytes = Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8)
        guard size == inertBytes.count else { return true }
        return (try? Data(contentsOf: rulesURL)) != inertBytes
    }

    private func contentBlockerOutputsContainRules() -> Bool {
        guard let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) else { return false }
        return ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform).contains {
            Self.outputFileContainsRules(at: containerURL.appendingPathComponent($0.rulesFilename))
        }
    }

    private static let failedPendingRebuildDefaultsKey = "wBlock.failedPendingRebuildRevisionsV1"
    private static let interruptedRunCountDefaultsKey = "wBlock.autoUpdateConsecutiveInterruptedRunsV1"
    #if os(iOS)
    /// Allow one immediate foreground catch-up after an iOS background kill; back off on repeats.
    private static let interruptedRunBackoffThreshold = 2
    #else
    private static let interruptedRunBackoffThreshold = 1
    #endif

    private static var sharedAutoUpdateDefaults: UserDefaults? {
        UserDefaults(suiteName: GroupIdentifier.shared.value)
    }

    private static func consecutiveInterruptedRuns() -> Int {
        sharedAutoUpdateDefaults?.integer(forKey: interruptedRunCountDefaultsKey) ?? 0
    }

    @discardableResult
    private static func recordInterruptedRun() -> Int {
        let next = consecutiveInterruptedRuns() + 1
        sharedAutoUpdateDefaults?.set(next, forKey: interruptedRunCountDefaultsKey)
        return next
    }

    private static func resetInterruptedRunCount() {
        sharedAutoUpdateDefaults?.removeObject(forKey: interruptedRunCountDefaultsKey)
    }

    private static func markFailedPendingRebuild(_ snapshot: PendingFilterUpdateRevisions.Snapshot) {
        guard !snapshot.isEmpty, let defaults = sharedAutoUpdateDefaults else { return }
        var stored = defaults.dictionary(forKey: failedPendingRebuildDefaultsKey) as? [String: String] ?? [:]
        for (filterID, token) in snapshot.tokensByFilterID { stored[filterID] = token }
        defaults.set(stored, forKey: failedPendingRebuildDefaultsKey)
    }

    private static func clearFailedPendingRebuild(filterIDs: Set<String>) {
        guard !filterIDs.isEmpty, let defaults = sharedAutoUpdateDefaults,
              var stored = defaults.dictionary(forKey: failedPendingRebuildDefaultsKey) as? [String: String]
        else { return }
        for id in filterIDs { stored.removeValue(forKey: id) }
        if stored.isEmpty {
            defaults.removeObject(forKey: failedPendingRebuildDefaultsKey)
        } else {
            defaults.set(stored, forKey: failedPendingRebuildDefaultsKey)
        }
    }

    /// Whether an app run should bypass the throttle for a downloaded revision it has not yet
    /// tried and failed to apply. A helper cannot apply one, so helpers keep the throttle.
    private func hasPendingFilterRevisions(trigger: String) async -> Bool {
        guard !isExternalHelperTrigger(trigger) else { return false }
        let selectedIDs = Set(
            await ProtobufDataManager.shared.getFilterLists().filter(\.isSelected).map { $0.id.uuidString }
        )
        let pending = PendingFilterUpdateRevisions.snapshotPublished(filterIDs: selectedIDs).tokensByFilterID
        guard !pending.isEmpty else { return false }
        let failed = Self.sharedAutoUpdateDefaults?.dictionary(forKey: Self.failedPendingRebuildDefaultsKey) as? [String: String] ?? [:]
        return pending.contains { filterID, token in failed[filterID] != token }
    }

    private func clearPersistedBlockingOutputsForPause(reloadContentBlockers: Bool) async -> Bool {
        let groupIdentifier = GroupIdentifier.shared.value
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        let result: ContentBlockerService.ClearBlockingOutputsResult
        do {
            result = try await ContentBlockerService.clearBlockingOutputs(
                targets: targets,
                groupIdentifier: groupIdentifier,
                reloadContentBlockers: reloadContentBlockers,
                forceReload: true,
                interactive: false
            )
        } catch {
            appendSharedLog("Failed to clear paused blocking outputs during auto-update: \(error.localizedDescription)")
            return false
        }

        let failedTargets = result.failedSaveNames + result.failedReloadNames
        let uncleared = result.failedSaveIDs.union(result.failedReloadIDs)

        // Only a blocker whose inert output was written and reloaded is recorded as zero. A blocker
        // that failed keeps its stored count, since Safari may still hold its previous rules. Staged
        // outputs (no reload) leave the counts alone.
        if reloadContentBlockers {
            let dataManager = await MainActor.run { ProtobufDataManager.shared }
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

    /// Reloads blockers with platform-aware concurrency, reporting progress. Work still
    /// follows the last reload, so it reports `.saving` rather than letting the sheet read as done.
    /// Unless `force`, a blocker whose reload marker shows Safari already has its
    /// rules is skipped, as in the app's apply.
    private func reloadTargets(
        _ targets: [ContentBlockerTargetInfo],
        ruleCounts: [String: Int],
        policy: AutoUpdateExecutionPolicy,
        force: Bool
    ) async throws -> [String: ContentBlockerService.ReloadAttemptResult] {
        enum TargetReloadOutcome: Sendable {
            case reloaded(ContentBlockerService.ReloadAttemptResult)
            case budgetExpired(Int)
            case cancelled
        }

        try Task.checkCancellation()
        let groupIdentifier = GroupIdentifier.shared.value
        let ordered = ContentBlockerReloadPolicy.orderedTargets(
            targets, ruleCounts: ruleCounts, groupIdentifier: groupIdentifier
        )
        var results: [String: ContentBlockerService.ReloadAttemptResult] = [:]
        var expiredRemaining: Int?
        await reportRunProgress(.reloading(done: 0, total: targets.count))
        let maxConcurrent = ContentBlockerReloadPolicy.defaultConcurrency(interactive: !policy.isBackground)
        await boundedConcurrentForEach(ordered, maxConcurrent: maxConcurrent, operation: { target in
            if Task.isCancelled { return (target.bundleIdentifier, TargetReloadOutcome.cancelled) }
            if policy.isBackground, let deadline = policy.deadline {
                let requiredTime = ContentBlockerReloadPolicy.needsRecovery(
                    identifier: target.bundleIdentifier, groupIdentifier: groupIdentifier
                ) ? max(policy.minimumTimeForReloadRetry, ContentBlockerReloadPolicy.recoveryTimeout)
                  : policy.minimumTimeForReloadRetry
                let remaining = deadline.timeIntervalSinceNow
                if remaining < requiredTime {
                    return (target.bundleIdentifier, .budgetExpired(max(0, Int(remaining.rounded(.down)))))
                }
            }
            let reload = force
                ? await ContentBlockerService.reloadWithRetry(
                    identifier: target.bundleIdentifier, maxRetries: 6,
                    groupIdentifier: groupIdentifier, targetRulesFilename: target.rulesFilename
                )
                : await ContentBlockerService.reloadIfNeeded(
                    identifier: target.bundleIdentifier, targetRulesFilename: target.rulesFilename,
                    groupIdentifier: groupIdentifier, maxRetries: 6
                )
            return (target.bundleIdentifier, .reloaded(reload))
        }, onResult: { bundleIdentifier, outcome in
            switch outcome {
            case .reloaded(let reload):
                results[bundleIdentifier] = reload
                await self.reportRunProgress(.reloading(done: results.count, total: targets.count))
            case .budgetExpired(let remaining):
                expiredRemaining = expiredRemaining ?? remaining
            case .cancelled:
                break
            }
        })
        try Task.checkCancellation()
        if let expiredRemaining {
            throw AutoUpdateError.backgroundBudgetExpired(
                phase: AutoUpdateBudgetPhase.reloadRetry,
                remainingSeconds: expiredRemaining
            )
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
        let extraRulesBySlot = Dictionary(requests.compactMap { r in r.extraRulesText.flatMap { $0.isEmpty ? nil : (r.target.slot, $0) } }, uniquingKeysWith: { _, b in b })
        let scope = CompilationScope(interactive: interactive, extraRulesBySlot: extraRulesBySlot)
        let earliestDeadline = requests.compactMap { req -> Date? in
            req.deadline.map { $0.addingTimeInterval(-req.minimumTime) }
        }.min()
        let deadlineTask: Task<Void, Never>? = earliestDeadline.map { deadline in
            Task.detached(priority: .utility) {
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 {
                    try? await TaskSleep.sleep(for: .seconds(remaining))
                }
                guard !Task.isCancelled else { return }
                scope.cancel()
            }
        }
        defer { deadlineTask?.cancel() }
        await withTaskCancellationHandler {
            await CompilationScope.$current.withValue(scope) {
                await boundedConcurrentForEach(requests, maxConcurrent: scope.targetCapacity, operation: { request in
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
                    if requests.count > 1 {
                        _ = CompilationScope.reading("marked-rebuild-incomplete") {
                            ContentBlockerService.setIncompleteRebuild(true, groupIdentifier: GroupIdentifier.shared.value)
                            return true
                        }
                    }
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
        if requests.count > 1,
           results.count == requests.count,
           results.allSatisfy({ $0.outcome != nil && $0.outcome!.truncatedRuleCount == 0 && $0.failureDescription == nil && $0.budgetExpired == nil }) {
            ContentBlockerService.setIncompleteRebuild(false, groupIdentifier: GroupIdentifier.shared.value)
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
    /// Minimum remaining budget required to start rebuilding a single blocker in the background.
    private static let soleBlockerMinimumTime: TimeInterval = 4.0

    /// Runs `body` under `scope`, cancelling the engine scope on task cancellation or deadline expiry.
    private nonisolated static func withCancellableScope<T>(
        _ scope: CompilationScope,
        deadline: Date?,
        _ body: () throws -> T
    ) async throws -> T {
        let watcher: Task<Void, Never>? = deadline.map { deadline in
            Task.detached(priority: .utility) {
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 { try? await TaskSleep.sleep(for: .seconds(remaining)) }
                guard !Task.isCancelled else { return }
                scope.cancel()
            }
        }
        defer { watcher?.cancel() }
        return try await withTaskCancellationHandler {
            try CompilationScope.$current.withValue(scope) { try body() }
        } onCancel: {
            scope.cancel()
        }
    }

    /// The one blocker a background run can bring up to date, or nil when the run must defer:
    /// several blockers changed, the selection exceeds a limit, an earlier rebuild is incomplete,
    /// the blocker is the widest and too large, its cost is unmeasured, or the time left does not cover it.
    private func soleBlockerForBackgroundRun(
        selectedFilters: [FilterList],
        policy: AutoUpdateExecutionPolicy
    ) async -> SoleBlocker? {
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value
        ) else { return nil }
        guard Self.conversionLimitError(selectedFilters) == nil,
              !ContentBlockerService.hasIncompleteRebuild(groupIdentifier: GroupIdentifier.shared.value, containerURL: containerURL)
        else { return nil }
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: currentPlatform)
        let disabledSites = await getDisabledSites()
        let zapper = await zapperRulesForCompilation()
        let scope = CompilationScope(extraRulesBySlot: zapper.flatMap { $0.isEmpty ? nil : [5: $0] } ?? [:])
        let scan = try? await Self.withCancellableScope(
            scope, deadline: policy.deadline?.addingTimeInterval(-Self.soleBlockerMinimumTime)
        ) {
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
              deadline.timeIntervalSinceNow >= max(expected * 1.5, Self.soleBlockerMinimumTime)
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
        let dataManager = await MainActor.run { ProtobufDataManager.shared }
        let zapper = await zapperRulesForCompilation()
        let distribution = ContentBlockerMappingService.plan(selectedFilters: selectedFilters, across: targets)
        let ordered = ContentBlockerMappingService.orderedForCompilation(selectedFilters)
        let target = blocker.target
        let compileStarted = Date()
        let outcome: ContentBlockerService.ContentBlockerTargetOutcome
        do {
            outcome = try await Self.withCancellableScope(blocker.scope, deadline: policy.deadline) {
                try ContentBlockerService.compileTargetRules(
                    filters: distribution.filtersByTarget[target] ?? [],
                    orderedSelectedFilters: ordered, targetInfo: target, allTargets: targets,
                    disabledSites: disabledSites, extraRulesText: target.slot == 5 ? zapper : nil,
                    groupIdentifier: GroupIdentifier.shared.value,
                    isCancelled: { Task.isCancelled }
                )
            }
        } catch is CancellationError where !Task.isCancelled {
            throw AutoUpdateError.backgroundBudgetExpired(
                phase: AutoUpdateBudgetPhase.conversionTarget,
                remainingSeconds: max(0, Int((policy.deadline?.timeIntervalSinceNow ?? 0).rounded(.down)))
            )
        }
        malloc_zone_pressure_relief(nil, 0)
        let compileSeconds = Date().timeIntervalSince(compileStarted)
        if outcome.truncatedRuleCount > 0 {
            throw Self.truncationError(target, dropped: outcome.truncatedRuleCount)
        }

        // Re-read disabled sites after compile so a site switch made in Safari during
        // conversion is not reverted when this blocker reloads.
        let postCompileDisabledSites = await getDisabledSites()
        if postCompileDisabledSites != disabledSites {
            _ = try? ContentBlockerService.fastUpdateDisabledSites(
                groupIdentifier: GroupIdentifier.shared.value,
                targetRulesFilename: target.rulesFilename,
                disabledSites: postCompileDisabledSites,
                includeAdvancedRules: false
            )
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
            let manager = ProtobufDataManager.shared
            return BlockingPauseStore.isPaused(.elementZapper)
                ? nil
                : ZapperContentBlockerRuleGenerator.generatedRulesText(
                    from: manager.getActiveZapperRulesByHost(),
                    excludingDisabledHosts: manager.getDisabledZapperDomains()
                )
        }
    }

    private static func truncationError(_ target: ContentBlockerTargetInfo, dropped: Int) -> ContentBlockerLimitError {
        ContentBlockerLimitError(message: String.localizedStringWithFormat(
            NSLocalizedString("%@ dropped %d rules at Safari's per-extension limit.", comment: "Truncated Safari rule count"),
            target.displayName, dropped))
    }

    /// Matches Apply's total-rule cap so background updates refuse oversized selections before planning.
    private static func conversionLimitError(_ selectedFilters: [FilterList]) -> ContentBlockerLimitError? {
        let rules = selectedFilters.reduce(0) { $0 + ($1.sourceRuleCount ?? 0) }
        guard rules > FilterListTooLargeError.maxApplyRules else { return nil }
        return ContentBlockerLimitError(message: String.localizedStringWithFormat(
            NSLocalizedString(
                "The enabled lists have %@ rules, more than wBlock can convert at once (%@). Turn off some lists and apply again.",
                comment: "Apply refused: too many rules across enabled lists"),
            rules.formatted(), FilterListTooLargeError.maxApplyRules.formatted()))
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
        if let limitError = Self.conversionLimitError(selectedFilters) { throw limitError }
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        let (initialDisabledSites, dataManager, blockedCount, zapper) = await MainActor.run {
            let manager = ProtobufDataManager.shared
            let disabled = DisabledSitesNormalizer.effectiveFilterDisabledDomains(
                master: manager.disabledSites,
                filterOnly: manager.filterDisabledSites
            )
            let zapperText: String? = BlockingPauseStore.isPaused(.elementZapper)
                ? nil
                : ZapperContentBlockerRuleGenerator.generatedRulesText(
                    from: manager.getActiveZapperRulesByHost(),
                    excludingDisabledHosts: manager.getDisabledZapperDomains()
                )
            return (disabled, manager, manager.isBlockedRequestCountEnabled, zapperText)
        }
        var disabledSites = initialDisabledSites
        let previousDNRSnapshot = RemoveParamDNRRuleGenerator.capturePublishedSnapshot(
            groupIdentifier: GroupIdentifier.shared.value
        )
        var dnrPublishedForRebuild = false
        func rollbackDNRIfNeeded() {
            guard dnrPublishedForRebuild, let previousDNRSnapshot else { return }
            dnrPublishedForRebuild = false
            RemoveParamDNRRuleGenerator.restorePublishedSnapshot(
                previousDNRSnapshot,
                groupIdentifier: GroupIdentifier.shared.value
            )
        }
        do {
            let summary = try RemoveParamDNRRuleGenerator.saveRules(for: selectedFilters, disabledSites: disabledSites, blockedCount: blockedCount, groupIdentifier: GroupIdentifier.shared.value)
            dnrPublishedForRebuild = true
            appendSharedLog("Prepared removeparam DNR rules: generated=\(summary.generatedRules) source=\(summary.removeParamRules) exceptions=\(summary.exceptionRules) skipped=\(summary.skippedRules) truncated=\(summary.truncatedRules)")
        } catch { appendSharedLog("Failed to prepare removeparam DNR rules: \(error.localizedDescription)") }
        let ordered = ContentBlockerMappingService.orderedForCompilation(selectedFilters)
        let byTarget = ContentBlockerMappingService.distribute(selectedFilters: selectedFilters, across: targets)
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
        var results = Dictionary(uniqueKeysWithValues: compiled.map { ($0.target.bundleIdentifier, $0) })

        // Element Zapper rules join slot 5 after list packing; if they push slot 5 over
        // Safari's limit, retry slot 5 without native Zapper rules so filter updates still apply.
        if zapper != nil,
           let slot5 = targets.first(where: { $0.slot == 5 }),
           let slot5Result = results[slot5.bundleIdentifier],
           slot5Result.sizeLimitError != nil || (slot5Result.outcome?.truncatedRuleCount ?? 0) > 0,
           let slot5Request = requests.first(where: { $0.target == slot5 }) {
            let withoutZapper = TargetCompilationRequest(
                target: slot5Request.target, filters: slot5Request.filters, allTargets: slot5Request.allTargets,
                disabledSites: slot5Request.disabledSites, orderedFilters: slot5Request.orderedFilters,
                extraRulesText: nil, deadline: slot5Request.deadline, minimumTime: slot5Request.minimumTime,
                isCancelled: slot5Request.isCancelled
            )
            if let retry = (await Self.compileTargets([withoutZapper])).first {
                results[slot5.bundleIdentifier] = retry
                appendSharedLog("Skipped native Element Zapper rules on \(slot5.displayName) to stay within Safari's limit")
            }
        }

        do {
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

            // Re-read disabled sites after compile so a site switch made in Safari during
            // conversion is not reverted when the rebuilt blockers reload.
            let postCompileDisabledSites = await getDisabledSites()
            if postCompileDisabledSites != disabledSites {
                disabledSites = postCompileDisabledSites
                for target in targets {
                    _ = try? ContentBlockerService.fastUpdateDisabledSites(
                        groupIdentifier: GroupIdentifier.shared.value,
                        targetRulesFilename: target.rulesFilename,
                        disabledSites: disabledSites,
                        includeAdvancedRules: false
                    )
                }
                _ = try? RemoveParamDNRRuleGenerator.saveDisabledSiteRules(
                    disabledSites,
                    groupIdentifier: GroupIdentifier.shared.value
                )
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
            dnrPublishedForRebuild = false
        } catch {
            rollbackDNRIfNeeded()
            throw error
        }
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
        let conversions = metrics.reduce(0) { $0 + $1.conversionMs }
        let reloads = metrics.reduce(0) { $0 + $1.reloadMs }
        let attempts = metrics.reduce(0) { $0 + $1.reloadAttempts }
        let safari = metrics.reduce(0) { $0 + $1.safariRules }
        let slow = metrics.max(by: { ($0.conversionMs + $0.reloadMs) < ($1.conversionMs + $1.reloadMs) }).map { "\($0.targetName)@\(formatDurationMs($0.conversionMs + $0.reloadMs))" } ?? "n/a"
        return RebuildAndReloadSummary(
            targetCount: metrics.count,
            cacheHits: hits,
            cacheMisses: max(0, metrics.count - hits),
            safariRulesTotal: safari,
            conversionDurationMs: conversions,
            reloadDurationMs: reloads,
            totalReloadAttempts: attempts,
            slowestTarget: slow,
            admittedSourceRuleCountsByFilterID: appliedSourceRuleCountsByFilterID
        )
    }

    // MARK: - Helpers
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
