//
//  AppDelegate.swift
//  wBlock
//
//  Created by Alexander Skula on 5/24/25.
//

import SwiftUI
import Combine
import os.log
#if os(macOS)
import Cocoa
import wBlockCoreService
#elseif os(iOS)
import UIKit
import UserNotifications
import BackgroundTasks
import wBlockCoreService
#endif

// Define the notification name globally or in a shared place
extension Notification.Name {
    static let applyWBlockChangesNotification = Notification.Name("applyWBlockChangesNotification_unique_identifier")
    /// Menu commands and hardware-keyboard shortcuts post these; ContentView
    /// routes them to whichever tab owns the sheet or search field.
    static let wBlockAddFilterListRequest = Notification.Name("wBlockAddFilterListRequest")
    static let wBlockAddUserScriptRequest = Notification.Name("wBlockAddUserScriptRequest")
    static let wBlockSearchRequest = Notification.Name("wBlockSearchRequest")
    /// Scoped update checks (#657): filters only or userscripts only.
    static let wBlockCheckFilterUpdatesRequest = Notification.Name("wBlockCheckFilterUpdatesRequest")
    static let wBlockCheckScriptUpdatesRequest = Notification.Name("wBlockCheckScriptUpdatesRequest")
    /// macOS menu bar items (#999). The tab request carries the tab index.
    static let wBlockSelectTabRequest = Notification.Name("wBlockSelectTabRequest")
    static let wBlockScrollFiltersToTopRequest = Notification.Name("wBlockScrollFiltersToTopRequest")
    static let wBlockUpdateRequest = Notification.Name("wBlockUpdateRequest")
    static let wBlockToggleEnabledOnlyRequest = Notification.Name("wBlockToggleEnabledOnlyRequest")
    static let wBlockShowLogsRequest = Notification.Name("wBlockShowLogsRequest")
    static let wBlockSetAppModeRequest = Notification.Name("wBlockSetAppModeRequest")
    /// Deep-link from the Safari popover to Site Overrides (optional host string in `object`).
    static let wBlockOpenSiteOverridesRequest = Notification.Name("wBlockOpenSiteOverridesRequest")
}
#if os(iOS)
private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

@MainActor
private final class BackgroundTaskHandle {
    private let application: UIApplication
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(application: UIApplication) { self.application = application }

    @discardableResult
    func start(name: String) -> Bool {
        identifier = application.beginBackgroundTask(withName: name) { [weak self] in
            os_log("Background task expired: %{public}@", type: .error, name)
            Task { @MainActor in self?.end() }
        }
        if identifier == .invalid {
            os_log("Failed to begin background task: %{public}@", type: .error, name)
            return false
        }
        return true
    }

