import SwiftUI
import wBlockCoreService

struct FilterInfoView: View {
    enum Tab: String, Hashable, Identifiable {
        case info
        case sites
        case fallbacks

        var id: String { rawValue }
    }

    let filter: FilterList
    @ObservedObject var filterManager: AppFilterManager
    @ObservedObject private var dataManager = ProtobufDataManager.shared
    var initialTab: Tab = .info
    /// Presents an action's sheet from the window instead of this view. A
    /// macOS popover would otherwise anchor the sheet to itself (#923).
    var onAction: ((FilterContextMenuAction) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: Tab
    @State private var showingMetadataEditor = false
    @State private var showingRules = false
    @State private var pendingDeletion: PendingItemDeletion?
    @State private var cachedMetadata = ContentInfoMetadata()
    @State private var cachedByteCount: Int?
    #if os(iOS)
    @State private var isExpanded = false
    #endif

    init(
        filter: FilterList,
        filterManager: AppFilterManager,
        initialTab: Tab = .info,
        onAction: ((FilterContextMenuAction) -> Void)? = nil
    ) {
        self.filter = filter
        self.filterManager = filterManager
        self.initialTab = initialTab
        self.onAction = onAction
        let isRemote = ["http", "https"].contains(filter.url.scheme?.lowercased())
        let resolvedTab: Tab = switch initialTab {
        case .sites: .sites
        case .fallbacks where isRemote: .fallbacks
        default: .info
        }
        _selectedTab = State(initialValue: resolvedTab)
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

    private var isDownloaded: Bool { filterManager.loader.filterFileExists(liveFilter) }
    private var isRemote: Bool { ["http", "https"].contains(liveFilter.url.scheme?.lowercased()) }

    private var liveFilter: FilterList {
        filterManager.filterLists.first(where: { $0.id == filter.id }) ?? filter
    }

    private var sourceRuleDetail: String? {
        if liveFilter.isSelected, let submitted = liveFilter.uniqueRuleCount {
            if let total = liveFilter.sourceRuleCount, total > submitted {
                return "\(submitted.formatted()) / \(total.formatted())"
            }
            return submitted.formatted()
        }
        if let total = liveFilter.sourceRuleCount, total > 0 {
            return total.formatted()
        }
        return nil
    }

    var body: some View {
        Group {
            let tabOptions: [InfoSheetTabOption<Tab>] = [
                InfoSheetTabOption("Info", value: .info),
                InfoSheetTabOption("Websites", value: .sites),
                isRemote ? InfoSheetTabOption("Fallbacks", value: .fallbacks) : nil,
            ].compactMap { $0 }
            InfoSheetContainer(fixedHeight: 480) {
                VStack(alignment: .leading, spacing: 0) {
                    InfoSheetHeader {
                        Text(liveFilter.localizedDisplayName)
                            .font(.title2.weight(.semibold))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } onDismiss: { dismiss() }

                    InfoSheetTabPicker(selection: $selectedTab, options: tabOptions)
                        .padding(.horizontal, SheetDesign.contentHorizontalPadding)
                        .padding(.bottom, 12)
                }
            } content: {
                if selectedTab == .sites {
                    SiteScopeEditor(
                        title: "Apply on",
                        onlySelectedSites: liveFilter.onlySelectedSites,
                        selectedSites: liveFilter.selectedSites,
                        excludedSites: liveFilter.onlySelectedSites ? nil : liveFilter.excludedSites,
                        emptySelectionMessage: "No sites selected, so this list is off.",
                        excludedMessage: "This list skips these sites.",
                        footer: "Sites include their subdomains. Use * for any top-level domain, as in amazon.*.",
                        updateMode: { filterManager.setOnlySelectedSites($0, for: liveFilter.id) },
                        updateSelected: { filterManager.setSelectedSites($0, for: liveFilter.id) },
                        updateExcluded: { filterManager.setExcludedSites($0, for: liveFilter.id) }
                    )
                } else if selectedTab == .fallbacks && isRemote {
                    URLFallbacksContent(
                        sourceURL: liveFilter.url,
                        urls: FilterListURLMirror.fallbackURLs(for: liveFilter.url),
                        emptyMessage: "No fallback URLs are configured for this list."
                    )
                } else {
                    infoContent
                }
            }
            #if os(macOS)
            .frame(width: 460)
            #endif
        }
        #if os(iOS)
        .expandableInfoSheetPresentationCompat(
            isExpanded: $isExpanded,
            allowsCompactScroll: selectedTab != .info
        )
        #endif
        .onChangeCompat(of: initialTab) { _, tab in
            selectedTab = switch tab {
            case .sites: .sites
            case .fallbacks where isRemote: .fallbacks
            default: .info
            }
        }
        .sheet(isPresented: $showingMetadataEditor) {
            EditCustomFilterView(filterManager: filterManager, filter: liveFilter)
        }
        .sheet(isPresented: $showingRules) {
            if liveFilter.isInlineUserList {
                EditUserListView(filterManager: filterManager, filter: liveFilter)
            } else {
                FilterRulesView(filter: liveFilter, filterManager: filterManager)
            }
        }
        .onAppear(perform: loadLocalHeader)
        .onChangeCompat(of: liveFilter.lastUpdated) { _ in loadLocalHeader() }
        .deleteItemConfirmationAlert($pendingDeletion)
    }

    /// Read before the first frame: rows that arrive after the popover opens
    /// resize it mid-animation, and AppKit slides it diagonally to refit.
    private func loadLocalHeader() {
        let local = FilterListLoader().localFilterHeader(liveFilter)
        cachedByteCount = local?.size
        cachedMetadata = ContentInfoMetadata.filterHeader(local?.header ?? "")
    }

    private func perform(_ action: FilterContextMenuAction, locally: () -> Void) {
        guard let onAction else { return locally() }
        dismiss()
        onAction(action)
    }

    private var infoContent: some View {
        let credit = BuiltInFilterCredits.credit(for: liveFilter)
        let author = credit?.author ?? cachedMetadata.author
        let homepages = credit?.homepages ?? cachedMetadata.homepage.map { [$0] } ?? []
        let hasAboutRows = sourceRuleDetail != nil
            || (isDownloaded && !liveFilter.version.isEmpty)
            || cachedByteCount != nil
            || (showsAllDetails && isRemote)
        let hasCreationRows = showsAllDetails && (author != nil || !homepages.isEmpty)

        return VStack(alignment: .leading, spacing: 16) {
            if !liveFilter.localizedDisplayDescription.isEmpty {
                Text(liveFilter.localizedDisplayDescription)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Section 1: Info in wBlock (type, status, automatic updates)
            InfoMetadataList {
                InfoMetadataRow(title: "Type", value: NSLocalizedString("Filters", comment: "Content type"), valueStyle: .typeBadge)
                if FilterCategorySupport.isDefaultRecommended(liveFilter) {
                    InfoMetadataRow(
                        title: "Default",
                        value: NSLocalizedString("Recommended", comment: "Filter recommended by default")
                    )
                }
                if isDownloaded || isRemote { InfoMetadataRow.downloadStatus(isDownloaded) }
                if liveFilter.isRemoteURL && isDownloaded {
                    let categoryEnabled = dataManager.autoUpdateFiltersEnabled
                    let isOn = liveFilter.effectivelyUpdatesAutomatically(categoryEnabled: categoryEnabled)
                    let description: LocalizedStringKey? = {
                        if categoryEnabled {
                            return isOn ? nil : "When off, wBlock leaves this list at its current version."
                        }
                        return isOn
                            ? "Updates automatically even while filter list automatic updates are off in Settings."
                            : "Filter list automatic updates are off in Settings. Turn on to update only this list automatically."
                    }()
                    InfoAutomaticUpdatesRow(
                        isOn: isOn,
                        description: description
                    ) { filterManager.setFilterList(liveFilter.id, autoUpdateToggle: $0, categoryEnabled: categoryEnabled) }
                }
            }
            .zIndex(1)

            // Section 2: Info about itself (source rules, version, size, source URL)
            if hasAboutRows {
                InfoMetadataList {
                    if let ruleDetail = sourceRuleDetail {
                        InfoMetadataRow(title: "Source Rules", value: ruleDetail)
                    }
                    if isDownloaded, !liveFilter.version.isEmpty {
                        InfoMetadataRow(title: "Version", value: liveFilter.version)
                    }
                    if let size = cachedByteCount {
                        InfoMetadataRow(title: "Size", value: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                    }
                    if showsAllDetails && isRemote {
                        InfoURLMetadataRow(url: liveFilter.url)
                    }
                }
            }

            // Section 3: Info about creation (author, homepage)
            if hasCreationRows {
                InfoMetadataList {
                    if let author {
                        InfoMetadataRow(title: "Author", value: author)
                    }
                    ForEach(homepages, id: \.self) { homepage in
                        InfoMetadataRow(title: "Homepage", value: homepage.absoluteString, url: homepage)
                    }
                }
            }

            if showsAllDetails {
                actionList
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

    @ViewBuilder
    private var actionList: some View {
        let actions = ContextMenuActionAvailability.filterActions(for: liveFilter, isDownloaded: isDownloaded)
        let hasBottomActions = actions.contains(.viewRules)
            || actions.contains(.editRules)
            || actions.contains(.editInfo)
            || actions.contains(.deleteList)
        if hasBottomActions {
            InfoActionList {
                if actions.contains(.viewRules) {
                    InfoActionRow("View Rules", systemImage: "doc.text") { perform(.viewRules) { showingRules = true } }
                }
                if actions.contains(.editRules) {
                    InfoActionRow("Edit Rules", systemImage: "pencil") { perform(.editRules) { showingRules = true } }
                }
                if actions.contains(.editInfo) {
                    InfoActionRow("Edit Info", systemImage: "square.and.pencil") { perform(.editInfo) { showingMetadataEditor = true } }
                }
                if actions.contains(.deleteList) {
                    InfoActionRow("Delete Added List", systemImage: "trash", role: .destructive) {
                        perform(.deleteList) {
                            pendingDeletion = .filterList(named: liveFilter.name) {
                                filterManager.removeFilterList(liveFilter)
                                dismiss()
                            }
                        }
                    }
                }
            }
        }
    }

}

struct FilterRulesView: View {
    let filter: FilterList
    @ObservedObject var filterManager: AppFilterManager
    @State private var rules = ""
    @StateObject private var editorController = CodeMirrorEditorController(text: "", language: .filterRules)
    @State private var wrapsLines = false
    @State private var analysis: FilterRuleAnalysis?
    @State private var isLoading = true
    @State private var shownKinds: Set<FilterRuleKind> = Set(FilterRuleKind.allCases)
    @State private var isShowingFilteredSubset = false
    @State private var rebuildTask: Task<Void, Never>?
    #if os(macOS)
    @State private var showingKinds = false
    @State private var kindsOnScreen = false
    @State private var closesAfterKinds = false
    #endif
    @Environment(\.dismiss) private var dismiss

    private static let highlightedKinds: [FilterRuleKind] = [.network, .elementHiding, .advanced, .removeParam, .unsupported, .duplicate]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: SourceControlMetrics.spacing) {
                Text(filter.localizedDisplayName)
                    .font(.headline)
                Spacer()
                SourceViewerControls(
                    wrapsLines: $wrapsLines, onSearch: editorController.openSearch, onClose: close, isLoading: isLoading
                ) {
                    if let analysis { filterMenu(analysis) }
                }
            }
            .padding(16)
            Divider()

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rules.isEmpty {
                Text("No Content Available")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CodeMirrorTextEditor(
                    controller: editorController,
                    isEditable: false,
                    isLineWrappingEnabled: wrapsLines
                )
            }
        }
        #if os(macOS)
        .frame(width: 1000, height: 700)
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sourceSheetPresentationCompat()
        #endif
        .task {
            // File reads stay off the main actor; the list lookup needs filterManager, so it runs here first.
            let filter = filter
            let earlier = earlierLists()
            rules = await Task.detached(priority: .userInitiated) {
                FilterListLoader().readLocalFilterContent(filter) ?? ""
            }.value
            editorController.replaceText(rules, lineKinds: [:], markClean: true)
            isLoading = false
            guard !rules.isEmpty else { return }
            let content = rules
            let worker = Task.detached(priority: .userInitiated) { () -> FilterRuleAnalysis in
                let loader = FilterListLoader()
                var seen = Set<String>()
                for list in earlier {
                    guard let text = loader.readLocalFilterContent(list) else { continue }
                    seen.formUnion(FilterRuleAnalysis.ruleSet(from: text, isCancelled: { Task.isCancelled }))
                }
                return FilterRuleAnalysis.analyze(
                    content: content,
                    seenInEarlierLists: seen,
                    isCancelled: { Task.isCancelled }
                )
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            if !result.lines.isEmpty {
                analysis = result
                rebuildDisplayedText()
            }
        }
        .onChangeCompat(of: shownKinds) { _ in rebuildDisplayedText() }
        .onDisappear { rebuildTask?.cancel() }
    }

    /// Closing the sheet under the open View popover flashed the sheet (#1123),
    /// so the popover goes first and the sheet closes once it has. The click
    /// on the close button already dismisses a transient popover, so this
    /// waits on the popover leaving the screen, not on showingKinds.
    private func close() {
        #if os(macOS)
        if kindsOnScreen {
            closesAfterKinds = true
            showingKinds = false
            return
        }
        #endif
        dismiss()
    }

    /// Enabled lists that compile before this one, so a rule the engine already
    /// has from another list shows as a duplicate here. Their contents are read
    /// off the main actor by the analysis task.
    private func earlierLists() -> [FilterList] {
        let selected = filterManager.filterLists.filter { $0.isSelected }
        let ordered = ContentBlockerMappingService.orderedForCompilation(selected)
        guard let index = ordered.firstIndex(where: { $0.id == filter.id }) else { return [] }
        return Array(ordered[..<index])
    }

    /// Each kind's count sits in its menu item; a legend under the editor
    /// cost a third of an iPhone screen (#1037) and its ViewThatFits/grid
    /// layout hung rotation while Find had the keyboard up (#1036).
    private func filterMenu(_ analysis: FilterRuleAnalysis) -> some View {
        Group {
            #if os(macOS)
            // AppKit closes a menu on every click and SwiftUI can't keep it
            // open, so the Mac lists the kinds in a popover that stays until
            // dismissed, as the iOS menu does (#1100).
            Button { showingKinds.toggle() } label: { filterMenuLabel }
                .popover(isPresented: $showingKinds, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 0) { filterMenuItems(analysis) }
                        .buttonStyle(PopoverRowStyle())
                        .padding(6)
                        .fixedSize()
                        .onAppear { kindsOnScreen = true }
                        .onDisappear {
                            kindsOnScreen = false
                            if closesAfterKinds { dismiss() }
                        }
                }
            #else
            Menu { filterMenuItems(analysis) } label: { filterMenuLabel }
                .menuIndicator(.visible)
                .menuStaysOpenCompat()
            #endif
        }
        .modifier(SourceMenuCapsule(isActive: shownKinds.count != FilterRuleKind.allCases.count))
        .fixedSize()
        .accessibilityLabel("View")
        .help("View")
    }

    @ViewBuilder
    private func filterMenuItems(_ analysis: FilterRuleAnalysis) -> some View {
        ForEach(Self.highlightedKinds, id: \.self) { kind in
            kindToggle(kind, analysis: analysis)
        }
        Divider()
        kindToggle(.comment, analysis: analysis)
    }

    /// The chevron marks it as a menu (#948) and the capsule keeps it apart
    /// from Wrap Lines' similar bars (#932); tinted while some kinds are hidden.
    private var filterMenuLabel: some View {
        HStack(spacing: 2) {
            Image(systemName: "line.3.horizontal.decrease")
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
        }
        .frame(height: SourceControlMetrics.menuLabelHeight)
        .contentShape(Rectangle())
    }

    /// A button rather than a toggle: a toggle item shows only a plain
    /// checkmark and drops its icon, so the key's colors never showed. The
    /// icon is the check itself, in the kind's color (#1079).
    private func kindToggle(_ kind: FilterRuleKind, analysis: FilterRuleAnalysis) -> some View {
        let isShown = shownKinds.contains(kind)
        return Button {
            if isShown { shownKinds.remove(kind) } else { shownKinds.insert(kind) }
        } label: {
            Label {
                Text(verbatim: "\(Self.title(for: kind)) (\(analysis.count(of: kind).formatted()))")
            } icon: {
                Self.menuIcon(isShown ? "checkmark.circle.fill" : "circle", color: Self.color(for: kind))
            }
        }
        // macOS menus drop a label's icon unless asked to keep it.
        .labelStyle(.titleAndIcon)
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }

    /// Joins the lines selected by the View menu off the main thread, then
    /// replaces the read-only CodeMirror document and its visible line classes.
    /// CodeMirror owns text search so filter viewing has the same Find/next/previous
    /// behavior as userscripts.
    private func rebuildDisplayedText() {
        rebuildTask?.cancel()
        guard let analysis else {
            isShowingFilteredSubset = false
            editorController.replaceText(rules, lineKinds: [:], markClean: true)
            return
        }
        let kinds = shownKinds
        let showingAllKinds = kinds.count == FilterRuleKind.allCases.count
        let needsTextReplacement = !showingAllKinds || isShowingFilteredSubset
        let lines = analysis.lines
        rebuildTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) { () -> (String?, [Int: String]) in
                var lineKinds: [Int: String] = [:]
                lineKinds.reserveCapacity(lines.count)
                if !needsTextReplacement {
                    for (index, line) in lines.enumerated() {
                        if Task.isCancelled { return (nil, [:]) }
                        lineKinds[index] = line.kind.rawValue
                    }
                    return (nil, lineKinds)
                }
                var text = ""
                text.reserveCapacity(lines.reduce(0) { $0 + $1.text.utf8.count + 1 })
                var index = 0
                for line in lines where kinds.contains(line.kind) {
                    if Task.isCancelled { return (nil, [:]) }
                    if index > 0 { text.append("\n") }
                    text.append(line.text)
                    lineKinds[index] = line.kind.rawValue
                    index += 1
                }
                return (text, lineKinds)
            }
            let built = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            if let text = built.0 {
                isShowingFilteredSubset = !showingAllKinds
                editorController.replaceText(text, lineKinds: built.1, markClean: true)
            } else {
                isShowingFilteredSubset = false
                editorController.updateLineKinds(built.1)
            }
        }
    }

    static func title(for kind: FilterRuleKind) -> String {
        switch kind {
        case .comment: return String(localized: "Comments")
        case .network: return String(localized: "Network Rules")
        case .elementHiding: return String(localized: "Element Hiding")
        case .advanced: return String(localized: "Needs wBlock Scripts")
        case .removeParam: return String(localized: "URL Parameters")
        case .unsupported: return String(localized: "Unsupported")
        case .duplicate: return String(localized: "Duplicates")
        }
    }

    /// A symbol baked in a color. Menus draw symbol images as one-color
    /// templates, so a plain tinted symbol lost its color there.
    private static func menuIcon(_ name: String, color: Color) -> Image {
        #if os(macOS)
        // One palette color painted the check the color of its circle, so the
        // menu showed dots; a white check draws a checkmark as iOS does (#1099).
        let tint = NSColor(color)
        let configuration = NSImage.SymbolConfiguration(paletteColors: name == "circle" ? [tint] : [.white, tint])
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return Image(systemName: name) }
        image.isTemplate = false
        return Image(nsImage: image)
        #else
        guard let image = UIImage(systemName: name)?
            .withTintColor(UIColor(color), renderingMode: .alwaysOriginal) else { return Image(systemName: name) }
        return Image(uiImage: image)
        #endif
    }

    static func color(for kind: FilterRuleKind) -> Color {
        switch kind {
        // Menus bake the icon color, so .secondary came out dark on dark menus.
        case .comment: return .gray
        case .network: return .green
        case .elementHiding: return .orange
        case .advanced: return .blue
        // Pink, since teal read as the same blue as wBlock Scripts.
        case .removeParam: return .pink
        case .unsupported: return .red
        case .duplicate: return .indigo
        }
    }

}

#if os(macOS)
/// A row in the View popover, highlighted under the pointer like a menu item.
private struct PopoverRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    private struct Row: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.16 : (isHovered ? 0.08 : 0)))
                )
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}
#endif
