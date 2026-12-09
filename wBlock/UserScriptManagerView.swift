//
//  UserScriptManagerView.swift
//  wBlock
//
//  Created by Alexander Skula on 6/7/25.
//

import SwiftUI
import wBlockCoreService
import UniformTypeIdentifiers

extension FilterListCategory {
    static var userScriptCategories: [FilterListCategory] {
        [.scriptProtection, .scriptVideo, .scriptReading, .scriptExperimental, .scriptAppearance, .scriptOther]
    }

    var userScriptCategoryName: String {
        if self == .scriptExperimental { return NSLocalizedString("Experimental", comment: "Userscript category") }
        return normalizedUserScriptCategory.localizedName
    }

    var normalizedUserScriptCategory: FilterListCategory {
        switch self {
        case .scriptBlocking: return .scriptProtection
        case .scriptFunctionality: return .scriptOther
        default: return Self.userScriptCategories.contains(self) ? self : .scriptOther
        }
    }

    var userScriptDisplayCategory: UserScriptDisplayCategory? {
        switch self {
        case .scriptProtection, .scriptBlocking: return .protection
        case .scriptVideo: return .video
        case .scriptReading: return .reading
        case .scriptExperimental: return .experimental
        case .scriptAppearance: return .appearance
        case .scriptOther, .scriptFunctionality: return .other
        default: return nil
        }
    }
}

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private struct UserScriptListItem: Identifiable, Hashable {
    let id: UUID
    let name: String
    let localizedDisplayName: String
    let localizedDisplayDescription: String
    /// Built once here so rows that scroll in skip the defaults read and formatting.
    let metadataSummary: String
    let url: URL?
    let updateURL: String?
    let isEnabled: Bool
    let version: String
    let lastUpdated: Date?
    let isLocal: Bool
    let isDownloaded: Bool
    let updatesAutomatically: Bool
    let hasMatchPatterns: Bool
    let hasFallbacks: Bool
    let isUserStyle: Bool
    var category: FilterListCategory
    var displayCategory: UserScriptDisplayCategory
    let isBuiltIn: Bool
    let isCustom: Bool
    let isBeta: Bool
    let isDarkReader: Bool
    let isTubeCleaner: Bool
    let isDeArrow: Bool
    let isPlayerCleaner: Bool

    init(
        script: UserScript,
        isDownloaded: Bool,
        isBuiltIn: Bool,
        builtInBasicGroup: BuiltInUserScriptBasicGroup?,
        isBeta: Bool = false,
        isDarkReader: Bool = false,
        isTubeCleaner: Bool = false,
        isDeArrow: Bool = false,
        isPlayerCleaner: Bool = false
    ) {
        id = script.id
        name = script.name
        localizedDisplayName = script.localizedDisplayName
        localizedDisplayDescription = script.localizedDisplayDescription
        metadataSummary = ContentRowMetadata.summary([
            NSLocalizedString(script.isUserStyle ? "Userstyle" : "Userscript", comment: "Content type"),
            ContentRowMetadata.versionLabel(isDownloaded || script.isLocal ? script.version : ""),
            ContentRowMetadata.updatedLabel(
                isDownloaded || script.isLocal ? (UserScriptModifiedStore.date(for: script) ?? script.lastUpdated) : nil
            ),
        ])
        url = script.url
        updateURL = script.updateURL
        isEnabled = script.isEnabled
        version = isDownloaded || script.isLocal ? script.version : ""
        lastUpdated = isDownloaded || script.isLocal ? script.lastUpdated : nil
        isLocal = script.isLocal
        self.isDownloaded = isDownloaded
        updatesAutomatically = script.updatesAutomatically
        hasMatchPatterns = !script.matches.isEmpty
        hasFallbacks = !script.isLocal && (script.url.map { !UserScriptDownload.fallbackURLs(for: $0).isEmpty } ?? false)
        isUserStyle = script.isUserStyle
        category = script.category
        displayCategory = UserScriptDisplayCategorySupport.category(
            isUserStyle: script.isUserStyle,
            builtInGroup: builtInBasicGroup,
            persistedCategory: script.category,
            isBeta: isBeta
        )
        self.isBuiltIn = isBuiltIn
        isCustom = !isBuiltIn
        self.isBeta = isBeta
        self.isDarkReader = isDarkReader
        self.isTubeCleaner = isTubeCleaner
        self.isDeArrow = isDeArrow
        self.isPlayerCleaner = isPlayerCleaner
    }
}

private struct UserScriptDisplaySection: Identifiable {
    let id: UserScriptDisplayCategory
    var title: LocalizedStringKey { LocalizedStringKey(id.rawValue) }
    let scripts: [UserScriptListItem]
}

private struct SelectedUserScript: Identifiable {
    let id: UUID
    let action: UserScriptContextMenuAction
}

enum BetaUserscriptWarning {
    static let acknowledgedKey = "wBlock.hasAcknowledgedBetaUserscriptWarning"

    private static var defaults: UserDefaults {
        GroupIdentifier.shared.sharedDefaults ?? .standard
    }

    static var hasAcknowledged: Bool {
        defaults.bool(forKey: acknowledgedKey)
    }

    static func acknowledge() {
        defaults.set(true, forKey: acknowledgedKey)
    }
}

struct UserScriptManagerView: View {
    @ObservedObject var userScriptManager: UserScriptManager
    let tabSelection: AppTabSelection
    /// Incremented by ContentView for ⌘⇧N / ⌘L; see `handledAddRequest`.
    let addRequest: Int
    let searchRequest: Int
    let onRefresh: () async -> Void
    /// The Filters tab's Update/Apply button, shared so both tabs match (#953).
    let applyButton: AnyView
    /// Whether Apply sits in a bubble of its own, as on the Filters tab.
    var splitsApply = false
    let pauseButton: AnyView
    /// Rows lock while an apply the user started runs, so nothing changes
    /// under it and is quietly left for the next one.
    var isApplying = false

    @State private var scripts: [UserScriptListItem] = []
    @AppStorage(ListDisplayOrder.scriptsKey) private var scriptDisplayOrder = Data()
    @State private var addingKind: AddUserScriptView.Kind?
    @State private var selectedScript: SelectedUserScript?
    @State private var selectedScriptInfo: SelectedUserScript?
    @State private var showOnlyEnabled = false
    @State private var searchText = ""
    @State private var showSearch = false
    @State private var downloadingScriptIDs = Set<UUID>()
    @State private var isDropTarget = false
    @State private var isDropProcessing = false
    @State private var dropErrorMessage: String?
    @State private var pendingBetaEnableScript: UserScriptListItem?
    @State private var handledAddRequest = 0
    @State private var handledSearchRequest = 0

    private var totalScriptsCount: Int {
        scripts.filter { !$0.isUserStyle }.count
    }

    private var totalStylesCount: Int {
        scripts.filter(\.isUserStyle).count
    }