    func end() {
        guard identifier != .invalid else { return }
        application.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif


@MainActor
class AppDelegate: NSObject {
    /// SwiftUI's delegate adaptor wraps this object, so `UIApplication.shared.delegate`
    /// is not an `AppDelegate` on iOS.
    private(set) static weak var current: AppDelegate?
    private var filterManagerWaiters: [CheckedContinuation<AppFilterManager, Never>] = []
    var filterManager: AppFilterManager? {
        didSet {
            guard let filterManager, !filterManagerWaiters.isEmpty else { return }
            let waiters = filterManagerWaiters
            filterManagerWaiters = []
            waiters.forEach { $0.resume(returning: filterManager) }
        }
    }
    var hasPendingApplyNotification = false
    /// Trigger saved when a foreground catch-up was skipped for an upgrade rebuild or active apply.
    private var deferredForegroundCatchUpTrigger: String?

    override init() {
        super.init()
        Self.current = self
    }

    // MARK: - Background Update Constants

    /// Time threshold (in seconds) for considering an update "due soon"
    private let dueSoonThresholdSeconds: TimeInterval = 300 // 5 minutes

    #if os(macOS)
    /// Percentage of interval used for scheduler tolerance (0.0-1.0)
    private let schedulerTolerancePercentage: Double = 0.2 // 20%
    /// Maximum tolerance in hours regardless of interval
    private let maxSchedulerToleranceHours: Double = 1.0
    /// Interval for periodic timer checks (in seconds)
    private let periodicTimerInterval: TimeInterval = 30 * 60 // 30 minutes
    /// macOS-only scheduler holder
    private var backgroundScheduler: NSBackgroundActivityScheduler?
    /// The interval `backgroundScheduler` was built with, so a settings change can rebuild it.
    private var scheduledAutoUpdateIntervalHours: Double?
    /// Periodic timer for regular update checks
    private var periodicUpdateTimer: Timer?
    private var lastAppLaunchCatchUpAt: Date?
    private var autoUpdateSaveObserver: AnyCancellable?
    private var lastObservedLaunchAgentDesiredState: Bool?
    private var mainWindowFrameRestorer: MainWindowFrameRestorer?
    var openNewTabHandler: (() -> Void)?
    private weak var pendingTabParentWindow: NSWindow?
    #endif

    #if os(iOS)
    private let backgroundTaskIdentifier = "com.alexanderskula.wblock.filter-update"
    private let backgroundProcessingIdentifier = "com.alexanderskula.wblock.filter-processing"

    #endif

    nonisolated static func shouldDeferForegroundCatchUp(skipReason: String) -> Bool {
        skipReason == "awaiting_app_upgrade" || skipReason == "foreground_apply"
    }

    nonisolated static func shouldLogAutoUpdateSchedule(
        logSchedule: Bool,
        isScheduleActive: Bool,
        outcome: SharedAutoUpdateManager.AutoUpdateRunOutcome
    ) -> Bool {
        guard logSchedule, isScheduleActive else { return false }
        if case .skipped(let reason) = outcome, reason == "auto_update_disabled" { return false }
        return true
    }

    func triggerDeferredForegroundCatchUpIfNeeded() {
        guard let trigger = deferredForegroundCatchUpTrigger else { return }
        deferredForegroundCatchUpTrigger = nil
        runForegroundAutoUpdate(trigger: trigger, forceWhenOverdue: true, logSchedule: false)
    }
}

private extension AppDelegate {
    func flushCloudSyncWithTimeout(nanoseconds: UInt64, completion: @escaping @MainActor () -> Void) {
        guard CloudSyncManager.shared.hasPendingUpload else { completion(); return }
        var finished = false
        let finishOnce: @MainActor () -> Void = {
            guard !finished else { return }
            finished = true
            completion()
        }
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanoseconds)
            finishOnce()
        }
        Task { @MainActor in
            await CloudSyncManager.shared.flushPendingUploadIfNeeded()
            timeoutTask.cancel()
            finishOnce()
        }
    }

    /// A catch-up that comes out over Safari's limit applies nothing; open the normal apply sheet.
    func showOverLimitFailure(after outcome: SharedAutoUpdateManager.AutoUpdateRunOutcome) {
        if case .overLimit = outcome { filterManager?.forceApplyChanges() }
    }

    func waitForFilterManagerReady() async {
        let manager: AppFilterManager = if let filterManager { filterManager }
        else { await withCheckedContinuation { filterManagerWaiters.append($0) } }
        await manager.waitUntilReady()
    }

    func runForegroundAutoUpdate(trigger: String, forceWhenOverdue: Bool, logSchedule: Bool) {
        #if os(macOS)
        guard !HeadlessLaunch.isHeadlessProcess else { return }
        #endif
        guard !BlockingPauseStore.isPaused(.filters) else { return }

        // Yield CPU so catch-up compilation doesn't stall scrolling right after launch.
        Task(priority: .utility) {
            await self.waitForFilterManagerReady()
            guard await MainActor.run(body: { ProtobufDataManager.shared.isAutoUpdateScheduleActive }) else { return }
            let status = await SharedAutoUpdateManager.shared.nextScheduleStatus()
            let isDueSoon = status.remaining.map { $0 < self.dueSoonThresholdSeconds } ?? false
            let shouldForce: Bool
            let catchUpReason: AutoUpdateDiagnosticResult?
            if forceWhenOverdue {
                shouldForce = status.isOverdue || (isDueSoon && !status.isRunning)
                catchUpReason = shouldForce ? (status.isOverdue ? .overdue : .dueSoon) : nil
            } else {
                let isSignificantlyOverdue = status.remaining == 0
                    && status.scheduledAt.map { Date().timeIntervalSince($0) > 3600 } ?? false
                shouldForce = isSignificantlyOverdue && !status.isRunning
                catchUpReason = shouldForce ? .overdue : nil
            }

            if shouldForce { os_log("App active with overdue/due update (%{public}@) - forcing update", type: .info, trigger) }
            let outcome = await SharedAutoUpdateManager.shared.maybeRunAutoUpdate(trigger: trigger, force: shouldForce)

            if case .skipped(let reason) = outcome {
                if Self.shouldDeferForegroundCatchUp(skipReason: reason) {
                    await MainActor.run { self.deferredForegroundCatchUpTrigger = trigger }
                }
            } else if let catchUpReason {
                await ProtobufDataManager.shared.recordAutoUpdateForegroundCatchUp(reason: catchUpReason)
            }

            await self.showOverLimitFailure(after: outcome)
            let isScheduleActive = await MainActor.run { ProtobufDataManager.shared.isAutoUpdateScheduleActive }
            if Self.shouldLogAutoUpdateSchedule(logSchedule: logSchedule, isScheduleActive: isScheduleActive, outcome: outcome) {
                let postRunStatus = await SharedAutoUpdateManager.shared.nextScheduleStatus()
                await ConcurrentLogManager.shared.info(.autoUpdate, scheduleMessage(from: postRunStatus), metadata: [:])
            }
        }
    }

