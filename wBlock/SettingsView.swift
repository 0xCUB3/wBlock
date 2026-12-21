#if os(macOS)
import AppKit
#endif
import SafariServices
import SwiftUI
import UniformTypeIdentifiers
import wBlockCoreService

struct SiteOverridesLink { let host: String? }

struct SettingsView: View {
    @ObservedObject var filterManager: AppFilterManager
    var onSwitchAppMode: ((AppMode) -> Void)? = nil
    @Binding var siteOverridesLink: SiteOverridesLink?
    @ObservedObject private var dataManager = ProtobufDataManager.shared
    @ObservedObject private var syncManager = CloudSyncManager.shared
    @ObservedObject private var zapperRuleManager = ZapperRuleManager.shared
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .basic
    @State private var showAllListsSwitch = UserDefaults.standard.string(forKey: AppMode.storageKey) == AppMode.advanced.rawValue
    @State private var cosmeticFilteringEnabled = CosmeticFilteringPreference.isEnabled()
    @State private var cosmeticIncludesGeneric = CosmeticFilteringPreference.sites().includesGeneric
    @State private var isCosmeticFilteringExpanded = false
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var safariSettingsAttempt: UUID?
    @State private var showSafariSettingsPath = false
    @State private var showsStatusPills = UserDefaults.standard.string(forKey: AppMode.storageKey) == AppMode.advanced.rawValue
    @State private var deferStatusPillsSyncOnModeChange = false
    @State private var isListNearTop = false
    #endif
    #if os(macOS)
    @Environment(\.openURL) private var openURL
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let autoUpdateIntervalPresets: [Double] = [1, 2, 4, 6, 12, 24, 48, 72, 168]
    static let reportIssueURL = URL(string: "https://github.com/0xCUB3/wBlock/issues/new?template=bug-report.yml")!
    static let featureRequestURL = URL(string: "https://github.com/0xCUB3/wBlock/issues/new?template=feature-request.yml")!
    static let sourceCodeURL = URL(string: "https://github.com/0xCUB3/wBlock")!
    private static let privacyPolicyURL = URL(string: "https://github.com/0xCUB3/wBlock/blob/main/PRIVACY_POLICY.md")!
    static let faqURL = URL(string: "https://github.com/0xCUB3/wBlock#faq")!
    static let contactURL = URL(string: "https://discord.gg/5kmuEbwsut")!
    @State private var nextScheduleLine = String(localized: "Waiting")
    /// Short form of the schedule for the Next Update pill.
    @State private var nextUpdateValue = String(localized: "Waiting")
    @State private var isOverdue = false
    #if os(macOS)
    @State private var launchAgentStatusLine = String(localized: "Checking background agent…")
    @State private var launchAgentNeedsApproval = false
    #endif
    @State private var showingRestartConfirmation = false
    @State private var isRestarting = false
    @State private var showingImportDialog = false
    @State private var showingRestoreBackupConfirmation = false
    @State private var pendingBackup: WBlockBackup? = nil
    @State private var backupStatusMessage: String? = nil
    @State private var showingBackupStatus = false
    @State private var syncProbeError: String?
    @State private var showingSyncAdoptPrompt = false
    @State private var syncAdoptTimestamp: String?
    @State private var showingBlockedCountWarning = false
    @State private var isAutoUpdateCategoriesExpanded = false
    @State private var scrollTarget: SettingsSection?
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    #if os(iOS)
        @State private var backupDocument: BackupDocument? = nil
        @State private var showingExportSheet = false
        @AppStorage(PortraitOrientationLock.storageKey) private var lockPortraitOrientation = false
    #endif

    // Computed properties backed by protobuf
    private var autoUpdateEnabled: Bool { dataManager.autoUpdateFiltersEnabled || dataManager.autoUpdateUserScriptsEnabled }
    private var autoUpdateFiltersEnabled: Bool { dataManager.autoUpdateFiltersEnabled }
    private var autoUpdateUserScriptsEnabled: Bool { dataManager.autoUpdateUserScriptsEnabled }
    private var isAutoUpdateScheduleActive: Bool { dataManager.isAutoUpdateScheduleActive }
    private var autoUpdateIntervalHours: Double { BackgroundUpdateSchedule.intervalHours(dataManager.autoUpdateIntervalHours) }
    private var autoUpdateDiagnostics: AutoUpdateDiagnosticsSnapshot { dataManager.autoUpdateDiagnostics }
    #if os(macOS)
    private var backgroundAgentDisabled: Bool { dataManager.backgroundAgentDisabled }
    #endif