    private var enabledScriptsCount: Int {
        scripts.filter { script in
            userScriptManager.userScriptToggleState(for: script.id)?.desired ?? script.isEnabled
        }.count
    }

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var displayedScripts: [UserScriptListItem] {
        let filteredByEnabled = showOnlyEnabled ? orderedScripts.filter(\.isEnabled) : orderedScripts
        let query = trimmedSearchText
        guard !query.isEmpty else { return filteredByEnabled }
        return filteredByEnabled.filter { script in
            script.localizedDisplayName.localizedCaseInsensitiveContains(query)
                || script.localizedDisplayDescription.localizedCaseInsensitiveContains(query)
                || (script.url?.absoluteString.localizedCaseInsensitiveContains(query) ?? false)
                || (script.updateURL?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private var orderedScripts: [UserScriptListItem] {
        ListDisplayOrder.sorted(scripts.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }, order: scriptDisplayOrder)
    }

    private func displayedScriptSections(
        from byCategory: [UserScriptDisplayCategory: [UserScriptListItem]]
    ) -> [UserScriptDisplaySection] {
        UserScriptDisplayCategory.allCases.compactMap { category in
            guard let matching = byCategory[category], !matching.isEmpty else { return nil }
            return UserScriptDisplaySection(id: category, scripts: matching)
        }
    }

    private func moveScript(_ id: UUID, to category: UserScriptDisplayCategory) {
        guard let script = userScriptManager.userScript(withId: id),
              let category = FilterListCategory.userScriptCategories.first(where: { $0.userScriptDisplayCategory == category }) else { return }
        Task {
            await userScriptManager.setUserScript(script, category: category)
            refreshScripts()
        }
    }

    private func scriptRows(_ section: UserScriptDisplaySection) -> some View {
        ReorderableRows(items: section.scripts, allItems: { orderedScripts },
                        order: $scriptDisplayOrder) { script in
            scriptRowView(script: script)
        }
    }

    var body: some View {
        userScriptContent
        .modifier(scriptsToolbar)
        .sheet(item: $addingKind, onDismiss: {
            refreshScripts()
        }) { kind in
            AddUserScriptView(userScriptManager: userScriptManager, kind: kind, onScriptAdded: {
                refreshScripts()
            })
        }
        .infoPresentation(item: $selectedScriptInfo, onDismiss: refreshScripts, content: scriptInfoContent)
        .sheet(item: $selectedScript, onDismiss: refreshScripts) { selection in
            UserScriptContentView(
                scriptId: selection.id,
                userScriptManager: userScriptManager,
                startsEditing: selection.action == .editContent,
                metadataOnly: selection.action == .editInfo
            )
        }
        .onAppear {
            refreshScripts()
            showOnlyEnabled = ProtobufDataManager.shared.getUserScriptShowEnabledOnly()
        }
        .onReceive(userScriptManager.$userScripts) { updatedScripts in
            // @Published emits in willSet, so use the emitted array instead of
            // reading the manager's still-stale value during this callback.
            refreshScripts(updatedScripts)
        }
        .onReceive(tabSelection.$value.removeDuplicates().dropFirst()) { _ in
            searchText = ""
            showSearch = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .wBlockToggleEnabledOnlyRequest)) { _ in
            guard tabSelection.value == 1 else { return }
            showOnlyEnabled.toggle()
            ProtobufDataManager.shared.setUserScriptShowEnabledOnly(showOnlyEnabled)
        }
        // task(id:) runs on appear too, so a request sent while this tab was
        // not yet built is still honored once it is.
        .task(id: addRequest) {
            guard addRequest > 0, addRequest != handledAddRequest else { return }
            handledAddRequest = addRequest
            addingKind = .script
        }
        .task(id: searchRequest) {
            guard searchRequest > 0, searchRequest != handledSearchRequest else { return }
            handledSearchRequest = searchRequest
            showSearch = true
        }
        .alert("Import Failed", isPresented: Binding(
            get: { dropErrorMessage != nil },
            set: { newValue in if !newValue { dropErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { dropErrorMessage = nil }
        } message: {
            Text(dropErrorMessage ?? "")
        }
        .alert("Enable Beta Userscript?", isPresented: Binding(
            get: { pendingBetaEnableScript != nil },
            set: { newValue in if !newValue { pendingBetaEnableScript = nil } }
        ), presenting: pendingBetaEnableScript) { script in
            Button("Cancel", role: .cancel) { pendingBetaEnableScript = nil }
            Button("Enable") {
                pendingBetaEnableScript = nil
                BetaUserscriptWarning.acknowledge()
                applyEnabledState(for: script, newValue: true)
            }
        } message: { _ in
            Text("Beta userscripts may break pages. Turn them off anytime.")
        }
    }

    @ViewBuilder
    private var userScriptContent: some View {
        let byCategory = Dictionary(grouping: displayedScripts, by: \.displayCategory)
        let sections = displayedScriptSections(from: byCategory)
        #if os(iOS)
        List {
            if !scripts.isEmpty {
                Section {
                    statsCardsView
                        .unifiedTabCardSectionRow()
                }
            }

            if scripts.isEmpty {
                Section {
                    emptyStateView
                        .padding(.vertical, 40)
                }
            } else if sections.isEmpty {
                Section {
                    noSearchResultsView
                        .padding(.vertical, 40)
                }
            } else {
                ForEach(sections) { scriptSection in
                    ContentListSection { displaySectionHeader(scriptSection) } content: {
                        scriptRows(scriptSection)
                    }
                }
            }
        }
        .unifiedTabListStyle()
        .topScrollEdgeEffectCompat()
        .refreshable {
            await onRefresh()
        }
        .searchableCompat(
            text: $searchText,
            isPresented: $showSearch,
            prompt: "Search scripts"
        )
        #else
        MacReorderableList(
            sections: scripts.isEmpty || sections.isEmpty ? [] : macScriptSections(from: byCategory),
            header: scripts.isEmpty ? nil : AnyView(statsCardsView.padding(.horizontal, 20).padding(.top, 20)),
            emptyContent: scripts.isEmpty ? AnyView(emptyStateView.padding(.vertical, 40))
                : (sections.isEmpty ? AnyView(noSearchResultsView.padding(.vertical, 40)) : nil),
            onMove: commitScriptMove
        )
        .scrollingUnderToolbar()
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: handleDrop(providers:))
        .overlay(alignment: .topTrailing) {
            ZStack(alignment: .topTrailing) {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                        .padding(8)
                        .overlay {
                            RoundedRectangle(cornerRadius: 16)
                                .fill(Color.accentColor.opacity(0.05))
                                .padding(8)
                        }
                }

                if isDropProcessing {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.8)
                        Text("Importing…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
                }
            }
        }
        #endif
    }

    #if os(macOS)
    private func macScriptSections(
        from byCategory: [UserScriptDisplayCategory: [UserScriptListItem]]
    ) -> [MacListSection] {
        UserScriptDisplayCategory.allCases.map { category in
            let section = UserScriptDisplaySection(id: category, scripts: byCategory[category] ?? [])
            return MacListSection(id: category.id, header: AnyView(displaySectionHeader(section)),
                                  rows: section.scripts.map { script in
                                      MacListRow(script.id, leavesSection: !script.isBuiltIn, onTap: {
                                          selectedScriptInfo = SelectedUserScript(id: script.id, action: .info)
                                      }) { scriptRowView(script: script) }
                                  },
                                  revealsOnlyWhileDragging: true)
        }
    }

    private func commitScriptMove(_ move: MacListMove) -> Bool {
        guard let category = UserScriptDisplayCategory(rawValue: move.sectionID),
              let persisted = FilterListCategory.userScriptCategories.first(where: { $0.userScriptDisplayCategory == category }),
              let index = scripts.firstIndex(where: { $0.id == move.itemID }),
              userScriptManager.userScript(withId: move.itemID) != nil,
              // Built-in scripts keep the category wBlock gives them (#1028).
              !scripts[index].isBuiltIn || scripts[index].displayCategory == category else { return false }
        let all = orderedScripts
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        let moved = move.orderedIDs.compactMap { byID[$0] }
        guard moved.count == move.orderedIDs.count else { return false }
        scriptDisplayOrder = ListDisplayOrder.saving(moved, in: all)
        if byID[move.itemID]?.displayCategory != category {
            scripts[index].category = persisted
            scripts[index].displayCategory = category
            moveScript(move.itemID, to: category)
        }
        return true
    }

    #endif

    private var scriptsToolbar: some ViewModifier {
        ListActionsToolbar(
            searchText: $searchText,
            focusRequest: $showSearch,
            showEnabledOnly: Binding(
                get: { showOnlyEnabled },
                set: {
                    showOnlyEnabled = $0
                    ProtobufDataManager.shared.setUserScriptShowEnabledOnly($0)
                }
            ),
            searchPrompt: "Search scripts",
            splitsApply: splitsApply
        ) {
            addMenu
        } apply: {
            applyButton
        } leading: {
            pauseButton
        }
    }

    /// Add asks which kind first so the sheet can name it and start the
    /// editor from the right metadata block (#933).
    private var addMenu: some View {
        Menu {
            Button { addingKind = .script } label: {
                Label("Userscript", systemImage: "curlybraces")
            }
            Button { addingKind = .style } label: {
                Label("Userstyle", systemImage: "paintbrush")
            }
        } label: {
            Label("Add Userscript or Userstyle", systemImage: "plus")
                #if os(macOS)
                // A toolbar menu draws its glyph lighter than a button does;
                // this matches Filters' Add (#1092).
                .font(.body.weight(.medium))
                #endif
        }
        // AppKit gives a toolbar menu with an arrow a bubble of its own, apart
        // from Show Enabled Only (#1091).
        .menuIndicator(.hidden)
        .help("Add Userscript or Userstyle")
    }

    private func refreshScripts() {
        refreshScripts(userScriptManager.userScripts)
    }

    private func refreshScripts(_ updatedScripts: [UserScript]) {
        scripts = updatedScripts.map { script in
            UserScriptListItem(
                script: script,
                isDownloaded: userScriptManager.hasDownloadedContent(for: script),
                isBuiltIn: userScriptManager.isDefaultUserScript(script),
                builtInBasicGroup: userScriptManager.builtInBasicGroup(for: script),
                isBeta: userScriptManager.isBeta(for: script),
                isDarkReader: userScriptManager.isDarkReader(script),
                isTubeCleaner: userScriptManager.isTubeCleaner(script),
                isDeArrow: userScriptManager.isDeArrow(script),
                isPlayerCleaner: userScriptManager.isPlayerCleaner(script)
            )
        }
    }

    #if os(macOS)
    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }

        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
            if let error {
                Task {
                    await ConcurrentLogManager.shared.error(.userScript, LocalizedStrings.text("Failed to load dropped item"), metadata: ["error": LogErrorDescriber.describe(error)])
                }
                return
            }

            var url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let droppedURL = item as? URL {
                url = droppedURL
            }

            guard let resolvedURL = url else {
                Task {
                    await ConcurrentLogManager.shared.error(.userScript, LocalizedStrings.text("Could not resolve URL from dropped item."))
                }
                return
            }

            Task {
                await MainActor.run { isDropProcessing = true }

                let error = await userScriptManager.addUserScript(fromLocalFile: resolvedURL)
                if let error {
                    await ConcurrentLogManager.shared.error(.userScript, LocalizedStrings.text("Failed to import dropped userscript"), metadata: ["error": LogErrorDescriber.describe(error)])
                    await MainActor.run {
                        dropErrorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    }
                } else {
                    await MainActor.run {
                        refreshScripts()
                    }
                }

                await MainActor.run { isDropProcessing = false }
            }
        }

