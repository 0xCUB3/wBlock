import SwiftUI
import wBlockCoreService

/// Manages user-defined regex URL redirects backed by Safari DNR `regexSubstitution` (#1176, #1191).
struct RegexRedirectsView: View {
    private enum SyncStatus: Equatable {
        case idle
        case syncing
        case synced
        case paused
        case failed
    }

    @ObservedObject var filterManager: AppFilterManager
    @State private var rules: [RegexRedirectPreference.Rule] = RegexRedirectPreference.rules()
    @State private var searchText = ""
    @State private var showingAddSheet = false
    @State private var editingRule: RegexRedirectPreference.Rule?
    @State private var undoStack: [[RegexRedirectPreference.Rule]] = []
    @State private var redoStack: [[RegexRedirectPreference.Rule]] = []
    @State private var syncStatus: SyncStatus = .idle

    private var filteredRules: [RegexRedirectPreference.Rule] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rules }
        return rules.filter {
            $0.pattern.localizedCaseInsensitiveContains(query)
                || $0.replacement.localizedCaseInsensitiveContains(query)
                || ($0.excludePattern?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    var body: some View {
        SettingsPage {
            if filterManager.hasUnappliedChanges || !rules.isEmpty || syncStatus != .idle {
                applySection
            }
            if !filteredRules.isEmpty {
                Section {
                    ForEach(filteredRules) { rule in
                        ruleRow(rule)
                    }
                } header: {
                    Text("Redirects")
                } footer: {
                    Text("Redirects apply automatically in Safari using regular expressions and capture groups ($1, $2, …). Requires Safari 17 or later.")
                }
            } else if rules.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.triangle.turn.up.right.circle")
                            .scaledSystemFont(size: 44, relativeTo: .largeTitle)
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("No Regex Redirects")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text("Redirect matching URLs automatically using regular expressions or built-in presets.")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            showingAddSheet = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus")
                                Text("Add Redirect")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                }
            } else {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "magnifyingglass")
                            .scaledSystemFont(size: 36, relativeTo: .largeTitle)
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("No Matching Redirects")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text("Try a different search.")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                }
            }
        }
        .pageTitle("Regex Redirects")
        .modifier(SitePageToolbar(
            canUndo: !undoStack.isEmpty,
            canRedo: !redoStack.isEmpty,
            undo: undo,
            redo: redo,
            searchText: $searchText
        ) {
            Button {
                showingAddSheet = true
            } label: {
                Label("Add Redirect", systemImage: "plus")
            }
            .labelStyle(.iconOnly)
            .help("Add Redirect")
        })
        .sheet(isPresented: $showingAddSheet) {
            AddRegexRedirectSheet(existingRules: rules) { added in
                guard !added.isEmpty else { return }
                Haptics.play(.success)
                commit(rules + added)
            }
        }
        .sheet(item: $editingRule) { rule in
            RegexRedirectRuleEditorSheet(rule: rule) { updated in
                var next = rules
                if let idx = next.firstIndex(where: { $0.id == updated.id }) {
                    next[idx] = updated
                    commit(next)
                }
            }
        }
        .onAppear {
            reloadRulesIfChanged()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .regexRedirectRulesDidChange)
                .filter { ($0.object as? String).map { $0 == GroupIdentifier.shared.value } ?? true }
                .receive(on: RunLoop.main)
        ) { _ in
            reloadRulesIfChanged()
        }
    }

    private func reloadRulesIfChanged() {
        let latest = RegexRedirectPreference.rules()
        guard latest != rules else { return }
        rules = latest
        undoStack = []
        redoStack = []
    }

    private func ruleRow(_ rule: RegexRedirectPreference.Rule) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: rule.pattern)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(verbatim: rule.replacement)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let exclude = rule.normalizedExcludePattern {
                    HStack(spacing: 4) {
                        Image(systemName: "nosign")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text(verbatim: exclude)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Button {
                    editingRule = rule
                } label: {
                    Image(systemName: "pencil.circle.fill")
                        .foregroundStyle(.secondary)
                        .scaledSystemFont(size: 18)
                        .frame(minWidth: 28, minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .noFocusRingCompat()
                .accessibilityLabel("Edit")

                Button {
                    commit(rules.filter { $0.id != rule.id })
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .scaledSystemFont(size: 18)
                        .frame(minWidth: 28, minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .noFocusRingCompat()
                .accessibilityLabel("Delete")
            }

            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { enabled in
                    var next = rules
                    if let idx = next.firstIndex(where: { $0.id == rule.id }) {
                        next[idx].isEnabled = enabled
                        commit(next)
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .fixedSize()
        }
    }

    private func commit(_ next: [RegexRedirectPreference.Rule]) {
        guard next != rules else { return }
        undoStack.append(rules)
        redoStack = []
        apply(next)
    }

    private func undo() {
        guard let previous = undoStack.popLast() else { return }
        Haptics.play(.toggle)
        redoStack.append(rules)
        apply(previous)
    }

    private func redo() {
        guard let next = redoStack.popLast() else { return }
        Haptics.play(.toggle)
        undoStack.append(rules)
        apply(next)
    }

    private var applySection: some View {
        Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    if filterManager.hasUnappliedChanges {
                        Text("Unapplied Changes")
                            .font(.subheadline.weight(.medium))
                        Text("Apply pending filter and redirect changes to Safari.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        switch syncStatus {
                        case .syncing:
                            Text("Applying to Safari…")
                                .font(.subheadline.weight(.medium))
                        case .synced:
                            Label("Applied to Safari", systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.green)
                        case .paused:
                            Text("Filtering is paused")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.orange)
                            Text("Resume filtering to apply redirect rules in Safari.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        case .failed:
                            Text("Could not save redirect rules")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.red)
                        case .idle:
                            Text("Safari Redirects")
                                .font(.subheadline.weight(.medium))
                            Text("Changes apply automatically, or apply now to force a rebuild.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: 8)

                if filterManager.hasUnappliedChanges {
                    Button("Apply Changes") {
                        Haptics.play(.toggle)
                        filterManager.checkAndEnableFilters(forceReload: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(filterManager.isLoading || filterManager.showingApplyProgressSheet)
                } else {
                    Button {
                        Haptics.play(.toggle)
                        Task { await refreshRedirectsNow() }
                    } label: {
                        if syncStatus == .syncing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Apply Now")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(syncStatus == .syncing || filterManager.isLoading)
                }
            }
        }
    }

    private func apply(_ next: [RegexRedirectPreference.Rule]) {
        rules = next
        RegexRedirectPreference.setRules(next)
        Task { await refreshRedirectsNow() }
    }

    private func refreshRedirectsNow() async {
        if BlockingPauseStore.isPaused(.filters) {
            syncStatus = .paused
            return
        }
        syncStatus = .syncing
        let saved = await filterManager.refreshDNRRules()
        if BlockingPauseStore.isPaused(.filters) {
            syncStatus = .paused
        } else {
            syncStatus = saved ? .synced : .failed
        }
    }
}

private struct AddRegexRedirectSheet: View {
    enum Mode: String, AddContentMode {
        case custom
        case searchEngine
        case presets

        var id: String { rawValue }

        var localizedTitle: LocalizedStringKey {
            switch self {
            case .custom: return "Custom"
            case .searchEngine: return "Search Engine"
            case .presets: return "Presets"
            }
        }

        var systemImage: String {
            switch self {
            case .custom: return "slider.horizontal.3"
            case .searchEngine: return "magnifyingglass"
            case .presets: return "sparkles"
            }
        }
    }

    let existingRules: [RegexRedirectPreference.Rule]
    let onAdd: ([RegexRedirectPreference.Rule]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .custom
    @State private var patternInput = ""
    @State private var replacementInput = ""
    @State private var excludePatternInput = ""
    @State private var isDocumentOnly = true
    @State private var selectedSearchEngine: RegexRedirectPreference.SafariSearchEngine = .google
    @State private var searchURLInput = ""
    @State private var selectedPresetIDs: Set<String> = []

    private var customValidationError: String? {
        let trimmedPattern = patternInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReplacement = replacementInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExclude = excludePatternInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPattern.isEmpty && trimmedReplacement.isEmpty && trimmedExclude.isEmpty { return nil }
        return RegexRedirectPreference.validationError(
            pattern: trimmedPattern,
            replacement: trimmedReplacement,
            excludePattern: trimmedExclude
        )
    }

    private var canSubmitCustom: Bool {
        RegexRedirectPreference.validationError(
            pattern: patternInput,
            replacement: replacementInput,
            excludePattern: excludePatternInput
        ) == nil
    }

    private var searchEngineCandidateRule: RegexRedirectPreference.Rule? {
        RegexRedirectPreference.makeSearchEngineRule(
            engine: selectedSearchEngine,
            destinationTemplate: searchURLInput
        )
    }

    private var isDuplicateSearchEngineRule: Bool {
        guard let candidate = searchEngineCandidateRule else { return false }
        return existingRules.contains { $0.matchesDefinition(of: candidate) }
    }

    private var searchEngineValidationError: String? {
        let trimmed = searchURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        if let error = RegexRedirectPreference.searchEngineValidationError(
            engine: selectedSearchEngine,
            destinationTemplate: trimmed
        ) {
            return error
        }
        if isDuplicateSearchEngineRule {
            return "This search engine redirect is already added."
        }
        return nil
    }

    private var canSubmitSearchEngine: Bool {
        searchEngineCandidateRule != nil && !isDuplicateSearchEngineRule
    }

    private var isSubmitDisabled: Bool {
        switch mode {
        case .custom: return !canSubmitCustom
        case .searchEngine: return !canSubmitSearchEngine
        case .presets: return selectedPresetIDs.isEmpty
        }
    }

    var body: some View {
        AddContentSheet(
            title: "Add Redirect",
            mode: $mode,
            isLoading: false,
            submitTitle: "Add",
            isSubmitDisabled: isSubmitDisabled,
            onDismiss: { dismiss() },
            onSubmit: submit
        ) { activeMode in
            switch activeMode {
            case .custom:
                customForm
            case .searchEngine:
                searchEngineForm
            case .presets:
                presetsForm
            }
        }
    }

    @ViewBuilder
    private var customForm: some View {
        Section {
            TextField(
                "Match pattern",
                text: $patternInput,
                prompt: Text("Match pattern")
            )
            .labelsHidden()
            .font(.system(.body, design: .monospaced))
            .siteEntryField()

            TextField(
                "Redirect to",
                text: $replacementInput,
                prompt: Text("Redirect to")
            )
            .labelsHidden()
            .font(.system(.body, design: .monospaced))
            .siteEntryField()

            TextField(
                "Exclude pattern",
                text: $excludePatternInput,
                prompt: Text("Exclude pattern (optional)")
            )
            .labelsHidden()
            .font(.system(.body, design: .monospaced))
            .siteEntryField()
            .onSubmit {
                if canSubmitCustom { submit() }
            }
        } header: {
            Text("Pattern")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                AddContentNote(
                    text: "Use a regular expression (with or without /…/) and $1, $2, … for capture groups. Add an exclude pattern to skip URLs and avoid loops.",
                    error: customValidationError
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Example")
                        .fontWeight(.medium)
                    (Text("Match: ") + Text(verbatim: "^https?://(?:www\\.)?reddit\\.com/(.*)$").font(.system(.caption, design: .monospaced)))
                    (Text("Redirect: ") + Text(verbatim: "https://old.reddit.com/$1").font(.system(.caption, design: .monospaced)))
                }
                #if os(macOS)
                .font(.caption)
                #else
                .font(.footnote)
                #endif
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }
        }

        Section {
            Toggle(isOn: $isDocumentOnly) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pages only")
                    Text("Applies only when navigating to a page, not to images or subresources.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("Requires Safari 17 or later.")
        }
    }

    @ViewBuilder
    private var searchEngineForm: some View {
        Section {
            Picker(selection: $selectedSearchEngine) {
                ForEach(RegexRedirectPreference.SafariSearchEngine.allCases) { engine in
                    Text(engine.displayName).tag(engine)
                }
            } label: {
                Text("Safari default")
            }
            .pickerStyle(.menu)

            TextField(
                "Search URL",
                text: $searchURLInput,
                prompt: Text("https://searx.example/search?q=%s")
            )
            .labelsHidden()
            .font(.system(.body, design: .monospaced))
            .siteEntryField()
            .onSubmit {
                if canSubmitSearchEngine { submit() }
            }
        } header: {
            Text("Safari Address Bar")
        } footer: {
            AddContentNote(
                text: "Redirects Safari address-bar searches before they reach the default engine while still letting you visit the site directly. Use %s for the query, and turn off Search Engine Suggestions in Safari settings to stop typed queries from reaching the default engine.",
                error: searchEngineValidationError
            )
        }

        Section {
            ForEach(RegexRedirectPreference.searchEngineTemplates) { template in
                let isSelected = searchURLInput.trimmingCharacters(in: .whitespacesAndNewlines) == template.urlTemplate
                Button {
                    Haptics.play(.toggle)
                    searchURLInput = template.urlTemplate
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(template.title)
                                .font(.body)
                                .foregroundStyle(.primary)
                            Text(verbatim: template.urlTemplate)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text("Quick Fill")
        } footer: {
            Text("Pick an engine to fill the URL, or enter your own instance such as SearXNG.")
        }
    }

    @ViewBuilder
    private var presetsForm: some View {
        Section {
            ForEach(RegexRedirectPreference.presets) { preset in
                presetRow(preset)
            }
        } header: {
            Text("Built-in Presets")
        } footer: {
            Text("Select one or more presets to add. You can edit or disable them afterward.")
        }
    }

    private func presetRow(_ preset: RegexRedirectPreference.Preset) -> some View {
        let isAlreadyAdded = existingRules.contains { $0.matchesDefinition(of: preset.rule) }
        let isSelected = selectedPresetIDs.contains(preset.id)
        return SelectableRow(
            title: Text(preset.title),
            subtitle: preset.subtitle,
            isSelected: isAlreadyAdded || isSelected
        ) {
            guard !isAlreadyAdded else { return }
            Haptics.play(.toggle)
            if isSelected {
                selectedPresetIDs.remove(preset.id)
            } else {
                selectedPresetIDs.insert(preset.id)
            }
        }
        .tint(isAlreadyAdded ? .green : .accentColor)
        .disabled(isAlreadyAdded)
        .opacity(isAlreadyAdded ? 0.65 : 1)
    }

    private func submit() {
        switch mode {
        case .custom:
            guard canSubmitCustom else { return }
            let newRule = RegexRedirectPreference.Rule(
                pattern: patternInput.trimmingCharacters(in: .whitespacesAndNewlines),
                replacement: replacementInput.trimmingCharacters(in: .whitespacesAndNewlines),
                excludePattern: excludePatternInput,
                isEnabled: true,
                isDocumentOnly: isDocumentOnly
            )
            onAdd([newRule])
            dismiss()
        case .searchEngine:
            guard canSubmitSearchEngine, let newRule = searchEngineCandidateRule else { return }
            onAdd([newRule])
            dismiss()
        case .presets:
            let added = RegexRedirectPreference.presets.compactMap { preset -> RegexRedirectPreference.Rule? in
                guard selectedPresetIDs.contains(preset.id),
                      !existingRules.contains(where: { $0.matchesDefinition(of: preset.rule) })
                else { return nil }
                var rule = preset.rule
                rule.id = UUID()
                return rule
            }
            guard !added.isEmpty else { return }
            onAdd(added)
            dismiss()
        }
    }
}

private struct RegexRedirectRuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pattern: String
    @State private var replacement: String
    @State private var excludePattern: String
    @State private var isDocumentOnly: Bool
    private let original: RegexRedirectPreference.Rule
    private let onSave: (RegexRedirectPreference.Rule) -> Void

    init(rule: RegexRedirectPreference.Rule, onSave: @escaping (RegexRedirectPreference.Rule) -> Void) {
        self.original = rule
        self.onSave = onSave
        _pattern = State(initialValue: rule.pattern)
        _replacement = State(initialValue: rule.replacement)
        _excludePattern = State(initialValue: rule.excludePattern ?? "")
        _isDocumentOnly = State(initialValue: rule.isDocumentOnly)
    }

    private var error: String? {
        RegexRedirectPreference.validationError(
            pattern: pattern,
            replacement: replacement,
            excludePattern: excludePattern
        )
    }

    var body: some View {
        FormActionSheet(
            title: "Edit Redirect",
            submitTitle: "Save",
            isSubmitDisabled: error != nil,
            onCancel: { dismiss() },
            onSubmit: {
                var updated = original
                updated.pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                let trimmedExclude = excludePattern.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.excludePattern = trimmedExclude.isEmpty ? nil : trimmedExclude
                updated.isDocumentOnly = isDocumentOnly
                onSave(updated)
                dismiss()
            }
        ) {
            SettingsPage {
                SettingsGroup(header: "Redirect Rule") {
                    TextField(
                        "Match pattern",
                        text: $pattern,
                        prompt: Text("Match pattern")
                    )
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .siteEntryField()
                    TextField(
                        "Redirect to",
                        text: $replacement,
                        prompt: Text("Redirect to")
                    )
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .siteEntryField()
                    TextField(
                        "Exclude pattern",
                        text: $excludePattern,
                        prompt: Text("Exclude pattern (optional)")
                    )
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .siteEntryField()
                    Toggle("Pages only", isOn: $isDocumentOnly)
                        .settingsSwitch()
                    if let error {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 320)
        #endif
    }
}
