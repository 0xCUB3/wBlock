//
//  LogsView.swift
//  wBlock
//
//  Created by Alexander Skula on 5/23/25.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

struct LogsView: View {
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #endif
    private static let availableCategories: [LogCategory] = [
        .system, .filterUpdate, .filterApply, .userScript, .network, .whitelist, .autoUpdate, .startup,
    ]

    @State private var entries: [LogEntry] = []
    @State private var hasLoadedLogs = false
    @State private var selectedLevel: LogLevel? = nil
    @State private var selectedCategory: LogCategory? = nil
    @State private var searchText = ""
    @State private var showSearch = false
    @State private var showingClearConfirmation = false
    @AppStorage(LogTimeZonePreference.storageKey) private var logTimeZoneIdentifier = LogTimeZonePreference.deviceIdentifier
    @AppStorage(LogDisplayPreference.showDateStorageKey) private var showDate = LogDisplayPreference.defaultShowDate
    @AppStorage(LogDisplayPreference.loggingEnabledStorageKey) private var loggingEnabled = LogDisplayPreference.defaultLoggingEnabled
    @AppStorage(LogRetentionPeriod.storageKey) private var retentionPeriodRawValue = LogRetentionPeriod.defaultPeriod.rawValue
    #if os(iOS)
    /// The export is written to a file first and the sheet is keyed on the
    /// URL, so the share never presents before the text exists (#682).
    @State private var exportFile: LogExportFile?
    #endif
    /// Set when presented as a sheet so the navigation bar carries the close
    /// button instead of a second "Logs" header above it.
    private let onDismiss: (() -> Void)?

    init(onDismiss: (() -> Void)? = nil) {
        self.onDismiss = onDismiss
    }

    // Cached filtered entries to avoid repeated filtering on scroll
    @State private var cachedFilteredEntries: [LogEntry] = []
    private var filteredEntries: [LogEntry] { cachedFilteredEntries }

    private func updateFilteredEntries() {
        cachedFilteredEntries = entries.filter { entry in
            if let level = selectedLevel, entry.level != level { return false }
            if let category = selectedCategory, entry.category != category { return false }
            guard !searchText.isEmpty else { return true }
            return entry.message.localizedCaseInsensitiveContains(searchText)
                || entry.category.rawValue.localizedCaseInsensitiveContains(searchText)
                || (entry.metadata?.values.contains { $0.localizedCaseInsensitiveContains(searchText) } ?? false)
        }.reversed()
    }

    var body: some View {
        navigationContainer
        .task {
            await loadLogs()
            updateFilteredEntries()
            hasLoadedLogs = true
        }
        .onChangeCompat(of: entries) { _, _ in updateFilteredEntries() }
        .onChangeCompat(of: selectedLevel) { _, _ in updateFilteredEntries() }
        .onChangeCompat(of: selectedCategory) { _, _ in updateFilteredEntries() }
        .onChangeCompat(of: searchText) { _, _ in updateFilteredEntries() }
        .onChangeCompat(of: retentionPeriodRawValue) { _, _ in
            Task {
                await ConcurrentLogManager.shared.applyRetentionPolicy()
                await loadLogs()
            }
        }
        #if os(iOS)
        .sheet(item: $exportFile) { ShareSheet(items: [$0.url]) }
        #endif
    }

    /// iOS pushes the page onto Settings' stack and only a sheet needs its
    /// own; a second stack inside the pushed page left a blank band under the
    /// bar and kept search from showing (#1099).
    @ViewBuilder
    private var navigationContainer: some View {
        #if os(iOS)
        if onDismiss != nil {
            CompatibleNavigationStack { content }
        } else {
            content
        }
        #else
        CompatibleNavigationStack { content }
        #endif
    }

