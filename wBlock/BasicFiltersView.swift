import SwiftUI
import wBlockCoreService

/// Basic mode Filters screen: Hero, switchless 3-up Core Trio with
/// Peek + scoped All Lists, 7 Annoyances rows, and More (Languages + Also on).
struct BasicFiltersView: View {
    @ObservedObject var filterManager: AppFilterManager
    @ObservedObject var safariHealth: SafariHealthMonitor
    @ObservedObject private var userScriptManager = UserScriptManager.shared

    let lastUpdatedDate: Date?
    let onOpenHealthDetail: () -> Void
    let onCheckForUpdates: () -> Void
    let onHealthAction: (SafariHealthStatus.Action) -> Void
    let onHeroVisibilityChange: (Bool) -> Void

    private struct AlsoOnSheetItem: Identifiable {
        let id = "alsoOn"
    }

    private struct LanguagesPopoverItem: Identifiable {
        let id = "languages"
    }

    private var languagesPopoverItem: Binding<LanguagesPopoverItem?> {
        Binding(
            get: { showingLanguagesSheet ? LanguagesPopoverItem() : nil },
            set: { showingLanguagesSheet = ($0 != nil) }
        )
    }

    @AppStorage(ListDisplayOrder.filtersKey) private var filterDisplayOrder = Data()
    @State private var toggleMemory = BasicBundleToggleMemory()
    @State private var peekBundle: BasicBundle?
    @State private var unownedSheetItem: AlsoOnSheetItem?
    @State private var showingLanguagesSheet = false
    @State private var storedLanguageCodes: Set<String> = BasicFiltersView.readStoredLanguageCodes()
    @State private var hasPendingLanguageApply = false
    @State private var showingHeroPopover = false
    @State private var isHeroVisible = true
    private static let stricterBlockingExpandedKey = "wBlock.basicStricterBlockingExpanded"
    private static let rememberedAlsoOnFilterIDsKey = "wBlock.basicRememberedAlsoOnFilterIDs"
    @State private var showStricterBlocking: Bool
    @State private var rememberedAlsoOnFilterIDs: Set<UUID> = BasicFiltersView.readRememberedAlsoOnFilterIDs()

