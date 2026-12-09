//
//  ContentView.swift
//  wBlock
//
//  Created by Alexander Skula on 5/23/25.
//

import Combine
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import wBlockCoreService

#if os(iOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

struct ContentView: View {
    @ObservedObject var filterManager: AppFilterManager
    @StateObject private var userScriptManager = UserScriptManager.shared
    @StateObject private var safariHealth = SafariHealthMonitor()
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic
    // Not observed: every save would redraw the whole list. The two values
    // read here are followed on their own below.
    private let dataManager = ProtobufDataManager.shared
    @State private var filterLastModified = ProtobufDataManager.shared.filterLastModified
    enum AddFilterSheetPresentation: Identifiable, Equatable {
        case manual
        case subscription(FilterListSubscriptionLink)

        var id: String {
            switch self {
            case .manual:
                return "manual"
            case .subscription(let link):
                return "subscription:\(link.location.absoluteString)|\(link.title ?? "")"
            }
        }

        var subscription: FilterListSubscriptionLink? {
            if case .subscription(let link) = self { return link }
            return nil
        }
    }

    @State private var addFilterSheetPresentation: AddFilterSheetPresentation?
    @State private var showingHealthDetail = false
    @State private var isBasicHeroVisible = true
    @State private var downloadingFilterIDs: Set<UUID> = []
    @State private var showingFilterDownloadError = false
    @AppStorage(ListDisplayOrder.filtersEnabledOnlyKey) private var showOnlyEnabledLists = false
    @AppStorage(ListDisplayOrder.filtersKey) private var filterDisplayOrder = Data()
    @State private var filterSearchText = ""
    @State private var showFilterSearch = false
    private struct SelectedFilterInfo: Identifiable {
        let filter: FilterList
        var tab: FilterInfoView.Tab = .info
        var id: UUID { filter.id }
    }

    @State private var editingCustomFilter: FilterList?
    @State private var selectedFilterInfo: SelectedFilterInfo?
    @State private var selectedFilterRules: FilterList?
    @State private var selectedCategoryInfo: FilterListCategory?
    @State private var isForeignFiltersExpanded = ProtobufDataManager.shared.isForeignFiltersExpanded
    // Keep a disabled row within reach so its switch can be turned back on.
    @State private var recentlyDisabledForeignFilterIDs: Set<UUID> = []
    @State private var showingCapacityPopover = false
    // Only AppTabView observes selection. A tab click must not invalidate every row.
    @State private var tabSelection = AppTabSelection()
    private var selectedTab: Int {
        get { tabSelection.value }
        nonmutating set { tabSelection.value = newValue }
    }

    // Prepared off the main actor: every progress publish re-renders this view,
    // and sorting the catalog there stalled older iPads until the watchdog fired (#860).
    @State private var filterPresentation = FilterListPresentation()
    @Environment(\.locale) private var locale

    private var filterPresentationInput: FilterListPresentation.Input {
        .init(filters: filterManager.filterLists, order: filterDisplayOrder,
              searchText: filterSearchText, enabledOnly: showOnlyEnabledLists,
              localeIdentifier: locale.identifier, downloadedIDs: filterManager.downloadedFilterIDs,
              lastModified: filterLastModified)
    }
    @State private var pendingEssentialFilter: FilterList?
    @State private var pendingRiskyEnable: RiskyFilterEnable?
    /// Monotonic tokens handed to the Userscripts tab so a ⌘⇧N or ⌘L that
    /// arrives before that tab has been built is still honored on appear.
    @State private var addUserScriptRequest = 0
    @State private var userScriptSearchRequest = 0
    @State private var filtersScrollToTopToken = 0
    @State private var showingLogs = false
    @State private var layoutTransitionTask: Task<Void, Never>?
    @State private var deferredModeFlushTask: Task<Void, Never>?
    @State private var modeSwitchState = AppModeSwitchState()
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var enabledListsCount: Int {
        filterManager.filterLists.filter { $0.isSelected }.count
    }

    /// Total source rules from selected filters (handles nil gracefully)
    private var sourceRulesCount: Int {
        filterManager.filterLists
            .filter { $0.isSelected }
            .reduce(0) { $0 + ($1.sourceRuleCount ?? 0) }
    }

    /// Safari rules applied to content blockers (the count that matters for limits)
    private var appliedSafariRulesCount: Int {
        filterManager.lastRuleCount
    }

    /// Paused filters load empty blockers, so neither count means anything.
    private var filtersPaused: Bool {
        filterManager.pausedComponents.contains(.filters)
    }

    /// Whether filters have been applied at least once
    private var hasAppliedFilters: Bool {
        filterManager.lastRuleCount > 0
    }

    private var hasPendingChanges: Bool {
        filterManager.hasUnappliedChanges
    }

    private var showsApply: Bool {
        hasPendingChanges && !filterManager.isLoading && !filterManager.isAutoUpdateRunning
    }
    /// showsApply, changed inside an animation so the toolbar glass morphs as
    /// Apply splits off and rejoins (#1087, #1098).
    @State private var splitsApply = false

    private var worstSafariCapacityFraction: Double {
        guard !filtersPaused, hasAppliedFilters else { return 0 }
        return max(filterManager.safariRuleCapacityFraction, filterManager.maxSafariSlotFraction)
    }

    private var applyChangesSymbolName: String {
        "arrow.triangle.2.circlepath"
    }

    private var categorizedFilters: [(category: FilterListCategory, filters: [FilterList])] {
        filterPresentation.sections.map { ($0.category, $0.filters) }
    }

