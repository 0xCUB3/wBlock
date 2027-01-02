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
enum WBlockAppEntry {
    static func main() {
        #if os(macOS)
        if #available(macOS 13.0, *) {
            WBlockMacApp.main()
        } else {
            wBlockApp.main()
        }
        #else
        wBlockApp.main()
        #endif
    }
}

#if os(macOS)
@available(macOS 13.0, *)
struct WBlockMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var filterManager = AppFilterManager()
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic
    @State private var showingRestartConfirmation = false

    var body: some Scene {
        WindowGroup(id: WBlockWindowID.main) {
            WBlockRootContent(
                appDelegate: appDelegate,
                filterManager: filterManager,
                showingRestartConfirmation: $showingRestartConfirmation
            )
            .modifier(MacOpenWindowBridge(appDelegate: appDelegate))
        }
        .handlesExternalEvents(matching: Set(["open", "site-overrides", "subscribe", "abp:", "ubo:"]))
        .commands {
            WBlockCommands(
                appDelegate: appDelegate,
                filterManager: filterManager,
                appMode: appMode,
                showingRestartConfirmation: $showingRestartConfirmation,
                supportsNewTab: true
            )
        }
    }
}
#endif

struct wBlockApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #elseif os(iOS)
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif

    @StateObject private var filterManager = AppFilterManager()
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic

    #if os(macOS)
    @State private var showingRestartConfirmation = false
    #endif

    var body: some Scene {
        WindowGroup {
            #if os(macOS)
            WBlockRootContent(
                appDelegate: appDelegate,
                filterManager: filterManager,
                showingRestartConfirmation: $showingRestartConfirmation
            )
            #else
            WBlockRootContent(
                appDelegate: appDelegate,
                filterManager: filterManager
            )
            #endif
        }
        #if os(macOS)
        .handlesExternalEvents(matching: Set(["open", "site-overrides", "subscribe", "abp:", "ubo:"]))
        #endif
        .commands {
            #if os(macOS)
            WBlockCommands(
                appDelegate: appDelegate,
                filterManager: filterManager,
                appMode: appMode,
                showingRestartConfirmation: $showingRestartConfirmation,
                supportsNewTab: false
            )
            #else
            WBlockCommands(
                filterManager: filterManager,
                appMode: appMode
            )
            #endif
        }
    }
}

private struct WBlockRootContent: View {
    let appDelegate: AppDelegate
    @ObservedObject var filterManager: AppFilterManager
    #if os(macOS)
    @Binding var showingRestartConfirmation: Bool
    #endif

    @Environment(\.scenePhase) private var scenePhase
    @State private var hasStartedLaunchSetup = false
    @State private var hasCompletedLaunchSetup = false
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system

    @ObservedObject private var homeActions = HomeScreenActions.shared
    @ObservedObject private var dataManager = ProtobufDataManager.shared

    private var readyForAction: Bool {
        #if os(iOS)
        guard scenePhase == .active else { return false }
        #endif
        return hasCompletedLaunchSetup && !filterManager.isReloadBusy && !filterManager.showingApplyProgressSheet
    }

    #if os(iOS)
    private func refreshShortcuts() {
        guard hasCompletedLaunchSetup else { return }
        homeActions.refresh(paused: filterManager.isBlockingPaused, onboarded: dataManager.hasCompletedOnboarding)
    }
    #endif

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

    var body: some View {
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
            .onChangeCompat(of: homeActions.pending) { _ in runPendingAction() }
            .onChangeCompat(of: readyForAction) { _ in runPendingAction() }
            #if os(iOS)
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
            NotificationCenter.default.post(name: .wBlockOpenSiteOverridesRequest, object: host)
        }
    }
}

extension HomeScreenActions {
    /// For Home Screen shortcuts and widget buttons.
    func request(_ action: Action) {
        // Update progress and the paused state show on Filters. A cold launch already starts there.
        NotificationCenter.default.post(name: .wBlockSelectTabRequest, object: 0)
        pending = action
    }
}

private struct WBlockCommands: Commands {
    #if os(macOS)
    let appDelegate: AppDelegate
    #endif
    @ObservedObject var filterManager: AppFilterManager
    let appMode: AppMode
    #if os(macOS)
    @Binding var showingRestartConfirmation: Bool
    let supportsNewTab: Bool
    #endif

    var body: some Commands {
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
            #if os(macOS)
            if supportsNewTab {
                Button("New Tab") { appDelegate.requestNewTab() }
                    .keyboardShortcut("t", modifiers: .command)
                Divider()
            }
            #endif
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

    private var pauseBlockingButton: some View {
        Button(filterManager.isBlockingPaused ? "Resume Blocking" : "Pause Blocking") {
            Task { await filterManager.setBlockingPaused(!filterManager.isBlockingPaused) }
        }
        .disabled(filterManager.isReloadBusy)
    }

    private func post(_ name: Notification.Name, _ object: Any? = nil) {
        NotificationCenter.default.post(name: name, object: object)
    }
}

#if os(macOS)
private enum WBlockWindowID {
    static let main = "main"
}

@available(macOS 13.0, *)
private struct MacOpenWindowBridge: ViewModifier {
    let appDelegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            appDelegate.openNewTabHandler = {
                openWindow(id: WBlockWindowID.main)
            }
        }
    }
}

struct MacWindowTabHook: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> HookView {
        let view = HookView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: HookView, context: Context) {
        nsView.onWindow = onWindow
        nsView.reportWindowIfNeeded()
    }

    final class HookView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        private weak var lastReportedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportWindowIfNeeded()
        }

        func reportWindowIfNeeded() {
            guard let window, lastReportedWindow !== window else { return }
            lastReportedWindow = window
            onWindow?(window)
        }
    }
}
#endif