    /// The same controls on both platforms (#1099): search, a Filter menu
    /// holding level, category and time zone, then Export and Clear. The
    /// count scrolls with the entries instead of sitting under the bar.
    @ViewBuilder
    private var logsBody: some View {
        #if os(macOS)
        ScrollView {
            if !filteredEntries.isEmpty {
                let firstID = filteredEntries.first?.id
                VStack(alignment: .leading, spacing: 8) {
                    statsLabel
                        .padding(.horizontal, 4)

                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filteredEntries) { entry in
                            if entry.id != firstID {
                                Divider()
                                    .padding(.horizontal, 12)
                            }
                            LogEntryRow(entry: entry, showDate: showDate, timeZoneIdentifier: logTimeZoneIdentifier)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                    }
                    .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if !hasLoadedLogs {
                ProgressView()
            } else if filteredEntries.isEmpty {
                emptyStateView
            }
        }
        #else
        // One List throughout: swapping in an empty state while the entries
        // loaded showed "No logs found" on every push, then the list.
        List {
            if !filteredEntries.isEmpty {
                statsLabel
                    .listRowInsets(rowInsets(vertical: 6))
                    .hiddenListRowSeparatorCompat()
            }
            ForEach(filteredEntries) { entry in
                LogEntryRow(entry: entry, showDate: showDate, timeZoneIdentifier: logTimeZoneIdentifier)
                    .listRowInsets(rowInsets(vertical: 8))
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .overlay {
            if !hasLoadedLogs {
                ProgressView()
            } else if filteredEntries.isEmpty {
                emptyStateView
            }
        }
        #endif
    }

    private var content: some View {
        logsBody
        #if os(iOS)
        .navigationTitle("Logs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // A conditional ToolbarItem needs iOS 16; a conditional view inside one doesn't.
            ToolbarItem(placement: .cancellationAction) {
                if let onDismiss {
                    SheetDoneButton(action: onDismiss)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                filterMenu
                Button {
                    Task {
                        let text = await ConcurrentLogManager.shared.exportAsText(
                            entries: Array(filteredEntries.reversed())
                        )
                        exportFile = LogExportFile.write(text)
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(hasLoadedLogs && entries.isEmpty)

                clearButton
                    .disabled(hasLoadedLogs && entries.isEmpty)

                optionsMenu
            }
        }
        .searchable(text: $searchText, prompt: "Search logs")
        .searchKeepsBarCompat()
        #else
        .modifier(MacPushedActionsToolbar {
            filterMenu

            Button {
                exportLogsToFile()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .help("Export")
            .disabled(entries.isEmpty)

            clearButton
                .help("Clear")
                .disabled(entries.isEmpty)

            optionsMenu
        })
        // The toolbar field the other pages use; .searchable drew nothing
        // on a pushed Mac page (#999).
        .toolbarSearch(text: $searchText, focusRequest: $showSearch, prompt: "Search logs")
        #endif
    }

    #if os(iOS)
    private func rowInsets(vertical: CGFloat) -> EdgeInsets {
        EdgeInsets(top: vertical, leading: 16, bottom: vertical, trailing: 16)
    }
    #endif

    /// The plain toolbar icon, filled with the accent color while a filter
    /// is on (#1107).
    @ViewBuilder
    private var filterMenu: some View {
        #if os(iOS)
        if selectedLevel == nil && selectedCategory == nil {
            filterMenuButton
        } else if #available(iOS 16.0, *) {
            // A toolbar draws a menu's button style only as a button menu.
            filterMenuButton.menuStyle(.button).glassButtonStyleCompat(prominent: true)
        } else {
            filterMenuButton
        }
        #else
        // AppKit toolbars ignore a prominent style, so the Mac fills the icon
        // blue instead, as Mail does (#1109).
        filterMenuButton
        #endif
    }

    private var isFiltering: Bool { selectedLevel != nil || selectedCategory != nil }

    private var filterMenuButton: some View {
        Menu {
            // Inline sections with checkmarks, as iOS draws them, on both.
            Group {
                levelFilterPicker
                categoryFilterPicker
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            #if os(macOS)
            // Omit explicit foregroundStyle when unfiltered so AppKit dims the
            // template icon automatically when the window is inactive (#1192).
            if isFiltering {
                Label("Filter Logs", systemImage: "line.3.horizontal.decrease.circle.fill")
                    .foregroundStyle(appearsActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            } else {
                Label("Filter Logs", systemImage: "line.3.horizontal.decrease")
            }
            #else
            Label("Filter Logs", systemImage: "line.3.horizontal.decrease")
            #endif
        }
        .help("Filter Logs")
    }

    private var optionsMenu: some View {
        Menu {
            Toggle("Enable Logging", isOn: $loggingEnabled)
            Divider()
            Toggle("Show Date", isOn: $showDate)
            timeZoneToggle
            Picker("Delete Entries After", selection: retentionBinding) {
                ForEach(LogRetentionPeriod.allCases) { period in
                    Text(period.localizedName).tag(period)
                }
            }
        } label: {
            #if os(macOS)
            Label("Log Options", systemImage: "ellipsis")
            #else
            Label("Log Options", systemImage: "ellipsis.circle")
            #endif
        }
        #if os(macOS)
        .menuIndicator(.hidden)
        #endif
        .help("Log Options")
    }

    private var retentionBinding: Binding<LogRetentionPeriod> {
        Binding(
            get: { LogRetentionPeriod(rawValue: retentionPeriodRawValue) ?? .defaultPeriod },
            set: { retentionPeriodRawValue = $0.rawValue }
        )
    }

    private var clearButton: some View {
        Button { showingClearConfirmation = true } label: {
            Label("Clear", systemImage: "trash")
        }
        .accessibilityLabel("Clear")
        .modifier(AnchoredConfirmation(
            isPresented: $showingClearConfirmation,
            title: Text("Clear Logs?"),
            message: Text("This deletes every log entry."),
            confirmLabel: Text("Clear")
        ) {
            Task {
                await ConcurrentLogManager.shared.clearLogs()
                await loadLogs()
            }
        })
    }

    /// Lives with the logs it formats rather than in Settings (#999).
    private var timeZoneToggle: some View {
        Toggle("Sync Timestamps with Device Time Zone", isOn: Binding(
            get: { logTimeZoneIdentifier.isEmpty },
            set: { newValue in
                if newValue {
                    logTimeZoneIdentifier = LogTimeZonePreference.deviceIdentifier
                } else if logTimeZoneIdentifier.isEmpty {
                    logTimeZoneIdentifier = TimeZone.current.identifier
                }
                LogDateFormatters.configureIfNeeded()
            }
        ))
    }

    private var levelFilterPicker: some View {
        Picker("All Levels", selection: $selectedLevel) {
            Text("All Levels").tag(nil as LogLevel?)
            ForEach(LogLevel.allCases, id: \.self) { level in
                Text(level.localizedName)
                    .tag(level as LogLevel?)
            }
        }
    }

    private var categoryFilterPicker: some View {
        Picker("All Categories", selection: $selectedCategory) {
            Text("All Categories").tag(nil as LogCategory?)
            ForEach(Self.availableCategories, id: \.self) { category in
                Text(category.localizedName)
                    .tag(category as LogCategory?)
            }
        }
    }

    private var statsLabel: some View {
        Text(
            LocalizedStrings.format(
                "%d entries",
                comment: "Log entry count label",
                filteredEntries.count
            )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var emptyStateView: some View {
        let loggingOff = entries.isEmpty && !loggingEnabled
        return VStack(spacing: 12) {
            Image(systemName: loggingOff ? "doc.text" : (entries.isEmpty ? "doc.text.magnifyingglass" : "magnifyingglass"))
                .scaledSystemFont(size: 44, relativeTo: .largeTitle)
                .foregroundStyle(.secondary.opacity(0.6))
            Text(loggingOff ? "Logging is Off" : (entries.isEmpty ? "No logs found" : "No Matching Logs"))
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(loggingOff
                 ? "Turn on Enable Logging in Log Options to record activity."
                 : (entries.isEmpty
                    ? "Logs will appear here as the app runs"
                    : "Try a different filter or search term."))
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadLogs() async {
        await ConcurrentLogManager.shared.ingestSharedAutoUpdateLog()
        await ConcurrentLogManager.shared.ingestSharedWebExtensionLog()
        entries = await ConcurrentLogManager.shared.getEntries()
    }

    #if os(macOS)
    private func exportLogsToFile() {
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.plainText]
        savePanel.nameFieldStringValue = "wBlock_logs_\(Date().formatted(date: .numeric, time: .omitted).replacingOccurrences(of: "/", with: "-")).txt"
        savePanel.canCreateDirectories = true

        savePanel.begin { response in
            guard response == .OK, let url = savePanel.url else { return }

            Task {
                let logsText = await ConcurrentLogManager.shared.exportAsText(
                    entries: Array(filteredEntries.reversed())
                )
                do {
                    try url.withSecurityScopedAccess { accessibleURL in
                        try logsText.write(to: accessibleURL, atomically: true, encoding: .utf8)
                    }
                } catch {
                    await ConcurrentLogManager.shared.error(.system, LocalizedStrings.text("Failed to export logs"), error: error)
                }
            }
        }
    }
    #endif
}

struct LogEntryRow: View {
    let entry: LogEntry
    var showDate: Bool = LogDisplayPreference.defaultShowDate
    var timeZoneIdentifier: String = LogTimeZonePreference.deviceIdentifier

    private var formattedTimestamp: String {
        _ = timeZoneIdentifier
        let formatter = showDate ? LogDateFormatters.dateTimeFormatter : LogDateFormatters.timeFormatter
        return formatter.string(from: entry.timestamp)
    }

    private var levelColor: Color {
        switch entry.level {
        case .trace: .gray
        case .debug: .purple
        case .info: .blue
        case .warning: .orange
        case .error: .red
        }
    }

    private var levelSymbol: String {
        switch entry.level {
        case .trace: "magnifyingglass.circle.fill"
        case .debug: "ant.circle.fill"
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    @State private var isExpanded = false

    /// Only metadata expands. A long message alone used to get an arrow that
    /// opened nothing, so it now shows in full instead (#999).
    private var hasDetails: Bool {
        !(entry.metadata?.isEmpty ?? true)
    }

    /// iOS uses the system disclosure row, so List animates the expansion itself.
    /// On macOS a DisclosureGroup put the chevron at the window edge with a wide
    /// gap before the level icon (#999), so the row draws its own trailing chevron.
    var body: some View {
        #if os(iOS)
        if hasDetails {
            DisclosureGroup(isExpanded: $isExpanded) {
                detailContent
            } label: {
                summaryContent
            }
        } else {
            summaryContent
        }
        #else
        VStack(alignment: .leading, spacing: 6) {
            if hasDetails {
                Button {
                    withMotion(.fade) { isExpanded.toggle() }
                } label: {
                    summaryContent.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if isExpanded { detailContent }
            } else {
                summaryContent
            }
        }
        // List may propose the cached collapsed height while this row expands.
        .fixedSize(horizontal: false, vertical: true)
        #endif
    }

    private var summaryContent: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(spacing: 2) {
                Image(systemName: levelSymbol)
                    .font(.body)
                    .foregroundStyle(levelColor)
                    .accessibilityLabel(entry.level.localizedName)

                if entry.count > 1 {
                    Text(String.localizedStringWithFormat(
                        NSLocalizedString("×%d", comment: "Collapsed duplicate log entry count"),
                        entry.count
                    ))
                    .scaledSystemFont(size: 9, relativeTo: .caption2)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(formattedTimestamp)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)

                    Text(entry.category.localizedName)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }

                Text(entry.message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(hasDetails && !isExpanded ? 2 : nil)
            }
            #if os(macOS)
            if hasDetails {
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    // Centered on the summary, as iOS draws its disclosure chevron (#1109).
                    .frame(maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
            #endif
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let metadata = entry.metadata, !metadata.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(metadata.keys.sorted(), id: \.self) { key in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(key)
                                .foregroundStyle(.secondary)
                                .frame(width: 96, alignment: .leading)
                            Text(metadata[key] ?? "")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .font(.caption)
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(.leading, 34)
        .padding(.vertical, 4)
    }

}

#if os(iOS)
struct LogExportFile: Identifiable {
    let url: URL
    var id: String { url.path }

    static func write(_ text: String) -> LogExportFile? {
        let stamp = Date().formatted(date: .numeric, time: .omitted).replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wBlock_logs_\(stamp).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return LogExportFile(url: url)
        } catch {
            Task { await ConcurrentLogManager.shared.error(.system, LocalizedStrings.text("Failed to export logs"), error: error) }
            return nil
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