    /// Invisible zero-size buttons that surface hardware-keyboard shortcuts.
    /// SwiftUI keeps delivering key events to them even though they render
    /// nothing, so the same shortcuts work on macOS and on iOS with an
    /// attached hardware keyboard.
    private var keyboardShortcutHandlers: some View {
        Group {
            // macOS and iPadOS get these from the menu bar (wBlockApp.commands),
            // so the hidden buttons only exist for iPhone hardware keyboards.
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone {
            Button {
                guard !filterManager.isLoading,
                    !filterManager.showingApplyProgressSheet
                else { return }
                applyPendingChanges()
            } label: {
                Color.clear
            }
            .keyboardShortcut("r", modifiers: .command)

            Button {
                selectedTab = 0
            } label: {
                Color.clear
            }
            .keyboardShortcut("1", modifiers: .command)

            Button {
                selectedTab = 1
            } label: {
                Color.clear
            }
            .keyboardShortcut("2", modifiers: .command)

            Button {
                selectedTab = 2
            } label: {
                Color.clear
            }
            .keyboardShortcut("3", modifiers: .command)

            Button {
                NotificationCenter.default.post(name: .wBlockAddFilterListRequest, object: nil)
            } label: {
                Color.clear
            }
            .keyboardShortcut("n", modifiers: .command)

            Button {
                NotificationCenter.default.post(name: .wBlockAddUserScriptRequest, object: nil)
            } label: {
                Color.clear
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

            Button {
                NotificationCenter.default.post(name: .wBlockSearchRequest, object: nil)
            } label: {
                Color.clear
            }
            .keyboardShortcut("l", modifiers: .command)

            Button {
                NotificationCenter.default.post(name: .wBlockCheckFilterUpdatesRequest, object: nil)
            } label: {
                Color.clear
            }
            .keyboardShortcut("r", modifiers: [.command, .option])

            Button {
                NotificationCenter.default.post(name: .wBlockCheckScriptUpdatesRequest, object: nil)
            } label: {
                Color.clear
            }
            .keyboardShortcut("r", modifiers: [.command, .option, .shift])
            }
            #endif
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private var latestFilterUpdateDate: Date? {
        let fromLists = filterManager.filterLists.compactMap(\.lastUpdated).max()
        let autoTs = dataManager.autoUpdateLastSuccessfulTime
        let fromAuto = autoTs > 0 ? Date(timeIntervalSince1970: TimeInterval(autoTs)) : nil
        switch (fromLists, fromAuto) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private var healthStatus: SafariHealthStatus {
        safariHealth.status(filterManager: filterManager, lastUpdatedDate: latestFilterUpdateDate)
    }

    private var showPausedBottomAccessory: Bool {
        guard filterManager.isBlockingPaused else { return false }
        // Basic Filters already surfaces paused protection in ProtectionHero with its own Resume button.
        if appMode == .basic && tabSelection.value == 0 {
            return false
        }
        return true
    }

    private var showBasicBottomAccessory: Bool {
        #if os(iOS)
        guard appMode == .basic,
              !healthStatus.isProtected,
              healthStatus != .applying,
              healthStatus != .checkingForUpdates
        else { return false }
        // Keep Filters owned solely by ProtectionHero so scrolling never resizes
        // the iOS 26 floating tab bar mid-scroll; show the accessory on Extras/Settings.
        if tabSelection.value == 0 || healthStatus.isPaused {
            return false
        }
        return true
        #else
        return false
        #endif
    }

    private var showBottomAccessory: Bool {
        showPausedBottomAccessory || showBasicBottomAccessory
    }

    private func handleHealthAction(_ action: SafariHealthStatus.Action) {
        switch action {
        case .openSafariSettings:
            SafariExtensionSetupSupport.openScriptsExtensionSettings()
        case .resume:
            Task { await filterManager.setBlockingPaused(false) }
        case .reviewRuleLimit:
            showingCapacityPopover = true
        case .tryAgain:
            if !filterManager.failedReloadTargets.isEmpty {
                filterManager.retryFailedReloads()
            } else {
                filterManager.forceApplyChanges()
            }
        }
    }

    private struct CapacityPopoverItem: Identifiable {
        let id = "safariRuleCapacity"
    }

    private var capacityPopoverItem: Binding<CapacityPopoverItem?> {
        Binding(
            get: { showingCapacityPopover ? CapacityPopoverItem() : nil },
            set: { showingCapacityPopover = ($0 != nil) }
        )
    }

    private func clearFilterPopoverSelections() {
        selectedFilterInfo = nil
        selectedCategoryInfo = nil
        showingCapacityPopover = false
    }

    private func switchAppMode(to newMode: AppMode, fromToggle: Bool = false) {
        layoutTransitionTask?.cancel()
        layoutTransitionTask = nil
        if modeSwitchState.activeMode != appMode && modeSwitchState.pendingMode == nil {
            modeSwitchState.activeMode = appMode
        }
        let transition = AppModeSwitchReducer.reduce(
            modeSwitchState,
            event: .requestSwitch(target: newMode, needsFlush: true)
        )
        modeSwitchState = transition.state
        guard let targetMode = modeSwitchState.pendingMode else { return }
        let generation = modeSwitchState.generation
        clearFilterPopoverSelections()
        filterSearchText = ""
        showFilterSearch = false
        if !fromToggle {
            Haptics.play(.tap)
        }
        layoutTransitionTask = Task { @MainActor in
            if fromToggle {
                // Let the native switch thumb finish gliding before rebuilding off-screen tabs.
                try? await Task.sleep(nanoseconds: 140_000_000)
                guard !Task.isCancelled else { return }
            }
            let committed = AppModeSwitchReducer.reduce(modeSwitchState, event: .commit(generation: generation))
            modeSwitchState = committed.state
            guard committed.didCommit else { return }
            #if os(macOS)
            // Swap without overlapping macOS Form/List and NSToolbar animations,
            // which crashes AppKit when triggered inside a grouped Form row action.
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                appMode = targetMode
            }
            #else
            if fromToggle {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    appMode = targetMode
                }
            } else {
                withMotion(.fade, reduceMotion: reduceMotion) {
                    appMode = targetMode
                }
            }
            #endif
        }
    }

    var body: some View {
        tabRootView
            .onReceive(tabSelection.$value.removeDuplicates().dropFirst()) { _ in
                selectedFilterInfo = nil
                selectedCategoryInfo = nil
                filterSearchText = ""
                showFilterSearch = false
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockAddFilterListRequest)) { _ in
                guard appMode == .advanced else { return }
                selectedTab = 0
                addFilterSheetPresentation = .manual
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockAddUserScriptRequest)) { _ in
                guard appMode == .advanced else { return }
                selectedTab = 1
                addUserScriptRequest += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockSearchRequest)) { _ in
                guard appMode == .advanced else { return }
                if selectedTab == 1 {
                    userScriptSearchRequest += 1
                } else {
                    selectedTab = 0
                    showFilterSearch = true
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockCheckFilterUpdatesRequest)) { _ in
                checkForUpdates(scope: .filters)
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockCheckScriptUpdatesRequest)) { _ in
                checkForUpdates(scope: .scripts)
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockSelectTabRequest)) { note in
                if let tab = note.object as? Int { selectedTab = tab }
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockScrollFiltersToTopRequest)) { _ in
                filtersScrollToTopToken += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockUpdateRequest)) { _ in
                guard !filterManager.isLoading, !filterManager.showingApplyProgressSheet else { return }
                applyPendingChanges()
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockToggleEnabledOnlyRequest)) { _ in
                guard appMode == .advanced else { return }
                if selectedTab == 0 { showOnlyEnabledLists.toggle() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockShowLogsRequest)) { _ in
                showingLogs = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockOpenSiteOverridesRequest)) { _ in
                selectedTab = 2
            }
            .onReceive(dataManager.isForeignFiltersExpandedChanges) { newValue in
                guard isForeignFiltersExpanded != newValue else { return }
                isForeignFiltersExpanded = newValue
            }
            .onReceive(dataManager.filterLastModifiedChanges) { newValue in
                guard filterLastModified != newValue else { return }
                filterLastModified = newValue
            }
            .onChangeCompat(of: isForeignFiltersExpanded) { _, newValue in
                recentlyDisabledForeignFilterIDs.removeAll()
                guard dataManager.isForeignFiltersExpanded != newValue else { return }
                Task {
                    await dataManager.setIsForeignFiltersExpanded(newValue)
                }
            }
            .onChangeCompat(of: filterManager.appliedSelectedFilterIDs) { _, current in
                guard !recentlyDisabledForeignFilterIDs.isSubset(of: current) else { return }
                recentlyDisabledForeignFilterIDs.formIntersection(current)
            }
            .onChangeCompat(of: recentlyDisabledForeignFilterIDs.isEmpty ? [] : filterManager.selectedFilterIDs) { _, selected in
                guard !recentlyDisabledForeignFilterIDs.isDisjoint(with: selected) else { return }
                recentlyDisabledForeignFilterIDs.subtract(selected)
            }
    }

    private var tabRootView: some View {
        AppTabView(
            selection: tabSelection,
            filters: filtersView,
            userscripts: userscriptsView,
            settings: settingsView,
            secondTabTitle: appMode == .basic ? "Extras" : "Userscripts",
            tabBarIdentity: appMode.rawValue,
            isBottomAccessoryEnabled: showBottomAccessory
        ) {
            if showPausedBottomAccessory {
                PauseBlockingBanner(filterManager: filterManager)
            } else {
                SafariHealthBottomAccessory(
                    status: healthStatus,
                    onTap: { showingHealthDetail = true },
                    onAction: handleHealthAction
                )
            }
        }
        .background(keyboardShortcutHandlers)
        .keyboardScrollingCompat()
        .onAppear {
            safariHealth.startIfNeeded()
        }
        .onChangeCompat(of: scenePhase) { _, newPhase in
            safariHealth.setSceneActive(newPhase == .active)
        }
        .onReceive(NotificationCenter.default.publisher(for: .wBlockSetAppModeRequest)) { notification in
            guard let raw = notification.object as? String,
                  let requested = AppMode(rawValue: raw) else { return }
            switchAppMode(to: requested)
        }
        .onChangeCompat(of: appMode) { _, newMode in
            modeSwitchState.activeMode = newMode
            clearFilterPopoverSelections()
            filterSearchText = ""
            showFilterSearch = false
            filterManager.showingAppliedBanner = false
            filterManager.showingNoUpdatesAlert = false
            deferredModeFlushTask?.cancel()
            deferredModeFlushTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 380_000_000)
                guard !Task.isCancelled else { return }
                filterManager.flushBasicAutoApplyIfNeeded(includeUnqueued: newMode == .basic)
            }
        }
        .sheet(isPresented: $showingHealthDetail) {
            SafariHealthDetailView(
                filterManager: filterManager,
                safariHealth: safariHealth,
                status: healthStatus,
                lastUpdatedDate: latestFilterUpdateDate,
                onCheckForUpdates: { checkForUpdates(scope: .all) }
            )
        }
        .task(id: filterPresentationInput) {
            let input = filterPresentationInput
            if let prepared = try? await FilterListPresentation.prepare(input),
               !Task.isCancelled, input == filterPresentationInput,
               !prepared.showsSameRows(as: filterPresentation) {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { filterPresentation = prepared }
            }
        }
        .modifier(
            ContentModifiers(
                filterManager: filterManager,
                userScriptManager: userScriptManager,
                dataManager: dataManager,
                applyProgress: filterManager.applyProgressViewModel,
                addFilterSheetPresentation: $addFilterSheetPresentation,
                scenePhase: scenePhase
            ))
        .sheet(item: $editingCustomFilter) { filter in
            EditCustomFilterView(filterManager: filterManager, filter: filter)
        }
        .sheet(item: $selectedFilterRules) { filter in
            if filter.isInlineUserList {
                EditUserListView(filterManager: filterManager, filter: filter)
            } else {
                FilterRulesView(filter: filter, filterManager: filterManager)
            }
        }
        .sheet(isPresented: $showingLogs) {
            #if os(iOS)
            LogsView { showingLogs = false }
            #else
            SheetContainer {
                SheetHeader(title: "Logs") { showingLogs = false }
                LogsView()
            }
            .frame(width: 700, height: 500)
            #endif
        }
        .alert("Error", isPresented: $showingFilterDownloadError) {
            Button("OK", role: .cancel) { filterManager.downloadTooLarge = nil }
        } message: {
            if let tooLarge = filterManager.downloadTooLarge {
                Text(Self.tooLargeMessage(tooLarge))
            } else {
                Text("Couldn't download this filter list. It was kept as not downloaded.")
            }
        }
        .alert("Disable Essential Filter?", isPresented: Binding(
            get: { pendingEssentialFilter != nil },
            set: { if !$0 { pendingEssentialFilter = nil } }
        ), presenting: pendingEssentialFilter) { filter in
            Button("Cancel", role: .cancel) { pendingEssentialFilter = nil }
            Button("Disable", role: .destructive) {
                setFilterRowSelection(filter, selected: false)
                pendingEssentialFilter = nil
            }
        } message: { _ in
            Text("This filter is essential protection. Disabling it may reduce blocking.")
        }
        // The info sheet shows its own copy; presenting this one too would
        // dismiss the sheet and then the alert with it.
        .riskyFilterAlert(selectedFilterInfo == nil ? $pendingRiskyEnable : .constant(nil))
    }

    private func applyPendingChanges() {
        guard !filterManager.isLoading else { return }
        filterManager.applyOrCheckForUpdates()
    }

    /// Scoped manual check (#657): only filters or only userscripts, so one
    /// side can be refreshed without touching the other.
    private func checkForUpdates(scope: AppFilterManager.UpdateCheckScope) {
        guard !filterManager.isLoading, !filterManager.showingApplyProgressSheet else { return }
        Task { await filterManager.checkForUpdates(scope: scope, presentation: .blocking) }
    }

    private var applyChangesToolbarButton: some View {
        #if os(macOS)
        applyOrUpdateButton
            .modifier(ApplySplitTracking(showsApply: showsApply, splitsApply: $splitsApply))
        #else
        updateToolbarButton
            .modifier(ApplySplitTracking(showsApply: showsApply, splitsApply: $splitsApply))
        #endif
    }

    #if os(macOS)
    @ViewBuilder
    private var applyOrUpdateButton: some View {
        if splitsApply {
            // A menu, which AppKit draws in a capsule of its own, so Apply
            // splits off from Pause and Update (#1087). A click applies; a
            // long press or right-click shows the apply variants (#651).
            Menu { scopedUpdateMenuItems } label: {
                Text("Apply").fontWeight(.semibold)
            } primaryAction: { applyPendingChanges() }
            .menuIndicator(.hidden)
            .accessibilityLabel(Text("Apply Changes"))
            .help(Text("Apply your pending changes"))
        } else {
            updateToolbarButton
        }
    }
    #endif

    private var updateToolbarButton: some View {
        let isBusy = filterManager.isLoading || filterManager.isAutoUpdateRunning
        // The spinner sits in the round icon's frame. Sizing it to the hidden
        // Apply word stretched the button into an empty pill during a run
        // that started with changes pending, such as the post-upgrade rebuild.
        return ApplyChangesButton(
            isDisabled: isBusy,
            hasPendingChanges: hasPendingChanges,
            onTap: {
                Haptics.play(.tap)
                applyPendingChanges()
            },
            onBusyTap: filterManager.showBackgroundApplyProgress
        ) {
            #if os(iOS)
            ApplyChangesToolbarLabel(
                hasPendingChanges: showsApply,
                symbolName: applyChangesSymbolName
            )
            #else
            Label("Update", systemImage: applyChangesSymbolName)
            #endif
        }
        #if os(macOS)
        // Right-click exposes the apply variants (#651); iOS uses pull-to-refresh
        // on each tab.
        .contextMenu { scopedUpdateMenuItems }
        #endif
    }

    @ViewBuilder
    private var scopedUpdateMenuItems: some View {
        Button("Check for Filter Updates") { checkForUpdates(scope: .filters) }
        Button("Check for Userscript Updates") { checkForUpdates(scope: .scripts) }
        Divider()
        Button("Apply Without Checking for Updates") { filterManager.forceApplyChanges() }
            .disabled(filterManager.isLoading)
        if !filterManager.failedReloadTargets.isEmpty {
            Button {
                filterManager.retryFailedReloads()
            } label: {
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString("Retry %d failed extension(s)", comment: "Summary button that reloads only the blockers that failed"),
                        filterManager.failedReloadTargets.count
                    )
                )
            }
            .disabled(filterManager.isLoading)
        }
    }

    @ViewBuilder
    private var filtersView: some View {
        #if os(macOS)
        CompatibleNavigationStack(requiresNavigationView: false) {
            filtersTabContent
        }
        .frame(
            minWidth: 480, idealWidth: 540, maxWidth: .infinity,
            minHeight: 550, idealHeight: 720, maxHeight: .infinity
        )
        #else
        if #available(iOS 18.0, *) {
            filtersTabContent
        } else {
            CompatibleNavigationStack(requiresNavigationView: false) {
                filtersTabContent
            }
        }
        #endif
    }

    private var filtersTabContent: some View {
        Group {
            if appMode == .basic {
                BasicFiltersView(
                    filterManager: filterManager,
                    safariHealth: safariHealth,
                    lastUpdatedDate: latestFilterUpdateDate,
                    onOpenHealthDetail: { showingHealthDetail = true },
                    onCheckForUpdates: {
                        guard !filterManager.isLoading else { return }
                        Task { await filterManager.checkForUpdates(scope: .all, presentation: .refresh, autoApply: true) }
                    },
                    onHealthAction: handleHealthAction,
                    onHeroVisibilityChange: { visible in
                        if isBasicHeroVisible != visible { isBasicHeroVisible = visible }
                    }
                )
                .infoPresentation(item: capacityPopoverItem, arrowEdge: .bottom) { _ in
                    RuleCapacityPopoverView(filterManager: filterManager)
                }
                #if os(iOS)
                .topScrollEdgeEffectCompat()
                #endif
                .modifier(basicToolbar)
                #if os(iOS)
                .transition(.opacity)
                #endif
            } else {
                nativeFiltersListView
                    .modifier(topBanners)
                    #if os(iOS)
                    .searchableCompat(
                        text: $filterSearchText,
                        isPresented: $showFilterSearch,
                        prompt: "Search filters"
                    )
                    #endif
                    // Inside the stack, like Userscripts; iOS ignores toolbar items attached outside it.
                    .modifier(filtersToolbar)
                    .infoPresentation(item: $selectedFilterInfo, content: filterInfoContent)
                    .infoPresentation(item: $selectedCategoryInfo, content: filterCategoryInfoContent)
                    #if os(macOS)
                    .infoPresentation(item: capacityPopoverItem, arrowEdge: .bottom) { _ in
                        RuleCapacityPopoverView(filterManager: filterManager)
                    }
                    #endif
                    #if os(iOS)
                    .transition(.opacity)
                    #endif
            }
        }
        #if os(iOS)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var basicToolbar: some ViewModifier {
        BasicActionsToolbar {
            basicUpdateToolbarButton
        } leading: {
            PauseBlockingButton(filterManager: filterManager)
        }
    }

    private var basicUpdateToolbarButton: some View {
        let isBusy = filterManager.isLoading || filterManager.isAutoUpdateRunning
        let heroShowsProgress = tabSelection.value == 0 && isBasicHeroVisible
        return ApplyChangesButton(
            isDisabled: isBusy,
            hasPendingChanges: false,
            showsSpinner: !heroShowsProgress,
            onTap: {
                guard !filterManager.isLoading else { return }
                Haptics.play(.tap)
                Task { await filterManager.checkForUpdates(scope: .all, presentation: .refresh, autoApply: true) }
            },
            onBusyTap: filterManager.showBackgroundApplyProgress
        ) {
            #if os(iOS)
            Image(systemName: applyChangesSymbolName)
            #else
            Label("Update", systemImage: applyChangesSymbolName)
            #endif
        }
    }

    private var filtersToolbar: some ViewModifier {
        ListActionsToolbar(
            searchText: $filterSearchText,
            focusRequest: $showFilterSearch,
            showEnabledOnly: $showOnlyEnabledLists,
            searchPrompt: "Search filters",
            splitsApply: splitsApply
        ) {
            Button {
                addFilterSheetPresentation = .manual
            } label: {
                Label("Add Filter", systemImage: "plus")
            }
            .help("Add Filter")
        } apply: {
            applyChangesToolbarButton
        } leading: {
            PauseBlockingButton(filterManager: filterManager)
        }
    }

    private var nativeFiltersListView: some View {
        #if os(iOS)
        let sections = categorizedFilters
        return ScrollViewReader { proxy in
            List {
                Section {
                    statsCardsView
                        .unifiedTabCardSectionRow()
                        .id("filters-top")
                }

                ForEach(sections, id: \.category) { item in
                    if item.category == .annoyances {
                        // One card per topic; the category title heads the first.
                        let groups = AnnoyanceTopic.groups(item.filters)
                        ForEach(groups, id: \.topic) { group in
                            ContentListSection {
                                if group.topic == groups.first?.topic {
                                    VStack(alignment: .leading, spacing: 14) {
                                        categoryHeader(item.category)
                                        ListTopicHeader(title: group.topic.title)
                                    }
                                } else {
                                    ListTopicHeader(title: group.topic.title)
                                }
                            } content: {
                                filterRows(group.filters)
                            }
                        }
                    } else {
                        ContentListSection { categoryHeader(item.category) } content: {
                            filterRows(item.category == .foreign ? visibleForeignFilters(item.filters) : item.filters)
                        }
                    }
                }
            }
            .unifiedTabListStyle()
            .topScrollEdgeEffectCompat()
            .refreshable {
                guard !filterManager.isLoading else { return }
                await filterManager.checkForUpdates(scope: .filters, presentation: .refresh)
            }
            .onChangeCompat(of: filtersScrollToTopToken) { _, _ in
                proxy.scrollTo("filters-top", anchor: .top)
                DispatchQueue.main.async {
                    proxy.scrollTo("filters-top", anchor: .top)
                }
            }
        }
        #else
        MacReorderableList(
            sections: macFilterSections,
            header: AnyView(statsCardsView.padding(.horizontal, 20).padding(.top, 20)),
            scrollToTopToken: filtersScrollToTopToken,
            onMove: commitFilterMove
        )
        .scrollingUnderToolbar()
        #endif
    }

    @ViewBuilder
    private var userscriptsView: some View {
        #if os(macOS)
        CompatibleNavigationStack(requiresNavigationView: false) {
            userscriptsTabContent
        }
        #else
        if #available(iOS 18.0, *) {
            userscriptsTabContent
        } else {
            CompatibleNavigationStack(requiresNavigationView: false) {
                userscriptsTabContent
            }
        }
        #endif
    }

    private var userscriptsTabContent: some View {
        Group {
            if appMode == .basic {
                BasicExtrasView(
                    userScriptManager: userScriptManager,
                    filterManager: filterManager,
                    onRefresh: {
                        guard !filterManager.isLoading else { return }
                        await filterManager.checkForUpdates(scope: .scripts, presentation: .refresh)
                    }
                )
                #if os(iOS)
                .topScrollEdgeEffectCompat()
                #endif
                .modifier(basicToolbar)
                #if os(iOS)
                .transition(.opacity)
                #endif
            } else {
                UserScriptManagerView(
                    userScriptManager: userScriptManager,
                    tabSelection: tabSelection,
                    addRequest: addUserScriptRequest,
                    searchRequest: userScriptSearchRequest,
                    onRefresh: {
                        guard !filterManager.isLoading else { return }
                        await filterManager.checkForUpdates(scope: .scripts, presentation: .refresh)
                    },
                    applyButton: AnyView(applyChangesToolbarButton),
                    splitsApply: splitsApply,
                    pauseButton: AnyView(PauseBlockingButton(filterManager: filterManager)),
                    isApplying: filterManager.showingApplyProgressSheet
                )
                .modifier(topBanners)
                #if os(iOS)
                .transition(.opacity)
                #endif
            }
        }
        #if os(iOS)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var settingsView: some View {
        SettingsView(
            filterManager: filterManager,
            onSwitchAppMode: { switchAppMode(to: $0, fromToggle: true) }
        )
    }

    private var topBanners: some ViewModifier {
        let showsDegradedBanner = safariHealth.isDegraded && healthStatus.isExtensionDegraded
        return ProgressBanners(
            filterManager: filterManager,
            applyProgress: filterManager.applyProgressViewModel,
            hasLeading: showsDegradedBanner
        ) {
            if showsDegradedBanner {
                SafariHealthCompactBanner(
                    status: healthStatus,
                    onTapDetail: { showingHealthDetail = true },
                    onOpenSettings: { SafariExtensionSetupSupport.openScriptsExtensionSettings() }
                )
            }
        }
    }

    private var statsCardsView: some View {
        let worstFraction = worstSafariCapacityFraction
        let isUnapplied = !filtersPaused && enabledListsCount > 0 && !hasAppliedFilters
        let warningColor: Color? = (!filtersPaused && hasAppliedFilters)
            ? (worstFraction >= 0.9 ? .red : (worstFraction >= 0.8 ? .orange : nil))
            : nil

        let rulesValueText: String = filtersPaused
            ? String(localized: "Paused")
            : enabledListsCount == 0
            ? 0.formatted()
            : isUnapplied
            ? (sourceRulesCount > 0 ? "~\(sourceRulesCount.formatted())" : 0.formatted())
            : appliedSafariRulesCount.formatted()

        let rulesValueColor: Color = (filtersPaused || enabledListsCount == 0 || isUnapplied)
            ? .secondary
            : (warningColor ?? .primary)

        return StatsCardsView {
            Button {
                Haptics.play(.toggle)
                showOnlyEnabledLists.toggle()
            } label: {
                StatCard(
                    title: "Enabled",
                    value: enabledListsCount.formatted(),
                    icon: showOnlyEnabledLists ? "checkmark.circle.fill" : "checkmark.circle",
                    valueColor: enabledListsCount > 0 ? .primary : .secondary,
                    isActive: showOnlyEnabledLists
                )
            }
            .buttonStyle(.plain)
            .noFocusRingCompat()
            .accessibilityAddTraits(showOnlyEnabledLists ? .isSelected : [])
            .accessibilityHint(Text(showOnlyEnabledLists ? "Show all filter lists" : "Show enabled filter lists only"))

            Button {
                showingCapacityPopover = true
            } label: {
                StatCard(
                    title: "Safari Rules",
                    value: rulesValueText,
                    icon: "shield.lefthalf.filled",
                    valueColor: rulesValueColor,
                    showsDisclosure: true,
                    warningColor: warningColor
                )
            }
            .buttonStyle(.plain)
            .noFocusRingCompat()
            #if os(macOS)
            .infoPopoverAnchor(CapacityPopoverItem().id)
            #else
            .sheet(isPresented: $showingCapacityPopover) {
                RuleCapacityPopoverView(filterManager: filterManager)
            }
            #endif
        }
    }

    private func categoryHeader(_ category: FilterListCategory) -> some View {
        let pickerTitle = FilterCategorySupport.pickerButtonTitle(for: category)
        let needsReset = FilterCategorySupport.needsResetToRecommended(for: category, in: filterManager.filterLists)
        let actionTitle: LocalizedStringKey? = pickerTitle.map { LocalizedStringKey($0) }
            ?? (needsReset ? "Reset to Recommended" : nil)
        let action: (() -> Void)? = if pickerTitle != nil {
            { selectedCategoryInfo = category }
        } else if needsReset {
            {
                let ids = Set(FilterCategorySupport.recommendedFilters(for: category, in: filterManager.filterLists).map(\.id))
                enableRecommended(ids, in: category)
            }
        } else {
            nil
        }
        return ListCategoryHeader(title: LocalizedStringKey(category.localizedName),
                           subtitle: Self.categorySubtitle(for: category),
                           isExpanded: foreignExpansion(for: category),
                           trailingActionTitle: actionTitle,
                           trailingAction: action,
                           trailingAnchorID: pickerTitle == nil ? nil : category.id)
    }

    private static func categorySubtitle(for category: FilterListCategory) -> LocalizedStringKey? {
        switch category {
        case .ads: "Blocks most ads on websites and videos."
        case .privacy: "Stops most trackers that follow you around the web and strips tracking from links."
        case .security: "Blocks sites known to carry malware, scams, and phishing attempts."
        case .annoyances: "Hides cookie banners, popups, social widgets, and other distractions."
        case .foreign: "Language-specific ad and tracker lists for non-English websites."
        case .multipurpose: "All-in-one lists combining ad, tracker, and malware blocking."
        case .experimental: "Stricter or specialized lists that may break some sites."
        case .custom: "Filter lists and custom rules you added yourself."
        default: nil
        }
    }

    // The Foreign section is the one collapsible category; its disclosure lives
    // in the header on both platforms now that macOS no longer renders
    // AppKit's outline cell.
    private func foreignExpansion(for category: FilterListCategory) -> Binding<Bool>? {
        guard category == .foreign, !filterPresentation.enabledOnly, !filterPresentation.isSearching else { return nil }
        return $isForeignFiltersExpanded
    }

    private func visibleForeignFilters(_ filters: [FilterList]) -> [FilterList] {
        if filterPresentation.enabledOnly || isForeignFiltersExpanded || filterPresentation.isSearching { return filters }
        // The snapshot can still hold the old selection after a toggle.
        let visibleIDs = filterManager.selectedFilterIDs.union(recentlyDisabledForeignFilterIDs)
        return filters.filter { visibleIDs.contains($0.id) }
    }

    private func setFilterRowSelection(_ filter: FilterList, selected: Bool) {
        guard filterManager.setFilterListSelection(id: filter.id, selected: selected),
              filter.category == .foreign else { return }
        if selected {
            recentlyDisabledForeignFilterIDs.remove(filter.id)
        } else if !isForeignFiltersExpanded, !showOnlyEnabledLists,
                  !filterPresentation.enabledOnly, !filterPresentation.isSearching {
            recentlyDisabledForeignFilterIDs.insert(filter.id)
        }
    }

    private func enableRecommended(_ ids: Set<UUID>, in category: FilterListCategory) {
        if category == .foreign { recentlyDisabledForeignFilterIDs.removeAll() }
        for filter in filterManager.filterLists where filter.category == category {
            // A list not downloaded yet downloads now, like its own switch, so
            // its row turns on at once instead of after Apply (#1098).
            if ids.contains(filter.id), !filterManager.downloadedFilterIDs.contains(filter.id) {
                downloadFilter(filter)
            } else {
                filterManager.setFilterListSelection(id: filter.id, selected: ids.contains(filter.id))
            }
        }
        filterManager.flushPendingSave()
    }

    /// Confirm risky built-in lists before enabling or downloading them.
    /// The alert is attached to the info sheet too, because an open sheet blocks alerts from the view underneath.
    /// Returns whether `enable` ran now, so the info sheet stays open for the alert instead of dismissing under it.
    @discardableResult
    private func confirmingExperimental(_ filter: FilterList, _ enable: @escaping () -> Void) -> Bool {
        if let warning = RiskyFilterEnable(filter: filter, enable: enable) {
            pendingRiskyEnable = warning
            return false
        }
        enable()
        return true
    }

    private func downloadFilter(_ filter: FilterList) {
        guard filter.isRemoteURL, !filterManager.isLoading,
              !downloadingFilterIDs.contains(filter.id),
              !filterManager.loader.filterFileExists(filter) else { return }
        downloadingFilterIDs.insert(filter.id)
        Task {
            let succeeded = await filterManager.filterUpdater.fetchAndProcessFilter(filter)
            let current = filterManager.filterLists.first(where: { $0.id == filter.id })
            // One transaction, so the switch fades in already on instead of snapping.
            withMotion(.fade, reduceMotion: reduceMotion) {
                downloadingFilterIDs.remove(filter.id)
                if succeeded, let current {
                    // The switch enables the list only after its content is persisted.
                    setFilterRowSelection(current, selected: true)
                }
            }
            guard let current else { return }
            if succeeded {
                filterManager.saveFilterListsCoalesced()
                if current.isSelected { filterManager.markNonSelectionChangesPending() }
            } else {
                showingFilterDownloadError = true
            }
        }
    }

    /// Why a list was refused, with the limits, so a huge list gets an answer
    /// instead of a crash.
    static func tooLargeMessage(_ error: FilterListTooLargeError) -> String {
        let limit = FilterListTooLargeError.maxRules.formatted()
        guard let count = error.ruleCount else {
            return LocalizedStrings.format(
                "This list is too large for wBlock to convert. Lists can have up to %@ rules, and Safari holds 150,000 per blocker.",
                comment: "Download refused: list over the size limit", limit)
        }
        return LocalizedStrings.format(
            "This list has %@ rules, more than wBlock can convert. Lists can have up to %@ rules, and Safari holds 150,000 per blocker.",
            comment: "Download refused: list over the rule limit", count.formatted(), limit)
    }

    private var orderedFilters: [FilterList] {
        FilterListPresentation.ordered(filterManager.filterLists, order: filterDisplayOrder)
    }

    private func moveFilter(_ id: UUID, to category: FilterListCategory, annoyanceTopic: AnnoyanceTopic? = nil) {
        guard category != .foreign,
              let index = filterManager.filterLists.firstIndex(where: { $0.id == id }) else { return }
        let existing = filterManager.filterLists[index]
        guard existing.category != .foreign else { return }
        let newTopic = category == .annoyances
            ? AnnoyanceTopic.storedValue(annoyanceTopic ?? .other, category: .annoyances)
            : nil
        guard existing.category != category || existing.annoyanceTopic != newTopic else { return }
        let categoryChanged = existing.category != category
        filterManager.filterLists[index].category = category
        filterManager.filterLists[index].annoyanceTopic = newTopic
        filterManager.saveFilterListsCoalesced()
        if categoryChanged {
            // Moving a list back to where it was applied clears Apply again (#953).
            filterManager.refreshPendingChanges()
        }
    }

    @ViewBuilder
    private func filterRows(_ filters: [FilterList]) -> some View {
        ReorderableRows(items: filters,
                        allItems: { orderedFilters }, order: $filterDisplayOrder) { filter in
            filterRowView(for: filter)
        }
    }

    private func filterRowView(for snapshot: FilterList) -> some View {
        // The presentation snapshot lands after an off-main sort with animations
        // off; reading it here made switches wait for it and then snap.
        let filter = filterManager.filterListIndex(for: snapshot.id).map { filterManager.filterLists[$0] } ?? snapshot
        let isDownloaded = filterManager.downloadedFilterIDs.contains(filter.id)
        return FilterRowView(
            filter: filter,
            text: filterPresentation.rowText[filter.id] ?? .init(
                filter, isDownloaded: isDownloaded,
                lastModified: filterLastModified[filter.id.uuidString]),
            isDownloaded: isDownloaded,
            isDownloading: downloadingFilterIDs.contains(filter.id),
            isRecommended: FilterCategorySupport.isDefaultRecommended(filter),
            onDownload: { confirmingExperimental(filter) { downloadFilter(filter) } },
            onInfo: { selectedFilterInfo = SelectedFilterInfo(filter: filter, tab: .info) },
            onFallbacks: { selectedFilterInfo = SelectedFilterInfo(filter: filter, tab: .fallbacks) },
            onViewRules: { selectedFilterRules = filter },
            onEdit: { selectedFilterRules = filter },
            onEditInfo: { editingCustomFilter = filter },
            onDelete: { filterManager.removeFilterList(filter) },
            onToggle: { newValue in
                if !newValue && FilterListLoader.essentialFilterNames.contains(filter.name) {
                    pendingEssentialFilter = filter
                } else if newValue {
                    confirmingExperimental(filter) { setFilterRowSelection(filter, selected: true) }
                } else {
                    setFilterRowSelection(filter, selected: false)
                }
            }
        )
        .equatable()
        // Lists can't change under an apply the user is watching.
        .disabled(filterManager.showingApplyProgressSheet)
    }

    private func filterInfoContent(_ selection: SelectedFilterInfo) -> some View {
        let filter = selection.filter
        return FilterInfoView(
            filter: filter,
            filterManager: filterManager,
            initialTab: selection.tab,
            onAction: macOSWindowAction { action in
                switch action {
                case .editInfo: editingCustomFilter = filter
                default: selectedFilterRules = filter
                }
            }
        )
        .riskyFilterAlert($pendingRiskyEnable)
    }

    private func filterCategoryInfoContent(_ category: FilterListCategory) -> some View {
        FilterCategoryInfoView(
            category: category, filterLists: filterManager.filterLists,
            onEnableRecommended: { enableRecommended($0, in: category) }
        ).infoSheetPresentationCompat()
    }

    #if os(macOS)
    private var macFilterSections: [MacListSection] {
        FilterListCategory.allCases.filter { $0 != .all && !$0.isUserScriptOnly }.flatMap { category -> [MacListSection] in
            let filters = filterPresentation.sections.first { $0.category == category }?.filters ?? []
            if category == .annoyances {
                return annoyanceSections(filters)
            }
            return macFilterSection(category, filters).map { [$0] } ?? []
        }
    }

    /// One section per topic, each reorderable (#1112). Custom lists can be
    /// dragged into any topic section (#1142); built-in rows stay in theirs.
    private func annoyanceSections(_ filters: [FilterList]) -> [MacListSection] {
        var groups = AnnoyanceTopic.groups(filters)
        if !groups.contains(where: { $0.topic == .other }) { groups.append((.other, [])) }
        let first = groups.first { !$0.filters.isEmpty }?.topic ?? .other
        return groups.map { group in
            let topicHeader = ListTopicHeader(title: group.topic.title)
            let header = group.topic == first
                ? AnyView(VStack(alignment: .leading, spacing: 10) { categoryHeader(.annoyances); topicHeader })
                : AnyView(topicHeader)
            let isOther = group.topic == .other
            return MacListSection(
                id: FilterListCategory.annoyances.rawValue + (isOther ? "" : "#" + group.topic.rawValue),
                header: header,
                rows: group.filters.map { filter in
                    MacListRow(filter.id, leavesSection: filter.isCustom, onTap: { selectedFilterInfo = SelectedFilterInfo(filter: filter) }) {
                        filterRowView(for: filter)
                    }
                },
                allowsCrossSectionMoves: true,
                revealsOnlyWhileDragging: isOther && group.filters.isEmpty)
        }
    }

    private func macFilterSection(_ category: FilterListCategory, _ filters: [FilterList]) -> MacListSection? {
        if category == .foreign {
            guard !filters.isEmpty else { return nil }
            let rows = visibleForeignFilters(filters).map { filter in
                MacListRow(filter.id, onTap: { selectedFilterInfo = SelectedFilterInfo(filter: filter) }) { filterRowView(for: filter) }
            }
            return MacListSection(id: category.id, header: AnyView(categoryHeader(category)),
                                  rows: rows, allowsCrossSectionMoves: false)
        }
        let acceptsMoves = FilterListCategory.moveTargets.contains(category)
        guard acceptsMoves || !filters.isEmpty else { return nil }
        return MacListSection(id: category.id, header: AnyView(categoryHeader(category)),
                              rows: filters.map { filter in
                                  MacListRow(filter.id, leavesSection: filter.isCustom, onTap: { selectedFilterInfo = SelectedFilterInfo(filter: filter) }) {
                                      filterRowView(for: filter)
                                  }
                              },
                              acceptsMoves: acceptsMoves, revealsOnlyWhileDragging: acceptsMoves)
    }

    private func commitFilterMove(_ move: MacListMove) -> Bool {
        // Annoyances topic sections are "Annoyances#topic" (no suffix for Other).
        let parts = move.sectionID.split(separator: "#", maxSplits: 1)
        let targetTopic = parts.count > 1 ? AnnoyanceTopic(rawValue: String(parts[1])) : AnnoyanceTopic.other
        guard let category = FilterListCategory(rawValue: String(parts[0])),
              let filter = filterManager.filterLists.first(where: { $0.id == move.itemID }),
              // Built-in lists keep the category and topic wBlock gives them (#1028).
              (filter.category == category && (category != .annoyances || filter.isCustom || AnnoyanceTopic.topic(for: filter) == targetTopic))
                || (filter.isCustom && FilterListCategory.moveTargets.contains(category)) else { return false }
        let all = orderedFilters
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        let moved = move.orderedIDs.compactMap { byID[$0] }
        guard moved.count == move.orderedIDs.count else { return false }
        filterDisplayOrder = ListDisplayOrder.saving(moved, in: all)
        moveFilter(move.itemID, to: category, annoyanceTopic: category == .annoyances ? targetTopic : nil)
        let live = Dictionary(uniqueKeysWithValues: filterManager.filterLists.map { ($0.id, $0) })
        let previous = filterPresentation.sections
        // Give the native outline the accepted arrangement immediately. The background
        // presentation task subsequently refreshes metadata and search results.
        filterPresentation.sections = FilterListCategory.allCases.compactMap { target in
            let others = previous.first { $0.category == target }?.filters.filter { $0.id != move.itemID } ?? []
            // Keep hidden regional rows and other annoyance topics in the snapshot.
            let rows = target != category ? others
                : (target == .annoyances || target == .foreign) ? ListDisplayOrder.sorted(
                    others + [live[move.itemID]].compactMap { $0 }, order: filterDisplayOrder)
                : move.orderedIDs.compactMap { live[$0] }
            return rows.isEmpty ? nil : FilterListPresentation.Section(category: target, filters: rows)
        }
        return true
    }
    #endif
}

