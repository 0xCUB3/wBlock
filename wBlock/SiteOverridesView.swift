import SwiftUI
import wBlockCoreService

/// Unified undo-only ledger of every per-site override and Element Zapper rule.
/// New per-site overrides are configured from the Safari extension popover;
/// this page lets users audit, filter, and undo them in one place.
struct SiteOverridesView: View {
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #endif
    @ObservedObject var filterManager: AppFilterManager
    var initialHost: String? = nil

    @ObservedObject private var dataManager = ProtobufDataManager.shared
    @ObservedObject private var userScriptManager = UserScriptManager.shared
    @ObservedObject private var ruleManager = ZapperRuleManager.shared

    @State private var searchText = ""
    @State private var selectedFilter: OverrideFeatureFilter = .all
    @State private var expandedDomains: Set<String> = []
    @State private var cosmeticSites = CosmeticFilteringPreference.sites()
    @State private var cosmeticGlobalEnabled = CosmeticFilteringPreference.isEnabled()
    @State private var showingAddSheet = false
    @State private var pendingConfirmation: PendingConfirmation?
    @State private var undoStack: [UndoRecord] = []
    @State private var redoStack: [UndoRecord] = []
    @State private var isMutationInFlight = false
    @State private var mutationGeneration = 0

    enum OverrideFeatureFilter: String, CaseIterable, Identifiable {
        case all
        case filtering
        case cosmetic
        case userscripts
        case zapper
        case autoplay

        var id: String { rawValue }

        var title: LocalizedStringKey {
            switch self {
            case .all: return "All"
            case .filtering: return "Content Filtering"
            case .cosmetic: return "Cosmetic Filtering"
            case .userscripts: return "Userscripts"
            case .zapper: return "Element Zapper"
            case .autoplay: return "Block Autoplay"
            }
        }
    }

    private enum PendingConfirmation: Identifiable {
        case reset(domain: String)

        var id: String {
            switch self {
            case .reset(let domain): return "reset:\(domain)"
            }
        }
    }

    private enum RemovalAction {
        case whitelist
        case filterDisabled
        case filterList(UUID)
        case cosmetic
        case userScriptsDisabled
        case userScript(UUID)
        case zapperDisabled
        case zapperRule(String)
        case autoplay
    }

    private struct OverrideLine: Identifiable {
        let id: String
        let feature: OverrideFeatureFilter
        let title: String
        let subtitle: String
        let systemImage: String
        let isMonospace: Bool
        let action: RemovalAction
    }

    private struct EditingZapperRule: Identifiable {
        let domain: String
        let selector: String
        var id: String { "\(domain):\(selector)" }
    }

    private struct AddingZapperRule: Identifiable {
        let id = UUID()
        let domain: String?
    }

    @State private var editingZapperRule: EditingZapperRule?
    @State private var addingZapperRule: AddingZapperRule?

    private struct SiteEntry: Identifiable {
        let domain: String
        let lines: [OverrideLine]

        var id: String { domain }
    }

    private struct SiteOverrideSnapshot: Equatable {
        var isWhitelisted = false
        var isFilterDisabled = false
        var excludedFilterIDs: Set<UUID> = []
        var selectedFilterIDs: Set<UUID> = []
        var cosmeticExcluded = false
        var cosmeticSelected = false
        var areUserScriptsDisabled = false
        var disabledScriptIDs: Set<String> = []
        var selectedScriptIDs: Set<String> = []
        var scriptOnlySelectedIDs: Set<String> = []
        var isZapperDisabled = false
        var zapperRules: [String] = []
        var autoplayOverride: Bool? = nil
    }

    private struct UndoRecord {
        let domain: String
        let before: SiteOverrideSnapshot
        let after: SiteOverrideSnapshot
    }

    static func overrideSiteCount(
        filterManager: AppFilterManager,
        dataManager: ProtobufDataManager = .shared,
        ruleManager: ZapperRuleManager = .shared
    ) -> Int {
        allCustomizedDomains(
            filterManager: filterManager,
            dataManager: dataManager,
            ruleManager: ruleManager,
            cosmeticSites: CosmeticFilteringPreference.sites()
        ).count
    }