    var body: some View {
        settingsContent
        #if os(macOS)
        .environment(\.controlActiveState, .active)
        #endif
        .task { await updateScheduleLine() }
        .task(id: refreshSchedule) {
            guard refreshSchedule else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
                await updateScheduleLine(shouldTriggerOverdue: false)
            }
        }
        .onDisappear {
            #if os(iOS)
            showsStatusPills = (appMode == .advanced)
            deferStatusPillsSyncOnModeChange = false
            #endif
        }
        .alert("Restart Onboarding?", isPresented: $showingRestartConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Restart", role: .destructive) { restartOnboarding() }
        } message: {
            Text(
                "This will remove all filters, userscripts, and preferences, then relaunch the onboarding flow."
            )
        }
        .alert("Restore Settings?", isPresented: $showingRestoreBackupConfirmation, presenting: pendingBackup) { _ in
            Button("Cancel", role: .cancel) { pendingBackup = nil }
            Button("Restore", role: .destructive) { performRestore() }
        } message: { backup in
            Text(backup.restoreConfirmation)
        }
        .alert("Turn On Blocked Request Count?", isPresented: $showingBlockedCountWarning) {
            Button("Cancel", role: .cancel) {}
            Button("Turn On") {
                Task {
                    await dataManager.setBlockedRequestCountEnabled(true)
                    await filterManager.refreshDNRRules()
                }
            }
        } message: {
            Text("Safari counts matching rules, not individual blocked elements. Counts include repeated requests and may be much lower than expected. wBlock applies the same blocking rules regardless of this count.")
        }
        .alert("iCloud Sync", isPresented: Binding(isPresented: $syncProbeError)) {
            Button("OK", role: .cancel) { syncProbeError = nil }
        } message: {
            Text(syncProbeError ?? "")
        }
        .alert("Backup", isPresented: $showingBackupStatus) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(backupStatusMessage ?? "")
        }
        .onChangeCompat(of: showingBackupStatus) { _, shown in
            if shown { Haptics.play(.failure) }
        }
        .fileImporter(isPresented: $showingImportDialog, allowedContentTypes: [.json], allowsMultipleSelection: false) {
            handleImportResult($0)
        }
        #if os(iOS)
        .fileExporter(
            isPresented: $showingExportSheet,
            document: backupDocument,
            contentType: .json,
            defaultFilename: exportFilename()
        ) { result in
            switch result {
            case .success:
                Haptics.play(.success)
                Task { await ConcurrentLogManager.shared.operation("settings-export", fields: ["result": "saved"]) }
            case .failure(let error):
                let failure = error as NSError
                Task { await ConcurrentLogManager.shared.operation("settings-export", fields: ["result": "failed", "domain": failure.domain, "code": String(failure.code)], level: .error) }
                showBackupError("Export failed: %@", comment: "Backup export failure", error: error)
            }
        }
        #endif
        .alert(
            "Use existing iCloud setup?",
            isPresented: $showingSyncAdoptPrompt
        ) {
            Button("Use iCloud Setup") {
                Task {
                    syncManager.setEnabled(true, startSync: false)
                    let applied = await CloudSyncManager.shared.downloadAndApplyLatestRemoteConfig(
                        trigger: "Settings-AdoptRemote"
                    )
                    if !applied {
                        await syncManager.syncNow(trigger: "Settings-AdoptRemoteFallback")
                    }
                }
            }
            Button("Start Fresh") {
                syncManager.enableReplacingRemote()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let syncAdoptTimestamp {
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "An existing wBlock configuration was found in iCloud (%@). Would you like to adopt it, or start fresh and upload your current setup?",
                            comment: "iCloud setup adoption prompt"
                        ),
                        syncAdoptTimestamp
                    )
                )
            } else {
                Text("An existing wBlock configuration was found in iCloud. Would you like to adopt it, or start fresh and upload your current setup?")
            }
        }
    }

    // MARK: - Shared section builders

    private func autoUpdateToggle(get: @escaping () -> Bool, update: @escaping (Bool) async -> Void) -> Binding<Bool> {
        Binding(get: get) { newValue in
            Task {
                await update(newValue)
                await handleAutoUpdateConfigChange()
            }
        }
    }

    private var autoUpdateToggleBinding: Binding<Bool> {
        autoUpdateToggle(get: { autoUpdateEnabled }) { await dataManager.setAutoUpdateEnabled($0) }
    }

    private var autoUpdateFiltersToggleBinding: Binding<Bool> {
        autoUpdateToggle(get: { autoUpdateFiltersEnabled }) {
            await dataManager.setAutoUpdateCategories(filtersEnabled: $0, userScriptsEnabled: autoUpdateUserScriptsEnabled)
        }
    }

    private var autoUpdateUserScriptsToggleBinding: Binding<Bool> {
        autoUpdateToggle(get: { autoUpdateUserScriptsEnabled }) {
            await dataManager.setAutoUpdateCategories(filtersEnabled: autoUpdateFiltersEnabled, userScriptsEnabled: $0)
        }
    }

    private var autoUpdateIntervalBinding: Binding<Double> {
        Binding(get: { Self.nearestPreset(to: autoUpdateIntervalHours) }) { newValue in
            Task {
                await dataManager.setAutoUpdateIntervalHours(newValue)
                await handleAutoUpdateConfigChange()
            }
        }
    }

    #if os(macOS)
    private var backgroundAgentEnabledBinding: Binding<Bool> {
        Binding(
            get: { !backgroundAgentDisabled },
            set: { newValue in
                Task {
                    await dataManager.setBackgroundAgentDisabled(!newValue)
                    let desired = dataManager.isAutoUpdateScheduleActive && !dataManager.backgroundAgentDisabled
                    await MainActor.run {
                        _ = AutoUpdateLaunchAgentManager.shared.reconcileWithAutoUpdateSetting(desired)
                    }
                    await updateScheduleLine(shouldTriggerOverdue: false)
                }
            }
        )
    }
    #endif

    private var syncEnabledBinding: Binding<Bool> {
        Binding(
            get: { syncManager.isEnabled },
            set: { newValue in
                guard syncManager.isCloudKitAvailable else { return }
                if newValue { probeAndEnableSync() } else { syncManager.setEnabled(false) }
            }
        )
    }

    private var showAllListsBinding: Binding<Bool> {
        Binding(
            get: { showAllListsSwitch },
            set: { showAll in
                let newMode: AppMode = showAll ? .advanced : .basic
                showAllListsSwitch = showAll
                #if os(iOS)
                deferStatusPillsSyncOnModeChange = (newMode != appMode)
                #endif
                if let onSwitchAppMode {
                    onSwitchAppMode(newMode)
                } else if newMode != appMode {
                    appMode = newMode
                }
            }
        )
    }

    @ViewBuilder
    private var generalSection: some View {
        Section {
            appearancePicker
            #if os(iOS)
            if PortraitOrientationLock.isAvailable {
                Toggle(isOn: $lockPortraitOrientation) {
                    rowLabel("Lock Portrait Orientation", detail: Text("Keeps the app in portrait even if the device is rotated."))
                }
                    .onChangeCompat(of: lockPortraitOrientation) { _ in
                        PortraitOrientationLock.apply()
                    }
            }
            #endif

            Toggle(isOn: showAllListsBinding) {
                rowLabel(
                    "Show All Lists",
                    detail: Text("Shows every filter list and userscript, with search, reordering, custom lists, and a manual Apply button.")
                )
            }

            Toggle(isOn: blockedRequestCountBinding) {
                rowLabel(
                    "Blocked Request Count",
                    detail: Text("Shows on the toolbar icon how many requests wBlock blocked on the current page. Only some blocks are counted.")
                )
            }

            openSafariSettingsButton
        } header: {
            #if os(macOS)
            // Keep status pills visible in both modes with matching header bleed so
            // cards align flush and toggling Show All Lists never shifts the switch.
            VStack(alignment: .leading, spacing: 16) {
                statusPills
                    .frame(maxWidth: .infinity)
                    .formHeaderBleed()
                sectionHeader(.general)
            }
            #else
            sectionHeader(.general)
            #endif
        }
    }

    private var appearancePicker: some View {
        Picker("Appearance", selection: $appearance) {
            ForEach(AppAppearance.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }

    private var masterProtectionBinding: Binding<Bool> {
        Binding(
            get: { filterManager.pausedComponents.isEmpty },
            set: { enabled in
                if !enabled { Haptics.play(.paused) }
                Task { await filterManager.setBlockingPaused(!enabled) }
            }
        )
    }

    private func componentEnabledBinding(_ component: BlockingPauseComponents) -> Binding<Bool> {
        Binding(
            get: { !filterManager.pausedComponents.contains(component) },
            set: { enabled in
                if !enabled { Haptics.play(.paused) }
                var next = filterManager.pausedComponents
                if enabled { next.remove(component) } else { next.insert(component) }
                Task { await filterManager.setPausedComponents(next) }
            }
        )
    }

    private var cosmeticFilteringBinding: Binding<Bool> {
        Binding(
            get: { cosmeticFilteringEnabled },
            set: { enabled in
                cosmeticFilteringEnabled = enabled
                if !enabled { isCosmeticFilteringExpanded = false }
                CosmeticFilteringPreference.setEnabled(enabled)
                filterManager.markNonSelectionChangesPending()
            }
        )
    }

    private var cosmeticGenericRulesBinding: Binding<Bool> {
        Binding(
            get: { cosmeticIncludesGeneric },
            set: { includesGeneric in
                cosmeticIncludesGeneric = includesGeneric
                let current = CosmeticFilteringPreference.sites()
                var updated = CosmeticFilteringPreference.Sites(
                    selectedSites: current.selectedSites,
                    excludedSites: current.excludedSites,
                    includesGeneric: includesGeneric
                )
                updated.onlySelectedSites = current.onlySelectedSites
                CosmeticFilteringPreference.setSites(updated)
                filterManager.markNonSelectionChangesPending()
            }
        )
    }

    private var blockAutoplayBinding: Binding<Bool> {
        Binding(
            get: { dataManager.isNoAutoplayEnabled },
            set: { enabled in Task { await dataManager.setNoAutoplayEnabled(enabled) } }
        )
    }

    private var gpcLearnMore: AttributedString {
        var text = AttributedString(localized: "Learn More")
        text.link = URL(string: "https://globalprivacycontrol.org/faq#StateCompliance")
        return text
    }

    private var globalPrivacyControlBinding: Binding<Bool> {
        Binding(
            get: { dataManager.isGlobalPrivacyControlEnabled },
            set: { enabled in Task { await dataManager.setGlobalPrivacyControlEnabled(enabled) } }
        )
    }

    private var blockedRequestCountBinding: Binding<Bool> {
        Binding(
            get: { dataManager.isBlockedRequestCountEnabled },
            set: { enabled in
                if enabled {
                    showingBlockedCountWarning = true
                } else {
                    Task {
                        await dataManager.setBlockedRequestCountEnabled(false)
                        await filterManager.refreshDNRRules()
                    }
                }
            }
        )
    }

    private var siteOverrideCount: Int {
        SiteOverridesView.overrideSiteCount(
            filterManager: filterManager,
            dataManager: dataManager,
            ruleManager: zapperRuleManager
        )
    }

    private func protectionToggle(
        _ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>, disabled: Bool = true
    ) -> some View {
        Toggle(isOn: isOn) { rowLabel(title, detail: Text(detail)) }
            .disabled(disabled && filterManager.isReloadBusy)
    }

    @ViewBuilder
    private var protectionSection: some View {
        Section {
            protectionToggle("wBlock", detail: "Turns every protection component on or off. The Pause button in the toolbar does the same thing.", isOn: masterProtectionBinding)
        } header: {
            sectionHeader(.protection)
        }
        .settingsAnchor(.protection)

        Section {
            protectionToggle("Content Filtering", detail: "Blocks ads, trackers, and annoyances with your enabled filter lists.", isOn: componentEnabledBinding(.filters))

            if !filterManager.pausedComponents.contains(.filters) {
                cosmeticFilteringRow.disabled(filterManager.isReloadBusy)
                if cosmeticFilteringEnabled && isCosmeticFilteringExpanded {
                    protectionToggle("Generic Rules", detail: "Hides elements on every site with rules that don't name one. Turning this off keeps site-specific hiding and makes pages lighter.", isOn: cosmeticGenericRulesBinding)
                }
            }

            protectionToggle("Userscripts & Userstyles", detail: "Runs your enabled userscripts and userstyles.", isOn: componentEnabledBinding(.userScripts))
            protectionToggle("Element Zapper", detail: "Applies the rules you made by zapping page elements.", isOn: componentEnabledBinding(.elementZapper))

            if filterManager.pausedComponents != .all {
                protectionToggle("Block Autoplay", detail: "Blocks video and audio from starting automatically until you interact with the page. Off uses Safari's default behavior.", isOn: blockAutoplayBinding, disabled: false)
            }
        } footer: {
            Text("These defaults apply to every website. To make an exception for one site, open it in Safari and use the wBlock button.")
        }
    }

    private func expandableToggleRow<Label: View>(
        isOn: Binding<Bool>,
        isExpanded: Binding<Bool>,
        canExpand: Bool = true,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Toggle(isOn: isOn) {
            Button {
                guard canExpand else { return }
                Haptics.play(.toggle)
                withMotion(.layout, reduceMotion: reduceMotion) { isExpanded.wrappedValue.toggle() }
            } label: {
                HStack(spacing: 8) {
                    label()
                    Spacer(minLength: 8)
                    if canExpand {
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded.wrappedValue ? 180 : 0))
                            .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .noFocusRingCompat()
        }
    }

    private var cosmeticFilteringRow: some View {
        expandableToggleRow(isOn: cosmeticFilteringBinding, isExpanded: $isCosmeticFilteringExpanded, canExpand: cosmeticFilteringEnabled) {
            rowLabel(
                "Cosmetic Filtering",
                detail: Text("Hides ad placeholders and other page elements using CSS rules from your filter lists.")
            )
        }
    }

    @ViewBuilder
    private var websitesSection: some View {
        Section {
            NavigationLink {
                SiteOverridesView(filterManager: filterManager)
                    .swipeBackNavigationCompat()
            } label: {
                siteOverridesRowLabel
            }

            if !ProtobufDataManager.safariHasGlobalPrivacyControl {
                Toggle(isOn: globalPrivacyControlBinding) {
                    rowLabel(
                        "Global Privacy Control",
                        detail: Text("Global Privacy Control asks websites not to sell or share personal data. Only some places require sites to honor it. It may make your browser easier to fingerprint.")
                            + Text(" ") + Text(gpcLearnMore)
                    )
                }
            }

            if ProtobufDataManager.safariSupportsRegexRedirects {
                NavigationLink {
                    RegexRedirectsView(filterManager: filterManager)
                        .swipeBackNavigationCompat()
                } label: {
                    SettingsRowLabel("Regex Redirects", accessory: .push)
                }
            }
        } header: {
            sectionHeader(.websites)
        } footer: {
            Text("Review or undo per-site overrides and Element Zapper rules in Site Overrides.")
        }
    }

    @ViewBuilder
    private var siteOverridesRowLabel: some View {
        let count = siteOverrideCount
        HStack {
            SettingsRowLabel("Site Overrides", accessory: .push)
            if count > 0 {
                #if !os(macOS)
                Spacer()
                #endif
                Text("\(count)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    @ViewBuilder
    private var advancedSection: some View {
        Section {
            NavigationLink {
                LogsView()
                    .macToolbarTitle("Logs")
                    .swipeBackNavigationCompat()
            } label: {
                SettingsRowLabel("View Logs", accessory: .push)
            }

            NavigationLink {
                autoUpdateDiagnosticsDetail
                    .swipeBackNavigationCompat()
            } label: {
                SettingsRowLabel("Background Diagnostics", accessory: .push)
            }
        } header: {
            sectionHeader(.advanced)
        }
    }

    /// A title over a footnote, the two-line label System Settings gives rows
    /// that need a sentence of explanation.
    private func rowLabel(_ title: LocalizedStringKey, detail: Text) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            // Plain gray: .secondary took the button's red or blue tint and
            // was hard to read under the Reset rows on iOS (#999).
            detail
                .font(.footnote)
                .foregroundStyle(Color.secondary)
        }
        #if os(macOS)
        .padding(.vertical, 4)
        // The form lines its switch or button up with the label's first
        // baseline, which pinned it to the title of a two-line row (#1027).
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
        #endif
    }

    private var nextScheduleSubtitle: Text {
        Text(String.localizedStringWithFormat(NSLocalizedString("Next update: %@", comment: "Auto-update schedule"), nextScheduleLine))
    }

    #if os(iOS)
    private var safariSettingsPath: Text {
        if #available(iOS 18, *) { return Text("Settings → Apps → Safari → Extensions") }
        return Text("Settings → Safari → Extensions")
    }

    private func requestSafariSettings() {
        let attempt = UUID()
        safariSettingsAttempt = attempt
        SafariExtensionSetupSupport.openExtensionSettings {
            guard safariSettingsAttempt == attempt else { return }
            safariSettingsAttempt = nil
            showSafariSettingsPath = true
        }
    }
    #endif

    private var openSafariSettingsButton: some View {
        Button {
            #if os(iOS)
            requestSafariSettings()
            #else
            SafariExtensionSetupSupport.openExtensionSettings()
            #endif
        } label: {
            #if os(iOS)
            Label {
                rowLabel("Open Safari Extension Settings", detail: safariSettingsPath)
            } icon: {
                Image(systemName: "gear")
            }
            #else
            SettingsRowLabel("Open Safari Extension Settings", systemImage: "gear", accessory: .app)
            #endif
        }
        #if os(macOS)
        .buttonStyle(MacSettingsActionStyle())
        #else
        .onChangeCompat(of: scenePhase) { phase in
            if phase != .active { safariSettingsAttempt = nil }
        }
        .task(id: safariSettingsAttempt) {
            // Settings can report success without switching apps on a repeat tap.
            guard let attempt = safariSettingsAttempt else { return }
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            guard safariSettingsAttempt == attempt, scenePhase == .active else { return }
            safariSettingsAttempt = nil
            showSafariSettingsPath = true
        }
        .alert("Open Safari Extension Settings", isPresented: $showSafariSettingsPath) {
            if #available(iOS 26.2, *) {
                Button("Try Again") { requestSafariSettings() }
            }
            Button("OK", role: .cancel) {}
        } message: {
            safariSettingsPath
        }
        #endif
    }

    /// Equal-width status cards at the top of Settings (#924, #1170).
    private var statusPills: some View {
        // Relative times in the cards age while Settings stays open.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            StatsCardsView {
                pillButton(to: .autoUpdate) {
                    StatCard(
                        title: "Next Update",
                        value: nextUpdateValue,
                        icon: "clock.arrow.circlepath",
                        valueColor: isAutoUpdateScheduleActive ? .primary : .secondary
                    )
                }

                if syncManager.isCloudKitAvailable {
                    pillButton(to: .sync) {
                        StatCard(
                            title: "iCloud Sync",
                            value: syncPillValue(now: context.date),
                            icon: syncManager.status == .error ? "exclamationmark.icloud" : "icloud",
                            valueColor: syncManager.status == .error ? .red
                                : (syncManager.isEnabled ? .primary : .secondary)
                        )
                    }
                }
            }
        }
    }

    /// A card that scrolls to the section it summarizes (#999).
    private func pillButton<Label: View>(to section: SettingsSection, @ViewBuilder label: () -> Label) -> some View {
        Button {
            Haptics.play(.toggle)
            scrollTarget = section
        } label: {
            label()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
    }

    private func syncPillValue(now: Date) -> String {
        guard syncManager.isEnabled else { return String(localized: "Off") }
        switch syncManager.status {
        case .error:
            return String(localized: "Error")
        case .checking, .downloading, .uploading, .working:
            return String(localized: "Syncing…")
        default:
            break
        }
        guard let date = syncManager.lastSyncDate else { return String(localized: "Never") }
        if now.timeIntervalSince(date) < 60 { return String(localized: "Just now") }
        return LocalizedFormatting.relativeDateTimeFormatter(unitsStyle: .abbreviated)
            .localizedString(for: date, relativeTo: now)
    }

    @ViewBuilder
    private var backupButtons: some View {
        #if os(macOS)
        CompatibleLabeledContent {
            HStack(spacing: 8) {
                Button("Export…") {
                    exportBackup()
                }

                Button("Import…") {
                    showingImportDialog = true
                }
            }
            .buttonStyle(MacSettingsActionStyle())
        } label: {
            Text("Local Backup")
        }
        #else
        Button { exportBackup() } label: {
            Label("Export Settings…", systemImage: "square.and.arrow.up")
        }
        Button { showingImportDialog = true } label: {
            Label("Import Settings…", systemImage: "square.and.arrow.down")
        }
        #endif
    }

    @ViewBuilder
    private var autoUpdateSection: some View {
        Section {
            autoUpdateMasterRow

            if isAutoUpdateCategoriesExpanded {
                Toggle("Filter Lists", isOn: autoUpdateFiltersToggleBinding)
                Toggle("Userscripts", isOn: autoUpdateUserScriptsToggleBinding)
            }

            if isAutoUpdateScheduleActive {
                autoUpdateIntervalPicker

                #if os(macOS)
                Toggle(isOn: backgroundAgentEnabledBinding) {
                    rowLabel(
                        "Background Update Agent",
                        detail: Text("Keeps filters updating while wBlock is closed. Turn off to update only while wBlock is open.")
                    )
                }
                #endif
            }

        } header: {
            sectionHeader(.autoUpdate)
        } footer: {
            // The Filters and Userscripts toolbars already check for updates.
            if isAutoUpdateScheduleActive {
                nextScheduleSubtitle
            }
        }
    }

    @ViewBuilder
    private var autoUpdateIntervalPicker: some View {
        #if os(macOS)
        if #available(macOS 13.0, *) {
            intervalPicker
        } else {
            // Monterey disables Picker items inside the inset Settings list (#1259).
            HStack {
                Text("Update Interval")
                Spacer()
                Menu(intervalDescription(hours: autoUpdateIntervalBinding.wrappedValue)) {
                    ForEach(Self.autoUpdateIntervalPresets, id: \.self) { hours in
                        Button(intervalDescription(hours: hours)) {
                            autoUpdateIntervalBinding.wrappedValue = hours
                        }
                    }
                }
                .fixedSize()
            }
        }
        #else
        intervalPicker
        #endif
    }

    private var intervalPicker: some View {
        Picker("Update Interval", selection: autoUpdateIntervalBinding) {
            ForEach(Self.autoUpdateIntervalPresets, id: \.self) { hours in
                Text(intervalDescription(hours: hours)).tag(hours)
            }
        }
    }

    private var autoUpdateMasterDetail: Text? {
        if autoUpdateFiltersEnabled && !autoUpdateUserScriptsEnabled {
            return Text("Filter lists only")
        }
        if !autoUpdateFiltersEnabled && autoUpdateUserScriptsEnabled {
            return Text("Userscripts only")
        }
        let optedInCount = dataManager.activePerItemAutoUpdateOptInCount
        if !autoUpdateEnabled && optedInCount > 0 {
            return Text(
                String.localizedStringWithFormat(
                    NSLocalizedString(
                        "On for %d selected item(s)",
                        comment: "Automatic Updates summary when only per-item opt-ins are active"
                    ),
                    optedInCount
                )
            )
        }
        return nil
    }

    private var autoUpdateMasterRow: some View {
        expandableToggleRow(isOn: autoUpdateToggleBinding, isExpanded: $isAutoUpdateCategoriesExpanded) {
            if let detail = autoUpdateMasterDetail {
                rowLabel("Automatic Updates", detail: detail)
            } else {
                Text("Automatic Updates").foregroundStyle(.primary)
            }
        }
    }

    @ViewBuilder
    private var autoUpdateDiagnosticsDetail: some View {
        diagnosticsContainer {
            Section {
                #if os(macOS)
                diagnosticDetailView(title: "Background Update Agent", detail: launchAgentStatusLine)
                if launchAgentNeedsApproval {
                    Button("Open Login Items") {
                        AutoUpdateLaunchAgentManager.shared.openLoginItemsSettings()
                    }
                }
                diagnosticDetailView(
                    title: "Auto-Update",
                    detail: dataManager.autoUpdateIsRunning ? String(localized: "Updating…")
                        : (isAutoUpdateScheduleActive ? String(localized: "Enabled") : String(localized: "Disabled"))
                )
                diagnosticDetailView(title: "Update Interval", detail: intervalDescription(hours: autoUpdateIntervalHours))
                diagnosticDetailView(title: "Next update", detail: nextScheduleLine)
                diagnosticDetailView(title: "Last Update Check", detail: formatDiagnosticTime(dataManager.autoUpdateLastCheckTime))
                diagnosticDetailView(title: "Last Successful Update", detail: formatDiagnosticTime(dataManager.autoUpdateLastSuccessfulTime))
                #else
                backgroundTaskDiagnosticsView(
                    title: "App Refresh Task",
                    diagnostics: autoUpdateDiagnostics.bgAppRefresh
                )
                backgroundTaskDiagnosticsView(
                    title: "Processing Task",
                    diagnostics: autoUpdateDiagnostics.bgProcessing
                )
                #endif
                diagnosticDetailView(title: "Foreground Catch-up", detail: foregroundCatchUpDiagnosticsLine)
            } footer: {
                #if os(iOS)
                Text("Filters update in the background, but timing is approximate. Force-quitting wBlock from the app switcher may prevent background updates until you reopen the app.")
                #endif
            }
        }
        .pageTitle("Background Diagnostics")
        .task {
            _ = await dataManager.refreshFromDiskIfModified(forceRead: true)
            await updateScheduleLine(shouldTriggerOverdue: false)
        }
    }

    /// macOS shows the diagnostics in a grouped Form like Settings; a plain
    /// List left an empty band and a divider above the first row.
    @ViewBuilder
    private func diagnosticsContainer<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        CompatibleGroupedForm { content() }
        #else
        List { content() }
        #endif
    }

    @ViewBuilder
    private func backgroundTaskDiagnosticsView(
        title: String,
        diagnostics: BackgroundTaskDiagnosticsSnapshot
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString("Scheduling: %@", comment: "Background task diagnostics"),
                    diagnosticEventLine(
                        timestamp: diagnostics.lastScheduleAttemptTime,
                        result: diagnostics.lastScheduleResult,
                        error: diagnostics.lastScheduleError,
                        fallback: String(localized: "No submit attempt yet")
                    )
                )
            )
            Text(
                String.localizedStringWithFormat(
                    NSLocalizedString("Execution: %@", comment: "Background task diagnostics"),
                    backgroundTaskExecutionLine(diagnostics)
                )
            )
        }
        .font(.body)
    }

    @ViewBuilder
    private func diagnosticDetailView(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(LocalizedStringKey(title))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(detail)
                .font(.body)
        }
    }


    private func syncOptionToggle(
        _ title: LocalizedStringKey,
        detail: LocalizedStringKey,
        isOn: Binding<Bool>
    ) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                // Changing what syncs mid-cycle would change what that cycle merges (#936).
                if syncManager.isSyncing {
                    Text("Available when the current sync finishes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(syncManager.isSyncing)
    }

    @ViewBuilder
    private var syncSection: some View {
        Section {
            Toggle("iCloud Sync", isOn: syncEnabledBinding)
                .disabled(!syncManager.isCloudKitAvailable)

            if syncManager.isCloudKitAvailable && syncManager.isEnabled {
                syncOptionToggle(
                    "Sync Userscript Enabled States",
                    detail: "When on, userscript on/off choices sync through iCloud. Turn this off to keep those choices on this device.",
                    isOn: Binding(get: { syncManager.syncUserScriptEnabledStates }, set: { syncManager.setSyncUserScriptEnabledStates($0) })
                )

                if ProtobufDataManager.safariSupportsRegexRedirects {
                    syncOptionToggle(
                        "Sync Regex Redirects",
                        detail: "When on, regex redirect rules sync through iCloud. Turn this off to keep redirects on this device.",
                        isOn: Binding(get: { syncManager.syncRegexRedirects }, set: { syncManager.setSyncRegexRedirects($0) })
                    )
                }

                #if os(macOS)
                CompatibleLabeledContent {
                    HStack(spacing: 8) {
                        if syncManager.isSyncing {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("Sync Now") {
                            Task { await syncManager.syncNow(trigger: "Manual") }
                        }
                        .buttonStyle(.bordered)
                        .disabled(syncManager.isSyncing)
                    }
                } label: {
                    Text(syncFooterLine)
                }
                #else
                Button {
                    Task { await syncManager.syncNow(trigger: "Manual") }
                } label: {
                    HStack {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                        Spacer()
                        if syncManager.isSyncing {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(syncManager.isSyncing)
                #endif
            }

            backupButtons
        } header: {
            sectionHeader(.sync)
        } footer: {
            if !syncManager.isCloudKitAvailable {
                Text("This GitHub/Homebrew build cannot use iCloud Sync. The App Store/TestFlight build can.")
            } else if syncManager.isEnabled {
                VStack(alignment: .leading, spacing: 2) {
                    #if os(iOS)
                    Text(syncFooterLine)
                    #endif
                    if let error = syncManager.lastErrorMessage {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
    }


    @ViewBuilder
    private var aboutSection: some View {
        Section {
            CompatibleLabeledContent("Version") {
                Text(
                    Bundle.main.infoDictionary?["CFBundleShortVersionString"]
                        as? String ?? "Unknown"
                )
            }
            aboutLinkRow("FAQ", destination: Self.faqURL)
            #if os(macOS)
            Button {
                presentMacHelpAndSupportMenu()
            } label: {
                SettingsRowLabel("Help & Support", accessory: .popover)
            }
            .buttonStyle(MacSettingsActionStyle())
            .background(MacHelpMenuAnchorView())
            #else
            NavigationLink {
                helpAndSupportDetail
                    .swipeBackNavigationCompat()
            } label: {
                SettingsRowLabel("Help & Support", accessory: .push)
            }
            #endif
            if appMode == .advanced {
                aboutLinkRow("Source Code", destination: Self.sourceCodeURL)
            }
            aboutLinkRow("Privacy Policy", destination: Self.privacyPolicyURL)
        } header: {
            sectionHeader(.about)
        }
    }

    @ViewBuilder
    private func aboutLinkRow(_ title: LocalizedStringKey, destination: URL) -> some View {
        #if os(macOS)
        Button {
            openURL(destination)
        } label: {
            SettingsRowLabel(title, accessory: .external)
        }
        .buttonStyle(MacSettingsActionStyle())
        #else
        Link(destination: destination) {
            SettingsRowLabel(title, accessory: .external)
        }
        #endif
    }

    #if os(iOS)
    private var helpAndSupportDetail: some View {
        List {
            Section {
                Link(destination: Self.reportIssueURL) {
                    Label("Report an Issue", systemImage: "exclamationmark.triangle")
                }
                Link(destination: Self.featureRequestURL) {
                    Label("Request a Feature", systemImage: "lightbulb")
                }
                Link(destination: Self.contactURL) {
                    Label("Discord", systemImage: "bubble.left")
                }
            }
        }
        .unifiedTabListStyle()
        .topScrollEdgeEffectCompat()
        .pageTitle("Help & Support")
    }
    #endif

    #if os(macOS)
    private func presentMacHelpAndSupportMenu() {
        let menu = NSMenu()
        for (title, symbol, url) in [
            (String(localized: "Report an Issue"), "exclamationmark.triangle", Self.reportIssueURL),
            (String(localized: "Request a Feature"), "lightbulb", Self.featureRequestURL),
            (String(localized: "Discord"), "bubble.left", Self.contactURL),
        ] {
            let item = NSMenuItem(title: title, action: #selector(MacURLMenuTarget.open(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.representedObject = url
            item.target = MacURLMenuTarget.shared
            menu.addItem(item)
        }
        if let anchor = MacHelpMenuAnchor.shared.view, anchor.window != nil {
            let origin = NSPoint(x: max(0, anchor.bounds.maxX - 180), y: anchor.isFlipped ? anchor.bounds.maxY : 0)
            menu.popUp(positioning: nil, at: origin, in: anchor)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
    #endif

    @ViewBuilder
    private var dangerZoneSection: some View {
        Section {
            #if os(macOS)
            CompatibleLabeledContent {
                Button(isRestarting ? "Restarting…" : "Restart", role: .destructive) {
                    showingRestartConfirmation = true
                }
                .buttonStyle(.bordered)
                .foregroundStyle(.red)
                .disabled(isRestarting)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] }
            } label: {
                rowLabel(
                    "Restart Onboarding",
                    detail: Text("This will remove all filters, userscripts, and preferences, then relaunch the onboarding flow.")
                )
                .foregroundStyle(.red)
            }
            #else
            Button(role: .destructive) {
                showingRestartConfirmation = true
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: isRestarting ? "hourglass" : "arrow.counterclockwise")
                        .font(.body)
                        .foregroundStyle(.red)
                        .frame(width: 24, alignment: .center)
                    rowLabel(
                        isRestarting ? "Restarting…" : "Restart Onboarding",
                        detail: Text("This will remove all filters, userscripts, and preferences, then relaunch the onboarding flow.")
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tint(.red)
            .disabled(isRestarting)
            #endif
        } header: {
            sectionHeader(.reset)
        }
    }

    private var settingsContent: some View {
        CompatibleTabNavigationStack { settingsRootContent }
    }

    private var settingsRootContent: some View {
        // Section headers carry ids, so the pills
        // can scroll to them in a page that has grown long (#999).
        ScrollViewReader { proxy in
            settingsList
                .swipeBackRootCompat()
                .toolbar {
                    PauseBlockingToolbarItem(filterManager: filterManager)
                }
                .onChangeCompat(of: scrollTarget) { _, target in
                    guard let target else { return }
                    withMotion(.layout, reduceMotion: reduceMotion) { proxy.scrollTo(target, anchor: Self.sectionScrollAnchor) }
                    scrollTarget = nil
                }
                .onAppear {
                    let isAdvanced = (appMode == .advanced)
                    showAllListsSwitch = isAdvanced
                    syncCosmeticFilteringState()
                    #if os(iOS)
                    showsStatusPills = isAdvanced
                    deferStatusPillsSyncOnModeChange = false
                    #endif
                }
                .onChangeCompat(of: dataManager.hasCompletedOnboarding) { _, completed in
                    syncCosmeticFilteringState()
                    if !completed {
                        isCosmeticFilteringExpanded = false
                        nextScheduleLine = String(localized: "Waiting")
                        nextUpdateValue = String(localized: "Waiting")
                        isOverdue = false
                    }
                }
                .modifier(SiteOverridesDeepLinkModifier(
                    isPresented: Binding(
                        get: { siteOverridesLink != nil },
                        set: { if !$0 { siteOverridesLink = nil } }
                    ),
                    host: siteOverridesLink?.host,
                    filterManager: filterManager
                ))
                .onChangeCompat(of: appMode) { _, newMode in
                    let isAdvanced = (newMode == .advanced)
                    if showAllListsSwitch != isAdvanced {
                        showAllListsSwitch = isAdvanced
                    }
                    #if os(iOS)
                    if deferStatusPillsSyncOnModeChange {
                        deferStatusPillsSyncOnModeChange = false
                        if isListNearTop, showsStatusPills != isAdvanced {
                            withMotion(.fade, reduceMotion: reduceMotion) {
                                showsStatusPills = isAdvanced
                            }
                        }
                    } else if showsStatusPills != isAdvanced {
                        showsStatusPills = isAdvanced
                    }
                    #endif
                }
        }
    }

    @ViewBuilder
    private var settingsList: some View {
        #if os(iOS)
        List {
            if showsStatusPills {
                Section {
                    statusPills
                        .unifiedTabCardSectionRow()
                }
            }
            settingsSections
        }
        .unifiedTabListStyle()
        .modifier(SettingsTopTrackingModifier(isNearTop: $isListNearTop) {
            let isAdvanced = (appMode == .advanced)
            if showsStatusPills != isAdvanced {
                withMotion(.fade, reduceMotion: reduceMotion) {
                    showsStatusPills = isAdvanced
                }
            }
        })
        .topScrollEdgeEffectCompat()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        #else
        // A grouped Form, as in System Settings (#1018), falling back to a scrollable inset List on macOS 12 (#1194).
        CompatibleGroupedForm { settingsSections }
        // The form lines a switch up with the label's first baseline, which sat
        // it high on a two-line row; this style centers it (#1034).
        .toggleStyle(MacTrailingSwitchToggleStyle())
        #endif
    }

    /// An iOS List scrolls a section's first row to the top of its frame,
    /// behind the translucent bar, so the target sits a header's height lower.
    #if os(iOS)
    private static let sectionScrollAnchor = UnitPoint(x: 0.5, y: 0.17)
    #else
    private static let sectionScrollAnchor = UnitPoint.top
    #endif

    /// The scroll target: the header in the Mac card list, which draws
    /// headers as plain views, and the whole section in an iOS List, where a
    /// header id scrolled to the wrong place.
    private func sectionHeader(_ section: SettingsSection) -> some View {
        #if os(macOS)
        Text(section.title).id(section)
        #else
        Text(section.title)
        #endif
    }

    @ViewBuilder
    private var settingsSections: some View {
        generalSection.settingsAnchor(.general)
        protectionSection
        websitesSection.settingsAnchor(.websites)
        autoUpdateSection.settingsAnchor(.autoUpdate)
        syncSection.settingsAnchor(.sync)
        advancedSection.settingsAnchor(.advanced)
        aboutSection.settingsAnchor(.about)
        dangerZoneSection.settingsAnchor(.reset)
    }

    private func handleAutoUpdateConfigChange() async {
        await SharedAutoUpdateManager.shared.resetScheduleAfterConfigurationChange()
        await updateScheduleLine()
    }

    private func probeAndEnableSync() {
        guard syncManager.isCloudKitAvailable else { return }
        Task {
            let probe = await CloudSyncManager.shared.probeRemoteConfig()
            if let error = probe.error {
                syncProbeError = error
                return
            }
            guard probe.exists else {
                syncManager.setEnabled(true)
                return
            }

            if let updatedAt = probe.updatedAt {
                let formatter = LocalizedFormatting.relativeDateTimeFormatter(unitsStyle: .short)
                let date = Date(timeIntervalSince1970: updatedAt)
                syncAdoptTimestamp = formatter.localizedString(for: date, relativeTo: Date())
            } else {
                syncAdoptTimestamp = nil
            }
            showingSyncAdoptPrompt = true
        }
    }
}
extension SettingsView {

    // MARK: - Backup/Restore

    private func exportFilename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "wBlock-Backup-\(formatter.string(from: Date())).json"
    }

    private func showBackupError(_ formatKey: String, comment: String, error: Error) {
        backupStatusMessage = String.localizedStringWithFormat(
            NSLocalizedString(formatKey, comment: comment),
            error.localizedDescription
        )
        showingBackupStatus = true
    }

    private func exportBackup() {
        Task { @MainActor in
            let data: Data
            do {
                let backup = try await BackupManager.createBackup(filterManager: filterManager)
                data = try await Task.detached(priority: .utility) {
                    try BackupManager.exportData(backup: backup)
                }.value
            } catch {
                await ConcurrentLogManager.shared.operation("settings-export", fields: ["result": "creation-failed"], level: .error)
                showBackupError("Export failed: %@", comment: "Backup export failure", error: error)
                return
            }

            #if os(macOS)
            // Attach the save panel to the window as a sheet (#625).
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else { return }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.json]
            panel.nameFieldStringValue = exportFilename()
            panel.beginSheetModal(for: window) { response in
                guard response == .OK, let url = panel.url else {
                    Task { await ConcurrentLogManager.shared.operation("settings-export", fields: ["result": "cancelled"]) }
                    return
                }
                do {
                    try url.withSecurityScopedAccess { try data.write(to: $0, options: .atomic) }
                    Task { await ConcurrentLogManager.shared.operation("settings-export", fields: ["result": "saved", "bytes": String(data.count)]) }
                } catch {
                    let failure = error as NSError
                    Task { await ConcurrentLogManager.shared.operation("settings-export", fields: ["result": "failed", "domain": failure.domain, "code": String(failure.code)], level: .error) }
                    showBackupError("Export failed: %@", comment: "Backup export failure", error: error)
                }
            }
            #else
            backupDocument = BackupDocument(data: data)
            showingExportSheet = true
            #endif
        }
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            Task { @MainActor in
                do {
                    pendingBackup = try await Task.detached(priority: .utility) {
                        try url.withSecurityScopedAccess { try BackupManager.importData(from: Data(contentsOf: $0)) }
                    }.value
                    showingRestoreBackupConfirmation = true
                } catch {
                    showBackupError("Failed to read backup: %@", comment: "Backup import read failure", error: error)
                }
            }
        case .failure(let error):
            showBackupError("Import failed: %@", comment: "Backup import failure", error: error)
        }
    }

    private func performRestore() {
        guard let backup = pendingBackup else { return }
        pendingBackup = nil
        Task {
            do {
                try await BackupManager.restoreBackup(backup, filterManager: filterManager)
            } catch {
                showBackupError("Import failed: %@", comment: "Backup import failure", error: error)
                return
            }
            #if os(iOS)
            PortraitOrientationLock.apply()
            #endif
            await MainActor.run { syncCosmeticFilteringState() }
            await SharedAutoUpdateManager.shared.resetScheduleAfterConfigurationChange()
            filterManager.forceApplyChanges(checkForUpdates: true)
        }
    }

    // MARK: - User Defaults / Onboarding

    private func restartOnboarding() {
        guard !isRestarting else { return }
        isRestarting = true
        showingRestartConfirmation = false

        Task {
            defer {
                Task { @MainActor in isRestarting = false }
            }
            await filterManager.completeResetForOnboarding()
            await MainActor.run {
                syncCosmeticFilteringState()
                isCosmeticFilteringExpanded = false
                nextScheduleLine = String(localized: "Waiting")
                nextUpdateValue = String(localized: "Waiting")
            }
        }
    }

    private func syncCosmeticFilteringState() {
        cosmeticFilteringEnabled = CosmeticFilteringPreference.isEnabled()
        cosmeticIncludesGeneric = CosmeticFilteringPreference.sites().includesGeneric
        if !cosmeticFilteringEnabled {
            isCosmeticFilteringExpanded = false
        }
    }

    private static func nearestPreset(to hours: Double) -> Double {
        autoUpdateIntervalPresets.min(by: { abs($0 - hours) < abs($1 - hours) }) ?? 6
    }

    private func intervalDescription(hours rawHours: Double) -> String {
        let hours = BackgroundUpdateSchedule.intervalHours(rawHours)
        if hours.truncatingRemainder(dividingBy: 24) == 0 {
            let days = Int(hours / 24)
            return localizedIntervalCount("Every %d days", count: days)
        }

        if hours >= 24 {
            let days = Int(hours / 24)
            let remainingHours = Int(hours) % 24
            if remainingHours == 0 {
                return localizedIntervalCount("Every %d days", count: days)
            }
            let duration = TimeInterval(hours * 3600)
            let formattedDuration = LocalizedFormatting.dateComponentsFormatter(
                allowedUnits: [.day, .hour],
                unitsStyle: .abbreviated,
                maximumUnitCount: 2
            ).string(from: duration)

            return String.localizedStringWithFormat(
                NSLocalizedString("Every %@", comment: "Auto-update interval"),
                formattedDuration ?? "\(days) \(remainingHours)"
            )
        }

        return localizedIntervalCount("Every %d hours", count: Int(hours))
    }

    private func localizedIntervalCount(_ key: String, count: Int) -> String {
        String.localizedStringWithFormat(
            NSLocalizedString(key, comment: "Auto-update interval"),
            count
        )
    }

    private func shortSchedule(_ status: SharedAutoUpdateManager.AutoUpdateStatus) -> String {
        if status.isRunning { return String(localized: "Updating…") }
        guard let scheduledAt = status.scheduledAt, let remaining = status.remaining else {
            return String(localized: "Waiting")
        }
        if status.isOverdue || remaining < 60 { return String(localized: "Due Now") }
        return LocalizedFormatting.relativeDateTimeFormatter(unitsStyle: .abbreviated)
            .localizedString(for: scheduledAt, relativeTo: Date())
    }

    private func formatSchedule(scheduledAt: Date?, remaining: TimeInterval?, isOverdue: Bool, isRunning: Bool)
        -> String
    {
        guard let scheduledAt, let remaining else {
            return String(localized: "Waiting")
        }

        if isOverdue || remaining <= 0 {
            if isRunning {
                return String(localized: "Updating…")
            }
            return String(localized: "due now")
        }

        let componentsFormatter = LocalizedFormatting.dateComponentsFormatter(
            allowedUnits: [.day, .hour, .minute],
            unitsStyle: .short,
            maximumUnitCount: 2
        )
        let relative = componentsFormatter.string(from: remaining) ?? String(localized: "soon")

        let timeFormatter = LocalizedFormatting.timeFormatter()
        let timeString = timeFormatter.string(from: scheduledAt)

        return String.localizedStringWithFormat(
            NSLocalizedString("in %@ (%@)", comment: "Relative schedule"),
            relative,
            timeString
        )
    }

    private var foregroundCatchUpDiagnosticsLine: String {
        let timestamp = autoUpdateDiagnostics.lastForegroundCatchUpTime
        guard timestamp > 0 else {
            return String(localized: "No foreground catch-up recorded")
        }

        return String.localizedStringWithFormat(
            NSLocalizedString("%@ %@", comment: "Diagnostic event summary"),
            humanReadableDiagnosticResult(autoUpdateDiagnostics.lastForegroundCatchUpReason),
            formatDiagnosticTime(timestamp)
        )
    }

    private func formatDiagnosticTime(_ timestamp: Int64) -> String {
        guard timestamp > 0 else { return String(localized: "never") }
        let formatter = LocalizedFormatting.relativeDateTimeFormatter(unitsStyle: .short)
        return formatter.localizedString(
            for: Date(timeIntervalSince1970: TimeInterval(timestamp)),
            relativeTo: Date()
        )
    }

    private func diagnosticEventLine(
        timestamp: Int64,
        result: String,
        error: String,
        fallback: String
    ) -> String {
        guard timestamp > 0 else { return fallback }
        let normalizedResult = result.isEmpty ? AutoUpdateDiagnosticResult.recorded.rawValue : result
        let status = humanReadableDiagnosticResult(normalizedResult)
        if error.isEmpty {
            return String.localizedStringWithFormat(
                NSLocalizedString("%@ %@", comment: "Diagnostic event summary"),
                status,
                formatDiagnosticTime(timestamp)
            )
        }
        return String.localizedStringWithFormat(
            NSLocalizedString("%@ %@, %@", comment: "Diagnostic event summary with error"),
            status,
            formatDiagnosticTime(timestamp),
            error
        )
    }

    private func backgroundTaskExecutionLine(_ diagnostics: BackgroundTaskDiagnosticsSnapshot) -> String {
        if diagnostics.lastExpirationTime >= diagnostics.lastCompletionTime,
           diagnostics.lastExpirationTime >= diagnostics.lastStartTime,
           diagnostics.lastExpirationTime > 0
        {
            return String.localizedStringWithFormat(
                NSLocalizedString("Expired %@", comment: "Background task execution status"),
                formatDiagnosticTime(diagnostics.lastExpirationTime)
            )
        }

        if diagnostics.lastCompletionTime > 0 {
            return String.localizedStringWithFormat(
                NSLocalizedString("%@ %@", comment: "Diagnostic event summary"),
                humanReadableDiagnosticResult(diagnostics.lastCompletionResult),
                formatDiagnosticTime(diagnostics.lastCompletionTime)
            )
        }

        if diagnostics.lastStartTime > 0 {
            return String.localizedStringWithFormat(
                NSLocalizedString("Started %@", comment: "Background task execution status"),
                formatDiagnosticTime(diagnostics.lastStartTime)
            )
        }

        return String(localized: "No background run recorded")
    }

    private func humanReadableDiagnosticResult(_ value: String) -> String {
        guard let result = AutoUpdateDiagnosticResult(
            rawValue: value.isEmpty ? AutoUpdateDiagnosticResult.recorded.rawValue : value
        ) else {
            return value.replacingOccurrences(of: "_", with: " ").localizedCapitalized
        }
        switch result {
        case .registered: return String(localized: "Registered")
        case .failed: return String(localized: "Failed")
        case .submitted: return String(localized: "Submitted")
        case .infoPlistMissing: return String(localized: "Info.plist missing")
        case .tooManyPending: return String(localized: "Too many pending tasks")
        case .unavailable: return String(localized: "Unavailable")
        case .schedulerError: return String(localized: "Scheduler error")
        case .submitFailed: return String(localized: "Submit failed")
        case .completed: return String(localized: "Completed")
        case .timedOut: return String(localized: "Timed out")
        case .deferred: return String(localized: "Deferred")
        case .overdue: return String(localized: "Overdue catch-up")
        case .dueSoon: return String(localized: "Due soon catch-up")
        case .recorded: return String(localized: "Recorded")
        @unknown default: return value.replacingOccurrences(of: "_", with: " ").localizedCapitalized
        }
    }

    private var syncFooterLine: String {
        if syncManager.lastErrorMessage != nil { return syncManager.statusLine }
        switch syncManager.status {
        case .checking, .downloading, .uploading, .working: return syncManager.statusLine
        default: return syncManager.lastSyncLine
        }
    }

    private func updateScheduleLine(shouldTriggerOverdue: Bool = true) async {
        #if os(macOS)
        let launchAgentStatus = await AutoUpdateLaunchAgentManager.shared.currentStatusForDisplay()
        guard !Task.isCancelled else { return }
        let agentIntentionallyOff = backgroundAgentDisabled && !launchAgentStatus.isRegistered
        let launchAgentDetail = agentIntentionallyOff
            ? String(localized: "Background agent off (updates run while wBlock is open)")
            : launchAgentStatus.detail
        let launchAgentApproval = agentIntentionallyOff ? false : launchAgentStatus.needsApproval
        #endif

        let status = isAutoUpdateScheduleActive ? await SharedAutoUpdateManager.shared.nextScheduleStatus() : nil
        guard !Task.isCancelled, !isRestarting, dataManager.hasCompletedOnboarding else { return }
        let scheduleDescription = status.map {
            formatSchedule(scheduledAt: $0.scheduledAt, remaining: $0.remaining, isOverdue: $0.isOverdue, isRunning: $0.isRunning)
        } ?? String(localized: "Disabled")
        let shortDescription = status.map(shortSchedule) ?? String(localized: "Off")
        let overdue = status?.isOverdue ?? false

        await MainActor.run {
            nextScheduleLine = scheduleDescription
            nextUpdateValue = shortDescription
            isOverdue = overdue
            #if os(macOS)
            launchAgentStatusLine = launchAgentDetail
            launchAgentNeedsApproval = launchAgentApproval
            #endif
        }

        if let status, shouldTriggerOverdue && status.isOverdue && !status.isRunning {
            await SharedAutoUpdateManager.shared.maybeRunAutoUpdate(trigger: "SettingsOverdueDetection", force: true)
            await updateScheduleLine(shouldTriggerOverdue: false)
        }
    }

    private var refreshSchedule: Bool {
        dataManager.hasCompletedOnboarding && !isRestarting && isAutoUpdateScheduleActive
    }
}

/// Floating bottom accessory shown while blocking is paused.
struct PauseBlockingBanner: View {
    @ObservedObject var filterManager: AppFilterManager

    private var pausedSubtitle: String? {
        let normalized = filterManager.pausedComponents.intersection(.all)
        guard !normalized.isEmpty else { return nil }
        if normalized == .all {
            return nil
        }
        return PauseBlockingCopy.pausedSummary(for: normalized)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.slash.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 1) {
                Text("Protection Paused")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if let pausedSubtitle {
                    Text(pausedSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            Button {
                Haptics.play(.tap)
                Task { await filterManager.setBlockingPaused(false) }
            } label: {
                if filterManager.isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("Resume")
                        .font(.caption.weight(.semibold))
                }
            }
            #if os(iOS)
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.mini)
            #else
            // Inside macOS 26 Liquid Glass, a prominent orange bezel double-vibrances into
            // washed-out yellow behind white text (#1232). Keep a neutral capsule bezel.
            .buttonStyle(.bordered)
            .controlSize(.small)
            #endif
            .modifier(CapsuleButtonShapeCompat())
            .fixedSize()
            .disabled(filterManager.isReloadBusy)
            .accessibilityLabel("Resume Blocking")
        }
        #if os(macOS)
        .padding(.horizontal, 16).padding(.vertical, 10)
        #else
        .padding(.horizontal, 14).padding(.vertical, 8)
        #endif
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

private struct CapsuleButtonShapeCompat: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 15.0, macOS 14.0, *) { content.buttonBorderShape(.capsule) } else { content }
    }
}

/// The pause control every tab shows in the same leading spot.
struct PauseBlockingToolbarItem: ToolbarContent {
    @ObservedObject var filterManager: AppFilterManager

    var body: some ToolbarContent {
        #if os(macOS)
        ToolbarItem(placement: .navigation) { PauseBlockingButton(filterManager: filterManager) }
        #else
        ToolbarItem(placement: .topBarLeading) { PauseBlockingButton(filterManager: filterManager) }
        #endif
    }
}

struct PauseBlockingButton: View {
    @ObservedObject var filterManager: AppFilterManager

    var body: some View {
        let isPaused = !filterManager.pausedComponents.isEmpty
        let title: LocalizedStringKey = isPaused ? "Resume Blocking" : "Pause Blocking"
        Toggle(isOn: Binding(get: { isPaused }) { newValue in
            guard newValue != isPaused else { return }
            if newValue { Haptics.play(.paused) }
            Task { await filterManager.setBlockingPaused(newValue) }
        }) {
            Label(title, systemImage: "pause.fill")
        }
        .toggleStyle(.button)
        .help(title)
        .disabled(filterManager.isReloadBusy)
    }
}

/// Pushes SiteOverridesView when deep-linked from the Safari extension popover.
private struct SiteOverridesDeepLinkModifier: ViewModifier {
    @Binding var isPresented: Bool
    let host: String?
    let filterManager: AppFilterManager

    func body(content: Content) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            content.navigationDestination(isPresented: $isPresented) {
                SiteOverridesView(filterManager: filterManager, initialHost: host)
                    .swipeBackNavigationCompat()
            }
        } else {
            content.sheet(isPresented: $isPresented) {
                CompatibleNavigationStack { SiteOverridesView(filterManager: filterManager, initialHost: host) }
            }
        }
    }
}

/// Settings' sections in page order, for the pills.
enum SettingsSection: Hashable {
    case general, protection, websites, autoUpdate, sync, advanced, about, reset

    var title: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .protection: "Protection"
        case .websites: "Advanced"
        case .autoUpdate: "Auto-Update"
        case .sync: "Sync & Backup"
        case .advanced: "Diagnostics"
        case .about: "About"
        case .reset: "Reset"
        }
    }
}

private extension View {
    @ViewBuilder
    func settingsAnchor(_ section: SettingsSection) -> some View {
        #if os(iOS)
        id(section)
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct SettingsTopTrackingModifier: ViewModifier {
    @Binding var isNearTop: Bool
    let onReachTop: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollGeometryChange(for: Bool.self) {
                $0.contentOffset.y + $0.contentInsets.top <= 40
            } action: { _, nearTop in
                if isNearTop != nearTop { isNearTop = nearTop }
                if nearTop { onReachTop() }
            }
        } else {
            content
        }
    }
}
#endif

#if os(macOS)
@MainActor
private final class MacHelpMenuAnchor {
    static let shared = MacHelpMenuAnchor()
    weak var view: NSView?
}

private struct MacHelpMenuAnchorView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        MacHelpMenuAnchor.shared.view = view
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { MacHelpMenuAnchor.shared.view = nsView }
}

private final class MacURLMenuTarget: NSObject {
    static let shared = MacURLMenuTarget()
    @objc func open(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.open(url) }
    }
}
#endif

#if os(macOS)
private struct MacSettingsActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let outline = RoundedRectangle(cornerRadius: 7, style: .continuous)
        configuration.label
            .foregroundStyle(.blue)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(outline.fill(Color.blue.opacity(configuration.isPressed ? 0.15 : 0)))
            .overlay(outline.strokeBorder(Color.blue.opacity(0.6)))
            .contentShape(outline)
    }
}
#endif