    func configuredAutoUpdateIntervalHours() -> Double {
        BackgroundUpdateSchedule.intervalHours(ProtobufDataManager.shared.autoUpdateIntervalHours)
    }
}

#if os(iOS)
/// Claims the single completion a background task may report. Synchronous, so the
/// expiration handler can claim and complete without waiting on other work.
private final class BGTaskCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var didComplete = false

    func claimCompletion() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !didComplete else { return false }
        didComplete = true
        return true
    }
}
#endif

// MARK: - Shared helper for schedule log formatting (platform-agnostic)
fileprivate func scheduleMessage(from status: SharedAutoUpdateManager.AutoUpdateStatus) -> String {
    var message = ""
    if let scheduledAt = status.scheduledAt, let remaining = status.remaining {
        if status.isRunning {
            message = LocalizedStrings.text("Auto-update: currently running")
        } else if status.isOverdue {
            message = LocalizedStrings.text("Auto-update: overdue (will run on next trigger)")
        } else if remaining == 0 {
            message = LocalizedStrings.text("Auto-update: due now (will run on next trigger)")
        } else {
            let hrs = Int(remaining) / 3600
            let mins = (Int(remaining) % 3600) / 60
            let secs = Int(remaining) % 60
            message = LocalizedStrings.format("Auto-update: next in %dh %dm %ds", hrs, mins, secs)
        }
        message += LocalizedStrings.format(" · Scheduled: %@", LogDateFormatters.exportTimeFormatter.string(from: scheduledAt))
    } else {
        message = LocalizedStrings.format("Auto-update: no prior run yet (interval=%dh)", status.intervalHours)
    }

    if let lastSuccessful = status.lastSuccessful {
        message += LocalizedStrings.format(" · Last success: %@", LogDateFormatters.exportTimeFormatter.string(from: lastSuccessful))
    }

    return message
}