        return true
    }
    #endif

    private func displaySectionHeader(_ section: UserScriptDisplaySection) -> some View {
        ListCategoryHeader(title: section.title)
    }

    private func scriptInfoContent(_ selection: SelectedUserScript) -> some View {
        let initialTab: UserScriptInfoView.Tab = switch selection.action {
        case .matchPatterns: .patterns
        case .fallbacks: .fallbacks
        default: .info
        }
        return UserScriptInfoView(
            scriptId: selection.id,
            userScriptManager: userScriptManager,
            initialTab: initialTab,
            onAction: macOSWindowAction { action in
                selectedScript = SelectedUserScript(id: selection.id, action: action)
            }
        )
    }

    /// Fetches a remote script's content without changing its enabled state (#665).
    /// Every switch enables through here, so a missing script downloads and
    /// turns on as filter lists do, and a beta warns before downloading (#941).
    private func requestEnable(_ script: UserScriptListItem) {
        guard !downloadingScriptIDs.contains(script.id) else { return }
        if script.isBeta, !BetaUserscriptWarning.hasAcknowledged {
            pendingBetaEnableScript = script
            return
        }
        applyEnabledState(for: script, newValue: true)
    }

    private func applyEnabledState(for script: UserScriptListItem, newValue: Bool) {
        guard let latestState = userScriptManager.userScriptToggleState(for: script.id),
              latestState.desired != newValue
        else { return }
        let managedScript = userScriptManager.userScript(withId: script.id)
        let shouldDownloadBeforeEnabling =
            // Disabled scripts drop their content from memory, so check the file.
            newValue && !(managedScript.map(userScriptManager.hasDownloadedContent) ?? script.isDownloaded)
                && !(managedScript?.isLocal ?? script.isLocal)
                && (managedScript?.url ?? script.url) != nil
        if shouldDownloadBeforeEnabling {
            downloadingScriptIDs.insert(script.id)
        }

        Task {
            guard let managedScript = userScriptManager.userScript(withId: script.id) else {
                await MainActor.run { _ = downloadingScriptIDs.remove(script.id) }
                return
            }
            await ConcurrentLogManager.shared.debug(
                .userScript,
                LocalizedStrings.text("Setting userscript enabled state"),
                metadata: ["script": script.name, "enabled": "\(newValue)"]
            )
            await userScriptManager.setUserScript(managedScript, isEnabled: newValue)
            await MainActor.run {
                withMotion(.fade) {
                    downloadingScriptIDs.remove(script.id)
                    refreshScripts()
                }
            }
        }
    }

    private var statsCardsView: some View {
        StatsCardsView {
            Button {
                Haptics.play(.toggle)
                showOnlyEnabled.toggle()
                ProtobufDataManager.shared.setUserScriptShowEnabledOnly(showOnlyEnabled)
            } label: {
                StatCard(
                    title: "Enabled",
                    value: enabledScriptsCount.formatted(),
                    icon: showOnlyEnabled ? "checkmark.circle.fill" : "checkmark.circle",
                    valueColor: enabledScriptsCount > 0 ? .primary : .secondary,
                    isActive: showOnlyEnabled
                )
            }
            .buttonStyle(.plain)
            .noFocusRingCompat()
            .accessibilityAddTraits(showOnlyEnabled ? .isSelected : [])
            .accessibilityHint(Text(showOnlyEnabled ? "Show all scripts" : "Show enabled scripts only"))

            #if os(macOS)
            StatCard(
                title: "Scripts",
                value: totalScriptsCount.formatted(),
                icon: "doc.text"
            )

            if totalStylesCount > 0 {
                StatCard(
                    title: "Styles",
                    value: totalStylesCount.formatted(),
                    icon: "paintbrush"
                )
            }
            #else
            StatCard(
                title: totalStylesCount > 0 ? "Total" : "Scripts",
                value: scripts.count.formatted(),
                icon: totalStylesCount > 0 ? "square.stack.3d.up" : "doc.text"
            )
            #endif
        }
    }

    private func scriptRowView(script: UserScriptListItem) -> some View {
        let managedScript = userScriptManager.userScript(withId: script.id)
        let toggleState = userScriptManager.userScriptToggleState(for: script.id)
        let displayedEnabled = toggleState?.desired ?? managedScript?.isEnabled ?? script.isEnabled
        let isToggleInFlight = toggleState?.isInFlight ?? false

        let scriptTextDetails = VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(script.localizedDisplayName)
                    .font(.body)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .infoPopoverAnchor(script.id, capturesClicks: false)
                if script.isBeta {
                    Badge(text: "Beta", color: .orange)
                }
                #if os(iOS)
                RowDisclosureChevron()
                #endif
            }

            if !script.localizedDisplayDescription.isEmpty {
                Text(script.localizedDisplayDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // One metadata line: kind, version, and update time. The Info
            // sheet carries the full detail.
            Text(script.metadataSummary)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            if displayedEnabled && !script.isDownloaded && script.isLocal {
                Badge(text: "Not Downloaded", color: .red)
            }
        }

        let scriptInlineControls = Group {
            if script.isDarkReader {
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
            }

            if script.isTubeCleaner {
                // Side by side when the column is wide enough, stacked otherwise.
                if #available(iOS 16.0, macOS 13.0, *) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { tubeCleanerControls(script) }
                        VStack(alignment: .leading, spacing: 4) { tubeCleanerControls(script) }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 4) { tubeCleanerControls(script) }
                }
            }
            if script.isPlayerCleaner {
                PlayerCleanerFeaturesPicker(
                    features: Binding(
                        get: { userScriptManager.playerCleanerFeatures },
                        set: { userScriptManager.setPlayerCleanerFeatures($0) }
                    )
                )
            }
            if script.isDeArrow {
                DeArrowSettingsPicker(
                    settings: Binding(
                        get: { userScriptManager.tubeCleanerDeArrow },
                        set: { userScriptManager.setTubeCleanerDeArrow($0) }
                    )
                )
            }
        }

        return HStack(alignment: .center, spacing: 10) {
            // Keep the iOS info button on the text block so it matches Standard mode's
            // press highlight without intercepting switch or inline-picker taps.
            #if os(iOS)
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    // Defer to avoid race with context menu dismissal on iOS.
                    DispatchQueue.main.async {
                        selectedScriptInfo = SelectedUserScript(id: script.id, action: .info)
                    }
                } label: {
                    HStack(spacing: 0) {
                        scriptTextDetails
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)

                scriptInlineControls
            }
            #else
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    scriptTextDetails
                        .macListRowPressHighlight()
                    scriptInlineControls
                }

                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                selectedScriptInfo = SelectedUserScript(id: script.id, action: .info)
            }
            .contentShape(.interaction, Rectangle())
            #endif

            if !script.isLocal && (downloadingScriptIDs.contains(script.id) || !script.isDownloaded) {
                ContentDownloadControl(
                    isDownloading: downloadingScriptIDs.contains(script.id),
                    name: script.name, action: { requestEnable(script) }
                )
            } else {
                Toggle("", isOn: Binding(
                    get: { displayedEnabled },
                    set: { newValue in
                        if newValue { requestEnable(script) } else { applyEnabledState(for: script, newValue: false) }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
                .disabled(isToggleInFlight || (script.isLocal && !script.isDownloaded))
            }
        }
        .id(script.id)
        .disabled(isApplying)
        #if os(macOS)
        .contextMenu { scriptMenuItems(script) }
        .padding(16)
        #else
        // iOS keeps one control flush right. The chevron by the title says
        // the row opens; the Info sheet lists every action, and long press
        // is a shortcut to the same actions.
        .contextMenu { scriptMenuItems(script) }

        #endif
    }

    @ViewBuilder
    private func tubeCleanerControls(_ script: UserScriptListItem) -> some View {
        SponsorBlockTransferButton(scriptID: script.id)
        TubeCleanerFeaturesPicker(
            features: Binding(
                get: { userScriptManager.tubeCleanerFeatures },
                set: { userScriptManager.setTubeCleanerFeatures($0) }
            )
        )
    }

    private func removeScript(_ managedScript: UserScript, name: String) {
        Task {
            await ConcurrentLogManager.shared.info(.userScript, LocalizedStrings.text("Removing userscript"), metadata: ["script": name])
            await userScriptManager.removeUserScript(managedScript)
            refreshScripts()
        }
    }

    @ViewBuilder
    private func scriptMenuItems(_ script: UserScriptListItem) -> some View {
        let actions = ContextMenuActionAvailability.userScriptActions(
            isBuiltIn: script.isBuiltIn,
            isLocal: script.isLocal,
            isDownloaded: script.isDownloaded,
            hasMatchPatterns: script.hasMatchPatterns,
            hasFallbacks: script.hasFallbacks
        )
        if actions.contains(.info) {
            Button { selectedScriptInfo = SelectedUserScript(id: script.id, action: .info) } label: {
                Label("Info", systemImage: "info.circle")
            }
        }
        if actions.contains(.matchPatterns) {
            Button { selectedScriptInfo = SelectedUserScript(id: script.id, action: .matchPatterns) } label: {
                Label(script.isUserStyle ? "Applies To" : "URL Patterns", systemImage: "list.bullet")
            }
        }
        if actions.contains(.fallbacks) {
            Button { selectedScriptInfo = SelectedUserScript(id: script.id, action: .fallbacks) } label: {
                Label("Fallbacks", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
            }
        }
        if actions.contains(.viewContent) {
            Button { selectedScript = SelectedUserScript(id: script.id, action: .viewContent) } label: {
                Label("View Content", systemImage: "doc.text")
            }
        }
        if actions.contains(.editContent) {
            Button { selectedScript = SelectedUserScript(id: script.id, action: .editContent) } label: {
                Label("Edit Content", systemImage: "pencil")
            }
        }
        if actions.contains(.editInfo) {
            Button { selectedScript = SelectedUserScript(id: script.id, action: .editInfo) } label: {
                Label("Edit Info", systemImage: "square.and.pencil")
            }
        }
        if actions.contains(.deleteScript),
           let managedScript = userScriptManager.userScript(withId: script.id) {
            Button(role: .destructive) {
                removeScript(managedScript, name: script.name)
            } label: {
                Label(script.isUserStyle ? "Delete Style" : "Delete Script", systemImage: "trash")
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text.magnifyingglass")
                .scaledSystemFont(size: 48, relativeTo: .largeTitle)
                .foregroundStyle(.secondary.opacity(0.6))
            Text("No Userscripts")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Add userscripts and userstyles to customize your browsing experience")
                .font(.body)
                .foregroundStyle(.secondary)
            addMenu
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
    }

    private var noSearchResultsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .scaledSystemFont(size: 36, relativeTo: .largeTitle)
                .foregroundStyle(.secondary.opacity(0.7))
            Text("No matching userscripts")
                .font(.headline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - UserScriptInfoView Subviews

private struct ScriptMatchPatternRowView: View {
    let index: Int
    let total: Int
    let pattern: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            // Size the number column from the largest index so "1000." never
            // wraps onto two lines (#614); the monospaced digits keep it aligned.
            Text(
                LocalizedStrings.format(
                    "%d.",
                    comment: "Userscript URL pattern row index",
                    index + 1
                )
            )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: CGFloat(6 * (String(total).count + 1)), alignment: .trailing)

            Text(pattern)
                .font(.caption)
                .foregroundStyle(.orange)
                .textSelection(.enabled)
                .lineLimit(nil)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }
}

private extension UserScript {
    /// Userstyles persist serialized @-moz-document conditions in `matches`;
    /// render them in a human-readable form instead of the storage format.
    func displayMatchPattern(_ pattern: String) -> String {
        guard isUserStyle else { return pattern }
        if pattern == "global" {
            return LocalizedStrings.text("All websites", comment: "Userstyle condition that applies everywhere")
        }
        for prefix in ["domain:", "url-prefix:", "url:", "regexp:"] where pattern.hasPrefix(prefix) {
            let value = String(pattern.dropFirst(prefix.count))
            return prefix == "url-prefix:" ? value + "…" : value
        }
        return pattern
    }

    var matchPatternsTabTitle: LocalizedStringKey {
        isUserStyle ? "Applies To" : "URL Patterns"
    }
}

struct UserScriptInfoView: View {
    enum Tab: String, Hashable, Identifiable {
        case info
        case sites
        case patterns
        case fallbacks

        var id: String { rawValue }
    }

    let scriptId: UUID
    @ObservedObject var userScriptManager: UserScriptManager
    @ObservedObject private var dataManager = ProtobufDataManager.shared
    var initialTab: Tab = .info
    /// Standard-mode Extras popovers show only core metadata (type, status, version,
    /// source URL, author, homepage) without technical tabs or advanced toggles (#1215).
    var isCompactMode: Bool = false
    /// Presents an action's sheet from the window instead of this view. A
    /// macOS popover would otherwise anchor the sheet to itself (#923).
    var onAction: ((UserScriptContextMenuAction) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var script: UserScript?
    @State private var selectedTab: Tab
    @State private var isLoading = true
    @State private var showingMetadataEditor = false
    @State private var showingSource = false
    #if os(iOS)
    @State private var isExpanded = false
    #endif

    init(
        scriptId: UUID,
        userScriptManager: UserScriptManager,
        initialTab: Tab = .info,
        isCompactMode: Bool = false,
        onAction: ((UserScriptContextMenuAction) -> Void)? = nil
    ) {
        self.scriptId = scriptId
        self.userScriptManager = userScriptManager
        self.initialTab = initialTab
        self.isCompactMode = isCompactMode
        self.onAction = onAction
        let persisted = userScriptManager.userScript(withId: scriptId)
        let hasPatterns = !isCompactMode && !(persisted?.matches.isEmpty ?? true)
        let hasFallbacks = !isCompactMode && (persisted.map { !Self.fallbackURLs(for: $0).isEmpty } ?? false)
        let resolvedTab: Tab = switch initialTab {
        case .sites: .sites
        case .patterns where hasPatterns: .patterns
        case .fallbacks where hasFallbacks: .fallbacks
        default: .info
        }
        _selectedTab = State(initialValue: resolvedTab)
    }

    private static func fallbackURLs(for script: UserScript) -> [URL] {
        guard !script.isLocal, let url = script.url else { return [] }
        return UserScriptDownload.fallbackURLs(for: url)
    }

    private var showsAllDetails: Bool {
        #if os(iOS)
        if #available(iOS 16.0, *) {
            return isExpanded
        }
        return true
        #else
        return true
        #endif
    }

    // Persisted metadata is already available; disk hydration only enriches it.
    private var liveScript: UserScript? {
        script ?? userScriptManager.userScript(withId: scriptId)
    }

    var body: some View {
        Group {
            if let script = liveScript {
                let hasPatterns = !isCompactMode && !script.matches.isEmpty
                let fallbackURLs = isCompactMode ? [] : Self.fallbackURLs(for: script)
                let hasFallbacks = !fallbackURLs.isEmpty
                let tabOptions: [InfoSheetTabOption<Tab>] = [
                    InfoSheetTabOption("Info", value: .info),
                    InfoSheetTabOption("Websites", value: .sites),
                    hasPatterns ? InfoSheetTabOption(script.matchPatternsTabTitle, value: .patterns) : nil,
                    hasFallbacks ? InfoSheetTabOption("Fallbacks", value: .fallbacks) : nil,
                ].compactMap { $0 }
                let hasTabs = tabOptions.count > 1
                InfoSheetContainer(fixedHeight: hasTabs ? 480 : nil) {
                    VStack(alignment: .leading, spacing: 0) {
                        InfoSheetHeader {
                            Text(script.localizedDisplayName)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        } onDismiss: { dismiss() }

                        if hasTabs {
                            InfoSheetTabPicker(selection: $selectedTab, options: tabOptions)
                                .padding(.horizontal, SheetDesign.contentHorizontalPadding)
                                .padding(.bottom, 12)
                        }
                    }
                } content: {
                    if selectedTab == .sites {
                        UserScriptSiteAccessEditor(scriptID: script.id, userScriptManager: userScriptManager)
                    } else if selectedTab == .patterns && hasPatterns {
                        patternsContent(for: script)
                    } else if selectedTab == .fallbacks && hasFallbacks, let sourceURL = script.url {
                        URLFallbacksContent(
                            sourceURL: sourceURL,
                            urls: fallbackURLs,
                            emptyMessage: "No fallback URLs are configured for this script."
                        )
                    } else {
                        infoContent(for: script)
                    }
                }
                #if os(macOS)
                .frame(width: 460)
                #endif
            } else {
                VStack(spacing: 0) {
                    InfoSheetHeader { EmptyView() } onDismiss: { dismiss() }
                    Group {
                        if isLoading {
                            ProgressView()
                        } else {
                            Text("Unable to load script").foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                #if os(macOS)
                .frame(width: 460)
                #endif
            }
        }
        #if os(iOS)
        .expandableInfoSheetPresentationCompat(
            isExpanded: $isExpanded,
            allowsCompactScroll: selectedTab != .info
        )
        #endif
        .onChangeCompat(of: initialTab) { _, tab in
            let hasPatterns = !isCompactMode && !(liveScript?.matches.isEmpty ?? true)
            let hasFallbacks = !isCompactMode && (liveScript.map { !Self.fallbackURLs(for: $0).isEmpty } ?? false)
            selectedTab = switch tab {
            case .sites: .sites
            case .patterns where hasPatterns: .patterns
            case .fallbacks where hasFallbacks: .fallbacks
            default: .info
            }
        }
        .sheet(isPresented: $showingMetadataEditor, onDismiss: {
            Task { script = await userScriptManager.userScriptEditorSnapshot(withId: scriptId) }
        }) {
            UserScriptContentView(scriptId: scriptId, userScriptManager: userScriptManager, metadataOnly: true)
        }
        .sheet(isPresented: $showingSource, onDismiss: {
            Task { script = await userScriptManager.userScriptEditorSnapshot(withId: scriptId) }
        }) {
            UserScriptContentView(
                scriptId: scriptId, userScriptManager: userScriptManager,
                startsEditing: liveScript.map { !userScriptManager.isDefaultUserScript($0) && $0.isLocal } ?? false
            )
        }
        .task(id: scriptId) {
            isLoading = true
            let previous = script
            let snapshot = await userScriptManager.userScriptEditorSnapshot(withId: scriptId)
            guard !Task.isCancelled, script == previous else { return }
            script = snapshot
            isLoading = false
        }
    }

    private func perform(_ action: UserScriptContextMenuAction, locally: () -> Void) {
        guard let onAction else { return locally() }
        dismiss()
        onAction(action)
    }

    private func infoContent(for script: UserScript) -> some View {
        let isDownloaded = userScriptManager.hasDownloadedContent(for: script)
        let contentLength = script.content.utf8.count
        let sourceMetadata = ContentInfoMetadata.userscript(script.content)
        let metadata = ContentInfoMetadata(
            author: script.author ?? sourceMetadata.author,
            homepage: script.homepage.flatMap(URL.init(string:)) ?? sourceMetadata.homepage
        )
        let liveScript = userScriptManager.userScript(withId: script.id) ?? script
        let hasAboutRows = (isDownloaded && !script.version.isEmpty)
            || (!isCompactMode && contentLength > 0)
            || (showsAllDetails && script.url != nil)
        let hasCreationRows = showsAllDetails && (metadata.author != nil || metadata.homepage != nil)

        return VStack(alignment: .leading, spacing: 16) {
            if !script.localizedDisplayDescription.isEmpty {
                Text(script.localizedDisplayDescription)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Section 1: Info in wBlock (type, status, automatic updates)
            InfoMetadataList {
                HStack(alignment: .center, spacing: 8) {
                    Text("Type")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        InfoTypeBadge(text: NSLocalizedString(
                            script.isUserStyle ? "Userstyle" : "Userscript",
                            comment: "Content type"
                        ))
                        if userScriptManager.isBeta(for: script) {
                            InfoTypeBadge(text: NSLocalizedString("Beta", comment: "Beta status badge"), tint: .orange)
                        }
                    }
                }
                if !script.isLocal { InfoMetadataRow.downloadStatus(isDownloaded) }
                if !isCompactMode, liveScript.isEligibleForAutomaticUpdates && isDownloaded {
                    let categoryEnabled = dataManager.autoUpdateUserScriptsEnabled
                    let isOn = liveScript.effectivelyUpdatesAutomatically(categoryEnabled: categoryEnabled)
                    let description: LocalizedStringKey? = {
                        if categoryEnabled {
                            return isOn ? nil : "When off, wBlock leaves this script at its current version."
                        }
                        return isOn
                            ? "Updates automatically even while userscript automatic updates are off in Settings."
                            : "Userscript automatic updates are off in Settings. Turn on to update only this script automatically."
                    }()
                    InfoAutomaticUpdatesRow(
                        isOn: isOn,
                        description: description
                    ) { enabled in
                        self.script?.applyAutoUpdateToggle(enabled, categoryEnabled: categoryEnabled)
                        Task {
                            await userScriptManager.setUserScript(
                                liveScript,
                                autoUpdateToggle: enabled,
                                categoryEnabled: categoryEnabled
                            )
                        }
                    }
                }
            }
            .zIndex(1)

            // Section 2: Info about itself (version, size, source URL)
            if hasAboutRows {
                InfoMetadataList {
                    if isDownloaded, !script.version.isEmpty {
                        InfoMetadataRow(title: "Version", value: script.version)
                    }
                    if !isCompactMode, contentLength > 0 {
                        InfoMetadataRow(title: "Size", value: formatFileSize(contentLength))
                    }
                    if showsAllDetails, let url = script.url {
                        InfoURLMetadataRow(url: url)
                    }
                }
            }

            // Section 3: Info about creation (author, homepage)
            if hasCreationRows {
                InfoMetadataList {
                    if let author = metadata.author {
                        InfoMetadataRow(title: "Author", value: author)
                    }
                    if let homepage = metadata.homepage {
                        InfoMetadataRow(title: "Homepage", value: homepage.absoluteString, url: homepage)
                    }
                }
            }

            if showsAllDetails {
                actionList(for: script)
                    .transition(.opacity)
            } else {
                #if os(iOS)
                InfoSheetExpandButton {
                    withMotion(.layout) {
                        isExpanded = true
                    }
                }
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
                #endif
            }
        }
        .motion(.layout, value: showsAllDetails)
    }

    private func patternsContent(for script: UserScript) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(script.matches.indices, id: \.self) { index in
                    ScriptMatchPatternRowView(
                        index: index,
                        total: script.matches.count,
                        pattern: script.displayMatchPattern(script.matches[index])
                    )
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    @ViewBuilder
    private func actionList(for script: UserScript) -> some View {
        let isBuiltIn = userScriptManager.isDefaultUserScript(script)
        let actions = ContextMenuActionAvailability.userScriptActions(
            isBuiltIn: isBuiltIn, isLocal: script.isLocal,
            isDownloaded: userScriptManager.hasDownloadedContent(for: script),
            hasMatchPatterns: !script.matches.isEmpty,
            hasFallbacks: !Self.fallbackURLs(for: script).isEmpty
        )
        let hasBottomActions = actions.contains(.viewContent)
            || actions.contains(.editContent)
            || actions.contains(.editInfo)
            || actions.contains(.deleteScript)
        if hasBottomActions {
            InfoActionList {
                if actions.contains(.viewContent) {
                    InfoActionRow("View Content", systemImage: "doc.text") { perform(.viewContent) { showingSource = true } }
                }
                if actions.contains(.editContent) {
                    InfoActionRow("Edit Content", systemImage: "pencil") { perform(.editContent) { showingSource = true } }
                }
                if actions.contains(.editInfo) {
                    InfoActionRow("Edit Info", systemImage: "square.and.pencil") { perform(.editInfo) { showingMetadataEditor = true } }
                }
                if actions.contains(.deleteScript) {
                    InfoActionRow(
                        script.isUserStyle ? "Delete Style" : "Delete Script",
                        systemImage: "trash", role: .destructive
                    ) {
                        Task {
                            await ConcurrentLogManager.shared.info(.userScript, LocalizedStrings.text("Removing userscript"), metadata: ["script": script.name])
                            await userScriptManager.removeUserScript(script)
                        }
                        dismiss()
                    }
                }
            }
        }
    }

    private func formatFileSize(_ bytes: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

/// Edit Content opens the shared source editor, View Content the read-only
/// viewer, and Edit Info only the metadata fields (#921).
struct UserScriptContentView: View {
    let scriptId: UUID
    var userScriptManager: UserScriptManager
    var startsEditing: Bool = false
    var metadataOnly: Bool = false
    @State private var script: UserScript?
    @State private var loadedContent = ""
    @State private var isLoadingContent = true

    var body: some View {
        Group {
            if let script {
                if metadataOnly {
                    UserScriptMetadataSheet(script: script) { name, description, author, homepage, category in
                        guard await userScriptManager.setUserScriptMetadataOverrides(
                            for: script.id, name: name, description: description,
                            author: author, homepage: homepage
                        ) else {
                            return String(localized: "Couldn't save the edited source.")
                        }
                        await userScriptManager.setUserScript(script, category: category)
                        return nil
                    }
                } else {
                    UserScriptSourceSheet(
                        script: script, content: loadedContent,
                        canEdit: startsEditing && script.isLocal && !userScriptManager.isDefaultUserScript(script)
                    ) { newContent in
                        guard newContent != loadedContent else { return nil }
                        return await userScriptManager.saveEditedContent(for: script.id, newContent: newContent)
                    }
                }
            } else if isLoadingContent {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    #if os(macOS)
                    .macSheetSize(width: 1000, idealHeight: 700)
                    #endif
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "doc.text")
                        .scaledSystemFont(size: 40, relativeTo: .largeTitle)
                        .foregroundStyle(.secondary)
                    Text("Unable to load script")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: scriptId) {
            isLoadingContent = true
            guard let loadedScript = await userScriptManager.userScriptEditorSnapshot(withId: scriptId) else {
                script = nil
                loadedContent = ""
                isLoadingContent = false
                return
            }
            var metadata = loadedScript
            loadedContent = loadedScript.content
            metadata.content = ""
            script = metadata
            isLoadingContent = false
        }
    }
}

/// Script source: the shared editor for local custom scripts, the read-only
/// viewer for everything else.
private struct UserScriptSourceSheet: View {
    let script: UserScript
    let canEdit: Bool
    let onSave: (String) async -> String?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var editorController: CodeMirrorEditorController
    @State private var wrapsLines = true

    init(script: UserScript, content: String, canEdit: Bool, onSave: @escaping (String) async -> String?) {
        self.script = script
        self.canEdit = canEdit
        self.onSave = onSave
        _editorController = StateObject(
            wrappedValue: CodeMirrorEditorController(text: content, language: script.isUserStyle ? .css : .javascript))
    }

    var body: some View {
        if canEdit {
            SourceEditorSheet(title: script.localizedDisplayName, editorController: editorController, onDone: onSave)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: SourceControlMetrics.spacing) {
                    Text(script.localizedDisplayName).font(.headline).lineLimit(1)
                    Spacer()
                    SourceViewerControls(wrapsLines: $wrapsLines, onSearch: editorController.openSearch, onClose: { dismiss() })
                }
                .padding(16)
                Divider()
                CodeMirrorTextEditor(controller: editorController, isEditable: false, isLineWrappingEnabled: wrapsLines)
            }
            #if os(macOS)
            .macSheetSize(width: 1000, idealHeight: 700)
            #else
            .sourceSheetPresentationCompat()
            #endif
        }
    }
}

/// Edit Info for custom scripts: the metadata fields filters use, plus author
/// and homepage.
private struct UserScriptMetadataSheet: View {
    let script: UserScript
    let onSave: (String, String, String?, String?, FilterListCategory) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var editedName: String
    @State private var editedDescription: String
    @State private var editedAuthor: String
    @State private var editedHomepage: String
    @State private var selectedCategory: FilterListCategory
    @State private var isSaving = false
    @State private var validationMessage: String?

    init(script: UserScript, onSave: @escaping (String, String, String?, String?, FilterListCategory) async -> String?) {
        self.script = script
        self.onSave = onSave
        _editedName = State(initialValue: script.name)
        _editedDescription = State(initialValue: script.description)
        _editedAuthor = State(initialValue: script.author ?? "")
        _editedHomepage = State(initialValue: script.homepage ?? "")
        let initialCategory = script.category.isUserScriptOnly
            ? script.category.normalizedUserScriptCategory
            : (script.isUserStyle ? .scriptAppearance : .scriptOther)
        _selectedCategory = State(initialValue: initialCategory)
    }

    var body: some View {
        MetadataEditSheet(title: "Edit Info", isSaving: isSaving,
                          canSave: hasChanges && !editedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          onSave: { Task { await save() } }) {
            Section {
                AddContentMetadataFields(name: $editedName, description: $editedDescription,
                    category: $selectedCategory, categories: FilterListCategory.userScriptCategories)
                TextField("Author", text: $editedAuthor, prompt: Text("Author"))
                    .labelsHidden()
                    .disableAutocorrection(true)
                TextField("Homepage", text: $editedHomepage, prompt: Text("Homepage"))
                    .labelsHidden()
                    .disableAutocorrection(true)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
            } footer: {
                if let validationMessage { Text(validationMessage).foregroundStyle(.red) }
            }
        }
    }

    private var hasChanges: Bool {
        let initialCategory = script.category.isUserScriptOnly
            ? script.category.normalizedUserScriptCategory
            : (script.isUserStyle ? .scriptAppearance : .scriptOther)
        return editedName != script.name || editedDescription != script.description
            || editedAuthor != (script.author ?? "") || editedHomepage != (script.homepage ?? "")
            || selectedCategory != initialCategory
    }

    @MainActor private func save() async {
        isSaving = true
        let error = await onSave(editedName.trimmingCharacters(in: .whitespacesAndNewlines),
                                 editedDescription, editedAuthor, editedHomepage, selectedCategory)
        isSaving = false
        if let error { validationMessage = error } else { dismiss() }
    }
}

struct Badge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(LocalizedStringKey(text)).font(.caption2).fontWeight(.medium)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.15)).foregroundStyle(color).cornerRadius(4)
    }
}

struct DarkReaderAppearancePicker: View {
    @Binding var followsSystemAppearance: Bool
    @Binding var pureBlack: Bool

    var body: some View {
        Menu {
            Button {
                followsSystemAppearance = true
            } label: {
                appearanceMenuItem(title: "Follow System", selected: followsSystemAppearance)
            }
            Button {
                followsSystemAppearance = false
            } label: {
                appearanceMenuItem(title: "Always Dark", selected: !followsSystemAppearance)
            }
            Divider()
            Toggle("Pure Black (OLED)", isOn: $pureBlack)
            Divider()
            // Credited like DeArrow (#1093).
            Link(destination: URL(string: "https://darkreader.org/")!) {
                Label("About Dark Reader", systemImage: "arrow.up.right.square")
            }
            Link("Donate to Dark Reader", destination: URL(string: "https://darkreader.org/support-us/")!)
        } label: {
            UserScriptSettingsPill(
                title: Text(followsSystemAppearance ? "Follow System" : "Always Dark"),
                systemImage: followsSystemAppearance ? "circle.lefthalf.filled" : "moon.fill"
            )
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .accessibilityLabel("Appearance")
        .accessibilityValue(followsSystemAppearance ? "Follow System" : "Always Dark")
        .padding(.top, 2)
    }

    @ViewBuilder
    private func appearanceMenuItem(title: LocalizedStringKey, selected: Bool) -> some View {
        if selected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }
}

/// Per-feature switches for Tube Cleaner (#671). Ad handling and native
/// controls are the script's purpose, so they are not listed.
struct TubeCleanerFeaturesPicker: View {
    @Binding var features: TubeCleanerDeArrowPreference.Features

    private var summary: String {
        features.allEnabled
            ? String(localized: "Features: All")
            : String.localizedStringWithFormat(
                NSLocalizedString("Features: %d off", comment: "Tube Cleaner feature picker label with the number of disabled features"),
                features.disabledCount
            )
    }

    var body: some View {
        Menu {
            Toggle("Chapters", isOn: $features.chapters)
            Toggle("Captions in Native Player", isOn: $features.captions)
            Toggle("Picture in Picture", isOn: $features.pictureInPicture)
            Toggle("Background Playback", isOn: $features.backgroundPlayback)
            Toggle("SponsorBlock", isOn: $features.sponsorBlock)
            Toggle("Resume Where You Left Off", isOn: $features.resumePosition)
            Toggle("Quality and Audio Toolbar", isOn: $features.toolbar)
            Divider()
            Toggle("Hide Shorts", isOn: $features.hideShorts)
            Toggle("Disable Autoplay", isOn: $features.disableAutoplay)
            Toggle("Disable Stable Volume", isOn: $features.disableStableVolume)
            Toggle("Disable Ambient Mode", isOn: $features.disableAmbientMode)
        } label: {
            UserScriptSettingsPill(title: Text(summary), systemImage: "slider.horizontal.3")
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .accessibilityLabel(summary)
    }
}

struct PlayerCleanerFeaturesPicker: View {
    @Binding var features: PlayerCleanerPreference.Features

    private var summary: String {
        features.allEnabled
            ? String(localized: "Features: All")
            : String.localizedStringWithFormat(
                NSLocalizedString("Features: %d off", comment: "Tube Cleaner feature picker label with the number of disabled features"),
                features.disabledCount
            )
    }

    var body: some View {
        Menu {
            Toggle("Automatic Picture in Picture", isOn: $features.autoPictureInPicture)
            Toggle("Background Playback", isOn: $features.backgroundPlayback)
        } label: {
            UserScriptSettingsPill(title: Text(summary), systemImage: "slider.horizontal.3")
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .accessibilityLabel(summary)
    }
}

struct DeArrowSettingsPicker: View {
    @Binding var settings: TubeCleanerDeArrowPreference.Settings
    @State private var showingChannels = false

    var body: some View {
        Menu {
            Toggle("Replace Titles", isOn: $settings.replaceTitles)
            Toggle("Replace Thumbnails", isOn: $settings.replaceThumbnails)
            Toggle("Random Frame When No Thumbnail", isOn: $settings.randomThumbnails)
                .disabled(!settings.replaceThumbnails)
            Toggle("Show Original on Hover", isOn: $settings.showOriginalOnHover)
            Divider()
            Button("Original Thumbnail Channels") { showingChannels = true }
            Divider()
            // DeArrow data is CC BY-NC-SA 4.0; the credit link is a license term.
            Link(destination: URL(string: "https://dearrow.ajay.app/")!) {
                Label("About DeArrow", systemImage: "arrow.up.right.square")
            }
            Link("Donate to DeArrow", destination: URL(string: "https://dearrow.ajay.app/donate/")!)
        } label: {
            UserScriptSettingsPill(title: Text("Settings"), systemImage: "gearshape")
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .accessibilityLabel("Settings")
        .padding(.top, 2)
        .sheet(isPresented: $showingChannels) {
            DeArrowChannelSettingsView(settings: $settings)
        }
    }
}

/// Full-size CodeMirror sheet used by the Add flows and the user list editor.
/// The caller owns the controller; text flows back through `onTextChanged`
/// when the sheet closes.
struct AddUserScriptView: View {
    var userScriptManager: UserScriptManager
    var onScriptAdded: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var urlInput: String = ""
    @State private var validationState: ValidationState = .idle
    @State private var urlImportError: String?
    private enum URLEntryMode { case single, bulk }
    @State private var urlEntryMode: URLEntryMode = .single
    @State private var isReviewingURLs = false
    @State private var isReviewingText = false
    @State private var urlNames: [String: String] = [:]
    @State private var urlDescriptions: [String: String] = [:]
    @State private var urlCategories: [String: FilterListCategory] = [:]
    @StateObject private var urlReview = URLImportReviewCoordinator(userscript: true)
    @State private var isAdding: Bool = false
    @State private var fileImportError: String?
    @State private var editorImportError: String?
    @State private var textInput = ""
    @State private var isShowingEditor = false
    @State private var showingPasteReplacementConfirmation = false
    @State private var pendingPasteText: String?
    @State private var showingFileImporter = false
    @State private var stagedFile: StagedScriptFile?
    @State private var isStagingFile = false
    @State private var stagingGeneration = 0
    @State private var importsURLList = false
    @State private var stagedName = ""
    @State private var stagedDescription = ""
    @State private var selectedCategory: FilterListCategory
    @State private var editorMetadataState = EditorMetadataAutofillState()
    @State private var editorMetadataRefreshTask: Task<Void, Never>?
    @State private var metadataRefreshGeneration = 0
    @State private var addMode: AddMode = .url
    @StateObject private var editorController: CodeMirrorEditorController
    /// Taken when the sheet opens, so a URL it adds doesn't flag itself while it closes.
    @State private var existingURLKeys: Set<String>
    @FocusState private var urlFieldFocused: Bool
    @FocusState private var textInputFocused: Bool

    enum Kind: String, Identifiable {
        case script, style
        var id: String { rawValue }

        /// A minimal metadata block, so a new script or style starts valid.
        var template: String {
            switch self {
            case .script:
                return "// ==UserScript==\n// @name        New Userscript\n// @match       *://*/*\n// ==/UserScript==\n\n"
            case .style:
                return "/* ==UserStyle==\n@name        New Userstyle\n@namespace   wblock\n==/UserStyle== */\n\n@-moz-document domain(\"example.com\") {\n\n}\n"
            }
        }
    }

    let kind: Kind

    init(userScriptManager: UserScriptManager, kind: Kind = .script, onScriptAdded: @escaping () -> Void) {
        self.userScriptManager = userScriptManager
        self.kind = kind
        self.onScriptAdded = onScriptAdded
        _selectedCategory = State(initialValue: kind == .style ? .scriptAppearance : .scriptOther)
        _editorController = StateObject(wrappedValue: CodeMirrorEditorController(text: "", language: kind == .style ? .css : .javascript))
        _existingURLKeys = State(initialValue: Set(userScriptManager.userScripts.compactMap(\.url).map(FilterListURLSupport.identityKey(for:))))
    }

    private struct StagedScriptFile {
        let filename: String
        let content: String
        let parsed: UserScript
    }

    private enum AddMode: String, CaseIterable, Identifiable, AddContentMode {
        case url = "URL"
        case text = "Text"
        case file = "File"

        var id: String { rawValue }
        var localizedTitle: LocalizedStringKey { LocalizedStringKey(rawValue) }
        var systemImage: String {
            switch self {
            case .url: return "link"
            case .text: return "text.alignleft"
            case .file: return "doc"
            }
        }
    }

    /// Leaves out URLs already in wBlock. Adding one would replace that
    /// script and move it to this sheet's category (#1039).
    private var parsedURLs: [URL] {
        newURLs(in: UserScriptURLSupport.parseRemoteURLs(from: urlInput))
    }

    private func newURLs(in urls: [URL]) -> [URL] {
        urls.filter { !existingURLKeys.contains(FilterListURLSupport.identityKey(for: $0)) }
    }

    var body: some View {
        AddContentSheet(
            title: kind == .style ? "Add Userstyle" : "Add Userscript",
            mode: $addMode,
            isLoading: isAdding,
            submitTitle: LocalizedStringKey(addURLButtonTitle),
            isSubmitDisabled: !canSubmit || isAdding || urlReview.isImportingFile,
            onDismiss: { dismiss() },
            onSubmit: submit,
            onBack: backAction
        ) { mode in
            modeContent(mode)
        }
        #if os(macOS)
        .onAppear {
            urlFieldFocused = addMode == .url
        }
        .onChangeCompat(of: addMode) { _, newValue in
            urlFieldFocused = newValue == .url
        }
        #endif
        .onChangeCompat(of: urlInput) { _, newValue in
            // Do not rewrite the field while typing: collapsing lines here ate the
            // Return key, which made bulk entry impossible (#642). Paste and
            // submit normalize explicitly; validation tolerates blank lines.
            isReviewingURLs = false
            if urlEntryMode == .single {
                let normalized = FilterListURLSupport.normalizeSingleURLInput(newValue)
                if normalized != newValue { urlInput = normalized; return }
            }
            validateInput(newValue)
            fetchURLMetadata()
        }
        .onChangeCompat(of: urlEntryMode) { _, mode in
            urlReview.cancelFileImport()
            isReviewingURLs = false
            if mode == .single { urlInput = FilterListURLSupport.normalizeSingleURLInput(urlInput) }
            validateInput(urlInput)
            fetchURLMetadata()
        }
        .onChangeCompat(of: addMode) { _, mode in
            urlReview.cancelFileImport()
            if mode == .text { scheduleEditorMetadataRefresh() }
            if mode == .url { fetchURLMetadata() } else {
                urlReview.cancelMetadata()
            }
        }
        .onChangeCompat(of: textInput) { _, _ in
            isReviewingText = false
            guard addMode == .text else { return }
            scheduleEditorMetadataRefresh()
        }
        .onChangeCompat(of: editorController.documentRevision) { _, _ in
            syncTextFromEditor()
        }
        .onChangeCompat(of: stagedName) { _, newValue in
            guard addMode == .text else { return }
            editorMetadataState.noteNameEdit(newValue)
        }
        .onChangeCompat(of: stagedDescription) { _, newValue in
            guard addMode == .text else { return }
            editorMetadataState.noteDescriptionEdit(newValue)
        }
        .onDisappear {
            editorMetadataRefreshTask?.cancel()
            urlReview.cancelMetadata()
        }
        .alert("Replace Existing Content?", isPresented: $showingPasteReplacementConfirmation) {
            Button("Cancel", role: .cancel) { pendingPasteText = nil }
            Button("Replace", role: .destructive) {
                if let pendingPasteText {
                    replaceEditorText(with: pendingPasteText)
                }
                pendingPasteText = nil
            }
        } message: {
            Text("Pasting will replace the existing content.")
        }
        .sheet(isPresented: $isShowingEditor) {
            SourceEditorSheet(title: kind == .style ? "Style Content" : "Script Content", editorController: editorController, onDone: { text in
                applyEditorText(text)
                return nil
            }, onPaste: pasteScriptFromClipboard)
        }
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: importsURLList ? [.plainText, .text] : allowedImportTypes) { result in
            switch result {
            case .success(let url):
                if importsURLList { importURLList(from: url) } else { stageFile(at: url) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled {
                    fileImportError = error.localizedDescription
                }
            }
        }
    }
    private var backAction: (() -> Void)? {
        switch addMode {
        case .url where isReviewingURLs:
            return {
                isReviewingURLs = false
                urlReview.cancelMetadata()
            }
        case .text where isReviewingText:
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
                    validationMessage
                }
                ForEach(parsedURLs, id: \.absoluteString) { url in
                    let key = url.absoluteString
                    AddContentURLMetadataSection(
                        url: url,
                        name: Binding(get: { urlNames[key] ?? automaticURLName(for: url) }, set: { urlNames[key] = $0 }),
                        description: Binding(get: { urlDescriptions[key] ?? urlReview.metadata[key]?.description ?? "" }, set: { urlDescriptions[key] = $0 }),
                        category: Binding(get: { urlCategories[key] ?? selectedCategory }, set: { urlCategories[key] = $0 }),
                        categories: FilterListCategory.userScriptCategories,
                        categoryName: { $0.userScriptCategoryName }
                    ) { EmptyView() }
                }
            } else {
                Section {
                    Picker("URL entry mode", selection: $urlEntryMode) {
                        Text("Single URL").tag(URLEntryMode.single)
                        Text("Bulk URLs").tag(URLEntryMode.bulk)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(isAdding)
                    urlInputEditor
                } footer: {
                    validationMessage
                }
            }
        case .text:
            if isReviewingText {
                Section { userScriptMetaFields } footer: { AddContentNote(error: editorImportError) }
            } else {
                AddContentSourceSection(title: kind == .style ? "Style Content" : "Script Content",
                    placeholder: kind == .style
                        ? "Paste or write a userstyle with a /* ==UserStyle== */ metadata block."
                        : "Paste or write a userscript with a // ==UserScript== metadata block.",
                    isEmpty: textInput.isEmpty, isDisabled: isAdding,
                    onPaste: pasteScriptFromClipboard, onOpenEditor: openEditorSheet) {
                        TextEditor(text: $textInput)
                            .hideEditorBackgroundCompat()
                            .autocorrectionDisabled()
                            .focused($textInputFocused)
                            .accessibilityLabel(Text("Script Content"))
                    } footer: {
                        AddContentNote(error: editorImportError)
                    }
            }
        case .file:
            Section {
                AddContentFileSelectionButton(
                    filename: stagedFile?.filename,
                    isLoading: isStagingFile,
                    isDisabled: isAdding
                ) {
                    importsURLList = false
                    showingFileImporter = true
                    fileImportError = nil
                }
                if stagedFile != nil { userScriptMetaFields }
            } footer: {
                AddContentNote(text: "Local imports won't auto-update; re-import to replace.", error: fileImportError)
            }
        }
    }

    private var userScriptMetaFields: some View {
        AddContentMetadataFields(name: $stagedName, description: $stagedDescription,
                                 category: $selectedCategory, categories: FilterListCategory.userScriptCategories,
                                 categoryName: { $0.userScriptCategoryName })
    }

    private var addURLButtonTitle: String {
        if (addMode == .url && !isReviewingURLs) || (addMode == .text && !isReviewingText) { return "Next" }
        return addMode == .url && parsedURLs.count > 1 ? "Add URLs" : "Add"
    }

    private func fetchURLMetadata() {
        urlReview.fetchMetadata(for: parsedURLs, isReviewing: isReviewingURLs)
    }

    private func automaticURLName(for url: URL) -> String {
        let title = urlReview.metadata[url.absoluteString]?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? UserScriptURLSupport.displayName(forRemoteURL: url) : title
    }

    private var urlInputEditor: some View {
        AddContentURLInput(
            text: $urlInput,
            isFocused: $urlFieldFocused,
            isBulk: urlEntryMode == .bulk,
            placeholder: Text(verbatim: "https://example.com/script.user.js"),
            label: urlEntryMode == .single ? "URL" : "URLs",
            isDisabled: isAdding,
            onPaste: pasteFromClipboard,
            pasteTitle: urlEntryMode == .single ? "Paste URL" : "Paste URLs",
            onImportFile: { importsURLList = true; showingFileImporter = true },
            isImportingFile: urlReview.isImportingFile
        )
    }

    private var urlValidationFeedback: ValidationState {
        if let urlImportError { return .invalid(urlImportError) }
        return validationState
    }

    private var validationMessage: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                switch urlValidationFeedback {
                case .idle:
                    Text("wBlock will fetch and enable the script automatically.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .invalid(let message):
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                case .valid:
                    Text("Content will be checked when you tap Add.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .motion(.micro, value: validationState)
    }


    private var canSubmit: Bool {
        if isAdding || (addMode == .url && isReviewingURLs && urlReview.isFetchingMetadata) { return false }
        switch addMode {
        case .url:
            if case .valid = validationState { return true }
            return false
        case .text:
            return !textInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .file:
            return !isStagingFile
                && stagedFile != nil
                && !stagedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func finishAdding() {
        Haptics.play(.success)
        onScriptAdded()
        dismiss()
    }

    private func submit() {
        switch addMode {
        case .url:
            guard case .valid(let urls) = validationState else { return }
            if !isReviewingURLs {
                isReviewingURLs = true
                urlFieldFocused = false
                fetchURLMetadata()
                return
            }

            isAdding = true
            urlImportError = nil

            Task(priority: .userInitiated) {
                for url in urls {
                    await ConcurrentLogManager.shared.info(.userScript, LocalizedStrings.text("Adding new userscript from URL"), metadata: ["url": url.absoluteString])
                    let key = url.absoluteString
                    let name = ImportMetadataReview.userProvided(urlNames[key], automatic: automaticURLName(for: url))
                    let description = ImportMetadataReview.userProvided(urlDescriptions[key], automatic: urlReview.metadata[key]?.description)
                    if let error = await userScriptManager.addUserScript(from: url, nameOverride: name, descriptionOverride: description, category: urlCategories[key] ?? selectedCategory) {
                        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        await ConcurrentLogManager.shared.error(.userScript, LocalizedStrings.text("Failed to add userscript from URL"), metadata: ["url": url.absoluteString, "error": message])
                        await MainActor.run {
                            urlImportError = message
                            isAdding = false
                            Haptics.play(.failure)
                        }
                        return
                    }
                    await ConcurrentLogManager.shared.info(.userScript, LocalizedStrings.text("Successfully added userscript from URL"), metadata: ["url": url.absoluteString])
                }

                await MainActor.run {
                    isAdding = false
                    finishAdding()
                }
            }
        case .text:
            if !isReviewingText {
                _ = editorMetadataOverrides(for: textInput)
                isReviewingText = true
                return
            }
            addScriptFromText()
        case .file:
            guard let stagedFile else { return }
            isAdding = true
            fileImportError = nil
            Task(priority: .userInitiated) {
                let error = await userScriptManager.addUserScript(
                    fromStagedImport: stagedFile.parsed,
                    nameOverride: stagedName,
                    descriptionOverride: stagedDescription,
                    category: selectedCategory
                )
                if let error {
                    await MainActor.run {
                        fileImportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        isAdding = false
                        Haptics.play(.failure)
                    }
                } else {
                    await MainActor.run {
                        isAdding = false
                        finishAdding()
                    }
                }
            }
        }
    }

    private var allowedImportTypes: [UTType] {
        var types: [UTType] = []

        types.append(UTType.javaScript)

        // Add fallback for .js extension
        if let jsExt = UTType(filenameExtension: "js") {
            types.append(jsExt)
        }

        let userJsTypes = UTType.types(tag: "user.js", tagClass: .filenameExtension, conformingTo: nil)
        if !userJsTypes.isEmpty {
            types.append(contentsOf: userJsTypes)
        } else if let userJsExt = UTType(filenameExtension: "user.js", conformingTo: .data) {
            types.append(userJsExt)
        }

        // Userstyles (.user.css / .css and offline compiler formats)
        types.append(UTType(filenameExtension: "css") ?? .plainText)
        types.append(UTType(filenameExtension: "less") ?? .plainText)
        types.append(UTType(filenameExtension: "styl") ?? .plainText)

        let userCssTypes = UTType.types(tag: "user.css", tagClass: .filenameExtension, conformingTo: nil)
        if !userCssTypes.isEmpty {
            types.append(contentsOf: userCssTypes)
        } else if let userCssExt = UTType(filenameExtension: "user.css", conformingTo: .data) {
            types.append(userCssExt)
        }

        return types
    }

    private func addScriptFromText() {
        isAdding = true
        editorImportError = nil

        Task(priority: .userInitiated) {
            let content = textInput
            let metadata = editorMetadataOverrides(for: content)
            let error = await userScriptManager.addUserScript(
                fromSourceContent: content,
                nameOverride: metadata.name,
                descriptionOverride: metadata.description,
                category: selectedCategory
            )

            if let error {
                await MainActor.run {
                    editorImportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    isAdding = false
                    Haptics.play(.failure)
                }
            } else {
                await ConcurrentLogManager.shared.info(.userScript, LocalizedStrings.text("Added userscript from editor"))

                await MainActor.run {
                    isAdding = false
                    finishAdding()
                }
            }
        }
    }

    private func importURLList(from url: URL) {
        isReviewingURLs = false
        urlImportError = nil
        urlReview.importURLList(from: url, onSuccess: { text in
            urlInput = UserScriptURLSupport.appendingPastedURLs(text, to: urlInput)
        }, onFailure: { urlImportError = $0 })
    }

    private func stageFile(at url: URL) {
        stagingGeneration += 1
        let generation = stagingGeneration
        isStagingFile = true
        fileImportError = nil
        let didAccess = url.startAccessingSecurityScopedResource()

        Task { @MainActor in
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            do {
                let parsed = try await Task.detached(priority: .userInitiated) {
                    try UserScriptManager.stageUserScriptImport(fromLocalFile: url)
                }.value

                guard generation == stagingGeneration else { return }
                stagedFile = StagedScriptFile(
                    filename: url.lastPathComponent,
                    content: parsed.content,
                    parsed: parsed
                )
                let metadataName = parsed.name.trimmingCharacters(in: .whitespacesAndNewlines)
                stagedName = metadataName.isEmpty
                    ? UserScriptURLSupport.displayName(forFilename: url.lastPathComponent)
                    : metadataName
                stagedDescription = parsed.description.trimmingCharacters(in: .whitespacesAndNewlines)
                selectedCategory = parsed.isUserStyle ? .scriptAppearance : .scriptOther
                isStagingFile = false
            } catch {
                guard generation == stagingGeneration else { return }
                isStagingFile = false
                fileImportError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func scheduleEditorMetadataRefresh() {
        editorMetadataRefreshTask?.cancel()
        metadataRefreshGeneration &+= 1
        let generation = metadataRefreshGeneration
        let editorRevision = editorController.documentRevision
        let readsEditor = isShowingEditor
        editorMetadataRefreshTask = Task { @MainActor in
            // CodeMirror can emit one revision per keystroke. Debounce the scan and
            // parse only the metadata-sized prefix, never the whole source document.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled,
                  generation == metadataRefreshGeneration,
                  addMode == .text
            else { return }

            let content: String
            if readsEditor {
                guard editorController.documentRevision == editorRevision else { return }
                content = await editorController.currentTextPrefix(maxCharacters: 16_000)
                guard !Task.isCancelled,
                      generation == metadataRefreshGeneration,
                      editorController.documentRevision == editorRevision
                else { return }
            } else {
                content = String(textInput.prefix(16_000))
            }

            guard generation == metadataRefreshGeneration else { return }
            _ = editorMetadataOverrides(for: content)
        }
    }

    private func editorMetadataOverrides(for content: String) -> (name: String, description: String) {
        var boundedLines: [Substring] = []
        boundedLines.reserveCapacity(120)
        var remaining = content.prefix(16_000)
        while !remaining.isEmpty && boundedLines.count < 120 {
            if let newline = remaining.firstIndex(where: \.isNewline) {
                boundedLines.append(remaining[..<newline])
                remaining = remaining[remaining.index(after: newline)...]
            } else {
                boundedLines.append(remaining)
                break
            }
        }
        var parsed = UserScript(
            name: "",
            content: boundedLines.joined(separator: "\n")
        )
        parsed.parseMetadata()

        let values = editorMetadataState.autofill(
            name: parsed.name,
            description: parsed.description,
            currentName: stagedName,
            currentDescription: stagedDescription
        )
        if stagedName != values.name { stagedName = values.name }
        if stagedDescription != values.description { stagedDescription = values.description }
        return values
    }

    private func validateInput(_ newValue: String) {
        urlImportError = nil
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            validationState = .idle
            return
        }

        let urls = UserScriptURLSupport.parseRemoteURLs(from: trimmed)
        guard !urls.isEmpty else {
            validationState = .invalid(String(localized: "Provide a valid http:// or https:// link ending in .js, .user.js, .user.css, .less, or .styl"))
            return
        }

        let newURLs = newURLs(in: urls)
        guard !newURLs.isEmpty else {
            validationState = .invalid(urls.count == 1
                ? String(localized: "A userscript or userstyle with this URL already exists in wBlock.")
                : String(localized: "All of these userscripts and userstyles are already in wBlock."))
            return
        }
        validationState = .valid(newURLs)
    }

    private func pasteFromClipboard() {
        #if os(iOS)
        let string = UIPasteboard.general.string
        #elseif os(macOS)
        let string = NSPasteboard.general.string(forType: .string)
        #endif
        guard let string else { return }
        urlInput = urlEntryMode == .single
            ? FilterListURLSupport.normalizeSingleURLInput(string)
            : UserScriptURLSupport.appendingPastedURLs(string, to: urlInput)
    }

    private func pasteScriptFromClipboard() {
        #if os(iOS)
        guard let string = UIPasteboard.general.string else { return }
        #elseif os(macOS)
        guard let string = NSPasteboard.general.string(forType: .string) else { return }
        #endif

        Task { @MainActor in
            let currentText = isShowingEditor ? await editorController.currentText() : textInput
            if currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                replaceEditorText(with: string)
            } else {
                pendingPasteText = string
                showingPasteReplacementConfirmation = true
            }
        }
    }

    private func replaceEditorText(with string: String) {
        editorImportError = nil
        textInput = string
        editorController.replaceText(string, markClean: true)
        scheduleEditorMetadataRefresh()
        DispatchQueue.main.async {
            if isShowingEditor {
                editorController.focus()
            } else {
                textInputFocused = true
            }
        }
    }

    private func openEditorSheet() {
        addMode = .text
        // An empty editor starts from the chosen kind's metadata block.
        editorController.replaceText(textInput.isEmpty ? kind.template : textInput, markClean: textInput.isEmpty == false)
        isShowingEditor = true
    }

    private func applyEditorText(_ text: String) {
        textInput = text
        editorController.replaceText(text, markClean: true)
        scheduleEditorMetadataRefresh()
    }

    private func syncTextFromEditor() {
        guard isShowingEditor else { return }
        Task { @MainActor in
            let text = await editorController.currentText()
            guard text != textInput else { return }
            textInput = text
            scheduleEditorMetadataRefresh()
        }
    }

    private enum ValidationState: Equatable {
        case idle
        case invalid(String)
        case valid([URL])
    }
}
