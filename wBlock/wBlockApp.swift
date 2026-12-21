//
//  wBlockApp.swift
//  wBlock
//
//  Created by Alexander Skula on 5/23/25.
//

import SwiftUI
import wBlockCoreService

@MainActor
enum WBlockLaunchSetup {
    static func run() async {
        await ProtobufDataManager.shared.waitUntilLoaded()
        await UserScriptManager.shared.waitUntilReady()
    }
}

@main
struct wBlockApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #elseif os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    @StateObject private var filterManager = AppFilterManager()

    @Environment(\.scenePhase) private var scenePhase
    @State private var hasStartedLaunchSetup = false
    @State private var hasCompletedLaunchSetup = false

    #if os(macOS)
    @State private var showingRestartConfirmation = false
    #endif

    private func startLaunchSetupIfNeeded() {
        guard !hasStartedLaunchSetup else { return }
        hasStartedLaunchSetup = true

        Task {
            await WBlockLaunchSetup.run()
            // Wait for AppFilterManager's launch migrations (retired list cleanup,
            // custom copy folding, and handover recording) before seeding AppMode
            // or starting CloudSync so neither sees pre-migration 3.2.3 state.
            await filterManager.waitUntilReady()
            await MainActor.run {
                AppMode.seedIfNeeded(
                    hasCompletedOnboarding: ProtobufDataManager.shared.hasCompletedOnboarding,
                    hasCustomContent: AppMode.detectCustomContent(
                        filterLists: filterManager.filterLists,
                        isRetiredBuiltInURL: FilterListLoader.isRetiredBuiltInURL
                    )
                )
                hasCompletedLaunchSetup = true
                CloudSyncManager.shared.activateAfterLaunchSetup()
            }
        }
    }

    #if os(iOS)
    @ObservedObject private var homeActions = HomeScreenActions.shared
    @ObservedObject private var dataManager = ProtobufDataManager.shared

    private var readyForAction: Bool {
        hasCompletedLaunchSetup && scenePhase == .active && !filterManager.isReloadBusy
            && !filterManager.showingApplyProgressSheet
    }

    private func refreshShortcuts() {
        guard hasCompletedLaunchSetup else { return }
        homeActions.refresh(paused: filterManager.isBlockingPaused, onboarded: dataManager.hasCompletedOnboarding)
    }

    private func runPendingAction() {
        guard let action = homeActions.take(
            ready: readyForAction, onboarded: dataManager.hasCompletedOnboarding, paused: filterManager.isBlockingPaused
        ) else { return }
        Task {
            switch action {
            case .updateFilters: await filterManager.checkForUpdates(scope: .filters)
            case .checkUpdates: await filterManager.checkForUpdates()
            case .pause, .resume: await filterManager.setBlockingPaused(action == .pause)
            }
        }
    }
    #endif

    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic

    var body: some Scene {
        WindowGroup {
            ContentView(filterManager: filterManager)
                .modifier(AppAppearanceModifier(appearance: appearance))
                .modifier(HapticHostModifier())
                .onAppear {
                    #if os(macOS)
                    if HeadlessLaunch.isHeadlessProcess {
                        for window in NSApp.windows { window.orderOut(nil) }
                        return
                    }
                    #endif
                    appDelegate.filterManager = filterManager
                    CloudSyncManager.shared.attach(filterManager: filterManager)
                    if appDelegate.hasPendingApplyNotification {
                        appDelegate.hasPendingApplyNotification = false
                        NotificationCenter.default.post(name: .applyWBlockChangesNotification, object: nil)
                    }

                    startLaunchSetupIfNeeded()
                }
                .onChangeCompat(of: scenePhase) { _, newPhase in
                    if newPhase != .active {
                        filterManager.flushBasicAutoApplyIfNeeded()
                        return
                    }
                    guard hasCompletedLaunchSetup else { return }
                    Task { await filterManager.refreshRuleCountsOnForeground() }
                    Task { await CloudSyncManager.shared.syncNow(trigger: "AppActive") }
                }
                .onOpenURL { handleIncomingURL($0) }
                #if os(iOS)
                .onChangeCompat(of: homeActions.pending) { _ in runPendingAction() }
                .onChangeCompat(of: readyForAction) { _ in runPendingAction() }
                .onChangeCompat(of: hasCompletedLaunchSetup) { _ in refreshShortcuts() }
                .onChangeCompat(of: filterManager.isBlockingPaused) { _ in refreshShortcuts() }
                .onChangeCompat(of: dataManager.hasCompletedOnboarding) { _ in refreshShortcuts() }
                #endif
                #if os(macOS)
                .handlesExternalEvents(
                    preferring: Set(["open", "site-overrides", "subscribe", "abp:", "ubo:"]),
                    allowing: Set(["*"])
                )
                .alert("Restart Onboarding?", isPresented: $showingRestartConfirmation) {
                    Button("Cancel", role: .cancel) {}
                    Button("Restart", role: .destructive) {
                        Task { @MainActor in await filterManager.completeResetForOnboarding() }
                    }
                } message: {
                    Text("This will remove all filters, userscripts, and preferences, then relaunch the onboarding flow.")
                }
                #endif
        }
        #if os(macOS)
        .handlesExternalEvents(matching: Set(["open", "site-overrides", "subscribe", "abp:", "ubo:"]))
        #endif
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { post(.wBlockSelectTabRequest, 2) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            #if os(macOS)
            CommandGroup(after: .appInfo) {
                Button("Restart Onboarding") { showingRestartConfirmation = true }
            }
            #endif
            CommandGroup(replacing: .newItem) {
                Button("Add Filter List…") { post(.wBlockAddFilterListRequest) }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(appMode == .basic)
                Button("Add Userscript or Userstyle…") { post(.wBlockAddUserScriptRequest) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(appMode == .basic)
            }
            CommandGroup(after: .textEditing) {
                Button("Search") { post(.wBlockSearchRequest) }
                    .keyboardShortcut("l", modifiers: .command)
                    .disabled(appMode == .basic)
            }
            CommandGroup(before: .toolbar) {
                Button("Filters") { post(.wBlockSelectTabRequest, 0) }
                    .keyboardShortcut("1", modifiers: .command)
                Button(appMode == .basic ? "Extras" : "Userscripts") { post(.wBlockSelectTabRequest, 1) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Settings") { post(.wBlockSelectTabRequest, 2) }
                    .keyboardShortcut("3", modifiers: .command)
                Divider()
                Toggle("Show All Lists", isOn: Binding(
                    get: { appMode == .advanced },
                    set: { showAll in
                        let newMode: AppMode = showAll ? .advanced : .basic
                        if newMode != appMode { post(.wBlockSetAppModeRequest, newMode.rawValue) }
                    }
                ))
                Button("Show Enabled Only") { post(.wBlockToggleEnabledOnlyRequest) }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(appMode == .basic)
                Button("Logs") { post(.wBlockShowLogsRequest) }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                #if os(macOS)
                pauseBlockingButton
                #endif
                Divider()
            }
            CommandGroup(replacing: .help) {
                Link("FAQ", destination: SettingsView.faqURL)
                Link("Report Issues", destination: SettingsView.reportIssueURL)
                Link("Request a Feature", destination: SettingsView.featureRequestURL)
                Link("Contact Us", destination: SettingsView.contactURL)
                Link("Source Code", destination: SettingsView.sourceCodeURL)
            }
            CommandMenu("Updates") {
                Button("Update") { post(.wBlockUpdateRequest) }
                    .keyboardShortcut("r", modifiers: .command)
                Button("Check for Filter Updates") { post(.wBlockCheckFilterUpdatesRequest) }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                Button("Check for Userscript Updates") { post(.wBlockCheckScriptUpdatesRequest) }
                    .keyboardShortcut("r", modifiers: [.command, .option, .shift])
                Divider()
                Button("Apply Without Checking for Updates") { filterManager.forceApplyChanges() }
                Divider()
                pauseBlockingButton
            }
        }
    }

    private var pauseBlockingButton: some View {
        Button(filterManager.isBlockingPaused ? "Resume Blocking" : "Pause Blocking") {
            Task { await filterManager.setBlockingPaused(!filterManager.isBlockingPaused) }
        }
        .disabled(filterManager.isReloadBusy)
    }

    private func handleIncomingURL(_ url: URL) {
        if let subscription = FilterListSubscriptionLink.parse(url) {
            filterManager.pendingFilterSubscription = subscription
            return
        }
        guard url.scheme?.lowercased() == "wblockapp" else { return }
        #if os(iOS)
        if url.host == "update-filters" {
            homeActions.pending = .updateFilters
            return
        }
        #endif
        if url.host == "site-overrides" {
            let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "host" })?.value
            post(.wBlockOpenSiteOverridesRequest, host)
        }
    }

    private func post(_ name: Notification.Name, _ object: Any? = nil) {
        NotificationCenter.default.post(name: name, object: object)
    }
}