#if os(macOS)
extension AppDelegate: NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // A headless run hides its only window at launch; it quits itself when done.
        !HeadlessLaunch.isHeadlessProcess
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let filterManager, filterManager.hasUnappliedChanges else {
            return flushPendingSavesBeforeTerminate()
        }

        let alert = NSAlert()
        alert.messageText = LocalizedStrings.text("Unapplied Filter Changes", comment: "Quit confirmation title")
        alert.informativeText = LocalizedStrings.text("You have unapplied filter changes. Do you want to apply them before quitting?", comment: "Quit confirmation message")
        alert.addButton(withTitle: LocalizedStrings.text("Apply Changes and Quit", comment: "Quit confirmation primary action"))
        alert.addButton(withTitle: LocalizedStrings.text("Quit Without Applying", comment: "Quit confirmation destructive action"))
        alert.alertStyle = .warning

        if alert.runModal() == .alertFirstButtonReturn {
            finishTerminationAfterFlushing(applyFirst: true)
            return .terminateLater
        }
        return flushPendingSavesBeforeTerminate()
    }

    private func flushPendingSavesBeforeTerminate() -> NSApplication.TerminateReply {
        guard filterManager?.pendingSaveTask != nil || ProtobufDataManager.shared.hasPendingSave
            || CloudSyncManager.shared.hasPendingUpload else { return .terminateNow }
        finishTerminationAfterFlushing(applyFirst: false)
        return .terminateLater
    }

    private func finishTerminationAfterFlushing(applyFirst: Bool) {
        Task { @MainActor in
            if applyFirst, let filterManager {
                filterManager.showBackgroundApplyProgress()
                while filterManager.isApplyInFlight { try? await Task.sleep(nanoseconds: 100_000_000) }
                var appliedCleanly = !filterManager.hasUnappliedChanges
                if !appliedCleanly {
                    let started = await filterManager.performFilterUpdate(showProgress: true, checkForUpdates: false, downloadMissing: true)
                    appliedCleanly = started && filterManager.lastApplySucceeded && !filterManager.hasError && !filterManager.hasUnappliedChanges
                }
                guard appliedCleanly else {
                    NSApp.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            await filterManager?.flushPendingSaveNow()
            _ = await ProtobufDataManager.shared.saveDataImmediately()
            flushCloudSyncWithTimeout(nanoseconds: 3_000_000_000) {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        mainWindowFrameRestorer?.saveAdoptedWindow()
        Task { await ConcurrentLogManager.shared.persistNow() }

        // Clean up periodic timer
        periodicUpdateTimer?.invalidate()
        periodicUpdateTimer = nil

        backgroundScheduler?.invalidate()
        backgroundScheduler = nil

        // Flush any pending coalesced filter list saves
        filterManager?.flushPendingSave()

        // Flush any pending protobuf saves
        ProtobufDataManager.shared.saveData()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Reduce AppKit's ~1.5-2s default tooltip delay so toolbar button
        // labels (Pause Blocking, Check for Updates, etc.) appear promptly.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 250])
        // A headless launch from the Safari extension (#528) must never show
        // a Dock icon or a window. Accessory policy has to be set before the
        // scene machinery creates the window.
        if HeadlessLaunch.isHeadlessProcess {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let reason = HeadlessLaunch.reason() {
            runHeadlessUpdateAndQuit(reason: reason)
            return
        }
        Task { await ConcurrentLogManager.shared.logLaunch() }
        let mainWindowFrameRestorer = MainWindowFrameRestorer()
        mainWindowFrameRestorer.install(application: NSApp)
        self.mainWindowFrameRestorer = mainWindowFrameRestorer

        UserScriptManager.invalidateDocumentStartExecutionCache()
        // Setup periodic auto-update system for macOS
        setupMacOSAutoUpdate()
        observeMacOSAutoUpdateSettingSaves()
        Task { @MainActor in
            await reconcileMacOSLaunchAgentRegistration(reason: "Launch")
        }

        // Opportunistic update on app launch
        lastAppLaunchCatchUpAt = Date()
        runForegroundAutoUpdate(trigger: "AppLaunch", forceWhenOverdue: false, logSchedule: true)
    }
    
    func applicationWillBecomeActive(_ notification: Notification) {
        if let launchedAt = lastAppLaunchCatchUpAt, Date().timeIntervalSince(launchedAt) < 5 {
            return
        }
        runForegroundAutoUpdate(trigger: "BecomeActive", forceWhenOverdue: true, logSchedule: false)
    }
    
    // MARK: - macOS Auto-Update System
    
    @MainActor private func setupMacOSAutoUpdate() {
        // More aggressive periodic trigger while app is running; tolerance lets macOS coalesce timer wakes.
        let timer = Timer.scheduledTimer(withTimeInterval: periodicTimerInterval, repeats: true) { [weak self] _ in
            Task { await self?.runMacOSBackgroundUpdate(trigger: "PeriodicTimer") }
        }
        timer.tolerance = 5 * 60
        periodicUpdateTimer = timer

        scheduleMacOSBackgroundActivity()
    }

    /// Builds the macOS background activity at the configured interval. Runs again when the
    /// interval changes, so the new value applies without a relaunch.
    @MainActor private func scheduleMacOSBackgroundActivity() {
        let intervalHours = configuredAutoUpdateIntervalHours()
        backgroundScheduler?.invalidate()

        let scheduler = NSBackgroundActivityScheduler(identifier: "com.alexanderskula.wblock.filterupdate")
        scheduler.repeats = true
        scheduler.interval = intervalHours * 60 * 60 // Use configured interval
        scheduler.tolerance = min(intervalHours * schedulerTolerancePercentage, maxSchedulerToleranceHours) * 60 * 60
        scheduler.qualityOfService = .utility
        scheduler.schedule { [weak self] completion in
            Task {
                await self?.runMacOSBackgroundUpdate(trigger: "BackgroundActivityScheduler")
                completion(NSBackgroundActivityScheduler.Result.finished)
            }
        }
        self.backgroundScheduler = scheduler
        scheduledAutoUpdateIntervalHours = intervalHours
    }

    @MainActor private func observeMacOSAutoUpdateSettingSaves() {
        autoUpdateSaveObserver = ProtobufDataManager.shared.didSaveData
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                Task { @MainActor in
                    await self?.reconcileMacOSLaunchAgentRegistration(reason: "SavedSettings")
                    if self?.configuredAutoUpdateIntervalHours() != self?.scheduledAutoUpdateIntervalHours {
                        self?.scheduleMacOSBackgroundActivity()
                    }
                }
            }
    }

    @MainActor private func reconcileMacOSLaunchAgentRegistration(reason: String) async {
        await ProtobufDataManager.shared.waitUntilLoaded()
        let dataManager = ProtobufDataManager.shared
        let desired = dataManager.isAutoUpdateScheduleActive && !dataManager.backgroundAgentDisabled
        guard lastObservedLaunchAgentDesiredState != desired || reason == "Launch" else { return }

        let status = AutoUpdateLaunchAgentManager.shared.reconcileWithAutoUpdateSetting(desired)
        if status.satisfies(desiredEnabled: desired) {
            lastObservedLaunchAgentDesiredState = desired
        }
        os_log(
            "Launch agent reconciliation (%{public}@): %{public}@",
            type: .info,
            reason,
            status.detail
        )
    }


    private func runMacOSBackgroundUpdate(trigger: String) async {
        await ProtobufDataManager.shared.waitUntilLoaded()
        guard await MainActor.run(body: { ProtobufDataManager.shared.isAutoUpdateScheduleActive }) else { return }
        let status = await SharedAutoUpdateManager.shared.nextScheduleStatus()
        _ = await SharedAutoUpdateManager.shared.maybeRunAutoUpdate(trigger: trigger, force: status.isOverdue && !status.isRunning)
    }

    private func runHeadlessUpdateAndQuit(reason: HeadlessLaunch.Reason) {
        for window in NSApp.windows { window.orderOut(nil) }
        Task { @MainActor in
            await ConcurrentLogManager.shared.info(.autoUpdate, "Headless launch from Safari extension", metadata: ["reason": reason.rawValue])
            let popupClaim = FilterUpdatePopupStatus.consumeUpdateRequest()
            if popupClaim != nil || reason == .stagedDownloads {
                let outcome = await SharedAutoUpdateManager.shared.maybeRunAutoUpdate(trigger: "Headless-\(reason.rawValue)", force: true)
                await ConcurrentLogManager.shared.info(.autoUpdate, "Headless update finished", metadata: ["reason": reason.rawValue, "outcome": "\(outcome)"])
                if reason == .stagedDownloads {
                    switch outcome {
                    case .completed:
                        HeadlessLaunch.recordAutoRebuildLaunchOutcome(.rebuildSucceeded)
                    case .skipped(reason: "already_running"), .skipped(reason: "awaiting_app_upgrade"):
                        break
                    default:
                        HeadlessLaunch.recordAutoRebuildLaunchOutcome(.rebuildFailed)
                    }
                }
                if let popupClaim { FilterUpdatePopupStatus.finish(outcome, claim: popupClaim) }
            }
            await ConcurrentLogManager.shared.persistNow()
            _ = await ProtobufDataManager.shared.saveDataImmediately()
            NSApp.terminate(nil)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: { url in
            guard let scheme = url.scheme?.lowercased() else { return false }
            return scheme == "wblockapp" || FilterListSubscriptionLink.parse(url) != nil
        }) else { return }
        // The popup's Update Filters button wakes the app only so it can run
        // the queued update; pulling focus away from Safari for that is what
        // users complain about. Everything else still brings the app forward.
        if url.scheme?.lowercased() == "wblockapp", url.host == "update-filters" { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func newWindowForTab(_ sender: Any?) {
        requestNewTab()
    }

    func requestNewTab() {
        guard let openNewTabHandler else { return }
        if let candidate = NSApp.keyWindow ?? NSApp.mainWindow,
           !(candidate is NSPanel),
           candidate.styleMask.contains(.titled),
           candidate.sheetParent == nil {
            pendingTabParentWindow = candidate
        } else {
            pendingTabParentWindow = nil
        }
        openNewTabHandler()
    }

    func attachPendingTabIfNeeded(_ window: NSWindow) {
        window.tabbingIdentifier = "wBlock.main"
        guard let parent = pendingTabParentWindow,
              parent !== window,
              !(window is NSPanel),
              window.styleMask.contains(.titled),
              window.sheetParent == nil else { return }
        pendingTabParentWindow = nil
        guard window.tabGroup !== parent.tabGroup else { return }
        parent.addTabbedWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
    }

}

#endif

#if os(iOS)
extension AppDelegate: UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = session.configuration
        guard session.role == .windowApplication else { return configuration }
        if let shortcut = options.shortcutItem {
            HomeScreenActions.shared.pending = HomeScreenActions.Action(rawValue: shortcut.type)
        }
        configuration.delegateClass = ShortcutSceneDelegate.self
        return configuration
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // Back app-group file locks with a real UIApplication background task on iOS
        // so RunningBoard does not suspend the app while an App Group flock is held (0xdead10cc).
        let appBox = UncheckedSendableBox(value: application)
        SuspensionGuard.installProcessActivityProvider { body in
            let stateLock = NSLock()
            var taskID: UIBackgroundTaskIdentifier = .invalid
            var expiring = false
            var ended = false
            let endTask: @Sendable (_ fromExpiration: Bool) -> Void = { fromExpiration in
                stateLock.lock()
                if !fromExpiration && expiring {
                    stateLock.unlock()
                    return
                }
                let id = taskID
                guard !ended else { stateLock.unlock(); return }
                ended = true
                taskID = .invalid
                stateLock.unlock()
                guard id != .invalid else { return }
                appBox.value.endBackgroundTask(id)
            }
            let id = appBox.value.beginBackgroundTask(withName: "wBlock app group lock") {
                stateLock.lock()
                expiring = true
                stateLock.unlock()
                DispatchQueue.global(qos: .userInitiated).async {
                    body(true)
                    endTask(true)
                }
            }
            stateLock.lock()
            if ended {
                stateLock.unlock()
                if id != .invalid { appBox.value.endBackgroundTask(id) }
                return
            }
            taskID = id
            stateLock.unlock()
            DispatchQueue.global(qos: .userInitiated).async {
                body(id == .invalid)
                endTask(id == .invalid)
            }
        }

        UNUserNotificationCenter.current().delegate = self
        Task { await ConcurrentLogManager.shared.logLaunch() }

        // Register background tasks for filter updates (refresh + processing)
        registerBackgroundTasks()

        // Scene-based SwiftUI apps never receive the app-level active and
        // background delegate callbacks, only their notifications (#891).
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)

        // Schedule only after the persisted interval and due date have loaded.
        Task { @MainActor in
            await rescheduleBackgroundTasks(reason: "Launch")
        }
        PortraitOrientationLock.apply()
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        PortraitOrientationLock.mask
    }

    @objc private func appDidBecomeActive() {
        // Run opportunistic updates only when app is active (not during background launches).
        runForegroundAutoUpdate(trigger: "BecomeActive", forceWhenOverdue: true, logSchedule: true)
    }
    
    @objc private func appDidEnterBackground() {
        // Run rescheduling, log persistence, and protobuf/iCloud flush inside ONE
        // background task so no untracked Task holds an App Group FileLock after
        // the background task ends (0xdead10cc).
        flushDataForBackgroundTransition(reason: "EnterBackground", reschedule: true)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        flushDataForBackgroundTransition(reason: "Terminate", reschedule: false)
    }

    // MARK: - Background Task Management

    private func flushDataForBackgroundTransition(reason: String, reschedule: Bool) {
        let backgroundTask = BackgroundTaskHandle(application: .shared)
        let didStartBackgroundTask = backgroundTask.start(name: "wBlock background flush: \(reason)")

        Task { @MainActor in
            if reschedule { await rescheduleBackgroundTasks(reason: reason) }
            await filterManager?.flushPendingSaveNow()
            if !(await ProtobufDataManager.shared.saveDataImmediately()) {
                os_log("Failed to flush protobuf data during %{public}@", type: .error, reason)
            }
            await ConcurrentLogManager.shared.persistNow()
            flushCloudSyncWithTimeout(nanoseconds: 5_000_000_000) {
                if didStartBackgroundTask { backgroundTask.end() }
            }
        }
    }

    private func registerBackgroundTasks() {
        func register<T: BGTask>(_ identifier: String, as _: T.Type, kind: AutoUpdateDiagnosticTaskKind, trigger: String) {
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
                guard let typed = task as? T else {
                    os_log("Unexpected BGTask type for %{public}@ (%{public}@)", type: .error, identifier, String(describing: type(of: task)))
                    task.setTaskCompleted(success: false)
                    return
                }
                self.handleBackgroundTask(typed, kind: kind, trigger: trigger)
            }
            if !registered { os_log("Failed to register BG task identifier %{public}@", type: .error, identifier) }
        }
        register(backgroundTaskIdentifier, as: BGAppRefreshTask.self, kind: .appRefresh, trigger: "BGAppRefreshTask")
        register(backgroundProcessingIdentifier, as: BGProcessingTask.self, kind: .processing, trigger: "BGProcessingTask")
    }

    private func scheduleBackgroundUpdate(request: BGTaskRequest, kind: AutoUpdateDiagnosticTaskKind) async {
        let data = ProtobufDataManager.shared
        await data.waitUntilLoaded()
        guard data.isAutoUpdateScheduleActive else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: request.identifier)
            return
        }
        let now = Date()
        var dueDate = BackgroundUpdateSchedule.earliestBeginDate(
            now: now,
            intervalHours: configuredAutoUpdateIntervalHours(),
            nextEligibleTime: data.autoUpdateNextEligibleTime,
            lastCheckTime: data.autoUpdateLastCheckTime
        )
        // Avoid a tight 60-second BGTask spin while waiting for the user to open 4.0 once.
        if !SharedAutoUpdateManager.appHasAppliedCurrentVersion() {
            dueDate = max(dueDate, now.addingTimeInterval(3600))
        }
        let delaySeconds = dueDate.timeIntervalSince(now)
        request.earliestBeginDate = dueDate
        do {
            // Submitting the same identifier replaces the pending request.
            // Cancelling first would lose it if submission failed.
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
            } else {
                try BGTaskScheduler.shared.submit(request)
            }
            #else
            try BGTaskScheduler.shared.submit(request)
            #endif
            if kind == .processing {
                os_log("Background processing task scheduled successfully (delay: %.1f hrs)", type: .info, delaySeconds / 3600)
            } else {
                os_log("Background filter update task scheduled successfully (delay: %.1f hrs)", type: .info, delaySeconds / 3600)
            }
            await ProtobufDataManager.shared.recordAutoUpdateTaskScheduleAttempt(
                kind,
                result: .submitted
            )
        } catch let error as NSError {
            let details = taskScheduleFailureDetails(for: error)
            Task {
                await ConcurrentLogManager.shared.error(
                    .autoUpdate,
                    LocalizedStrings.text("Failed to schedule background update"),
                    error: error,
                    metadata: ["task": request.identifier]
                )
            }
            os_log("Failed to schedule %{public}@: %{public}@", type: .error, request.identifier, details.message)
            await ProtobufDataManager.shared.recordAutoUpdateTaskScheduleAttempt(
                kind,
                result: details.result,
                error: details.message
            )
        }
    }
    
    private func taskScheduleFailureDetails(for error: NSError) -> (result: AutoUpdateDiagnosticResult, message: String) {
        guard error.domain == BGTaskScheduler.errorDomain else { return (.submitFailed, error.localizedDescription) }
        switch BGTaskScheduler.Error.Code(rawValue: error.code) {
        case .unavailable: return (.unavailable, "Background tasks unavailable")
        case .tooManyPendingTaskRequests: return (.tooManyPending, "Too many pending tasks")
        case .notPermitted: return (.schedulerError, "Background task not permitted: " + error.localizedDescription)
        default: return (.schedulerError, error.localizedDescription)
        }
    }

    /// The run's budget. Inside a BGTask `backgroundTimeRemaining` reads as a huge value, so it
    /// only tightens the budget when it is a real, small number.
    @MainActor
    private func backgroundAutoUpdateDeadline(kind: AutoUpdateDiagnosticTaskKind) -> Date {
        let budget: TimeInterval = kind == .processing ? 180 : 25
        var deadline = Date().addingTimeInterval(budget)
        let remaining = UIApplication.shared.backgroundTimeRemaining
        if remaining.isFinite, remaining < 600 {
            deadline = min(deadline, Date().addingTimeInterval(max(0, remaining - 3)))
        }
        return deadline
    }

    private func diagnosticResult(for outcome: SharedAutoUpdateManager.AutoUpdateRunOutcome) -> AutoUpdateDiagnosticResult {
        switch outcome {
        case .completed, .skipped: .completed
        case .cancelled: .timedOut
        case .deferred: .deferred
        case .failed, .overLimit: .failed
        @unknown default: .failed
        }
    }

    private func handleBackgroundTask(_ task: BGTask, kind: AutoUpdateDiagnosticTaskKind, trigger: String) {
        let taskLabel = task.identifier
        os_log("%{public}@ started", type: .info, taskLabel)
        let completionState = BGTaskCompletionState()
        let updateTask = Task {
            let policy: SharedAutoUpdateManager.AutoUpdateExecutionPolicy = .background(
                trigger: trigger, deadline: self.backgroundAutoUpdateDeadline(kind: kind), allowsFullRebuild: kind == .processing
            )
            await self.rescheduleBackgroundTasks(reason: trigger)
            guard !Task.isCancelled else { return }
            await ProtobufDataManager.shared.recordAutoUpdateTaskStart(kind)
            let outcome = await SharedAutoUpdateManager.shared.maybeRunAutoUpdate(trigger: trigger, policy: policy)
            let success = outcome.isSuccessfulForBackgroundTask
            let result = diagnosticResult(for: outcome)

            switch outcome {
            case .completed, .skipped: os_log("%{public}@ completed successfully", type: .info, taskLabel)
            case let .deferred(phase): os_log("%{public}@ deferred at %{public}@", type: .info, taskLabel, phase)
            case let .failed(message): os_log("%{public}@ failed: %{public}@", type: .error, taskLabel, message)
            case .overLimit(let message): os_log("%{public}@ over limit: %{public}@", type: .error, taskLabel, message)
            case .cancelled: os_log("%{public}@ cancelled", type: .default, taskLabel)
            @unknown default: os_log("%{public}@ failed with an unknown outcome", type: .error, taskLabel)
            }

            guard completionState.claimCompletion() else { return }
            await ProtobufDataManager.shared.recordAutoUpdateTaskCompletion(kind, result: result)
            await self.rescheduleBackgroundTasks(reason: trigger)
            task.setTaskCompleted(success: success)
        }

        task.expirationHandler = {
            os_log("%{public}@ expired", type: .default, taskLabel)
            updateTask.cancel()
            guard completionState.claimCompletion() else { return }
            task.setTaskCompleted(success: false)
        }
    }

    private func rescheduleBackgroundTasks(reason: String) async {
        await ProtobufDataManager.shared.waitUntilLoaded()
        guard ProtobufDataManager.shared.isAutoUpdateScheduleActive else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: backgroundTaskIdentifier)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: backgroundProcessingIdentifier)
            os_log("Auto-update disabled; canceled background tasks (%{public}@)", type: .info, reason)
            return
        }
        await scheduleBackgroundUpdate(request: BGAppRefreshTaskRequest(identifier: backgroundTaskIdentifier), kind: .appRefresh)
        let processing = BGProcessingTaskRequest(identifier: backgroundProcessingIdentifier)
        processing.requiresNetworkConnectivity = true
        processing.requiresExternalPower = false
        await scheduleBackgroundUpdate(request: processing, kind: .processing)
        os_log("Rescheduled background tasks (%{public}@)", type: .info, reason)
    }
}

extension AppDelegate: @preconcurrency UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo

        if let actionType = userInfo["action_type"] as? String, actionType == "apply_wblock_changes" {
            if filterManager != nil {
                NotificationCenter.default.post(name: .applyWBlockChangesNotification, object: nil)
            } else {
                hasPendingApplyNotification = true
            }
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([]) // Don't show alert if app is open, or choose .banner, .list, .sound
    }
}
#endif