/// Equal rows skip their body, so a switch redraws one row instead of every
/// row on screen. The closures only capture the list, which equal rows share.
struct FilterRowView: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.filter == rhs.filter && lhs.text == rhs.text
            && lhs.isDownloaded == rhs.isDownloaded && lhs.isDownloading == rhs.isDownloading
            && lhs.isRecommended == rhs.isRecommended
    }

    let filter: FilterList
    let text: FilterListPresentation.RowText
    let isDownloaded: Bool
    let isDownloading: Bool
    let isRecommended: Bool
    var onDownload: () -> Void
    var onInfo: () -> Void
    var onFallbacks: () -> Void
    var onViewRules: () -> Void
    var onEdit: () -> Void
    var onEditInfo: () -> Void
    var onDelete: () -> Void
    var onToggle: (Bool) -> Void

    @ViewBuilder
    private var contextMenuItems: some View {
        let actions = ContextMenuActionAvailability.filterActions(for: filter, isDownloaded: isDownloaded)
        if actions.contains(.info) {
            Button {
                onInfo()
            } label: {
                Label("Info", systemImage: "info.circle")
            }
        }
        if actions.contains(.fallbacks) {
            Button {
                onFallbacks()
            } label: {
                Label("Fallbacks", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
            }
        }
        if actions.contains(.viewRules) {
            Button {
                onViewRules()
            } label: {
                Label("View Rules", systemImage: "doc.text")
            }
        }
        if actions.contains(.editRules) {
            Button {
                onEdit()
            } label: {
                Label("Edit Rules", systemImage: "pencil")
            }
        }
        if actions.contains(.editInfo) {
            Button(action: onEditInfo) { Label("Edit Info", systemImage: "square.and.pencil") }
        }
        if actions.contains(.deleteList) {
            Button(role: .destructive, action: onDelete) {
                Label("Delete Added List", systemImage: "trash")
            }
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            // Keep the iOS info button on the text column so it cannot consume switch taps
            // while matching Standard mode's plain-button press highlight.
            // On macOS, MacReorderableList drives both onTap and press highlight on non-drag clicks.
            #if os(iOS)
            Button(action: onInfo) {
                filterDetails
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            #else
            filterDetails
                .macListRowPressHighlight()
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onInfo() }
                .contentShape(.interaction, Rectangle())
            #endif
            if filter.isRemoteURL && (isDownloading || !isDownloaded) {
                ContentDownloadControl(isDownloading: isDownloading, name: text.name, action: onDownload)
            } else {
                Toggle(
                    "",
                    isOn: Binding(
                        get: { filter.isSelected },
                        set: { newValue in
                            // Keep the explicit Toggle value across the deferred callback. The row's
                            // captured filter can be stale after another state update.
                            DispatchQueue.main.async {
                                onToggle(newValue)
                            }
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
            }
        }
        #if os(macOS)
        .contextMenu { contextMenuItems }
        .padding(16)
        #else
        // iOS keeps one control flush right. The chevron by the title says
        // the row opens; the Info sheet lists every action, and long press
        // is a shortcut to the same actions.
        .contextMenu { contextMenuItems }

        #endif
        .motion(.fade, value: isDownloading)
        .motion(.fade, value: isDownloaded)
    }

    private var filterDetails: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                filterTitleText
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .infoPopoverAnchor(filter.id, capturesClicks: false)
                    .help(isRecommended ? Text("Recommended by default") : Text(verbatim: ""))

                if !text.languages.isEmpty {
                    Text(text.languages)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !text.description.isEmpty {
                    Text(text.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        #if os(iOS)
                        .lineLimit(2)
                        #endif
                        .fixedSize(horizontal: false, vertical: true)
                }

                // One crisp metadata line: active/source rule count and relative update time.
                // Full source/expanded/version breakdown lives in the Info sheet.
                if !text.metadata.isEmpty {
                    Text(text.metadata)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var filterTitleText: Text {
        var result = Text(text.name)
        if isRecommended {
            result = result + RecommendedIndicator.inlineCheckmarkText
        }
        #if os(iOS)
        result = result + Text(verbatim: " ") + Text(Image(systemName: "chevron.right"))
            .font(.footnote.weight(.semibold))
            .foregroundColor(Color.secondary.opacity(0.55))
        #endif
        return result
    }

}

#if os(iOS)
/// Size class rather than idiom decides the presentation, so the regular-width
/// inner display of iPhone Duo gets the sheet iPad already uses.
/// Onboarding is a sheet in regular width and full screen in compact width.
/// Both presenters stay attached and only their bindings follow the size class.
/// Branching on the size class swapped the whole view tree when Stage Manager
/// crossed the compact width, and the Apply sheet hosted on that tree came back
/// with no dimming behind it (#923).
private struct OnboardingPresentationModifier: ViewModifier {
    @Binding var isPresented: Bool
    let filterManager: AppFilterManager
    let onDismiss: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: presented(when: true), onDismiss: onDismiss) {
                OnboardingView(filterManager: filterManager)
            }
            .fullScreenCover(isPresented: presented(when: false), onDismiss: onDismiss) {
                OnboardingView(filterManager: filterManager)
            }
    }

    private func presented(when regular: Bool) -> Binding<Bool> {
        Binding(
            get: { isPresented && (horizontalSizeClass == .regular) == regular },
            set: { if !$0 { isPresented = false } }
        )
    }
}
#endif

struct ContentModifiers: ViewModifier {
    @ObservedObject var filterManager: AppFilterManager
    @ObservedObject var userScriptManager: UserScriptManager
    @ObservedObject var dataManager: ProtobufDataManager
    @ObservedObject var applyProgress: ApplyChangesViewModel
    @Binding var addFilterSheetPresentation: ContentView.AddFilterSheetPresentation?
    let scenePhase: ScenePhase

    // Use explicit @State for sheet presentation to avoid computed binding issues
    @State private var showOnboardingSheet = false
    @State private var showUpgradeNotice = false
    /// False from the moment the upgrade notice is presented until its dismissal finishes,
    /// preventing apply failure sheets, startup alerts, and macOS mode-switch TabView swaps
    /// from colliding with the sheet window.
    @State private var upgradeNoticeSettled = true
    @State private var pendingUpgradeNoticeModeSwitch: AppMode? = nil
    /// The notice is owed but waits for the apply sheet to close.
    @State private var upgradeNoticeDue = false
    // Track if initial presentation check has been done to avoid re-showing after dismiss
    @State private var hasPerformedInitialCheck = false
    // False from the moment onboarding is requested until its dismissal finishes.
    // Onboarding requests Apply as it dismisses; presenting Apply on the same
    // host mid-dismissal crashed UIKit on iOS 16.
    @State private var onboardingSettled = true

    private var applyRunVisible: Bool {
        onboardingSettled && upgradeNoticeSettled && filterManager.showingApplyProgressSheet
    }

    private var startupAlertsAllowed: Bool {
        onboardingSettled && upgradeNoticeSettled && !showOnboardingSheet && !showUpgradeNotice && !progressSheetPresented
    }

    /// A running apply shows a banner under the toolbar instead of a sheet
    /// (#1051). The sheet is left for picking updates and for runs that
    /// failed or finished with a warning.
    private var progressSheetPresented: Bool {
        guard applyRunVisible else { return false }
        switch applyProgress.state.mode {
        case .progress: return false
        case .result: return resultNeedsAttention
        case .review, .failed: return true
        }
    }

    private var resultNeedsAttention: Bool {
        applyProgress.state.resultNeedsAttention || !filterManager.failedReloadTargets.isEmpty
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: $addFilterSheetPresentation) { presentation in
                AddFilterListView(
                    filterManager: filterManager,
                    initialSubscription: presentation.subscription
                )
            }
            .sheet(isPresented: Binding(
                get: { progressSheetPresented },
                set: { presented in
                    if !presented && !filterManager.isLoading {
                        filterManager.showingApplyProgressSheet = false
                        filterManager.showingNoUpdatesAlert = false
                    }
                }
            )) {
                ApplyChangesProgressView(
                    filterManager: filterManager,
                    viewModel: filterManager.applyProgressViewModel,
                    isPresented: $filterManager.showingApplyProgressSheet
                )
            }
            .onChangeCompat(of: applyProgress.state.mode) { _, mode in
                if mode == .result && !resultNeedsAttention {
                    filterManager.showingApplyProgressSheet = false
                }
            }
            .onChangeCompat(of: showOnboardingSheet) { _, presented in
                if presented { onboardingSettled = false }
            }
            .onChangeCompat(of: progressSheetPresented) { _, presented in
                if !presented { presentUpgradeNoticeIfDue() }
            }
            .onChangeCompat(of: startupAlertsAllowed) { _, allowed in
                if allowed { presentPendingFilterSubscriptionIfReady() }
            }
            .onChangeCompat(of: filterManager.pendingFilterSubscription) { _, _ in
                presentPendingFilterSubscriptionIfReady()
            }
            .alert("Filters Auto-Disabled", isPresented: Binding(
                get: { startupAlertsAllowed && filterManager.showingAutoDisabledAlert },
                set: { if !$0 { filterManager.showingAutoDisabledAlert = false } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                if filterManager.autoDisabledFilters.isEmpty {
                    Text("Some filters were automatically disabled because Safari's rule limits were exceeded.")
                } else {
                    let filterNames = filterManager.autoDisabledFilters
                        .map(\.localizedDisplayName)
                        .joined(separator: "\n")
                    Text(
                        String.localizedStringWithFormat(
                            NSLocalizedString(
                                "The following filters were automatically disabled:\n\n%@\n\nTo re-enable these filters, disable other large filters and apply changes again.",
                                comment: "Auto-disabled filters alert"
                            ),
                            filterNames
                        )
                    )
                }
            }
            .alert(
                "Duplicate Userscripts Found",
                isPresented: Binding(
                    get: { startupAlertsAllowed && !filterManager.showingAutoDisabledAlert && userScriptManager.showingDuplicatesAlert },
                    set: { if !$0 { userScriptManager.showingDuplicatesAlert = false } }
                )
            ) {
                Button("Remove Older Versions", role: .destructive) {
                    userScriptManager.confirmDuplicateRemoval()
                }
                Button("Keep All", role: .cancel) {
                    userScriptManager.cancelDuplicateRemoval()
                }
            } message: {
                Text(userScriptManager.duplicatesMessage)
            }
            .alert(
                "Duplicate Filter Lists",
                isPresented: Binding(
                    get: {
                        startupAlertsAllowed
                            && !filterManager.showingAutoDisabledAlert
                            && !userScriptManager.showingDuplicatesAlert
                            && filterManager.duplicateListPair != nil
                    },
                    set: { if !$0 { filterManager.duplicateListPair = nil } }
                ),
                presenting: filterManager.duplicateListPair
            ) { pair in
                Button("Remove Copy", role: .destructive) {
                    filterManager.resolveDuplicateLists(pair, removeCopy: true)
                }
                Button("Keep Both", role: .cancel) {
                    filterManager.resolveDuplicateLists(pair, removeCopy: false)
                }
            } message: { pair in
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "\"%@\" has almost the same rules as \"%@\", so wBlock is applying them twice. Remove the copy?",
                            comment: "Duplicate filter lists alert"
                        ),
                        pair.copy.localizedDisplayName,
                        pair.original.localizedDisplayName
                    )
                )
            }
            .onAppear {
                filterManager.setUserScriptManager(userScriptManager)
            }
            .sheet(isPresented: $showUpgradeNotice, onDismiss: {
                UpgradeNotice.markSeen()
                upgradeNoticeSettled = true
                if let nextMode = pendingUpgradeNoticeModeSwitch {
                    pendingUpgradeNoticeModeSwitch = nil
                    NotificationCenter.default.post(name: .wBlockSetAppModeRequest, object: nextMode.rawValue)
                }
            }) {
                UpgradeNoticeView { nextMode in
                    pendingUpgradeNoticeModeSwitch = nextMode
                }
            }
            .onChangeCompat(of: showUpgradeNotice) { _, isPresented in
                if !isPresented { upgradeNoticeSettled = true }
            }
            // Show onboarding/setup sheets only on initial load
            .task {
                await WBlockLaunchSetup.run()
                await filterManager.waitUntilReady()
                AppMode.seedIfNeeded(
                    hasCompletedOnboarding: dataManager.hasCompletedOnboarding,
                    hasCustomContent: AppMode.detectCustomContent(
                        filterLists: filterManager.filterLists,
                        isRetiredBuiltInURL: FilterListLoader.isRetiredBuiltInURL
                    )
                )
                // Only check once on initial load
                if !hasPerformedInitialCheck {
                    hasPerformedInitialCheck = true
                    updateSheetPresentation()
                }
            }
            // React to hasCompletedOnboarding changes
            .onChangeCompat(of: dataManager.hasCompletedOnboarding) { oldValue, newValue in
                if newValue && !oldValue {
                    showOnboardingSheet = false
                } else if !newValue && oldValue {
                    // Onboarding was reset (e.g., from Settings), show onboarding again
                    showOnboardingSheet = true
                }
            }
            #if os(iOS)
                .onChangeCompat(of: scenePhase) { _, newPhase in
                    if newPhase == .background && filterManager.hasUnappliedChanges {
                        scheduleNotification(delay: 1)
                    }
                }
                .onReceive(
                    NotificationCenter.default.publisher(for: .applyWBlockChangesNotification)
                ) { _ in
                    applyFilterChangesFromExternalTrigger()
                }
                .modifier(OnboardingPresentationModifier(
                    isPresented: $showOnboardingSheet,
                    filterManager: filterManager,
                    onDismiss: onboardingDismissed
                ))
            #elseif os(macOS)
                .sheet(isPresented: $showOnboardingSheet, onDismiss: onboardingDismissed) {
                    OnboardingView(filterManager: filterManager)
                }
            #endif
    }

    /// A size-class swap dismisses one onboarding presenter while the other stays up.
    private func onboardingDismissed() {
        onboardingSettled = !showOnboardingSheet
    }

    /// Determines which sheet (if any) should be shown on initial app load.
    /// Called only once after initial data load completes.
    private func updateSheetPresentation() {
        if !dataManager.hasCompletedOnboarding {
            showOnboardingSheet = true
        }
        upgradeNoticeDue = UpgradeNotice.isPending(
            hasCompletedOnboarding: dataManager.hasCompletedOnboarding,
            canMarkNewInstall: dataManager.lastError == nil && !dataManager.didRecoverToDefaultData
        )
        presentUpgradeNoticeIfDue()
        presentPendingFilterSubscriptionIfReady()
    }

    private func presentPendingFilterSubscriptionIfReady() {
        guard hasPerformedInitialCheck,
              startupAlertsAllowed,
              let subscription = filterManager.pendingFilterSubscription else { return }
        filterManager.pendingFilterSubscription = nil
        addFilterSheetPresentation = .subscription(subscription)
    }

    /// SwiftUI shows one sheet at a time, so the notice waits while the apply sheet is up.
    private func presentUpgradeNoticeIfDue() {
        guard upgradeNoticeDue, !progressSheetPresented else { return }
        upgradeNoticeDue = false
        upgradeNoticeSettled = false
        showUpgradeNotice = true
    }

    private func applyFilterChangesFromExternalTrigger() {
        guard !filterManager.isLoading else { return }
        filterManager.checkAndEnableFilters(forceReload: true)
    }

    #if os(iOS)
        private func scheduleNotification(delay: TimeInterval = 1.0) {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Psst! You forgot something!")
            content.body = String(localized: "You have unapplied filter changes in wBlock. Tap to apply them now!")
            content.sound = .default
            content.userInfo = ["action_type": "apply_wblock_changes"]

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            let request = UNNotificationRequest(
                identifier: UUID().uuidString, content: content, trigger: trigger)

            UNUserNotificationCenter.current().add(request) { _ in }
        }
    #endif
}

extension FilterListCategory {
    static var userListCategories: [FilterListCategory] {
        [.custom] + allCases.filter { $0 != .all && $0 != .custom && $0 != .scripts && !$0.isUserScriptOnly }
    }

    /// Categories a filter list can be moved into, including ones with no lists yet.
    static var moveTargets: [FilterListCategory] {
        allCases.filter { $0 != .all && $0 != .foreign && $0 != .scripts && !$0.isUserScriptOnly }
    }
}

struct FilterListAddValidation {
    static func isDuplicateName(candidate: String, existingNames: [String]) -> Bool {
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty else { return false }
        return existingNames.contains {
            $0.caseInsensitiveCompare(trimmedCandidate) == .orderedSame
        }
    }
}

struct AddFilterListView: View {
    @ObservedObject var filterManager: AppFilterManager
    let initialSubscription: FilterListSubscriptionLink?

    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic
	@Environment(\.dismiss) private var dismiss
	@FocusState private var urlFieldIsFocused: Bool

    @State private var isReviewingURLs: Bool
    @State private var urlCategories: [String: FilterListCategory] = [:]
    @State private var urlAnnoyanceTopics: [String: AnnoyanceTopic] = [:]
    @State private var urlLanguages: [String: Set<String>] = [:]
    @State private var userListAnnoyanceTopic: AnnoyanceTopic = .other
    @State private var userListLanguages: Set<String> = []
    @State private var urlEntryMode: URLEntryMode = .single
    @State private var urlInput: String

    init(filterManager: AppFilterManager, initialSubscription: FilterListSubscriptionLink? = nil) {
        self.filterManager = filterManager
        self.initialSubscription = initialSubscription
        if let initialSubscription {
            _urlInput = State(initialValue: initialSubscription.location.absoluteString)
            _isReviewingURLs = State(initialValue: !filterManager.hasFilterList(at: initialSubscription.location))
        } else {
            _urlInput = State(initialValue: "")
            _isReviewingURLs = State(initialValue: false)
        }
    }
    @State private var isReviewingText = false
    @State private var textMetadataState = EditorMetadataAutofillState()
    @State private var customURLNames: [String: String] = [:]
    @State private var customURLDescriptions: [String: String] = [:]
    @StateObject private var urlReview = URLImportReviewCoordinator(identity: FilterListURLSupport.identityKey(for:))
    @State private var submittedURLs: [URL]?
    @State private var isSaving: Bool = false
    /// Names as they were before this add saved. The list being added must
    /// not flag itself as a duplicate while the sheet closes (#955).
    @State private var namesBeforeSave: [String]?
    @State private var showingFileImporter = false
    @State private var importErrorMessage: String?
    @State private var pastedRules: String = ""
    @State private var isShowingRulesEditor = false
    @StateObject private var rulesEditorController = CodeMirrorEditorController(text: "", language: .filterRules, classifiesRules: true)
    @State private var userListTitle: String = ""
    @State private var userListDescription: String = ""
    @State private var selectedCategory: FilterListCategory = .custom
    @State private var stagedFile: StagedFilterFile?
    @State private var isStagingFile = false
    @State private var stagingGeneration = 0
    @State private var importsURLList = false

    private struct StagedFilterFile {
        let filename: String
        let content: String
    }

    private enum URLEntryMode: String, CaseIterable, Identifiable {
        case single
        case bulk

        var id: String { rawValue }
    }

    private enum AddMode: String, CaseIterable, Identifiable, AddContentMode {
        case url = "URL"
        case paste = "Text"
        case file = "File"

        var id: String { rawValue }
        var localizedTitle: LocalizedStringKey { LocalizedStringKey(rawValue) }
        var systemImage: String {
            switch self {
            case .url: return "link"
            case .paste: return "text.alignleft"
            case .file: return "doc"
            }
        }
    }

    @State private var addMode: AddMode = .url


    private var parsedURLInput: FilterListURLParseResult {
        FilterListURLSupport.parseRemoteURLs(from: urlInput)
    }

    private var newURLs: [URL] {
        if let submittedURLs { return submittedURLs }
        var seen = Set<String>()
        return parsedURLInput.urls.filter { url in
            let canonicalKey = AppFilterManager.canonicalIdentityKey(for: url)
            return !filterManager.hasFilterList(at: url) && seen.insert(canonicalKey).inserted
        }
    }

    private var existingURLCount: Int {
        parsedURLInput.urls.count - newURLs.count
    }

    private var validationState: ValidationState {
        validationState(for: urlInput)
    }

    var body: some View {
        AddContentSheet(
            title: "Add Filter List",
            mode: $addMode,
            isLoading: isSaving,
            submitTitle: LocalizedStringKey(addButtonTitle),
            isSubmitDisabled: !canSubmit || isSaving || urlReview.isImportingFile || (isReviewingURLs && urlReview.isFetchingMetadata),
            onDismiss: { dismiss() },
            onSubmit: submit,
            onBack: backAction
        ) { mode in
            modeContent(mode)
        }
        .onChangeCompat(of: urlInput) { oldValue, newValue in
            isReviewingURLs = false
            let normalized: String
            if urlEntryMode == .single {
                normalized = FilterListURLSupport.normalizeSingleURLInput(from: oldValue, to: newValue)
            } else {
                normalized = FilterListURLSupport.normalizeURLInput(from: oldValue, to: newValue)
            }
            if normalized != newValue {
                urlInput = normalized
            } else {
                syncURLMetadataFields()
                fetchMetadataForCurrentURLs()
            }
        }
        .onChangeCompat(of: urlEntryMode) { oldValue, newValue in
            cancelURLListImport()
            isReviewingURLs = false
            if newValue == .single {
                urlInput = FilterListURLSupport.normalizeSingleURLInput(urlInput)
            } else {
                urlInput = FilterListURLSupport.normalizeURLInput(urlInput, rejoinWrappedLines: false)
            }
            syncURLMetadataFields()
            fetchMetadataForCurrentURLs()
        }
        .onChangeCompat(of: addMode) { _, mode in
            cancelURLListImport()
            if mode == .url { fetchMetadataForCurrentURLs() } else {
                urlReview.cancelMetadata()
            }
        }
        .onChangeCompat(of: pastedRules) { _, _ in isReviewingText = false }
        .onChangeCompat(of: userListTitle) { _, newValue in
            if addMode == .paste { textMetadataState.noteNameEdit(newValue) }
        }
        .onChangeCompat(of: userListDescription) { _, newValue in
            if addMode == .paste { textMetadataState.noteDescriptionEdit(newValue) }
        }
        .onDisappear {
            urlReview.cancelMetadata()
        }
        .onAppear {
            #if os(macOS)
            urlFieldIsFocused = addMode == .url && !isReviewingURLs
            #endif
            if isReviewingURLs {
                fetchMetadataForCurrentURLs()
            }
        }
        #if os(macOS)
        .onChangeCompat(of: addMode) { _, newValue in
            urlFieldIsFocused = newValue == .url && !isReviewingURLs
        }
        #endif
        .sheet(isPresented: $isShowingRulesEditor) {
            SourceEditorSheet(title: "Rules", editorController: rulesEditorController) { text in
                pastedRules = text
                return nil
            }
        }
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: importsURLList ? [.plainText, .text] : filterImportTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                if importsURLList { importURLList(from: url) } else { stageFile(at: url) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    importErrorMessage = error.localizedDescription
                }
            }
        }
        .alert(
            "Couldn’t Add List",
            isPresented: Binding(get: { importErrorMessage != nil }, set: { _ in importErrorMessage = nil })
        ) {
            Button("OK", role: .cancel) { importErrorMessage = nil }
        } message: {
            Text(importErrorMessage ?? "")
	        }
	    }

    private var backAction: (() -> Void)? {
        switch addMode {
        case .url where isReviewingURLs && initialSubscription == nil:
            return {
                isReviewingURLs = false
                urlReview.cancelMetadata()
            }
        case .paste where isReviewingText:
            return { isReviewingText = false }
        default:
            return nil
        }
    }

    @ViewBuilder
    private func modeContent(_ mode: AddMode) -> some View {
        switch mode {
        case .url:
            if isReviewingURLs {
                Section {
                    if urlReview.isFetchingMetadata { ProgressView().controlSize(.small) }
                } footer: {
                    if !isSaving { urlFooterMessage }
                }
                urlMetadataSections
            } else {
                Section {
                    urlEntryModePicker
                    urlInputEditor
                } footer: {
                    if !isSaving { urlFooterMessage }
                }
            }
        case .paste:
            if isReviewingText {
                Section { userListMetaFields } footer: { duplicateNameNote(for: userListTitle) }
            } else {
                AddContentSourceSection(title: "Rules", placeholder: "Paste or type filter rules.",
                    isEmpty: pastedRules.isEmpty, isDisabled: isSaving, onPaste: pasteRulesFromClipboard,
                    onOpenEditor: {
                        rulesEditorController.replaceText(pastedRules, markClean: true)
                        isShowingRulesEditor = true
                    }, font: SyntaxHighlightingTextView.font, textInsets: SyntaxHighlightingTextView.textInsets) {
                        SyntaxHighlightingTextView(text: $pastedRules)
                    } footer: {
                        AddContentNote(text: "Local imports won't auto-update; re-import to replace.")
                    }
            }
        case .file:
            Section {
                AddContentFileSelectionButton(
                    filename: stagedFile?.filename,
                    isLoading: isStagingFile,
                    isDisabled: isSaving
                ) {
                    importsURLList = false
                    showingFileImporter = true
                    importErrorMessage = nil
                }
                if stagedFile != nil { userListMetaFields }
            } footer: {
                AddContentNote(text: "Local imports won't auto-update; re-import to replace.", error: importErrorMessage)
                if stagedFile != nil { duplicateNameNote(for: userListTitle) }
            }
        }
    }

    private var urlEntryModePicker: some View {
        Picker("URL entry mode", selection: $urlEntryMode) {
            Text("Single URL").tag(URLEntryMode.single)
            Text("Bulk URLs").tag(URLEntryMode.bulk)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(isSaving)
    }

    private var urlMetadataSections: some View {
        ForEach(newURLs, id: \.absoluteString) { url in
            AddContentURLMetadataSection(
                url: url,
                name: nameBinding(for: url),
                description: descriptionBinding(for: url),
                category: Binding(
                    get: { urlCategories[url.absoluteString] ?? selectedCategory },
                    set: { urlCategories[url.absoluteString] = $0 }
                ),
                categories: FilterListCategory.userListCategories,
                annoyanceTopic: Binding(
                    get: { urlAnnoyanceTopics[url.absoluteString] ?? userListAnnoyanceTopic },
                    set: { urlAnnoyanceTopics[url.absoluteString] = $0 }
                ),
                languages: Binding(
                    get: { urlLanguages[url.absoluteString] ?? [] },
                    set: { urlLanguages[url.absoluteString] = $0 }
                )
            ) {
                duplicateNameNote(for: nameBinding(for: url).wrappedValue)
            }
        }
    }

    private var urlInputEditor: some View {
        AddContentURLInput(
            text: $urlInput,
            isFocused: $urlFieldIsFocused,
            isBulk: urlEntryMode == .bulk,
            placeholder: urlEntryMode == .single
                ? Text(verbatim: "https://example.com/filter.txt")
                : Text("Paste one or more filter URLs, one per line."),
            label: urlEntryMode == .single ? "URL" : "URLs",
            isDisabled: isSaving,
            onPaste: pasteURLsFromClipboard,
            pasteTitle: urlEntryMode == .single ? "Paste URL" : "Paste URLs",
            onImportFile: { importsURLList = true; showingFileImporter = true },
            isImportingFile: urlReview.isImportingFile
        )
    }

    // MARK: - Footer
	    private var urlFooterMessage: some View {
	        Group {
	            if !isReviewingURLs {
	                switch validationState {
	                case .idle:
	                    Text("wBlock will fetch and enable the filter list automatically")
                            .foregroundStyle(.secondary)
	                case .invalid:
                        if urlEntryMode == .single {
                            Text("This isn’t a valid http(s) filter URL.")
                                .foregroundStyle(.orange)
                        } else if let lineNumber = parsedURLInput.invalidLineNumbers.first {
                            Text(LocalizedStrings.format(
                                "Line %d isn’t a valid http(s) filter URL.",
                                comment: "Invalid bulk filter URL line",
                                lineNumber
                            ))
                            .foregroundStyle(.orange)
                        }
	                case .duplicate:
                        if parsedURLInput.urls.count == 1,
                           let url = parsedURLInput.urls.first,
                           let existing = filterManager.existingFilterList(at: url) {
                            Text(LocalizedStrings.format(
                                "Already in wBlock as “%@”.",
                                comment: "Duplicate filter URL naming the existing list",
                                existing.name
                            ))
                            .foregroundStyle(.orange)
                        } else {
                            Text(parsedURLInput.urls.count == 1
                                ? LocalizedStrings.text(
                                    "A filter list with this URL already exists in wBlock.",
                                    comment: "Single duplicate filter URL validation"
                                )
                                : LocalizedStrings.text(
                                    "All of these filter lists are already in wBlock.",
                                    comment: "Bulk duplicate filter URL validation"
                                ))
                                .foregroundStyle(.orange)
                        }
	                case .valid:
                        if existingURLCount > 0 {
                            Text("Existing filter lists will be skipped.")
                                .foregroundStyle(.secondary)
                        }
	                }
	            }
	        }
	        .font(.footnote)
	    }

    private var canSubmit: Bool {
        if isSaving || isCustomNameDuplicate { return false }
        switch addMode {
        case .url:
            if case .valid = validationState { return true }
            return false
        case .paste:
            return (!isReviewingText || !userListTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                && !pastedRules.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .file:
            return !isStagingFile
                && stagedFile != nil
                && !userListTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func finishAdding() {
        if appMode == .basic {
            filterManager.scheduleBasicAutoApply()
        }
        Haptics.play(.success)
        dismiss()
    }

    private func submit() {
        switch addMode {
        case .url:
            guard case .valid(let urls) = validationState else { return }
            if !isReviewingURLs {
                isReviewingURLs = true
                urlFieldIsFocused = false
                fetchMetadataForCurrentURLs()
                return
            }
            submittedURLs = urls
            beginSaving()
            Task { @MainActor in
                filterManager.hasError = false
                var addedAny = false
                for url in urls {
                    let countBefore = filterManager.filterLists.count
                    let key = FilterListURLSupport.identityKey(for: url)
                    let automaticName = automaticName(for: url)
                    let name = ImportMetadataReview.userProvided(customURLNames[key], automatic: automaticName)
                    let automaticDescription = urlReview.metadata[key]?.description
                    let description = ImportMetadataReview.userProvided(
                        customURLDescriptions[key], automatic: automaticDescription)
                    let category = urlCategories[url.absoluteString] ?? selectedCategory
                    let topic = urlAnnoyanceTopics[url.absoluteString] ?? userListAnnoyanceTopic
                    filterManager.addFilterList(
                        name: name.flatMap { $0.isEmpty ? nil : $0 } ?? automaticName,
                        urlString: url.absoluteString,
                        category: category,
                        hasUserProvidedName: name?.isEmpty == false,
                        hasUserProvidedDescription: description != nil,
                        description: description ?? automaticDescription,
                        languages: Array(urlLanguages[url.absoluteString] ?? []),
                        annoyanceTopic: AnnoyanceTopic.storedValue(topic, category: category)
                    )
                    if filterManager.filterLists.count > countBefore {
                        addedAny = true
                    }
                }
                if addedAny || !filterManager.hasError {
                    finishAdding()
                } else {
                    isSaving = false
                    submittedURLs = nil
                    namesBeforeSave = nil
                    importErrorMessage = filterManager.statusDescription
                    Haptics.play(.failure)
                }
            }
        case .paste:
            if !isReviewingText {
                if let message = AppFilterManager.userListContentError(pastedRules) {
                    importErrorMessage = message
                    Haptics.play(.failure)
                    return
                }
                let metadata = FilterListMetadataParser.parse(from: pastedRules, maxLines: 80)
                let values = textMetadataState.autofill(
                    name: metadata.title ?? "",
                    description: metadata.description ?? "",
                    currentName: userListTitle,
                    currentDescription: userListDescription
                )
                userListTitle = values.name
                userListDescription = values.description
                isReviewingText = true
                return
            }
            beginSaving()
            Task { @MainActor in
                let finalName = userListTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalDescription = userListDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalRules = pastedRules.trimmingCharacters(in: .whitespacesAndNewlines)
                filterManager.addUserList(
                    name: finalName,
                    description: finalDescription.isEmpty ? nil : finalDescription,
                    content: finalRules,
                    category: selectedCategory,
                    isSelected: true,
                    languages: Array(userListLanguages),
                    annoyanceTopic: AnnoyanceTopic.storedValue(userListAnnoyanceTopic, category: selectedCategory)
                )
                isSaving = false
                if !filterManager.hasError {
                    finishAdding()
                } else {
                    namesBeforeSave = nil
                    importErrorMessage = filterManager.statusDescription
                    Haptics.play(.failure)
                }
            }
        case .file:
            guard let stagedFile else { return }
            beginSaving()
            Task { @MainActor in
                let finalName = userListTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                let finalDescription = userListDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                filterManager.addUserList(
                    name: finalName,
                    description: finalDescription.isEmpty ? nil : finalDescription,
                    content: stagedFile.content,
                    category: selectedCategory,
                    isSelected: true,
                    languages: Array(userListLanguages),
                    annoyanceTopic: AnnoyanceTopic.storedValue(userListAnnoyanceTopic, category: selectedCategory)
                )
                isSaving = false
                if !filterManager.hasError {
                    finishAdding()
                } else {
                    namesBeforeSave = nil
                    importErrorMessage = filterManager.statusDescription
                    Haptics.play(.failure)
                }
            }
        }
    }

    private var addButtonTitle: String {
        if (addMode == .url && !isReviewingURLs) || (addMode == .paste && !isReviewingText) { return "Next" }
        switch addMode {
        case .url:
            if newURLs.count > 1 {
                return LocalizedStrings.text(
                    "Add URLs",
                    comment: "Bulk filter URL add button"
                )
            }
            return "Add"
        case .paste, .file: return "Add"
        }
    }

    private var userListMetaFields: some View {
        AddContentMetadataFields(name: $userListTitle, description: $userListDescription,
                                 category: $selectedCategory, categories: FilterListCategory.userListCategories,
                                 annoyanceTopic: $userListAnnoyanceTopic, languages: $userListLanguages)
    }

    private var filterImportTypes: [UTType] {
        FilterListContentValidator.supportedLocalFileExtensions.compactMap {
            UTType(filenameExtension: $0, conformingTo: .plainText)
        }
    }

    // MARK: - Helpers

    private func pasteRulesFromClipboard() {
        #if os(iOS)
        if let string = UIPasteboard.general.string { pastedRules = string }
        #elseif os(macOS)
        if let string = NSPasteboard.general.string(forType: .string) { pastedRules = string }
        #endif
    }

    private func pasteURLsFromClipboard() {
        #if os(iOS)
        let pasted = UIPasteboard.general.string
        #else
        let pasted = NSPasteboard.general.string(forType: .string)
        #endif
        guard let pasted else { return }
        if urlEntryMode == .single {
            urlInput = FilterListURLSupport.normalizeSingleURLInput(pasted)
        } else {
            urlInput = UserScriptURLSupport.appendingPastedURLs(pasted, to: urlInput)
        }
    }

    private func automaticName(for url: URL) -> String {
        let title = trimmed(urlReview.metadata[FilterListURLSupport.identityKey(for: url)]?.title)
        if !title.isEmpty { return title }
        if let suggested = suggestedSubscriptionTitle(for: url) { return suggested }
        return defaultName(for: url)
    }

    private func suggestedSubscriptionTitle(for url: URL) -> String? {
        if let initialSubscription,
           FilterListURLSupport.isSameList(initialSubscription.location, url),
           let title = initialSubscription.title {
            return title
        }
        for line in urlInput.components(separatedBy: .newlines) {
            if let link = FilterListSubscriptionLink.parse(line),
               FilterListURLSupport.isSameList(link.location, url),
               let title = link.title {
                return title
            }
        }
        return nil
    }

    private func nameBinding(for url: URL) -> Binding<String> {
        let key = FilterListURLSupport.identityKey(for: url)
        return Binding(
            get: { customURLNames[key] ?? automaticName(for: url) },
            set: { customURLNames[key] = Self.singleLineMetadataField($0) }
        )
    }

    private func descriptionBinding(for url: URL) -> Binding<String> {
        let key = FilterListURLSupport.identityKey(for: url)
        return Binding(
            get: { customURLDescriptions[key] ?? urlReview.metadata[key]?.description ?? "" },
            set: { customURLDescriptions[key] = Self.singleLineMetadataField($0) }
        )
    }

    private func syncURLMetadataFields() {
        let keys = Set(newURLs.map { FilterListURLSupport.identityKey(for: $0) })
        customURLNames = customURLNames.filter { keys.contains($0.key) }
        customURLDescriptions = customURLDescriptions.filter { keys.contains($0.key) }
        urlReview.metadata = urlReview.metadata.filter { keys.contains($0.key) }
    }

    private static func singleLineMetadataField(_ value: String) -> String {
        value.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private func fetchMetadataForCurrentURLs() {
        urlReview.fetchMetadata(for: newURLs, isReviewing: isReviewingURLs)
    }

    private func trimmed(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func cancelURLListImport() {
        urlReview.cancelFileImport()
    }

    private func importURLList(from url: URL) {
        isReviewingURLs = false
        importErrorMessage = nil
        urlReview.importURLList(from: url, onSuccess: { text in
            urlInput = UserScriptURLSupport.appendingPastedURLs(text, to: urlInput)
        }, onFailure: { importErrorMessage = $0 })
    }

    private func stageFile(at url: URL) {
        stagingGeneration += 1
        let generation = stagingGeneration
        isStagingFile = true
        importErrorMessage = nil
        let didAccess = url.startAccessingSecurityScopedResource()

        Task { @MainActor in
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    () throws -> (content: String, title: String?, description: String?) in
                    guard FilterListContentValidator.isSupportedLocalFile(url) else {
                        throw NSError(domain: "wBlock.filterImport", code: 3, userInfo: [
                            NSLocalizedDescriptionKey: LocalizedStrings.text(
                                "That doesn't look like a filter list.",
                                comment: "User list validation error"
                            )
                        ])
                    }
                    let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard fileSize <= UserScriptImportLimits.maximumSourceFileBytes else {
                        throw NSError(domain: "wBlock.filterImport", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: LocalizedStrings.text(
                                "The selected file is too large. Maximum size is 10 MB.",
                                comment: "Local filter import size error"
                            )
                        ])
                    }
                    let content = try String(contentsOf: url, encoding: .utf8)
                    let error = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? LocalizedStrings.text("That doesn't look like a filter list.", comment: "User list validation error")
                        : AppFilterManager.userListContentError(content)
                    if let error {
                        throw NSError(domain: "wBlock.filterImport", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: error
                        ])
                    }

                    let metadata = FilterListMetadataParser.parse(from: content, maxLines: 80)
                    return (content, metadata.title, metadata.description)
                }.value

                guard generation == stagingGeneration else { return }
                stagedFile = StagedFilterFile(filename: url.lastPathComponent, content: result.content)
                let metadataTitle = result.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                userListTitle = metadataTitle.isEmpty ? fallbackFileName(for: url) : metadataTitle
                userListDescription = result.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                isStagingFile = false
            } catch {
                guard generation == stagingGeneration else { return }
                isStagingFile = false
                importErrorMessage = error.localizedDescription
            }
        }
    }

    private func fallbackFileName(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "User List" : name
    }

    private func validationState(for rawValue: String) -> ValidationState {
        guard !rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .idle
        }

        let parsed = FilterListURLSupport.parseRemoteURLs(from: rawValue)
        guard parsed.invalidLineNumbers.isEmpty, !parsed.urls.isEmpty else {
            return .invalid
        }

        guard !newURLs.isEmpty else {
            return .duplicate
        }

        return .valid(newURLs)
    }

    private func defaultName(for url: URL) -> String {
        let lastComponent = url.deletingPathExtension().lastPathComponent
        if lastComponent.isEmpty {
            return url.host ?? "Custom Filter"
        }
        return lastComponent.replacingOccurrences(of: "-", with: " ").replacingOccurrences(
            of: "_", with: " "
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isCustomNameDuplicate: Bool {
        duplicateNameCandidates.contains(where: isDuplicateName)
    }

    /// Every name the add would save. Reviewed URLs count with their fetched
    /// titles too, not just typed names, and every URL is checked (#948).
    /// Only names on screen count, so a name left in another step can't
    /// quietly disable Next (#952).
    private var duplicateNameCandidates: [String] {
        switch addMode {
        case .url: return isReviewingURLs ? newURLs.map { nameBinding(for: $0).wrappedValue } : []
        case .paste: return isReviewingText ? [userListTitle] : []
        case .file: return stagedFile != nil ? [userListTitle] : []
        }
    }

    private func isDuplicateName(_ name: String) -> Bool {
        FilterListAddValidation.isDuplicateName(
            candidate: name, existingNames: namesBeforeSave ?? filterManager.filterLists.map(\.name))
    }

    private func beginSaving() {
        namesBeforeSave = filterManager.filterLists.map(\.name)
        isSaving = true
    }

    /// Under the name it's about, in every add mode (#952).
    @ViewBuilder
    private func duplicateNameNote(for name: String) -> some View {
        if isDuplicateName(name) {
            AddContentNote(error: LocalizedStrings.text("That name is already used by another filter list."))
        }
    }

    private enum ValidationState: Equatable {
        case idle
        case invalid
        case duplicate
        case valid([URL])
    }

}

struct EditCustomFilterView: View {
    @ObservedObject var filterManager: AppFilterManager
    let filter: FilterList

    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var description: String
    @State private var selectedCategory: FilterListCategory
    @State private var annoyanceTopic: AnnoyanceTopic
    @State private var languages: Set<String>
    @State private var errorMessage: String?

    init(filterManager: AppFilterManager, filter: FilterList) {
        self.filterManager = filterManager
        self.filter = filter
        self._name = State(initialValue: filter.name)
        self._description = State(initialValue: filter.description)
        self._selectedCategory = State(initialValue: filter.category)
        self._annoyanceTopic = State(initialValue: AnnoyanceTopic.topic(for: filter))
        self._languages = State(initialValue: Set(filter.languages))
    }

    var body: some View {
        MetadataEditSheet(title: "Edit Info", canSave: canSave, onSave: save) {
            Section {
                AddContentMetadataFields(name: $name, description: $description,
                    category: $selectedCategory, categories: FilterListCategory.userListCategories,
                    annoyanceTopic: $annoyanceTopic, languages: $languages)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if !filter.isInlineUserList {
                        Text(filter.url.absoluteString)
                            .textSelection(.enabled)
                    }
                    if isDuplicate {
                        Text("That name is already used by another filter list.")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .alert(
            "Error",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { _ in errorMessage = nil }
            )
        ) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDuplicate: Bool {
        let candidate = trimmedName
        guard !candidate.isEmpty else { return false }
        return filterManager.filterLists.contains(where: {
            $0.id != filter.id && $0.name.caseInsensitiveCompare(candidate) == .orderedSame
        })
    }

    private var canSave: Bool {
        !trimmedName.isEmpty && !isDuplicate
    }

    private func save() {
        if filterManager.updateCustomFilterList(
            id: filter.id,
            name: trimmedName,
            category: selectedCategory,
            description: description,
            languages: Array(languages),
            annoyanceTopic: AnnoyanceTopic.storedValue(annoyanceTopic, category: selectedCategory)
        ) {
            dismiss()
        } else {
            errorMessage = filterManager.statusDescription
        }
    }
}

/// Inline user lists open straight into the shared source editor (#921).
struct EditUserListView: View {
    @ObservedObject var filterManager: AppFilterManager
    let filter: FilterList

    @StateObject private var editorController = CodeMirrorEditorController(text: "", language: .filterRules, classifiesRules: true)
    @State private var isLoaded = false

    var body: some View {
        Group {
            if isLoaded {
                SourceEditorSheet(title: filter.localizedDisplayName, editorController: editorController) { text in
                    filterManager.updateUserList(
                        id: filter.id, name: filter.name, description: filter.description,
                        category: filter.category, content: text
                    )
                    return filterManager.hasError ? filterManager.statusDescription : nil
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(macOS)
                    .frame(width: 1000, height: 700)
                    #endif
            }
        }
        .task {
            let snapshot = filter
            let rules = await Task.detached { FilterListLoader().readLocalFilterContent(snapshot) ?? "" }.value
            editorController.replaceText(rules, markClean: true)
            isLoaded = true
        }
    }
}

struct RuleCapacityPopoverView: View {
    @ObservedObject var filterManager: AppFilterManager
    @Environment(\.dismiss) private var dismiss

    private var targets: [ContentBlockerTargetInfo] {
        ContentBlockerTargetManager.shared.allTargets(forPlatform: filterManager.currentPlatform)
    }

    private var filtersPaused: Bool {
        filterManager.pausedComponents.contains(.filters)
    }

    private var totalCapacity: Int {
        filterManager.safariRuleCapacity
    }

    private var enabledListsCount: Int {
        filterManager.filterLists.filter(\.isSelected).count
    }

    private var sourceRulesCount: Int {
        filterManager.filterLists
            .filter(\.isSelected)
            .reduce(0) { $0 + ($1.sourceRuleCount ?? 0) }
    }

    private var totalUsed: Int {
        filtersPaused ? 0 : filterManager.lastRuleCount
    }

    private var isUnapplied: Bool {
        !filtersPaused && enabledListsCount > 0 && filterManager.lastRuleCount == 0
    }

    private var hidingRules: Int {
        filtersPaused ? 0 : (filterManager.appliedRuleCounts?.elementHiding ?? 0)
    }

    private var networkRules: Int {
        max(0, totalUsed - hidingRules)
    }

    private var capacityFraction: Double {
        filtersPaused ? 0 : filterManager.safariRuleCapacityFraction
    }

    private var estimatedFraction: Double {
        totalCapacity > 0 ? min(Double(sourceRulesCount) / Double(totalCapacity), 1.0) : 0
    }

    private var worstFraction: Double {
        filtersPaused ? 0 : max(capacityFraction, filterManager.maxSafariSlotFraction)
    }

    private var capacityPercentColor: Color {
        if filtersPaused || isUnapplied { return .secondary }
        if worstFraction >= 0.9 { return .red }
        if worstFraction >= 0.8 { return .orange }
        return .secondary
    }

    var body: some View {
        #if os(macOS)
        capacityContent
            .padding(16)
            .frame(width: 340)
        #else
        capacitySheetContent
            .frame(idealWidth: 560, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .largeSheetPresentationCompat()
            .fittedFormSheetSizingCompat()
        #endif
    }

    #if !os(macOS)
    private var capacityColumn: some View {
        capacityContent
            .padding(SheetDesign.contentHorizontalPadding)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
            // The column stays readable in landscape, but the X sits in the
            // sheet's corner like every other sheet's (cameren, Discord).
            .overlay(alignment: .topTrailing) {
                SheetDoneButton { dismiss() }.padding(SheetDesign.contentHorizontalPadding)
            }
    }

    /// Keep the scroll indicator beside the content and scroll only when
    /// the expanded capacity panel cannot fit vertically.
    @ViewBuilder
    private var capacitySheetContent: some View {
        if #available(iOS 16.0, *) {
            ViewThatFits(in: .vertical) {
                capacityColumn
                capacityScrollView
            }
        } else {
            capacityScrollView
        }
    }

    private var capacityScrollView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            capacityColumn
        }
        .scrollBounceBasedOnSizeCompat()
    }
    #endif

    private var capacityContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Applied Rules", systemImage: "shield.lefthalf.filled")
                    .font(.headline)
                    .foregroundStyle(Color.accentColor)
                Spacer()
                #if os(macOS)
                SheetDoneButton { dismiss() }
                #else
                // Keeps the row as tall as the X drawn over the sheet's corner.
                SheetDoneButton { dismiss() }.hidden()
                #endif
            }

            safariContentBlockersSection
            scriptsExtensionSection
            footerSummary
        }
    }

    private var safariContentBlockersSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionCaption("Safari Content Blockers")

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if filtersPaused {
                        Text("Paused")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.secondary)
                    } else if isUnapplied {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(sourceRulesCount > 0 ? "~\(sourceRulesCount.formatted())" : "0")
                                .font(.title3.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                            if sourceRulesCount > 0 {
                                Text("estimated")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(totalUsed.formatted())
                                .font(.title3.weight(.semibold).monospacedDigit())
                            Text("/ \(totalCapacity.formatted())")
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    if !filtersPaused {
                        Text(isUnapplied
                            ? "~\(LocalizedFormatting.percent(sourceRulesCount > 0 ? estimatedFraction : 0))"
                            : LocalizedFormatting.percent(capacityFraction))
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(capacityPercentColor)
                    }
                }

                if isUnapplied {
                    RuleTypeCapacityBar(
                        fraction: sourceRulesCount > 0 ? estimatedFraction : 0,
                        color: Color.primary.opacity(0.45),
                        opacity: 0.35
                    )
                    .frame(height: 8)
                } else {
                    RuleTypeCapacityBar(hiding: hidingRules, total: totalUsed, capacity: totalCapacity)
                        .frame(height: 8)
                }

                if isUnapplied {
                    Text("Apply changes to see the exact Safari rule count.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !filtersPaused {
                    safariLegendView
                }

                Divider()

                VStack(spacing: 8) {
                    let sizeLimit = ContentBlockerService.safariContentBlockerJSONSizeLimit
                    ForEach(targets, id: \.slot) { target in
                        let count = filtersPaused ? 0 : (filterManager.ruleCountsByExtension[target.bundleIdentifier] ?? 0)
                        let slotHiding = filtersPaused ? 0 : (filterManager.appliedRuleCounts?.elementHidingByTarget[target.bundleIdentifier] ?? 0)
                        let slotBytes = (filtersPaused || count == 0) ? 0 : (filterManager.appliedRuleCounts?.jsonBytesByTarget[target.bundleIdentifier] ?? 0)
                        let slotFraction = min(Double(count) / Double(ContentBlockerService.safariContentBlockerRuleLimit), 1.0)
                        let sizeFraction = sizeLimit > 0 ? min(Double(slotBytes) / Double(sizeLimit), 1.0) : 0
                        let maxFraction = max(slotFraction, sizeFraction)
                        let isRuleApproaching = !filtersPaused && (slotFraction >= 0.8 || filterManager.extensionsApproachingLimit.contains(target.bundleIdentifier))
                        let isApproaching = !filtersPaused && (maxFraction >= 0.8 || isRuleApproaching)
                        let ruleColor: Color = slotFraction >= 0.9 ? .red : (isRuleApproaching ? .orange : .secondary)
                        let sizeColor: Color = sizeFraction >= 0.9 ? .red : (sizeFraction >= 0.8 ? .orange : .secondary)
                        let warningColor: Color = maxFraction >= 0.9 ? .red : (isApproaching ? .orange : .secondary)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text(target.displayName)
                                    .font(.subheadline.weight(.medium))
                                if isApproaching {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(warningColor)
                                }
                                Spacer()
                                Text("\(count.formatted()) / \(ContentBlockerService.safariContentBlockerRuleLimit.formatted())")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(ruleColor)
                            }

                            RuleTypeCapacityBar(
                                hiding: slotHiding,
                                total: count,
                                capacity: ContentBlockerService.safariContentBlockerRuleLimit
                            )
                            .frame(height: 4)

                            if !isUnapplied && sizeLimit > 0 {
                                HStack {
                                    Spacer()
                                    Text("\(Self.formattedMegabytes(slotBytes)) / \(AppFilterManager.megabytes(sizeLimit)) MB")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(sizeColor)
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
            .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Text("Safari allows 150,000 rules in each of wBlock's 5 content blockers.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var scriptsExtensionSection: some View {
        let scriptsCount = filterManager.appliedRuleCounts?.scripts ?? 0
        let urlParametersCount = filterManager.appliedRuleCounts?.urlParameters ?? 0
        let urlParamLimit = RemoveParamDNRRuleGenerator.maxGeneratedRules
        let urlParamFraction = min(Double(urlParametersCount) / Double(max(urlParamLimit, 1)), 1.0)
        let urlParamColor: Color = urlParamFraction >= 0.9 ? .red : (urlParamFraction >= 0.8 ? .orange : .secondary)

        return VStack(alignment: .leading, spacing: 6) {
            sectionCaption("wBlock Scripts Extension")

            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    ruleTypeRow(.advanced, title: "Scripts & Advanced CSS", count: scriptsCount)
                    Text("No rule limit")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 16)
                }

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    ruleTypeRow(
                        .removeParam,
                        count: urlParametersCount,
                        limit: urlParamLimit,
                        countColor: urlParamColor
                    )
                    RuleTypeCapacityBar(
                        fraction: urlParamFraction,
                        color: FilterRulesView.color(for: .removeParam)
                    )
                    .frame(height: 4)
                }
            }
            .padding(12)
            .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Text(
                LocalizedStrings.format(
                    "Applied by wBlock Scripts. Not counted toward Safari's %@ limit.",
                    comment: "Applied rules sheet: explains that wBlock Scripts rules do not count toward Safari's content blocker limit",
                    totalCapacity.formatted()
                )
            )
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footerSummary: some View {
        let text: String = {
            if enabledListsCount == 0 {
                return String(localized: "No lists enabled")
            }
            if sourceRulesCount > 0 {
                if enabledListsCount == 1 {
                    return LocalizedStrings.format(
                        "From 1 enabled list · %@ source rules",
                        comment: "Applied rules sheet footer for a single enabled list with source rule count",
                        sourceRulesCount.formatted()
                    )
                }
                return LocalizedStrings.format(
                    "From %@ enabled lists · %@ source rules",
                    comment: "Applied rules sheet footer for multiple enabled lists with source rule count",
                    enabledListsCount.formatted(),
                    sourceRulesCount.formatted()
                )
            }
            if enabledListsCount == 1 {
                return String(localized: "From 1 enabled list")
            }
            return LocalizedStrings.format(
                "From %@ enabled lists",
                comment: "Applied rules sheet footer for multiple enabled lists",
                enabledListsCount.formatted()
            )
        }()

        return Text(text)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    private func sectionCaption(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    private static func formattedMegabytes(_ bytes: Int) -> String {
        if bytes > 0 && bytes < 50_000 {
            return "<\(AppFilterManager.megabytes(100_000))"
        }
        return AppFilterManager.megabytes(bytes)
    }

    @ViewBuilder
    private var safariLegendView: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    compactLegendItem(.network, count: networkRules)
                    Spacer(minLength: 8)
                    compactLegendItem(.elementHiding, count: hidingRules)
                }
                VStack(alignment: .leading, spacing: 4) {
                    ruleTypeRow(.network, count: networkRules)
                    ruleTypeRow(.elementHiding, count: hidingRules)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ruleTypeRow(.network, count: networkRules)
                ruleTypeRow(.elementHiding, count: hidingRules)
            }
        }
    }

    private func compactLegendItem(_ kind: FilterRuleKind, count: Int) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(FilterRulesView.color(for: kind))
                .frame(width: 8, height: 8)
            Text(FilterRulesView.title(for: kind))
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(count.formatted())
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func ruleTypeRow(
        _ kind: FilterRuleKind,
        title: LocalizedStringKey? = nil,
        count: Int,
        limit: Int? = nil,
        countColor: Color = .secondary
    ) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(FilterRulesView.color(for: kind))
                .frame(width: 8, height: 8)
            if let title {
                Text(title)
                    .font(.subheadline)
            } else {
                Text(FilterRulesView.title(for: kind))
                    .font(.subheadline)
            }
            Spacer()
            Text(limit.map { "\(count.formatted()) / \($0.formatted())" } ?? count.formatted())
                .font(.caption.monospacedDigit())
                .foregroundStyle(countColor)
        }
    }
}

/// Progress bar shared by the Filters header meter and the Applied Rules sheet,
/// drawing either a Network + Element Hiding split or a single-color fill.
struct RuleTypeCapacityBar: View {
    private enum Mode {
        case split(hiding: Int, total: Int, capacity: Int)
        case single(fraction: Double, color: Color, opacity: Double)
    }

    private let mode: Mode

    init(hiding: Int, total: Int, capacity: Int) {
        self.mode = .split(hiding: hiding, total: total, capacity: capacity)
    }

    init(fraction: Double, color: Color, opacity: Double = 1) {
        self.mode = .single(fraction: fraction, color: color, opacity: opacity)
    }

    var body: some View {
        GeometryReader { proxy in
            switch mode {
            case let .split(hiding, total, capacity):
                let scale = proxy.size.width / CGFloat(max(capacity, 1))
                let hidingWidth = CGFloat(min(hiding, total)) * scale
                let usedWidth = min(CGFloat(total) * scale, proxy.size.width)
                // The filled part is its own capsule, so it ends rounded like a
                // progress bar instead of square where element hiding stops.
                HStack(spacing: 0) {
                    Rectangle().fill(FilterRulesView.color(for: .network)).frame(width: max(0, usedWidth - hidingWidth))
                    Rectangle().fill(FilterRulesView.color(for: .elementHiding)).frame(width: min(hidingWidth, usedWidth))
                }
                .clipShape(Capsule())
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))

            case let .single(fraction, color, opacity):
                let clamped = min(max(fraction, 0), 1)
                Capsule()
                    .fill(color.opacity(opacity))
                    .frame(width: proxy.size.width * CGFloat(clamped))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Capsule().fill(Color.secondary.opacity(0.15)))
            }
        }
    }
}

private extension View {
    func riskyFilterAlert(_ pending: Binding<RiskyFilterEnable?>) -> some View {
        alert(pending.wrappedValue?.title ?? "", isPresented: Binding(
            get: { pending.wrappedValue != nil },
            set: { if !$0 { pending.wrappedValue = nil } }
        ), presenting: pending.wrappedValue) { filter in
            Button("Cancel", role: .cancel) { pending.wrappedValue = nil }
            Button("Enable") {
                filter.enable()
                pending.wrappedValue = nil
            }
        } message: { filter in
            Text(filter.message)
        }
    }
}

/// Follows showsApply inside an animation, so Apply splits off and rejoins
/// with the toolbar glass morphing.
private struct ApplySplitTracking: ViewModifier {
    let showsApply: Bool
    @Binding var splitsApply: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { splitsApply = showsApply }
            .onChangeCompat(of: showsApply) { _, splits in
                withMotion(.layout) { splitsApply = splits }
            }
    }
}