    private static func allCustomizedDomains(
        filterManager: AppFilterManager,
        dataManager: ProtobufDataManager,
        ruleManager: ZapperRuleManager,
        cosmeticSites: CosmeticFilteringPreference.Sites
    ) -> [String] {
        var domains = Set<String>()
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.disabledSites))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.filterDisabledSites))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayAllowedSites))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayBlockedSites))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.userScriptsDisabledSites))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.getUserScriptDisabledHosts().values.flatMap { $0 }))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.getUserScriptAllowedHosts().values.flatMap { $0 }))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: dataManager.getDisabledZapperDomains()))
        domains.formUnion(DisabledSitesNormalizer.normalizedDomains(from: ruleManager.domains))
        domains.formUnion(FilterListSiteExclusion.normalizedDomains(from: cosmeticSites.excludedSites))
        domains.formUnion(FilterListSiteExclusion.normalizedDomains(from: cosmeticSites.selectedSites ?? []))
        for list in filterManager.filterLists {
            domains.formUnion(FilterListSiteExclusion.normalizedDomains(from: list.excludedSites))
            domains.formUnion(FilterListSiteExclusion.normalizedDomains(from: list.selectedSites))
        }
        return domains.sorted()
    }

    var body: some View {
        page
            .pageTitle("Site Overrides")
            .modifier(SitePageToolbar(
                canUndo: !undoStack.isEmpty && !isMutationInFlight,
                canRedo: !redoStack.isEmpty && !isMutationInFlight,
                undo: undoMutation,
                redo: redoMutation,
                searchText: $searchText
            ) {
                filterMenu
                Menu {
                    Button {
                        showingAddSheet = true
                    } label: {
                        Label("Add Site Override", systemImage: "globe")
                    }
                    Button {
                        addingZapperRule = AddingZapperRule(domain: nil)
                    } label: {
                        Label("Add Element Zapper Rule", systemImage: "wand.and.stars")
                    }
                } label: {
                    Label("Add Override", systemImage: "plus")
                }
                .labelStyle(.iconOnly)
                .help("Add Override")
                .disabled(isMutationInFlight)
            })
            .sheet(isPresented: $showingAddSheet) {
                let paused = filterManager.pausedComponents
                AddSiteOverrideSheet(
                    allProtectionPaused: paused == .all,
                    globalContentFilteringEnabled: !paused.contains(.filters),
                    globalCosmeticEnabled: CosmeticFilteringPreference.isEnabled(),
                    globalUserScriptsEnabled: !paused.contains(.userScripts),
                    globalZapperEnabled: !paused.contains(.elementZapper),
                    globalAutoplayAllowed: !dataManager.isNoAutoplayEnabled
                ) { request in
                    addOverride(request)
                }
            }
            .sheet(item: $addingZapperRule) { target in
                AddZapperRuleSheet(initialDomain: target.domain) { domain, selector in
                    addZapperRule(selector, on: domain)
                }
            }
            .sheet(item: $editingZapperRule) { editing in
                EditZapperRuleSheet(domain: editing.domain, selector: editing.selector) { updatedSelector in
                    updateZapperRule(from: editing.selector, to: updatedSelector, on: editing.domain)
                }
            }
            .task {
                await ruleManager.refreshNow()
                refreshCosmeticState()
                applyInitialHostIfNeeded()
            }
            .onChangeCompat(of: initialHost) { _, _ in
                applyInitialHostIfNeeded()
            }
            .alert(item: $pendingConfirmation) { confirmation in
                switch confirmation {
                case .reset(let domain):
                    return Alert(
                        title: Text("Reset Site Settings"),
                        message: Text(
                            String.localizedStringWithFormat(
                                NSLocalizedString(
                                    "This removes all overrides and Element Zapper rules for %@.",
                                    comment: "Reset site overrides confirmation message"
                                ),
                                domain
                            )
                        ),
                        primaryButton: .destructive(Text("Reset")) {
                            resetSite(domain)
                        },
                        secondaryButton: .cancel(Text("Cancel"))
                    )
                }
            }
    }

    private var isFiltering: Bool { selectedFilter != .all }

    @ViewBuilder
    private var filterMenu: some View {
        #if os(iOS)
        if !isFiltering {
            filterMenuButton
        } else if #available(iOS 16.0, *) {
            filterMenuButton.menuStyle(.button).glassButtonStyleCompat(prominent: true)
        } else {
            filterMenuButton
        }
        #else
        filterMenuButton
        #endif
    }

    private var filterMenuButton: some View {
        Menu {
            Picker("Show", selection: $selectedFilter) {
                ForEach(OverrideFeatureFilter.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            #if os(macOS)
            if isFiltering {
                Label("Show", systemImage: "line.3.horizontal.decrease.circle.fill")
                    .foregroundStyle(appearsActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            } else {
                Label("Show", systemImage: "line.3.horizontal.decrease")
            }
            #else
            Label("Show", systemImage: "line.3.horizontal.decrease")
            #endif
        }
        .help("Show")
        .disabled(allEntries.isEmpty || isMutationInFlight)
    }

    @ViewBuilder
    private var page: some View {
        SettingsPage {
            let entries = filteredEntries
            if !entries.isEmpty {
                SettingsGroup(footer: ["Removing an item returns that setting to your global default. Add overrides here or from the wBlock button in Safari."]) {
                    ForEach(entries) { entry in
                        siteHeaderRow(entry)
                        if expandedDomains.contains(entry.domain) {
                            Group {
                                siteLines(entry)
                            }
                            .padding(.leading, 16)
                        }
                    }
                }
                .disabled(isMutationInFlight)
            } else {
                Section {
                    emptyStateView
                }
            }
        }
    }

    // MARK: - Data aggregation

    private var allEntries: [SiteEntry] {
        let whitelisted = Set(DisabledSitesNormalizer.normalizedDomains(from: dataManager.disabledSites))
        let filterDisabled = Set(DisabledSitesNormalizer.normalizedDomains(from: dataManager.filterDisabledSites))
        let autoplayAllowed = Set(DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayAllowedSites))
        let autoplayBlocked = Set(DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayBlockedSites))
        let scriptsDisabled = Set(DisabledSitesNormalizer.normalizedDomains(from: dataManager.userScriptsDisabledSites))
        let scriptDisabledByID = dataManager.getUserScriptDisabledHosts()
        let scriptAllowedByID = dataManager.getUserScriptAllowedHosts()
        let zapperDisabled = Set(DisabledSitesNormalizer.normalizedDomains(from: dataManager.getDisabledZapperDomains()))
        let cosmeticExcluded = Set(cosmeticSites.excludedSites)
        let cosmeticSelected = Set(cosmeticSites.selectedSites ?? [])
        let scriptsByID = Dictionary(userScriptManager.userScripts.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        let globalAutoplayAllowed = !dataManager.isNoAutoplayEnabled
        let pausedComponents = filterManager.pausedComponents
        let allPaused = pausedComponents == .all
        let filtersPaused = pausedComponents.contains(.filters)
        let userScriptsPaused = pausedComponents.contains(.userScripts)
        let zapperPaused = pausedComponents.contains(.elementZapper)
        let cosmeticEffectiveGlobalEnabled = cosmeticGlobalEnabled && !filtersPaused

        let domains = Self.allCustomizedDomains(
            filterManager: filterManager,
            dataManager: dataManager,
            ruleManager: ruleManager,
            cosmeticSites: cosmeticSites
        )

        return domains.compactMap { domain in
            var lines: [OverrideLine] = []
            func append(
                _ suffix: String, feature: OverrideFeatureFilter, title: String, subtitle: String,
                icon: String, mono: Bool = false, action: RemovalAction
            ) {
                lines.append(OverrideLine(
                    id: "\(domain):\(suffix)", feature: feature, title: title,
                    subtitle: subtitle, systemImage: icon, isMonospace: mono, action: action
                ))
            }
            func offSubtitle(matchesDefault: Bool) -> String {
                matchesDefault ? String(localized: "Off here (matches default)") : String(localized: "Off on this site")
            }

            if whitelisted.contains(domain) {
                append("whitelist", feature: .filtering, title: String(localized: "wBlock"),
                       subtitle: offSubtitle(matchesDefault: allPaused), icon: "shield.slash", action: .whitelist)
            }
            if filterDisabled.contains(domain) {
                append("filter-disabled", feature: .filtering, title: String(localized: "Content Filtering"),
                       subtitle: offSubtitle(matchesDefault: filtersPaused), icon: "shield", action: .filterDisabled)
            }
            for list in filterManager.filterLists {
                if list.excludedSites.contains(domain) {
                    append("list-ex:\(list.id.uuidString)", feature: .filtering, title: list.localizedDisplayName,
                           subtitle: String(localized: "Filter list off on this site"), icon: "list.bullet", action: .filterList(list.id))
                } else if list.selectedSites.contains(domain) {
                    append("list-in:\(list.id.uuidString)", feature: .filtering, title: list.localizedDisplayName,
                           subtitle: String(localized: "Filter list on for this site only"), icon: "list.bullet", action: .filterList(list.id))
                }
            }
            let isCosmeticExcluded = cosmeticExcluded.contains(domain)
            let isCosmeticSelected = cosmeticSelected.contains(domain)
            if isCosmeticExcluded || isCosmeticSelected {
                let subtitle: String = if isCosmeticExcluded && cosmeticEffectiveGlobalEnabled {
                    String(localized: "Off on this site")
                } else if isCosmeticSelected && !cosmeticGlobalEnabled {
                    String(localized: "On for this site only")
                } else if isCosmeticSelected {
                    String(localized: "On here (matches default)")
                } else {
                    String(localized: "Off here (matches default)")
                }
                append("cosmetic", feature: .cosmetic, title: String(localized: "Cosmetic Filtering"),
                       subtitle: subtitle, icon: "paintbrush", action: .cosmetic)
            }
            if scriptsDisabled.contains(domain) {
                append("scripts-disabled", feature: .userscripts, title: String(localized: "Userscripts"),
                       subtitle: offSubtitle(matchesDefault: userScriptsPaused), icon: "curlybraces", action: .userScriptsDisabled)
            }
            for (prefix, hostsByID, subtitle) in [
                ("script-ex", scriptDisabledByID, String(localized: "Userscript off on this site")),
                ("script-in", scriptAllowedByID, String(localized: "Userscript on for this site only")),
            ] {
                for (scriptIDString, hosts) in hostsByID where hosts.contains(domain) {
                    guard let scriptUUID = UUID(uuidString: scriptIDString) else { continue }
                    let name = scriptsByID[scriptIDString]?.localizedDisplayName ?? scriptIDString
                    append("\(prefix):\(scriptIDString)", feature: .userscripts, title: name,
                           subtitle: subtitle, icon: "curlybraces", action: .userScript(scriptUUID))
                }
            }
            if zapperDisabled.contains(domain) {
                append("zapper-disabled", feature: .zapper, title: String(localized: "Element Zapper"),
                       subtitle: offSubtitle(matchesDefault: zapperPaused), icon: "wand.and.stars", action: .zapperDisabled)
            }
            for rule in ruleManager.rules(for: domain) {
                append("zapper-rule:\(rule)", feature: .zapper, title: rule,
                       subtitle: String(localized: "Element Zapper rule"), icon: "wand.and.stars", mono: true, action: .zapperRule(rule))
            }
            if autoplayAllowed.contains(domain) || autoplayBlocked.contains(domain) {
                let blocked = autoplayBlocked.contains(domain)
                let allowed = !blocked && autoplayAllowed.contains(domain)
                let autoplayEffectiveGlobalBlocked = !globalAutoplayAllowed && !allPaused
                let subtitle: String = if allowed && autoplayEffectiveGlobalBlocked {
                    String(localized: "Off on this site")
                } else if blocked && !autoplayEffectiveGlobalBlocked {
                    allPaused ? String(localized: "Off here (matches default)") : String(localized: "On for this site only")
                } else {
                    (allowed || allPaused) ? String(localized: "Off here (matches default)") : String(localized: "On here (matches default)")
                }
                append("autoplay", feature: .autoplay, title: String(localized: "Block Autoplay"),
                       subtitle: subtitle, icon: allowed ? "play.circle" : "pause.circle", action: .autoplay)
            }
            return lines.isEmpty ? nil : SiteEntry(domain: domain, lines: lines)
        }
    }

    private var filteredEntries: [SiteEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allEntries.compactMap { entry in
            if !query.isEmpty {
                let domainMatch = entry.domain.lowercased().contains(query)
                let lineMatch = entry.lines.contains {
                    $0.title.lowercased().contains(query) || $0.subtitle.lowercased().contains(query)
                }
                guard domainMatch || lineMatch else { return nil }
            }
            let matchingLines = selectedFilter == .all
                ? entry.lines
                : entry.lines.filter { $0.feature == selectedFilter }
            guard !matchingLines.isEmpty else { return nil }
            return SiteEntry(domain: entry.domain, lines: matchingLines)
        }
    }

    // MARK: - Rows

    private func siteHeaderRow(_ entry: SiteEntry) -> some View {
        let isExpanded = expandedDomains.contains(entry.domain)
        return Button {
            withSiteRowAnimation {
                if isExpanded {
                    expandedDomains.remove(entry.domain)
                } else {
                    expandedDomains.insert(entry.domain)
                }
            }
        } label: {
            HStack {
                Text(entry.domain)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(overrideCountLabel(entry.lines.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .contextMenu {
            Button {
                addingZapperRule = AddingZapperRule(domain: entry.domain)
            } label: {
                Label("Add Element Zapper Rule", systemImage: "wand.and.stars")
            }
            Button(role: .destructive) {
                pendingConfirmation = .reset(domain: entry.domain)
            } label: {
                Label("Reset Site Settings", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func siteLines(_ entry: SiteEntry) -> some View {
        ForEach(entry.lines) { line in
            HStack(spacing: 10) {
                Image(systemName: line.systemImage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.title)
                        .font(line.isMonospace ? .system(.caption, design: .monospaced) : .body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(line.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if case .zapperRule(let selector) = line.action {
                    rowIconButton("pencil", size: 16, label: "Edit", value: line.title) {
                        editingZapperRule = EditingZapperRule(domain: entry.domain, selector: selector)
                    }
                }
                rowIconButton("xmark.circle.fill", size: 18, label: "Remove", value: line.title) {
                    removeLine(line, on: entry.domain)
                }
            }
        }

        Button {
            addingZapperRule = AddingZapperRule(domain: entry.domain)
        } label: {
            Text("Add Element Zapper Rule")
                .foregroundStyle(Color.accentColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        Button(role: .destructive) {
            pendingConfirmation = .reset(domain: entry.domain)
        } label: {
            Text("Reset Site Settings")
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rowIconButton(_ symbol: String, size: CGFloat, label: LocalizedStringKey, value: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.play(.tap)
            action()
        } label: {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .scaledSystemFont(size: size)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "globe")
                .scaledSystemFont(size: 44, relativeTo: .largeTitle)
                .foregroundStyle(.secondary.opacity(0.6))
            Text(allEntries.isEmpty ? "No Site Overrides" : "No Matching Overrides")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(allEntries.isEmpty
                 ? "Add per-site overrides here or configure them from the wBlock button in Safari."
                 : "Try a different filter or search term.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if allEntries.isEmpty {
                HStack(spacing: 10) {
                    Button {
                        showingAddSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus")
                            Text("Add Override")
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        addingZapperRule = AddingZapperRule(domain: nil)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "wand.and.stars")
                            Text("Add Zapper Rule")
                        }
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    // MARK: - Mutations & Undo/Redo

    private func refreshCosmeticState() {
        cosmeticGlobalEnabled = CosmeticFilteringPreference.isEnabled()
        cosmeticSites = CosmeticFilteringPreference.sites()
    }

    private func applyInitialHostIfNeeded() {
        guard let rawHost = initialHost,
              let normalized = DisabledSitesNormalizer.normalizedDomain(rawHost),
              !normalized.isEmpty else { return }
        expandedDomains.insert(normalized)
        if allEntries.count > 1 {
            searchText = normalized
        }
    }

    private func overrideCountLabel(_ count: Int) -> String {
        if count == 1 {
            return String(localized: "1 item")
        }
        return String.localizedStringWithFormat(
            NSLocalizedString("%d items", comment: "Count of overrides for one site"),
            count
        )
    }

    private func snapshot(for domain: String) -> SiteOverrideSnapshot {
        let disabledHosts = dataManager.getUserScriptDisabledHosts()
        let allowedHosts = dataManager.getUserScriptAllowedHosts()
        let cosmetic = CosmeticFilteringPreference.sites()
        return SiteOverrideSnapshot(
            isWhitelisted: DisabledSitesNormalizer.normalizedDomains(from: dataManager.disabledSites).contains(domain),
            isFilterDisabled: DisabledSitesNormalizer.normalizedDomains(from: dataManager.filterDisabledSites).contains(domain),
            excludedFilterIDs: Set(filterManager.filterLists.filter { $0.excludedSites.contains(domain) }.map(\.id)),
            selectedFilterIDs: Set(filterManager.filterLists.filter { $0.selectedSites.contains(domain) }.map(\.id)),
            cosmeticExcluded: cosmetic.excludedSites.contains(domain),
            cosmeticSelected: (cosmetic.selectedSites ?? []).contains(domain),
            areUserScriptsDisabled: DisabledSitesNormalizer.normalizedDomains(from: dataManager.userScriptsDisabledSites).contains(domain),
            disabledScriptIDs: Set(disabledHosts.compactMap { $0.value.contains(domain) ? $0.key : nil }),
            selectedScriptIDs: Set(allowedHosts.compactMap { $0.value.contains(domain) ? $0.key : nil }),
            scriptOnlySelectedIDs: Set(allowedHosts.keys.filter { dataManager.userScriptSiteAccess(forScriptID: $0).onlySelectedSites }),
            isZapperDisabled: DisabledSitesNormalizer.normalizedDomains(from: dataManager.getDisabledZapperDomains()).contains(domain),
            zapperRules: ruleManager.rules(for: domain),
            autoplayOverride: DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayBlockedSites).contains(domain)
                ? false
                : (DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayAllowedSites).contains(domain) ? true : nil)
        )
    }

    private func removeLine(_ line: OverrideLine, on domain: String) {
        mutate(domain: domain) {
            switch line.action {
            case .whitelist:
                let remaining = DisabledSitesNormalizer.normalizedDomains(from: dataManager.disabledSites).filter { $0 != domain }
                await dataManager.setWhitelistedDomains(remaining)
            case .filterDisabled:
                let remaining = DisabledSitesNormalizer.normalizedDomains(from: dataManager.filterDisabledSites).filter { $0 != domain }
                await dataManager.setFilterDisabledDomains(remaining)
            case .filterList(let listID):
                if let list = filterManager.filterLists.first(where: { $0.id == listID }) {
                    let excluded = FilterListSiteExclusion.normalizedDomains(from: list.excludedSites)
                    if excluded.contains(domain) {
                        filterManager.setExcludedSites(excluded.filter { $0 != domain }, for: listID)
                    }
                    let selected = FilterListSiteExclusion.normalizedDomains(from: list.selectedSites)
                    if selected.contains(domain) {
                        filterManager.setSelectedSites(selected.filter { $0 != domain }, for: listID)
                    }
                }
            case .cosmetic:
                let cleared = CosmeticFilteringPreference.clearingOverride(sites: CosmeticFilteringPreference.sites(), onHost: domain)
                CosmeticFilteringPreference.setSites(cleared)
                refreshCosmeticState()
                filterManager.markNonSelectionChangesPending()
            case .userScriptsDisabled:
                await dataManager.setUserScriptsDisabled(false, onHost: domain)
                UserScriptManager.invalidateDocumentStartExecutionCache()
            case .userScript(let scriptID):
                await userScriptManager.setUserScript(withId: scriptID, disabledOnHost: domain, disabled: false)
                let access = dataManager.userScriptSiteAccess(forScriptID: scriptID.uuidString)
                if access.hosts.contains(domain) {
                    let remaining = access.hosts.filter { $0 != domain }
                    await userScriptManager.setUserScriptSiteAccess(
                        UserScriptSiteAccess(onlySelectedSites: access.onlySelectedSites, hosts: remaining),
                        for: scriptID
                    )
                }
            case .zapperDisabled:
                await ruleManager.performMutation {
                    await dataManager.setZapperRulesDisabled(false, forHost: domain)
                    await ruleManager.refreshNow()
                }
                ZapperRuleManager.notifySafariRulesChanged()
                filterManager.markNonSelectionChangesPending()
            case .zapperRule(let rule):
                await ruleManager.performMutation {
                    await dataManager.deleteZapperRule(rule, forHost: domain)
                    await ruleManager.refreshNow()
                }
                ZapperRuleManager.notifySafariRulesChanged()
                filterManager.markNonSelectionChangesPending()
            case .autoplay:
                await dataManager.clearAutoplayOverride(onHost: domain)
            }
        }
    }

    private func resetSite(_ domain: String) {
        mutate(domain: domain) {
            await apply(SiteOverrideSnapshot(), to: domain)
            expandedDomains.remove(domain)
        }
    }

    private func undoMutation() { stepHistory(isUndo: true) }
    private func redoMutation() { stepHistory(isUndo: false) }

    private func stepHistory(isUndo: Bool) {
        guard let record = (isUndo ? undoStack : redoStack).last, let gen = beginMutation() else { return }
        Task { @MainActor in
            defer { finishMutation(gen) }
            await apply(isUndo ? record.before : record.after, to: record.domain)
            guard gen == mutationGeneration else { return }
            if isUndo {
                undoStack.removeLast()
                redoStack.append(record)
            } else {
                redoStack.removeLast()
                undoStack.append(record)
            }
        }
    }

    private func mutate(domain: String, operation: @escaping @MainActor () async -> Void) {
        guard let gen = beginMutation() else { return }
        Task { @MainActor in
            defer { finishMutation(gen) }
            let before = snapshot(for: domain)
            await operation()
            guard gen == mutationGeneration else { return }
            let after = snapshot(for: domain)
            guard before != after else { return }
            undoStack.append(UndoRecord(domain: domain, before: before, after: after))
            redoStack = []
        }
    }

    private func toggling(_ list: [String], domain: String, included: Bool) -> [String]? {
        guard list.contains(domain) != included else { return nil }
        let others = list.filter { $0 != domain }
        return included ? others + [domain] : others
    }

    private func apply(_ target: SiteOverrideSnapshot, to domain: String) async {
        // Whitelist & content filtering site disable
        if let next = toggling(DisabledSitesNormalizer.normalizedDomains(from: dataManager.disabledSites), domain: domain, included: target.isWhitelisted) {
            await dataManager.setWhitelistedDomains(next)
        }
        if let next = toggling(DisabledSitesNormalizer.normalizedDomains(from: dataManager.filterDisabledSites), domain: domain, included: target.isFilterDisabled) {
            await dataManager.setFilterDisabledDomains(next)
        }

        // Per-list exclusions & selections
        for list in filterManager.filterLists {
            if let next = toggling(list.excludedSites, domain: domain, included: target.excludedFilterIDs.contains(list.id)) {
                filterManager.setExcludedSites(next, for: list.id)
            }
            if let next = toggling(list.selectedSites, domain: domain, included: target.selectedFilterIDs.contains(list.id)) {
                filterManager.setSelectedSites(next, for: list.id)
            }
        }

        // Cosmetic filtering overrides
        var cosmetic = CosmeticFilteringPreference.sites()
        var cosmeticChanged = false
        if let next = toggling(cosmetic.excludedSites, domain: domain, included: target.cosmeticExcluded) {
            cosmetic.excludedSites = FilterListSiteExclusion.normalizedDomains(from: next)
            cosmeticChanged = true
        }
        if let next = toggling(cosmetic.selectedSites ?? [], domain: domain, included: target.cosmeticSelected) {
            let wasOnlySelected = cosmetic.onlySelectedSites
            let updatedSel = FilterListSiteExclusion.normalizedDomains(from: next)
            cosmetic.selectedSites = updatedSel.isEmpty && !wasOnlySelected ? nil : updatedSel
            cosmetic.onlySelectedSites = wasOnlySelected
            cosmeticChanged = true
        }
        if cosmeticChanged {
            CosmeticFilteringPreference.setSites(cosmetic)
            refreshCosmeticState()
            filterManager.markNonSelectionChangesPending()
        }

        // Userscripts whole-site disable
        if DisabledSitesNormalizer.normalizedDomains(from: dataManager.userScriptsDisabledSites).contains(domain) != target.areUserScriptsDisabled {
            await dataManager.setUserScriptsDisabled(target.areUserScriptsDisabled, onHost: domain)
            UserScriptManager.invalidateDocumentStartExecutionCache()
        }

        // Individual userscripts
        let disabledHosts = dataManager.getUserScriptDisabledHosts()
        let allowedHosts = dataManager.getUserScriptAllowedHosts()
        let allScriptIDs = Set(disabledHosts.keys)
            .union(allowedHosts.keys)
            .union(target.disabledScriptIDs)
            .union(target.selectedScriptIDs)
            .union(target.scriptOnlySelectedIDs)
        for idString in allScriptIDs {
            guard let uuid = UUID(uuidString: idString) else { continue }
            let wasDisabled = disabledHosts[idString]?.contains(domain) == true
            if wasDisabled != target.disabledScriptIDs.contains(idString) {
                await userScriptManager.setUserScript(withId: uuid, disabledOnHost: domain, disabled: target.disabledScriptIDs.contains(idString))
            }
            let access = dataManager.userScriptSiteAccess(forScriptID: idString)
            let wasSelected = access.hosts.contains(domain)
            let shouldSelect = target.selectedScriptIDs.contains(idString)
            let shouldRestrict = target.scriptOnlySelectedIDs.contains(idString)
            if wasSelected != shouldSelect || (shouldSelect && access.onlySelectedSites != shouldRestrict) {
                let others = access.hosts.filter { $0 != domain }
                let nextHosts = shouldSelect ? others + [domain] : others
                let nextOnlySelected = shouldSelect
                    ? shouldRestrict
                    : access.onlySelectedSites
                await userScriptManager.setUserScriptSiteAccess(
                    UserScriptSiteAccess(onlySelectedSites: nextOnlySelected, hosts: nextHosts),
                    for: uuid
                )
            }
        }

        // Zapper disable & rules
        let currentZapperDisabled = DisabledSitesNormalizer.normalizedDomains(from: dataManager.getDisabledZapperDomains()).contains(domain)
        let currentRules = ruleManager.rules(for: domain)
        if currentZapperDisabled != target.isZapperDisabled || currentRules != target.zapperRules {
            await ruleManager.performMutation {
                if currentZapperDisabled != target.isZapperDisabled {
                    await dataManager.setZapperRulesDisabled(target.isZapperDisabled, forHost: domain)
                }
                if currentRules != target.zapperRules {
                    await dataManager.setZapperRules(forHost: domain, rules: target.zapperRules)
                }
                await ruleManager.refreshNow()
            }
            ZapperRuleManager.notifySafariRulesChanged()
            filterManager.markNonSelectionChangesPending()
        }

        // Autoplay
        let currentAutoplay: Bool? = DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayBlockedSites).contains(domain)
            ? false
            : (DisabledSitesNormalizer.normalizedDomains(from: dataManager.noAutoplayAllowedSites).contains(domain) ? true : nil)
        if currentAutoplay != target.autoplayOverride {
            if let override = target.autoplayOverride {
                await dataManager.setAutoplayAllowed(override, onHost: domain)
            } else {
                await dataManager.clearAutoplayOverride(onHost: domain)
            }
        }
    }

    private func addZapperRule(_ selector: String, on domain: String) {
        let normalized = normalizeZapperSelectorInput(selector)
        guard !normalized.isEmpty else { return }
        mutate(domain: domain) {
            var next = snapshot(for: domain)
            if !next.zapperRules.contains(normalized) {
                next.zapperRules.append(normalized)
            }
            await apply(next, to: domain)
            expandedDomains.insert(domain)
            Haptics.play(.success)
        }
    }

    private func updateZapperRule(from oldSelector: String, to newSelector: String, on domain: String) {
        let trimmed = normalizeZapperSelectorInput(newSelector)
        guard !trimmed.isEmpty, trimmed != oldSelector else { return }
        mutate(domain: domain) {
            var next = snapshot(for: domain)
            if let index = next.zapperRules.firstIndex(of: oldSelector) {
                if next.zapperRules.contains(trimmed) { next.zapperRules.remove(at: index) }
                else { next.zapperRules[index] = trimmed }
            }
            await apply(next, to: domain)
            Haptics.play(.success)
        }
    }

    private func addOverride(_ request: AddSiteOverrideRequest) {
        let domain = request.domain
        mutate(domain: domain) {
            var next = snapshot(for: domain)
            if request.disableAll { next.isWhitelisted = true }
            if request.disableContentFiltering { next.isFilterDisabled = true }
            if let cosmetic = request.cosmeticOverride {
                next.cosmeticExcluded = !cosmetic
                next.cosmeticSelected = cosmetic
            }
            if request.disableUserScripts { next.areUserScriptsDisabled = true }
            if request.disableZapper { next.isZapperDisabled = true }
            if let autoplay = request.autoplayOverride { next.autoplayOverride = autoplay }
            await apply(next, to: domain)
            expandedDomains.insert(domain)
            Haptics.play(.success)
        }
    }

    private func beginMutation() -> Int? {
        guard !isMutationInFlight else { return nil }
        mutationGeneration += 1
        isMutationInFlight = true
        return mutationGeneration
    }

    private func finishMutation(_ gen: Int) {
        guard gen == mutationGeneration else { return }
        isMutationInFlight = false
    }
}

private struct AddSiteOverrideRequest {
    let domain: String
    let disableAll: Bool
    let disableContentFiltering: Bool
    let cosmeticOverride: Bool?
    let disableUserScripts: Bool
    let disableZapper: Bool
    let autoplayOverride: Bool?
}

private struct AddSiteOverrideSheet: View {
    let allProtectionPaused: Bool
    let globalContentFilteringEnabled: Bool
    let globalCosmeticEnabled: Bool
    let globalUserScriptsEnabled: Bool
    let globalZapperEnabled: Bool
    let globalAutoplayAllowed: Bool
    let onAdd: (AddSiteOverrideRequest) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isDomainFocused: Bool
    @State private var domainInput = ""
    @State private var wBlockEnabled = false
    @State private var contentFilteringEnabled: Bool
    @State private var cosmeticFilteringEnabled: Bool
    @State private var userScriptsEnabled: Bool
    @State private var zapperEnabled: Bool
    @State private var blockAutoplay: Bool

    init(
        allProtectionPaused: Bool,
        globalContentFilteringEnabled: Bool,
        globalCosmeticEnabled: Bool,
        globalUserScriptsEnabled: Bool,
        globalZapperEnabled: Bool,
        globalAutoplayAllowed: Bool,
        onAdd: @escaping (AddSiteOverrideRequest) -> Void
    ) {
        self.allProtectionPaused = allProtectionPaused
        self.globalContentFilteringEnabled = globalContentFilteringEnabled
        self.globalCosmeticEnabled = globalCosmeticEnabled
        self.globalUserScriptsEnabled = globalUserScriptsEnabled
        self.globalZapperEnabled = globalZapperEnabled
        self.globalAutoplayAllowed = globalAutoplayAllowed
        self.onAdd = onAdd
        _contentFilteringEnabled = State(initialValue: globalContentFilteringEnabled)
        _cosmeticFilteringEnabled = State(initialValue: globalContentFilteringEnabled && globalCosmeticEnabled)
        _userScriptsEnabled = State(initialValue: globalUserScriptsEnabled)
        _zapperEnabled = State(initialValue: globalZapperEnabled)
        _blockAutoplay = State(initialValue: !globalAutoplayAllowed)
    }

    private var trimmedInput: String {
        domainInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedDomain: String? {
        guard !trimmedInput.isEmpty else { return nil }
        return DisabledSitesNormalizer.normalizedDomain(trimmedInput)
    }

    private var disableContentFilteringOverride: Bool {
        wBlockEnabled && globalContentFilteringEnabled && !contentFilteringEnabled
    }

    private var cosmeticOverride: Bool? {
        guard wBlockEnabled && globalContentFilteringEnabled && contentFilteringEnabled else { return nil }
        return cosmeticFilteringEnabled == globalCosmeticEnabled ? nil : cosmeticFilteringEnabled
    }

    private var disableUserScriptsOverride: Bool {
        wBlockEnabled && globalUserScriptsEnabled && !userScriptsEnabled
    }

    private var disableZapperOverride: Bool {
        wBlockEnabled && globalZapperEnabled && !zapperEnabled
    }

    private var autoplayOverride: Bool? {
        guard !allProtectionPaused else { return nil }
        let allowed = !blockAutoplay
        return allowed == globalAutoplayAllowed ? nil : allowed
    }

    private var hasSelectedOverride: Bool {
        !wBlockEnabled
            || disableContentFilteringOverride
            || cosmeticOverride != nil
            || disableUserScriptsOverride
            || disableZapperOverride
            || autoplayOverride != nil
    }

    private var canSubmit: Bool {
        normalizedDomain != nil && hasSelectedOverride
    }

    private var cosmeticToggleBinding: Binding<Bool> {
        Binding(
            get: { globalContentFilteringEnabled && contentFilteringEnabled && cosmeticFilteringEnabled },
            set: { cosmeticFilteringEnabled = $0 }
        )
    }

    private var domainFooter: String {
        if let normalizedDomain, normalizedDomain != trimmedInput.lowercased() {
            return String.localizedStringWithFormat(
                NSLocalizedString("Applies to %@", comment: "Normalized domain preview in Add Site Override"),
                normalizedDomain
            )
        }
        return NSLocalizedString(
            "Enter a website domain or URL. Overrides apply to the domain and its subdomains.",
            comment: "Add Site Override domain helper"
        )
    }

    private func featureToggle(_ title: LocalizedStringKey, isOn: Binding<Bool>, offInSettings: Bool, disabled: Bool = false) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if offInSettings {
                    Text("Off in Settings").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .settingsSwitch()
        .disabled(disabled)
    }

    var body: some View {
        FormActionSheet(
            title: "Add Site Override",
            submitTitle: "Add",
            isSubmitDisabled: !canSubmit,
            onCancel: { dismiss() },
            onSubmit: { submit() }
        ) {
            SettingsPage {
                Section {
                    TextField("Website", text: $domainInput, prompt: Text(verbatim: "example.com"))
                        .labelsHidden()
                        .siteEntryField()
                        .focused($isDomainFocused)
                        .onSubmit { if canSubmit { submit() } }
                } header: {
                    Text("Website")
                } footer: {
                    if !trimmedInput.isEmpty && normalizedDomain == nil {
                        Text("Enter a valid domain name (for example, example.com).").foregroundStyle(.red)
                    } else {
                        Text(domainFooter)
                    }
                }

                Section {
                    Toggle(isOn: $wBlockEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("wBlock")
                            Text("Turn off to disable all blocking and scripts on this site.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .settingsSwitch()

                    if wBlockEnabled {
                        featureToggle("Content Filtering", isOn: $contentFilteringEnabled,
                                      offInSettings: !globalContentFilteringEnabled, disabled: !globalContentFilteringEnabled)
                        featureToggle("Cosmetic Filtering", isOn: cosmeticToggleBinding,
                                      offInSettings: !globalContentFilteringEnabled || (!globalCosmeticEnabled && !cosmeticFilteringEnabled),
                                      disabled: !globalContentFilteringEnabled || !contentFilteringEnabled)
                        featureToggle("Userscripts & Userstyles", isOn: $userScriptsEnabled,
                                      offInSettings: !globalUserScriptsEnabled, disabled: !globalUserScriptsEnabled)
                        featureToggle("Element Zapper", isOn: $zapperEnabled,
                                      offInSettings: !globalZapperEnabled, disabled: !globalZapperEnabled)
                    }
                } header: {
                    Text("Features")
                }

                if !allProtectionPaused {
                    Section {
                        featureToggle("Block Autoplay", isOn: $blockAutoplay,
                                      offInSettings: globalAutoplayAllowed && !blockAutoplay)
                    } header: {
                        Text("Block Autoplay")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 400)
        #endif
        .onAppear {
            DispatchQueue.main.async {
                isDomainFocused = true
            }
        }
    }

    private func submit() {
        guard let domain = normalizedDomain, hasSelectedOverride else { return }
        onAdd(AddSiteOverrideRequest(
            domain: domain,
            disableAll: !wBlockEnabled,
            disableContentFiltering: disableContentFilteringOverride,
            cosmeticOverride: cosmeticOverride,
            disableUserScripts: disableUserScriptsOverride,
            disableZapper: disableZapperOverride,
            autoplayOverride: autoplayOverride
        ))
        dismiss()
    }
}

private func normalizeZapperSelectorInput(_ input: String) -> String {
    let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !raw.isEmpty else { return "" }
    if let open = raw.firstIndex(of: "{"),
       let close = raw.lastIndex(of: "}"),
       close > open,
       raw[raw.index(after: close)...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return raw[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return raw
}

private struct AddZapperRuleSheet: View {
    let initialDomain: String?
    let onAdd: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?
    @State private var domainInput: String
    @State private var selectorInput = ""

    private enum Field { case domain, selector }

    init(initialDomain: String?, onAdd: @escaping (String, String) -> Void) {
        self.initialDomain = initialDomain
        self.onAdd = onAdd
        _domainInput = State(initialValue: initialDomain ?? "")
    }

    private var trimmedDomainInput: String {
        domainInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedDomain: String? {
        if let initialDomain { return initialDomain }
        guard !trimmedDomainInput.isEmpty else { return nil }
        return DisabledSitesNormalizer.normalizedDomain(trimmedDomainInput)
    }

    private var normalizedSelector: String {
        normalizeZapperSelectorInput(selectorInput)
    }

    private var canAdd: Bool {
        normalizedDomain != nil && !normalizedSelector.isEmpty
    }

    var body: some View {
        FormActionSheet(
            title: "Add Element Zapper Rule",
            submitTitle: "Add",
            isSubmitDisabled: !canAdd,
            onCancel: { dismiss() },
            onSubmit: { submit() }
        ) {
            SettingsPage {
                if initialDomain == nil {
                    Section {
                        TextField("Website", text: $domainInput, prompt: Text(verbatim: "example.com"))
                            .labelsHidden()
                            .siteEntryField()
                            .focused($focusedField, equals: .domain)
                            .onSubmit { focusedField = .selector }
                    } header: {
                        Text("Website")
                    } footer: {
                        if !trimmedDomainInput.isEmpty && normalizedDomain == nil {
                            Text("Enter a valid domain name (for example, example.com).").foregroundStyle(.red)
                        } else if let normalizedDomain, normalizedDomain != trimmedDomainInput.lowercased() {
                            Text(String.localizedStringWithFormat(
                                NSLocalizedString("Applies to %@", comment: "Normalized domain preview in Add Element Zapper Rule"),
                                normalizedDomain
                            ))
                        } else {
                            Text("Enter the website domain where this selector should be hidden.")
                        }
                    }
                }

                Section {
                    TextField(
                        "CSS selector",
                        text: $selectorInput,
                        prompt: Text(verbatim: ".ad-banner")
                    )
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .siteEntryField()
                    .focused($focusedField, equals: .selector)
                    .onSubmit { if canAdd { submit() } }
                } header: {
                    if let initialDomain {
                        Text(verbatim: initialDomain)
                    } else {
                        Text("CSS Selector")
                    }
                } footer: {
                    Text("Enter a CSS selector to hide on this site (for example, #vuukle-comments or .ad-banner).")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: initialDomain == nil ? 280 : 210)
        #endif
        .onAppear {
            DispatchQueue.main.async {
                focusedField = initialDomain == nil ? .domain : .selector
            }
        }
    }

    private func submit() {
        guard let domain = normalizedDomain, !normalizedSelector.isEmpty else { return }
        onAdd(domain, normalizedSelector)
        dismiss()
    }
}

private struct EditZapperRuleSheet: View {
    let domain: String
    let originalSelector: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isSelectorFocused: Bool
    @State private var selectorInput: String

    init(domain: String, selector: String, onSave: @escaping (String) -> Void) {
        self.domain = domain
        self.originalSelector = selector
        self.onSave = onSave
        _selectorInput = State(initialValue: selector)
    }

    private var trimmedSelector: String {
        selectorInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedSelector.isEmpty && trimmedSelector != originalSelector
    }

    var body: some View {
        FormActionSheet(
            title: "Edit Element Zapper Rule",
            submitTitle: "Save",
            isSubmitDisabled: !canSave,
            onCancel: { dismiss() },
            onSubmit: {
                onSave(trimmedSelector)
                dismiss()
            }
        ) {
            SettingsPage {
                Section {
                    TextField(
                        "CSS selector",
                        text: $selectorInput,
                        prompt: Text(verbatim: ".ad-banner")
                    )
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .siteEntryField()
                    .focused($isSelectorFocused)
                    .onSubmit {
                        if canSave {
                            onSave(trimmedSelector)
                            dismiss()
                        }
                    }
                } header: {
                    Text(verbatim: domain)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 200)
        #endif
        .onAppear {
            DispatchQueue.main.async {
                isSelectorFocused = true
            }
        }
    }
}
