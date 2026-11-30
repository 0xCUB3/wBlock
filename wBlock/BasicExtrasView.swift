import SwiftUI
import wBlockCoreService

/// Basic mode Extras tab: curated Video & Reading cards with bespoke IconBadges,
/// Dark Reader live appearance swatch badge, inline settings pills revealed only
/// when enabled, automatic scripts hidden, and active advanced/custom scripts
/// surfaced truthfully under "Also on".
struct BasicExtrasView: View {
    @ObservedObject var userScriptManager: UserScriptManager
    @ObservedObject var filterManager: AppFilterManager
    let onRefresh: () async -> Void

    private struct ScriptActionSelection: Identifiable {
        let id: UUID
        let action: UserScriptContextMenuAction
    }

    private static let rememberedAlsoOnScriptIDsKey = "wBlock.basicRememberedAlsoOnScriptIDs"
    @State private var downloadingScriptIDs = Set<UUID>()
    @State private var pendingBetaScript: UserScript?
    @State private var selectedScriptInfo: UserScript?
    @State private var scriptPendingDeletion: UserScript?
    @State private var selectedScriptAction: ScriptActionSelection?
    @State private var selectedScriptSettings: ScriptActionSelection?
    @State private var selectedScriptPatterns: ScriptActionSelection?
    @State private var rememberedAlsoOnScriptIDs: Set<UUID> = BasicExtrasView.readRememberedAlsoOnScriptIDs()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: GroupIdentifier.shared.value) ?? .standard
    }

    private var activeLanguageCodes: Set<String> {
        var codes = Set(Locale.preferredLanguages.compactMap {
            Locale(identifier: $0).languageCode?.lowercased()
        })
        if let stored = Self.sharedDefaults.stringArray(forKey: OnboardingView.selectedLanguagesDefaultsKey) {
            codes.formUnion(stored.map { $0.lowercased() })
        }
        return codes
    }

    private func featuredScripts(in group: BuiltInUserScriptBasicGroup) -> [UserScript] {
        let preferredOrder: [String]
        switch group {
        case .video:
            preferredOrder = ["Tube Cleaner", "Player Cleaner", "DeArrow", "Return YouTube Dislike", "TwitchAdSolutions (vaft)"]
        case .reading:
            preferredOrder = ["Dark Reader", "Disable AMP", "Bypass Paywalls Clean"]
        case .protection:
            preferredOrder = ["tinyShield", "AdGuard Popup Blocker", "Cross-Site Redirect Protection", "AdGuard Extra"]
        }

        let langs = activeLanguageCodes
        let matching = userScriptManager.userScripts.filter { script in
            guard userScriptManager.builtInTier(for: script) == .featured,
                  userScriptManager.builtInBasicGroup(for: script) == group else {
                return false
            }
            let scriptLangs = userScriptManager.builtInLanguages(for: script)
            if scriptLangs.isEmpty || script.isEnabled {
                return true
            }
            return !Set(scriptLangs).isDisjoint(with: langs)
        }
        return matching.sorted { lhs, rhs in
            let lIdx = preferredOrder.firstIndex(of: lhs.name) ?? Int.max
            let rIdx = preferredOrder.firstIndex(of: rhs.name) ?? Int.max
            if lIdx != rIdx { return lIdx < rIdx }
            return lhs.localizedDisplayName.localizedCaseInsensitiveCompare(rhs.localizedDisplayName) == .orderedAscending
        }
    }

    /// Advanced-only built-in scripts and custom user-added scripts/styles
    /// surfaced under "Also on". Custom scripts stay listed even when turned
    /// off until explicitly deleted; advanced-only built-in scripts stay
    /// listed once enabled until explicitly removed. Automatic scripts stay
    /// hidden with their state untouched.
    private var alsoOnScripts: [UserScript] {
        userScriptManager.userScripts.filter { script in
            let tier = userScriptManager.builtInTier(for: script)
            guard tier == .advancedOnly || tier == nil else { return false }
            let isEnabled = userScriptManager.userScriptToggleState(for: script.id)?.desired ?? script.isEnabled
            return isEnabled || tier == nil || rememberedAlsoOnScriptIDs.contains(script.id)
        }
    }

    private static func readRememberedAlsoOnScriptIDs() -> Set<UUID> {
        let raw = UserDefaults.standard.stringArray(forKey: rememberedAlsoOnScriptIDsKey) ?? []
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    private func saveRememberedAlsoOnScriptIDs(_ ids: Set<UUID>) {
        guard ids != rememberedAlsoOnScriptIDs else { return }
        rememberedAlsoOnScriptIDs = ids
        UserDefaults.standard.set(ids.map(\.uuidString).sorted(), forKey: Self.rememberedAlsoOnScriptIDsKey)
    }

    private func syncRememberedAlsoOnScriptIDs() {
        let advancedOnlyScripts = userScriptManager.userScripts.filter {
            userScriptManager.builtInTier(for: $0) == .advancedOnly
        }
        let validIDs = Set(advancedOnlyScripts.map(\.id))
        let activeIDs = Set(advancedOnlyScripts.filter { script in
            userScriptManager.userScriptToggleState(for: script.id)?.desired ?? script.isEnabled
        }.map(\.id))
        let next = rememberedAlsoOnScriptIDs.intersection(validIDs).union(activeIDs)
        saveRememberedAlsoOnScriptIDs(next)
    }

    private func removeAlsoOnScript(_ script: UserScript) {
        Haptics.play(.tap)
        var next = rememberedAlsoOnScriptIDs
        next.remove(script.id)
        saveRememberedAlsoOnScriptIDs(next)

        if userScriptManager.builtInTier(for: script) == nil {
            Task {
                await userScriptManager.removeUserScript(script)
            }
        } else if script.isEnabled {
            setScriptEnabled(script, enabled: false)
        }
    }

    var body: some View {
        extrasContainer
            .confirmationDialog(
                scriptPendingDeletion?.isUserStyle == true ? "Remove Style?" : "Remove Userscript?",
                isPresented: Binding(
                    get: { scriptPendingDeletion != nil },
                    set: { if !$0 { scriptPendingDeletion = nil } }
                ),
                presenting: scriptPendingDeletion
            ) { script in
                Button("Remove", role: .destructive) {
                    scriptPendingDeletion = nil
                    removeAlsoOnScript(script)
                }
                Button("Cancel", role: .cancel) {
                    scriptPendingDeletion = nil
                }
            } message: { script in
                Text(
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "Remove \"%@\"? This deletes the script and removes it from your synced devices.",
                            comment: "Confirm deleting custom script from Standard Extras"
                        ),
                        script.name
                    )
                )
            }
            .infoPresentation(item: $selectedScriptInfo) { script in
                UserScriptInfoView(
                    scriptId: script.id,
                    userScriptManager: userScriptManager,
                    onDownload: {
                        handleToggle(script, enabled: true)
                    },
                    onAction: macOSWindowAction { action in
                        let routed = ScriptActionSelection(id: script.id, action: action)
                        switch action {
                        case .settings: selectedScriptSettings = routed
                        case .matchPatterns: selectedScriptPatterns = routed
                        default: selectedScriptAction = routed
                        }
                    }
                )
            }
            .infoPresentation(item: $selectedScriptSettings) { selection in
                UserScriptSettingsView(scriptID: selection.id, userScriptManager: userScriptManager)
                    .infoSheetPresentationCompat()
            }
            .infoPresentation(item: $selectedScriptPatterns) { selection in
                if let script = userScriptManager.userScript(withId: selection.id) {
                    ScriptMatchPatternsSheet(script: script)
                        .infoSheetPresentationCompat()
                }
            }
            .sheet(item: $selectedScriptAction) { selection in
                UserScriptContentView(
                    scriptId: selection.id,
                    userScriptManager: userScriptManager,
                    startsEditing: selection.action == .editContent,
                    metadataOnly: selection.action == .editInfo
                )
            }
            .alert("Enable Beta Feature?", isPresented: Binding(
                get: { pendingBetaScript != nil },
                set: { if !$0 { pendingBetaScript = nil } }
            ), presenting: pendingBetaScript) { script in
                Button("Cancel", role: .cancel) { pendingBetaScript = nil }
                Button("Enable") {
                    pendingBetaScript = nil
                    BetaUserscriptWarning.acknowledge()
                    setScriptEnabled(script, enabled: true)
                }
            } message: { _ in
                Text("These are beta features that we're still testing. They may behave strangely on some sites. You can disable them anytime.")
            }
            .onAppear {
                syncRememberedAlsoOnScriptIDs()
            }
            .onChangeCompat(of: userScriptManager.userScripts) { _, _ in
                syncRememberedAlsoOnScriptIDs()
            }
    }

    @ViewBuilder
    private var extrasContainer: some View {
        #if os(iOS)
        List {
            extrasSections
        }
        .unifiedTabListStyle()
        .refreshable {
            await onRefresh()
        }
        #else
        Form {
            extrasSections
        }
        .groupedFormStyleCompat()
        #endif
    }

    @ViewBuilder
    private var extrasSections: some View {
        let protection = featuredScripts(in: .protection)
        if !protection.isEmpty {
            groupSection(title: "Protection", scripts: protection)
        }

        let video = featuredScripts(in: .video)
        if !video.isEmpty {
            groupSection(title: "Video", scripts: video)
        }

        let reading = featuredScripts(in: .reading)
        if !reading.isEmpty {
            groupSection(title: "Reading", scripts: reading)
        }

        if !alsoOnScripts.isEmpty {
            groupSection(title: "Also on", scripts: alsoOnScripts, allowsRemove: true)
        }
    }

    private func groupSection(title: LocalizedStringKey, scripts: [UserScript], allowsRemove: Bool = false) -> some View {
        Section {
            ForEach(scripts) { script in
                extraRow(script, allowsRemove: allowsRemove)
            }
        } header: {
            SectionHeaderText(title)
        }
    }

    private func extraRow(_ script: UserScript, allowsRemove: Bool = false) -> some View {
        let toggleState = userScriptManager.userScriptToggleState(for: script.id)
        let isEnabled = toggleState?.desired ?? script.isEnabled
        let isInFlight = (toggleState?.isInFlight ?? false) || downloadingScriptIDs.contains(script.id)
        let isBeta = userScriptManager.isBeta(for: script)
        let isCustom = userScriptManager.builtInTier(for: script) == nil
        let ringPhase: BadgeRingPhase = isInFlight ? .applying(progress: nil) : .idle
        let removeLabel = isCustom
            ? NSLocalizedString(script.isUserStyle ? "Delete Style" : "Delete Script", comment: "Delete custom script or style action")
            : NSLocalizedString("Remove", comment: "Remove script from Also on action")

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    selectedScriptInfo = script
                } label: {
                    HStack(alignment: .center, spacing: 12) {
                        badgeView(for: script, isOn: isEnabled, ringPhase: ringPhase)

                        VStack(alignment: .leading, spacing: 3) {
                            extraTitleView(name: script.localizedDisplayName, isBeta: isBeta, scriptID: script.id)

                            let subtitle = plainDescription(for: script)
                            if !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .noFocusRingCompat()

                if allowsRemove && !isEnabled && !isInFlight {
                    Button {
                        if isCustom {
                            scriptPendingDeletion = script
                        } else {
                            removeAlsoOnScript(script)
                        }
                    } label: {
                        Image(systemName: isCustom ? "trash" : "minus.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .noFocusRingCompat()
                    .accessibilityLabel(removeLabel)
                    .help(removeLabel)
                }

                Toggle("", isOn: Binding(
                    get: { isEnabled },
                    set: { newValue in
                        handleToggle(script, enabled: newValue)
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
                .disabled(isInFlight)
            }

            // Inline settings pills span the full row width underneath the switch
            // so controls like SponsorBlock Backups + Features fit on one line.
            if isEnabled {
                inlineSettingsControls(for: script)
                    .padding(.leading, IconBadge.defaultSize + 12)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 2)
        .insetListRowSeparatorCompat(leading: IconBadge.defaultSize + 12)
        .motion(.fade, value: isEnabled)
        .contextMenu {
            Button {
                selectedScriptInfo = script
            } label: {
                Label("Info", systemImage: "info.circle")
            }
            if allowsRemove && !isEnabled && !isInFlight {
                Button(role: .destructive) {
                    if isCustom {
                        scriptPendingDeletion = script
                    } else {
                        removeAlsoOnScript(script)
                    }
                } label: {
                    Label(removeLabel, systemImage: isCustom ? "trash" : "minus.circle")
                }
            }
        }
    }

    @ViewBuilder
    private func extraTitleView(name: String, isBeta: Bool, scriptID: UUID) -> some View {
        let titleText = inlineDisclosedTitle(name)
            .fixedSize(horizontal: false, vertical: true)
            .infoPopoverAnchor(scriptID, capturesClicks: false)

        if isBeta {
            if #available(iOS 16.0, macOS 13.0, *) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        inlineDisclosedTitle(name)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .infoPopoverAnchor(scriptID, capturesClicks: false)
                        betaPill
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        titleText
                        betaPill
                    }
                }
            } else {
                HStack(spacing: 6) {
                    titleText
                    betaPill
                }
            }
        } else {
            titleText
        }
    }

    private func inlineDisclosedTitle(_ name: String) -> Text {
        #if os(iOS)
        Text(name)
            .font(.body.weight(.medium))
            .foregroundColor(.primary)
            + Text(" ")
            + Text(Image(systemName: "chevron.right"))
                .font(.caption2.weight(.semibold))
                .foregroundColor(Color(uiColor: .tertiaryLabel))
        #else
        Text(name)
            .font(.body.weight(.medium))
            .foregroundColor(.primary)
        #endif
    }

    private var betaPill: some View {
        Text("Beta")
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }

    @ViewBuilder
    private func badgeView(for script: UserScript, isOn: Bool, ringPhase: BadgeRingPhase) -> some View {
        if userScriptManager.isDarkReader(script) {
            DarkReaderSwatchBadge(
                isOn: isOn,
                followsSystem: userScriptManager.darkReaderFollowsSystemAppearance,
                pureBlack: userScriptManager.darkReaderPureBlack,
                ringPhase: ringPhase
            )
        } else {
            let style = Self.badgeStyle(for: script, userScriptManager: userScriptManager)
            IconBadge(
                systemName: style.symbol,
                tint: style.tint,
                isOn: isOn,
                ringPhase: ringPhase
            )
        }
    }

    @ViewBuilder
    private func inlineSettingsControls(for script: UserScript) -> some View {
        if userScriptManager.isDarkReader(script) {
            DarkReaderAppearancePicker(
                followsSystemAppearance: Binding(
                    get: { userScriptManager.darkReaderFollowsSystemAppearance },
                    set: { userScriptManager.setDarkReaderFollowsSystemAppearance($0) }
                ),
                pureBlack: Binding(
                    get: { userScriptManager.darkReaderPureBlack },
                    set: { userScriptManager.setDarkReaderPureBlack($0) }
                )
            )
        } else if userScriptManager.isTubeCleaner(script) {
            if #available(iOS 16.0, macOS 13.0, *) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { tubeCleanerControls(script) }
                    VStack(alignment: .leading, spacing: 4) { tubeCleanerControls(script) }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) { tubeCleanerControls(script) }
            }
        } else if userScriptManager.isPlayerCleaner(script) {
            PlayerCleanerFeaturesPicker(
                features: Binding(
                    get: { userScriptManager.playerCleanerFeatures },
                    set: { userScriptManager.setPlayerCleanerFeatures($0) }
                )
            )
        } else if userScriptManager.isDeArrow(script) {
            DeArrowSettingsPicker(
                settings: Binding(
                    get: { userScriptManager.tubeCleanerDeArrow },
                    set: { userScriptManager.setTubeCleanerDeArrow($0) }
                )
            )
        }
    }

    @ViewBuilder
    private func tubeCleanerControls(_ script: UserScript) -> some View {
        SponsorBlockTransferButton(scriptID: script.id)
        TubeCleanerFeaturesPicker(
            features: Binding(
                get: { userScriptManager.tubeCleanerFeatures },
                set: { userScriptManager.setTubeCleanerFeatures($0) }
            )
        )
    }

    private func handleToggle(_ script: UserScript, enabled: Bool) {
        if enabled && userScriptManager.isBeta(for: script) && !BetaUserscriptWarning.hasAcknowledged {
            pendingBetaScript = script
            return
        }
        setScriptEnabled(script, enabled: enabled)
    }

    private func setScriptEnabled(_ script: UserScript, enabled: Bool) {
        let needsDownload = enabled && !userScriptManager.hasDownloadedContent(for: script) && !script.isLocal && script.url != nil
        if needsDownload {
            downloadingScriptIDs.insert(script.id)
        }

        // Pairing Bypass Paywalls Clean with its filter list (same as OnboardingView.swift:936).
        if userScriptManager.isBypassPaywallsClean(script) {
            togglePairedBypassPaywallsFilter(enabled: enabled)
        }

        Task {
            await userScriptManager.setUserScript(script, isEnabled: enabled)
            await MainActor.run {
                _ = downloadingScriptIDs.remove(script.id)
            }
        }
    }

    private func togglePairedBypassPaywallsFilter(enabled: Bool) {
        guard let filter = filterManager.filterLists.first(where: BasicBundle.isPairedBypassPaywallsFilter) else { return }
        if filterManager.setFilterListSelection(id: filter.id, selected: enabled) {
            filterManager.flushPendingSave()
            filterManager.scheduleBasicAutoApply()
        }
    }

    static func badgeStyle(for script: UserScript, userScriptManager: UserScriptManager) -> (symbol: String, tint: Color) {
        if userScriptManager.isTubeCleaner(script) {
            return ("play.rectangle.fill", .accentColor)
        }
        if userScriptManager.isPlayerCleaner(script) {
            return ("pip.enter", .accentColor)
        }
        if userScriptManager.isDeArrow(script) {
            return ("text.badge.checkmark", .accentColor)
        }
        if script.name.localizedCaseInsensitiveContains("return youtube dislike") {
            return ("hand.thumbsdown.fill", .accentColor)
        }
        if script.name.localizedCaseInsensitiveContains("twitch") {
            return ("tv.fill", .accentColor)
        }
        if script.name.localizedCaseInsensitiveContains("disable amp") {
            return ("bolt.slash.fill", .accentColor)
        }
        if userScriptManager.isBypassPaywallsClean(script) {
            return ("newspaper.fill", .accentColor)
        }
        if script.name.localizedCaseInsensitiveContains("tinyshield") {
            return ("hand.raised.fill", .accentColor)
        }
        if script.name.localizedCaseInsensitiveContains("popup blocker") {
            return ("macwindow.badge.plus", .accentColor)
        }
        if script.name.localizedCaseInsensitiveContains("redirect protection") {
            return ("arrow.uturn.backward.circle.fill", .accentColor)
        }
        if script.name.localizedCaseInsensitiveContains("adguard extra") {
            return ("sparkles", .accentColor)
        }
        return ("puzzlepiece.extension.fill", .accentColor)
    }

    private func plainDescription(for script: UserScript) -> String {
        let lower = script.name.lowercased()
        if lower.contains("return youtube dislike") {
            return NSLocalizedString(
                "Shows dislike counts on YouTube again, using data from the Return YouTube Dislike community.",
                comment: "Default userscript description"
            )
        }
        if lower.contains("bypass paywalls") {
            return NSLocalizedString(
                "Gets past paywalls on English-language news sites, and some in other languages.",
                comment: "Default userscript description"
            )
        }
        let desc = script.localizedDisplayDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if desc.lowercased() == "default userscript" {
            return ""
        }
        return desc
    }
}