    init(
        filterManager: AppFilterManager,
        safariHealth: SafariHealthMonitor,
        lastUpdatedDate: Date?,
        onOpenHealthDetail: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        onHealthAction: @escaping (SafariHealthStatus.Action) -> Void,
        onHeroVisibilityChange: @escaping (Bool) -> Void
    ) {
        self.filterManager = filterManager
        self.safariHealth = safariHealth
        self.lastUpdatedDate = lastUpdatedDate
        self.onOpenHealthDetail = onOpenHealthDetail
        self.onCheckForUpdates = onCheckForUpdates
        self.onHealthAction = onHealthAction
        self.onHeroVisibilityChange = onHeroVisibilityChange

        // Respect the user's saved dropdown state when set; on first visit,
        // start already expanded (without an appear animation) if any stricter
        // annoyance list is active (#1150).
        let initialExpanded: Bool
        if UserDefaults.standard.object(forKey: Self.stricterBlockingExpandedKey) != nil {
            initialExpanded = UserDefaults.standard.bool(forKey: Self.stricterBlockingExpandedKey)
        } else {
            initialExpanded = AnnoyanceChoice.basicStricterChoices.contains {
                BasicBundle.annoyance($0).state(in: filterManager.filterLists) != .off
            }
        }
        _showStricterBlocking = State(initialValue: initialExpanded)
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: GroupIdentifier.shared.value) ?? .standard
    }

    private var healthStatus: SafariHealthStatus {
        safariHealth.status(filterManager: filterManager, lastUpdatedDate: lastUpdatedDate)
    }

    private var applyProgress: Double? {
        guard filterManager.isApplyInFlight else { return nil }
        let p = Double(filterManager.progress)
        return p >= 0.02 ? min(1, p) : nil
    }

    private var isBypassPaywallsCleanEnabled: Bool {
        userScriptManager.userScripts.contains {
            userScriptManager.isBypassPaywallsClean($0) && $0.isEnabled
        }
    }

    private var unownedFilters: [FilterList] {
        BasicBundle.unownedFilters(
            in: filterManager.filterLists,
            rememberedIDs: rememberedAlsoOnFilterIDs,
            isBypassPaywallsCleanEnabled: isBypassPaywallsCleanEnabled
        )
    }

    private static func readRememberedAlsoOnFilterIDs() -> Set<UUID> {
        let raw = UserDefaults.standard.stringArray(forKey: rememberedAlsoOnFilterIDsKey) ?? []
        return Set(raw.compactMap(UUID.init(uuidString:)))
    }

    private func saveRememberedAlsoOnFilterIDs(_ ids: Set<UUID>) {
        guard ids != rememberedAlsoOnFilterIDs else { return }
        rememberedAlsoOnFilterIDs = ids
        UserDefaults.standard.set(ids.map(\.uuidString).sorted(), forKey: Self.rememberedAlsoOnFilterIDsKey)
    }

    private func syncRememberedAlsoOnFilterIDs() {
        let activeBuiltInUnownedIDs = Set(
            BasicBundle.unownedActiveFilters(
                in: filterManager.filterLists,
                isBypassPaywallsCleanEnabled: isBypassPaywallsCleanEnabled
            )
            .filter { !$0.isCustom }
            .map(\.id)
        )
        let validBuiltInUnownedIDs = Set(
            BasicBundle.unownedFilters(
                in: filterManager.filterLists,
                rememberedIDs: rememberedAlsoOnFilterIDs,
                isBypassPaywallsCleanEnabled: isBypassPaywallsCleanEnabled
            )
            .filter { !$0.isCustom }
            .map(\.id)
        )
        let next = rememberedAlsoOnFilterIDs
            .intersection(validBuiltInUnownedIDs)
            .union(activeBuiltInUnownedIDs)
        saveRememberedAlsoOnFilterIDs(next)
    }

    private func removeAlsoOnFilter(_ filter: FilterList) {
        Haptics.play(.tap)
        var next = rememberedAlsoOnFilterIDs
        next.remove(filter.id)
        saveRememberedAlsoOnFilterIDs(next)

        if filter.isCustom {
            filterManager.removeCustomFilterList(filter)
            filterManager.flushPendingSave()
            filterManager.scheduleBasicAutoApply()
        } else if filter.isSelected {
            if filterManager.setFilterListSelection(id: filter.id, selected: false) {
                filterManager.flushPendingSave()
                filterManager.scheduleBasicAutoApply()
            }
        }
    }

    private var languageOptions: [RegionalLanguageOption] {
        RegionalLanguageOption.fromForeignFilters(filterManager.filterLists)
    }

    private static func readStoredLanguageCodes() -> Set<String> {
        Set((sharedDefaults.stringArray(forKey: OnboardingView.selectedLanguagesDefaultsKey) ?? [])
            .map(RegionalLanguageOption.canonicalCode))
    }

    private var activeLanguageCodes: Set<String> {
        BasicBundle.activeRegionalLanguageCodes(
            in: filterManager.filterLists,
            storedCodes: storedLanguageCodes
        )
    }

    private var languageSelectionBinding: Binding<Set<String>> {
        Binding(
            get: { activeLanguageCodes },
            set: { newVisible in
                let nextStored = BasicBundle.updatedStoredRegionalLanguageCodes(
                    previousVisible: activeLanguageCodes,
                    newVisible: newVisible,
                    storedCodes: storedLanguageCodes,
                    in: filterManager.filterLists
                )
                applyLanguageSelection(nextStored)
            }
        )
    }

    private var languageSummary: String {
        let codes = activeLanguageCodes
        guard !codes.isEmpty else { return String(localized: "None") }
        let displayLocale = RegionalLanguageOption.displayLocale
        let names = codes
            .map { code -> (sortKey: String, native: String) in
                let display = displayLocale.localizedString(forLanguageCode: code) ?? code
                let native = Locale.nativeLanguageName(for: code) ?? display
                return (display, native)
            }
            .sorted { $0.sortKey.localizedCaseInsensitiveCompare($1.sortKey) == .orderedAscending }
            .map(\.native)
        return ListFormatter.localizedString(byJoining: names)
    }

    var body: some View {
        basicFiltersContainer
            .coordinateSpace(name: "basicFiltersScroll")
            .onPreferenceChange(BasicScrollOffsetKey.self) { offset in
                if #unavailable(iOS 18.0, macOS 15.0) {
                    updateHeroVisibility(offset < 110)
                }
            }
            .infoPresentation(item: $peekBundle) { bundle in
                BasicBundlePeekView(
                    bundle: bundle,
                    filterManager: filterManager,
                    state: bundle.state(in: filterManager.filterLists),
                    onToggle: { turnOn in
                        toggleBundle(bundle, turnOn: turnOn)
                    },
                    onResetToRecommended: {
                        resetBundleToRecommended(bundle)
                    }
                )
                .id(bundle.id)
            }
        .infoPresentation(item: $unownedSheetItem) { _ in
            ScopedBundleListsSheet(
                title: String(localized: "Other"),
                filters: FilterListPresentation.ordered(unownedFilters, order: filterDisplayOrder),
                filterManager: filterManager,
                onMutation: {
                    filterManager.scheduleBasicAutoApply()
                },
                onRemove: { filter in
                    removeAlsoOnFilter(filter)
                }
            )
        }
        #if os(iOS)
        .sheet(isPresented: $showingLanguagesSheet) {
            RegionalLanguageList(
                selectedLanguages: languageSelectionBinding,
                options: languageOptions
            )
        }
        #else
        .infoPresentation(item: languagesPopoverItem) { _ in
            RegionalLanguageList(
                selectedLanguages: languageSelectionBinding,
                options: languageOptions
            )
        }
        #endif
        .onAppear {
            storedLanguageCodes = Self.readStoredLanguageCodes()
            syncRememberedAlsoOnFilterIDs()
        }
        .onChangeCompat(of: filterManager.filterLists) { _, _ in
            syncRememberedAlsoOnFilterIDs()
        }
        .onDisappear { flushPendingLanguageApplyIfNeeded() }
        .onChangeCompat(of: showingLanguagesSheet) { _, isShowing in
            if isShowing { storedLanguageCodes = Self.readStoredLanguageCodes() }
            else { flushPendingLanguageApplyIfNeeded() }
        }
    }

    private func flushPendingLanguageApplyIfNeeded() {
        guard hasPendingLanguageApply else { return }
        hasPendingLanguageApply = false
        filterManager.flushPendingSave()
        filterManager.scheduleBasicAutoApply()
    }

    // MARK: - Native Container

    @ViewBuilder
    private var basicFiltersContainer: some View {
        #if os(iOS)
        List {
            basicFiltersSections
        }
        .unifiedTabListStyle()
        .modifier(BasicFiltersTopMarginCompat())
        .refreshable {
            guard !filterManager.isLoading else { return }
            // Let the pull-to-refresh control dismiss immediately so the
            // Hero's progress ring is the single indicator during refresh.
            Task {
                await filterManager.checkForUpdates(scope: .filters, presentation: .refresh, autoApply: true)
            }
        }
        #else
        CompatibleGroupedForm {
            basicFiltersSections
        }
        #endif
    }

    @ViewBuilder
    private var basicFiltersSections: some View {
        #if os(macOS)
        // Render Hero and Core Trio in a section header on macOS so grouped Form
        // does not wrap them in an outer card box (card-in-a-card).
        Section {
            EmptyView()
        } header: {
            VStack(spacing: 16) {
                heroSection
                    .background(ScrollOffsetTracker())
                    .frame(maxWidth: .infinity)

                if !dynamicTypeSize.isAccessibilitySize {
                    coreTrioSection
                        .formHeaderBleed()
                }
            }
            .textCase(nil)
            .padding(.bottom, 10)
        }
        if dynamicTypeSize.isAccessibilitySize {
            Section {
                stackedCoreRows
            }
        }
        #else
        if dynamicTypeSize.isAccessibilitySize {
            Section {
                heroSection
                    .background(ScrollOffsetTracker())
                    .frame(maxWidth: .infinity)
                    .background(ListRowHeightSync(invalidationKey: heroRowLayoutKey, isVisible: isHeroVisible))
                    .unifiedTabCardSectionRow()
            }

            Section {
                stackedCoreRows
            }
        } else {
            Section {
                VStack(spacing: 16) {
                    heroSection
                        .background(ScrollOffsetTracker())
                        .frame(maxWidth: .infinity)

                    coreTrioSection
                }
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {}
                }
                .background(ListRowHeightSync(invalidationKey: heroRowLayoutKey, isVisible: isHeroVisible))
                .unifiedTabCardSectionRow()
            }
        }
        #endif

        annoyancesSection

        moreSection
    }

    // MARK: - Hero

    private var heroSection: some View {
        ProtectionHero(
            status: healthStatus,
            arcStates: safariHealth.arcStates,
            isWelded: safariHealth.hysteresis.isWelded,
            weldCelebrationCount: safariHealth.weldCelebrationCount,
            applyProgress: applyProgress,
            statusSubtitleOverride: filterManager.showingBasicUpToDateStatus
                ? String(localized: "Filters are up to date.")
                : nil,
            onTapHero: {
                #if os(macOS)
                showingHeroPopover = true
                #else
                onOpenHealthDetail()
                #endif
            },
            onAction: onHealthAction
        )
        #if os(macOS)
        .modalPopover(isPresented: $showingHeroPopover, arrowEdge: .bottom) {
            SafariHealthDetailView(
                filterManager: filterManager,
                safariHealth: safariHealth,
                status: healthStatus,
                lastUpdatedDate: lastUpdatedDate,
                onCheckForUpdates: onCheckForUpdates,
                showsStatusHeader: false
            )
        }
        #endif
        .modifier(HeroScrollVisibilityCompat(onVisibilityChange: updateHeroVisibility))
    }

    private struct HeroRowLayoutKey: Equatable {
        let status: SafariHealthStatus
        let showingUpToDate: Bool
        let dynamicTypeSize: DynamicTypeSize
    }

    private var heroRowLayoutKey: HeroRowLayoutKey {
        HeroRowLayoutKey(
            status: healthStatus,
            showingUpToDate: filterManager.showingBasicUpToDateStatus,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    private func updateHeroVisibility(_ visible: Bool) {
        if isHeroVisible != visible {
            isHeroVisible = visible
        }
        onHeroVisibilityChange(visible)
    }

    // MARK: - Core Protection Trio

    private var coreTrioSection: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                stackedCoreCard
            } else if #available(iOS 16.0, macOS 13.0, *) {
                ViewThatFits(in: .horizontal) {
                    horizontalCoreTrio
                    stackedCoreCard
                }
            } else {
                horizontalCoreTrio
            }
        }
    }

    private var horizontalCoreTrio: some View {
        HStack(spacing: 10) {
            ForEach(CoreProtectionBundle.allCases) { core in
                coreTile(core)
            }
        }
    }

    private func coreTile(_ core: CoreProtectionBundle) -> some View {
        let bundle = BasicBundle.core(core)
        let state = bundle.state(in: filterManager.filterLists)
        let tileShape = RoundedRectangle(cornerRadius: DesignRadius.tile, style: .continuous)

        let label = VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                CoreTileBadge(
                    bundle: core,
                    state: state,
                    size: IconBadge.defaultSize,
                    ringPhase: ringPhase(for: bundle),
                    showsFailedDot: hasFailed(for: bundle)
                )
                Spacer(minLength: 4)
                RowDisclosureChevron()
            }

            VStack(alignment: .leading, spacing: 2) {
                // fixedSize(horizontal: true) lets ViewThatFits fall back to
                // stacked rows whenever a long localized title (Russian,
                // Polish, French) would otherwise truncate on one line.
                Text(core.localizedTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .infoPopoverAnchor(bundle.id, capturesClicks: false)

                Text(state.accessibilityLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(state == .partlyOn ? Color.orange : Color.secondary)
                    .lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tileShape.fill(cardBackground))
        .contentShape(tileShape)

        return Button {
            peekBundle = bundle
        } label: {
            label
        }
        #if os(iOS)
        .buttonStyle(.borderless)
        #else
        .buttonStyle(.plain)
        #endif
        .noFocusRingCompat()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(core.localizedTitle))
        .accessibilityValue(Text(state.accessibilityLabel))
        .accessibilityAddTraits(.isButton)
    }

    private var stackedCoreRows: some View {
        ForEach(CoreProtectionBundle.allCases) { core in
            stackedCoreRow(core)
        }
    }

    private func stackedCoreRow(_ core: CoreProtectionBundle) -> some View {
        let bundle = BasicBundle.core(core)
        let state = bundle.state(in: filterManager.filterLists)

        return Button {
            peekBundle = bundle
        } label: {
            HStack(spacing: 12) {
                CoreTileBadge(
                    bundle: core,
                    state: state,
                    size: IconBadge.defaultSize,
                    ringPhase: ringPhase(for: bundle),
                    showsFailedDot: hasFailed(for: bundle)
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(core.localizedTitle)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .infoPopoverAnchor(bundle.id, capturesClicks: false)
                    Text(core.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                Text(state.accessibilityLabel)
                    .font(.subheadline)
                    .foregroundStyle(state == .partlyOn ? Color.orange : Color.secondary)

                RowDisclosureChevron()
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .insetListRowSeparatorCompat(leading: IconBadge.defaultSize + 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(core.localizedTitle))
        .accessibilityValue(Text(state.accessibilityLabel))
        .accessibilityAddTraits(.isButton)
    }

    private var stackedCoreCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(CoreProtectionBundle.allCases.enumerated()), id: \.element.id) { index, core in
                stackedCoreRow(core)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                if index < CoreProtectionBundle.allCases.count - 1 {
                    Divider().padding(.leading, 16 + IconBadge.defaultSize + 12)
                }
            }
        }
        .background {
            RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
                .fill(cardBackground)
        }
    }

    // MARK: - Annoyances

    private var primaryAnnoyances: [AnnoyanceChoice] { AnnoyanceChoice.basicPrimaryChoices() }
    private var stricterAnnoyances: [AnnoyanceChoice] { AnnoyanceChoice.basicStricterChoices }
    private var activeStricterAnnoyanceCount: Int {
        stricterAnnoyances.filter { BasicBundle.annoyance($0).state(in: filterManager.filterLists) != .off }.count
    }

    private var annoyancesSection: some View {
        Section {
            ForEach(primaryAnnoyances) { annoyanceRow($0) }
            stricterBlockingRow
            if showStricterBlocking { ForEach(stricterAnnoyances) { annoyanceRow($0) } }
        } header: {
            SectionHeaderText("Annoyances")
        } footer: {
            if showStricterBlocking {
                Text("Stricter filters can sometimes break parts of a website.")
            }
        }
    }

    private var stricterBlockingRow: some View {
        let activeCount = activeStricterAnnoyanceCount
        let summaryValue: String = activeCount > 0
            ? String.localizedStringWithFormat(
                NSLocalizedString("%d On", comment: "Count of active stricter blocking toggles"),
                activeCount
            )
            : NSLocalizedString("Off", comment: "Stricter blocking inactive value")

        return Button {
            Haptics.play(.toggle)
            withMotion(.layout) {
                showStricterBlocking.toggle()
            }
            UserDefaults.standard.set(showStricterBlocking, forKey: Self.stricterBlockingExpandedKey)
        } label: {
            HStack(spacing: 12) {
                IconBadge(
                    systemName: "slider.horizontal.3",
                    tint: .accentColor,
                    isOn: activeCount > 0
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text("Stricter Blocking")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("Social, chat, AI, and general")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                Text(summaryValue)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(showStricterBlocking ? 180 : 0))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .insetListRowSeparatorCompat(leading: IconBadge.defaultSize + 12)
    }

    private func annoyanceRow(_ choice: AnnoyanceChoice) -> some View {
        let bundle = BasicBundle.annoyance(choice)
        let state = bundle.state(in: filterManager.filterLists)
        let isOn = state != .off
        let rowSubtitle: String = choice == .general
            ? "\(choice.subtitle) \(NSLocalizedString("Also hides Google AI Overview.", comment: "General annoyance caveat"))"
            : choice.subtitle

        return HStack(spacing: 12) {
            HStack(spacing: 12) {
                IconBadge(
                    systemName: choice.symbolName,
                    tint: choice.tint,
                    isOn: isOn,
                    ringPhase: ringPhase(for: bundle),
                    showsFailedDot: hasFailed(for: bundle)
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(LocalizedStringKey(choice.title))
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .infoPopoverAnchor(bundle.id, capturesClicks: false)
                        if AnnoyanceChoice.recommended.contains(choice) {
                            RecommendedIndicator()
                        }
                        if state == .partlyOn {
                            Text("Custom")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(rowSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                peekBundle = bundle
            }

            Toggle("", isOn: Binding(
                get: { isOn },
                set: { newValue in
                    toggleBundle(bundle, turnOn: newValue)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .fixedSize()
        }
        .padding(.vertical, 2)
        .insetListRowSeparatorCompat(leading: IconBadge.defaultSize + 12)
    }

    // MARK: - More

    private var moreSection: some View {
        Section {
            languagesRow
            if !unownedFilters.isEmpty { alsoOnRow }
        } header: {
            SectionHeaderText("More")
        }
    }

    private func moreDisclosureRow<Title: View>(
        systemName: String,
        isOn: Bool,
        ringPhase: BadgeRingPhase,
        showsFailedDot: Bool,
        subtitle: Text,
        action: @escaping () -> Void,
        @ViewBuilder title: () -> Title
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                IconBadge(
                    systemName: systemName, tint: .accentColor,
                    isOn: isOn, ringPhase: ringPhase, showsFailedDot: showsFailedDot
                )
                VStack(alignment: .leading, spacing: 2) {
                    title()
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    subtitle
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                RowDisclosureChevron()
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .insetListRowSeparatorCompat(leading: IconBadge.defaultSize + 12)
    }

    private var languagesRow: some View {
        let foreignFilters = filterManager.filterLists.filter { !$0.isCustom && $0.category == .foreign }
        let isDirty = BasicBundle.isLanguagesDirty(in: filterManager.filterLists, appliedSelectedIDs: filterManager.appliedSelectedFilterIDs)
        return moreDisclosureRow(
            systemName: "globe",
            isOn: foreignFilters.contains(where: \.isSelected),
            ringPhase: rowRingPhase(for: Set(foreignFilters.map(\.id)), isDirty: isDirty),
            showsFailedDot: filterManager.lastBasicApplyFailed && isDirty,
            subtitle: Text(verbatim: languageSummary),
            action: { showingLanguagesSheet = true }
        ) {
            Text("Languages").infoPopoverAnchor(LanguagesPopoverItem().id, capturesClicks: false)
        }
    }

    private var alsoOnSummary: String {
        let active = unownedFilters.filter(\.isSelected)
        guard !active.isEmpty else { return NSLocalizedString("Off", comment: "Also on inactive value") }
        let customCount = active.filter(\.isCustom).count
        let otherCount = active.count - customCount
        if customCount > 0 && otherCount > 0 {
            return String.localizedStringWithFormat(
                NSLocalizedString("%d custom, %d other", comment: "Also on custom and built-in list count"),
                customCount, otherCount
            )
        }
        if customCount > 0 {
            return customCount == 1
                ? NSLocalizedString("1 custom list", comment: "Also on single custom list")
                : String.localizedStringWithFormat(NSLocalizedString("%d custom lists", comment: "Also on multiple custom lists"), customCount)
        }
        return active.count == 1
            ? NSLocalizedString("1 list", comment: "Also on single list")
            : String.localizedStringWithFormat(NSLocalizedString("%d lists", comment: "Also on active unowned lists count"), active.count)
    }

    private var alsoOnRow: some View {
        let isDirty = BasicBundle.isUnownedDirty(
            in: filterManager.filterLists,
            appliedSelectedIDs: filterManager.appliedSelectedFilterIDs,
            isBypassPaywallsCleanEnabled: isBypassPaywallsCleanEnabled
        )
        return moreDisclosureRow(
            systemName: "square.stack.3d.up.fill",
            isOn: unownedFilters.contains(where: \.isSelected),
            ringPhase: rowRingPhase(for: Set(unownedFilters.map(\.id)), isDirty: isDirty),
            showsFailedDot: filterManager.lastBasicApplyFailed && isDirty,
            subtitle: Text(alsoOnSummary),
            action: { unownedSheetItem = AlsoOnSheetItem() }
        ) {
            Text("Other").infoPopoverAnchor("alsoOn", capturesClicks: false)
        }
    }

    // MARK: - Actions & Derivation

    private func applyBundleChanges(_ changes: [(id: UUID, selected: Bool)]) {
        guard !changes.isEmpty else { return }
        for change in changes {
            filterManager.setFilterListSelection(id: change.id, selected: change.selected)
        }
        filterManager.flushPendingSave()
        filterManager.scheduleBasicAutoApply()
    }

    private func toggleBundle(_ bundle: BasicBundle, turnOn: Bool) {
        applyBundleChanges(toggleMemory.selectionChanges(for: bundle, turnOn: turnOn, in: filterManager.filterLists))
    }

    private func resetBundleToRecommended(_ bundle: BasicBundle) {
        applyBundleChanges(toggleMemory.resetToRecommendedChanges(for: bundle, in: filterManager.filterLists))
    }

    private func applyLanguageSelection(_ languages: Set<String>) {
        let regionalOptionCodes = Set(languageOptions.map(\.code))
        let preservedNonRegional = storedLanguageCodes.filter { !regionalOptionCodes.contains($0) }
        let normalized = Set(languages.map(RegionalLanguageOption.canonicalCode)).union(preservedNonRegional)
        storedLanguageCodes = normalized
        Self.sharedDefaults.set(Array(normalized).sorted(), forKey: OnboardingView.selectedLanguagesDefaultsKey)

        let foreignLists = filterManager.filterLists.filter { !$0.isCustom && $0.category == .foreign }
        let recommendedIDs = BasicBundle.recommendedRegionalFilterIDs(for: normalized, in: foreignLists)
        let updates = foreignLists.compactMap { filter -> (id: UUID, selected: Bool)? in
            let shouldBeSelected = recommendedIDs.contains(filter.id)
            return filter.isSelected != shouldBeSelected ? (id: filter.id, selected: shouldBeSelected) : nil
        }

        if !updates.isEmpty, filterManager.setFilterListSelections(updates) {
            if showingLanguagesSheet {
                // Wait until the picker closes before starting compile/reload
                // work so toggling multiple languages stays instant.
                hasPendingLanguageApply = true
                filterManager.markPendingBasicAutoApply()
            } else {
                filterManager.flushPendingSave()
                filterManager.scheduleBasicAutoApply()
            }
        }
    }

    private func ringPhase(for bundle: BasicBundle) -> BadgeRingPhase {
        let scoped = bundle.scopedFilters(in: filterManager.filterLists)
        let scopedIDs = Set(scoped.map(\.id))
        let isDirty = scoped.contains { $0.isSelected != filterManager.appliedSelectedFilterIDs.contains($0.id) }
        return rowRingPhase(for: scopedIDs, isDirty: isDirty)
    }

    private func rowRingPhase(for filterIDs: Set<UUID>, isDirty: Bool) -> BadgeRingPhase {
        if !filterIDs.isDisjoint(with: filterManager.activeDownloadingFilterIDs) {
            return .applying(progress: nil)
        }
        if filterManager.lastBasicApplyFailed && isDirty {
            return .failed
        }
        return .idle
    }

    private func hasFailed(for bundle: BasicBundle) -> Bool {
        guard filterManager.lastBasicApplyFailed else { return false }
        let ownedIDs = Set(bundle.ownedFilters(in: filterManager.filterLists).map(\.id))
        return !ownedIDs.isDisjoint(with: filterManager.lastBasicApplyFailedFilterIDs)
    }

    // MARK: - Chrome Helpers

    private var cardBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.groupFill
        #endif
    }
}

// MARK: - Peek Popover / Sheet

struct BasicBundlePeekView: View {
    let bundle: BasicBundle
    @ObservedObject var filterManager: AppFilterManager
    let state: BasicBundleState
    let onToggle: (Bool) -> Void
    let onResetToRecommended: () -> Void

    @AppStorage(ListDisplayOrder.filtersKey) private var filterDisplayOrder = Data()
    @State private var showAllLists = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var scopedFilters: [FilterList] {
        FilterListPresentation.ordered(
            bundle.scopedFilters(in: filterManager.filterLists),
            order: filterDisplayOrder
        )
    }

    var body: some View {
        #if os(macOS)
        peekBody
            .padding(16)
            .frame(width: 360)
        #else
        CompatibleNavigationStack {
            iosSheetBody
                .navigationTitle(bundle.localizedTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if #available(iOS 26.0, *) {
                            Button(role: .close) { dismiss() }
                        } else {
                            Button("Done") { dismiss() }
                        }
                    }
                }
        }
        .modifier(BasicBundleSheetDetentsCompat(
            isExpanded: $showAllLists,
            collapsedHeight: state == .partlyOn ? 320 : 272
        ))
        #endif
    }

    #if os(iOS)
    private var iosSheetBody: some View {
        let lists = scopedFilters
        let showsRecommendedBadges = bundle.showsRecommendedBadges(in: lists)
        return List {
            Section {
                Toggle(bundle.toggleTitle, isOn: Binding(
                    get: { state != .off },
                    set: { onToggle($0) }
                ))
                if state == .partlyOn {
                    Button("Reset to Recommended") {
                        Haptics.play(.tap)
                        onResetToRecommended()
                    }
                }
            } footer: {
                Text(bundle.subtitle)
            }

            if !lists.isEmpty {
                Section {
                    Button {
                        withMotion(.layout, reduceMotion: reduceMotion) {
                            showAllLists.toggle()
                        }
                    } label: {
                        HStack {
                            Text("Customize Lists")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(showAllLists ? 90 : 0))
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showAllLists {
                        ForEach(lists) { filter in
                            inlineScopedRow(filter, showsRecommendedBadges: showsRecommendedBadges)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollBounceBasedOnSizeCompat()
    }
    #endif

    #if os(macOS)
    private var peekBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconBadge(
                    systemName: bundle.symbolName,
                    tint: bundle.tint,
                    isOn: state != .off,
                    size: 34
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(bundle.localizedTitle)
                        .font(.headline)
                    Text(state.accessibilityLabel)
                        .font(.caption)
                        .foregroundStyle(state == .partlyOn ? Color.orange : Color.secondary)
                }

                Spacer(minLength: 8)

                SheetDoneButton { dismiss() }
            }

            Text(bundle.subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Deliberate master switch (+ Reset to Recommended when customized)
            VStack(spacing: 0) {
                HStack {
                    Text(bundle.toggleTitle)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 12)
                    Toggle("", isOn: Binding(
                        get: { state != .off },
                        set: { onToggle($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

                if state == .partlyOn {
                    Divider().padding(.leading, 12)
                    Button {
                        Haptics.play(.tap)
                        onResetToRecommended()
                    } label: {
                        HStack {
                            Text("Reset to Recommended")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .noFocusRingCompat()
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )

            if !scopedFilters.isEmpty {
                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        withMotion(.layout, reduceMotion: reduceMotion) {
                            showAllLists.toggle()
                        }
                    } label: {
                        HStack {
                            Text("Customize Lists")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .rotationEffect(.degrees(showAllLists ? 90 : 0))
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .noFocusRingCompat()

                    if showAllLists {
                        inlineScopedLists
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .transition(.opacity)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var inlineScopedLists: some View {
        let lists = scopedFilters
        let showsRecommendedBadges = bundle.showsRecommendedBadges(in: lists)
        let rows = VStack(spacing: 0) {
            ForEach(Array(lists.enumerated()), id: \.element.id) { index, filter in
                inlineScopedRow(filter, showsRecommendedBadges: showsRecommendedBadges)
                if index < lists.count - 1 {
                    Divider()
                }
            }
        }
        if lists.count > 4 {
            ScrollView {
                rows
                    .padding(.trailing, 4)
            }
            .frame(height: 220)
        } else {
            rows
        }
    }
    #endif

    private func inlineScopedRow(_ filter: FilterList, showsRecommendedBadges: Bool) -> some View {
        let note = BasicBundle.concisePeekNote(for: filter)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    RecommendedInlineTitle(
                        title: filter.localizedDisplayName,
                        isRecommended: showsRecommendedBadges && bundle.isRecommendedMember(filter),
                        message: bundle.recommendedIndicatorMessage
                    )
                    if filter.isCustom {
                        Text("Custom")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                if let note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(
                get: { filter.isSelected },
                set: { newValue in
                    if filterManager.setFilterListSelection(id: filter.id, selected: newValue) {
                        filterManager.flushPendingSave()
                        filterManager.scheduleBasicAutoApply()
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            #if os(macOS)
            .controlSize(.small)
            #endif
            .fixedSize()
        }
        #if os(macOS)
        .padding(.vertical, 7)
        #endif
    }
}

// MARK: - Scoped Category / Unowned Lists Sheet

/// Shows ONLY a single category's or unowned group's real filter lists and
/// returns straight to Basic on dismiss without ever flipping global AppMode.
/// Snapshots the presented filter IDs on open so toggling a custom or unowned
/// list off keeps its row visible until the sheet closes.
struct ScopedBundleListsSheet: View {
    let title: String
    @ObservedObject var filterManager: AppFilterManager
    let onMutation: () -> Void
    var onRemove: ((FilterList) -> Void)? = nil

    @State private var capturedFilterIDs: [UUID]
    @State private var pendingDeletion: PendingItemDeletion?
    @Environment(\.dismiss) private var dismiss

    init(
        title: String,
        filters: [FilterList],
        filterManager: AppFilterManager,
        onMutation: @escaping () -> Void,
        onRemove: ((FilterList) -> Void)? = nil
    ) {
        self.title = title
        self.filterManager = filterManager
        self.onMutation = onMutation
        self.onRemove = onRemove
        _capturedFilterIDs = State(initialValue: filters.map(\.id))
    }

    private var liveFilters: [FilterList] {
        let byID = Dictionary(uniqueKeysWithValues: filterManager.filterLists.map { ($0.id, $0) })
        return capturedFilterIDs.compactMap { byID[$0] }
    }

    var body: some View {
        #if os(macOS)
        sheetBody
            .padding(16)
            .frame(width: 360)
            .deleteItemConfirmationAlert($pendingDeletion)
        #else
        CompatibleNavigationStack {
            List {
                ForEach(liveFilters) { filter in
                    scopedRow(filter)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if #available(iOS 26.0, *) {
                        Button(role: .close) { dismiss() }
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
            }
        }
        .modifier(AlsoOnSheetDetentsCompat())
        .deleteItemConfirmationAlert($pendingDeletion)
        #endif
    }

    #if os(macOS)
    private var sheetBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                IconBadge(
                    systemName: "square.stack.3d.up.fill",
                    tint: .accentColor,
                    isOn: liveFilters.contains(where: \.isSelected),
                    size: 34
                )

                Text(title)
                    .font(.headline)

                Spacer(minLength: 8)

                SheetDoneButton { dismiss() }
            }

            Divider()

            let rows = VStack(spacing: 0) {
                ForEach(Array(liveFilters.enumerated()), id: \.element.id) { index, filter in
                    scopedRow(filter)
                    if index < liveFilters.count - 1 {
                        Divider()
                    }
                }
            }
            .padding(.horizontal, 6)

            if liveFilters.count > 5 {
                ScrollView {
                    rows
                        .padding(.trailing, 4)
                }
                .frame(height: 260)
                .padding(.horizontal, -6)
            } else {
                rows
                    .padding(.horizontal, -6)
            }
        }
    }
    #endif

    private func scopedRow(_ filter: FilterList) -> some View {
        let removeLabel = filter.isCustom
            ? NSLocalizedString("Delete Added List", comment: "Delete custom filter list action")
            : NSLocalizedString("Remove", comment: "Remove filter from Also on action")
        let removeIcon = filter.isCustom ? "trash" : "minus.circle"

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(filter.localizedDisplayName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if filter.isCustom {
                        Text("Custom")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                }
                if !filter.localizedDisplayDescription.isEmpty {
                    Text(filter.localizedDisplayDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if let onRemove, !filter.isSelected {
                Button { requestRemoveFilter(filter, action: onRemove) } label: {
                    Image(systemName: removeIcon)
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
                get: { filter.isSelected },
                set: { newValue in
                    if filterManager.setFilterListSelection(id: filter.id, selected: newValue) {
                        filterManager.flushPendingSave()
                        onMutation()
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            #if os(macOS)
            .controlSize(.small)
            #endif
            .fixedSize()
        }
        #if os(macOS)
        .padding(.vertical, 7)
        #endif
        .contextMenu {
            if let onRemove {
                Button(role: .destructive) { requestRemoveFilter(filter, action: onRemove) } label: {
                    Label(removeLabel, systemImage: removeIcon)
                }
            }
        }
    }

    private func requestRemoveFilter(_ filter: FilterList, action: @escaping (FilterList) -> Void) {
        if filter.isCustom {
            pendingDeletion = .filterList(named: filter.name) {
                removeFilter(filter, action: action)
            }
        } else {
            removeFilter(filter, action: action)
        }
    }

    private func removeFilter(_ filter: FilterList, action: (FilterList) -> Void) {
        capturedFilterIDs.removeAll { $0 == filter.id }
        action(filter)
        if liveFilters.isEmpty {
            dismiss()
        }
    }
}

#if os(iOS)
private struct BasicFiltersTopMarginCompat: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.contentMargins(.top, 0, for: .scrollContent)
        } else {
            content
        }
    }
}

private struct AlsoOnSheetDetentsCompat: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}

private struct BasicBundleSheetDetentsCompat: ViewModifier {
    @Binding var isExpanded: Bool
    let collapsedHeight: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.modifier(BasicBundleSheetDetentsModifier(
                isExpanded: $isExpanded,
                collapsedHeight: collapsedHeight
            ))
        } else {
            content
        }
    }
}

@available(iOS 16.0, *)
private struct BasicBundleSheetDetentsModifier: ViewModifier {
    @Binding var isExpanded: Bool
    let collapsedHeight: CGFloat
    @State private var selectedDetent: PresentationDetent
    @State private var allowsDetentGestureExpand = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isExpanded: Binding<Bool>, collapsedHeight: CGFloat) {
        self._isExpanded = isExpanded
        self.collapsedHeight = collapsedHeight
        self._selectedDetent = State(initialValue: isExpanded.wrappedValue ? .medium : .height(collapsedHeight))
    }

    func body(content: Content) -> some View {
        let compact = PresentationDetent.height(collapsedHeight)
        content
            .presentationDetents([compact, .medium, .large], selection: $selectedDetent)
            .presentationDragIndicator(.visible)
            .onAppear {
                selectedDetent = isExpanded ? .medium : compact
                allowsDetentGestureExpand = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { allowsDetentGestureExpand = true }
            }
            .onChangeCompat(of: isExpanded) { _, expanded in
                if expanded, selectedDetent == compact {
                    selectedDetent = .medium
                } else if !expanded, selectedDetent != compact {
                    selectedDetent = compact
                }
            }
            .onChangeCompat(of: collapsedHeight) { _, newHeight in
                if !isExpanded {
                    selectedDetent = .height(newHeight)
                }
            }
            .onChangeCompat(of: selectedDetent) { _, detent in
                if detent == compact, isExpanded {
                    withMotion(.layout, reduceMotion: reduceMotion) { isExpanded = false }
                } else if detent != compact, !isExpanded {
                    guard allowsDetentGestureExpand else {
                        selectedDetent = compact
                        return
                    }
                    withMotion(.layout, reduceMotion: reduceMotion) { isExpanded = true }
                }
            }
    }
}

/// Keeps a SwiftUI `List` cell's `UICollectionView` self-sizing height in sync
/// when its content height changes while scrolled offscreen (for example, when
/// `ProtectionHero` grows from a 1-line "Protected" subtitle to a 2-line
/// "Applying Filters…" subtitle after toggling a switch while scrolled down).
private struct ListRowHeightSync<Key: Equatable>: UIViewRepresentable {
    let invalidationKey: Key
    let isVisible: Bool

    func makeUIView(context: Context) -> ProbeView {
        ProbeView()
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.update(isVisible: isVisible, keyChanged: context.coordinator.record(invalidationKey))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        private var lastKey: Key?

        func record(_ key: Key) -> Bool {
            defer { lastKey = key }
            guard let lastKey else { return false }
            return lastKey != key
        }
    }

    final class ProbeView: UIView {
        private var isVisible = true
        private var needsRelayoutWhenVisible = false
        private var isRelayoutScheduled = false
        private var lastAttemptedContentHeight: CGFloat = -1
        private var lastAttemptedCellHeight: CGFloat = -1

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func update(isVisible: Bool, keyChanged: Bool) {
            self.isVisible = isVisible
            if keyChanged {
                lastAttemptedContentHeight = -1
                lastAttemptedCellHeight = -1
                if !isVisible || window == nil {
                    needsRelayoutWhenVisible = true
                }
            }
            if isVisible && window != nil {
                relayoutCellIfNeeded()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { relayoutCellIfNeeded() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if window != nil { relayoutCellIfNeeded() }
        }

        private func relayoutCellIfNeeded() {
            guard window != nil,
                  let cell = ancestor(of: UICollectionViewCell.self),
                  let collectionView = ancestor(of: UICollectionView.self) else { return }
            let contentHeight = bounds.height, cellHeight = cell.bounds.height
            let hasSizeMismatch = contentHeight > 0 && cellHeight > 0 && abs(contentHeight - cellHeight) > 0.5
            guard needsRelayoutWhenVisible || hasSizeMismatch,
                  isVisible || collectionView.visibleCells.contains(cell) else { return }
            if !needsRelayoutWhenVisible,
               abs(contentHeight - lastAttemptedContentHeight) < 0.5,
               abs(cellHeight - lastAttemptedCellHeight) < 0.5 { return }

            needsRelayoutWhenVisible = false
            lastAttemptedContentHeight = contentHeight
            lastAttemptedCellHeight = cellHeight
            guard !isRelayoutScheduled else { return }
            isRelayoutScheduled = true

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRelayoutScheduled = false
                guard self.window != nil,
                      let cell = self.ancestor(of: UICollectionViewCell.self),
                      let collectionView = self.ancestor(of: UICollectionView.self),
                      self.isVisible || collectionView.visibleCells.contains(cell) else { return }
                UIView.performWithoutAnimation {
                    cell.contentView.invalidateIntrinsicContentSize()
                    cell.invalidateIntrinsicContentSize()
                    if let indexPath = collectionView.indexPath(for: cell),
                       let contextType = type(of: collectionView.collectionViewLayout).invalidationContextClass as? UICollectionViewLayoutInvalidationContext.Type {
                        let context = contextType.init()
                        context.invalidateItems(at: [indexPath])
                        collectionView.collectionViewLayout.invalidateLayout(with: context)
                    }
                    collectionView.performBatchUpdates(nil)
                }
            }
        }

        private func ancestor<T: UIView>(of type: T.Type) -> T? {
            var current: UIView? = superview
            while let view = current {
                if let match = view as? T { return match }
                current = view.superview
            }
            return nil
        }
    }
}
#endif

// MARK: - Scroll Tracking

private struct BasicScrollOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct ScrollOffsetTracker: View {
    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: BasicScrollOffsetKey.self,
                value: -proxy.frame(in: .named("basicFiltersScroll")).minY
            )
        }
    }
}

private struct HeroScrollVisibilityCompat: ViewModifier {
    let onVisibilityChange: (Bool) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onScrollVisibilityChange(threshold: 0.15) { visible in
                onVisibilityChange(visible)
            }
        } else {
            content
        }
    }
}
