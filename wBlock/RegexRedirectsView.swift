import SwiftUI
import wBlockCoreService

private extension View {
    func redirectWarning<Value>(_ pending: Binding<Value?>, confirm: @escaping (Value) -> Void) -> some View {
        alert("Same Match Pattern", isPresented: Binding(isPresented: pending), presenting: pending.wrappedValue) { value in
            Button("Cancel", role: .cancel) {}
            Button("Continue") { confirm(value) }
        } message: { _ in
            Text("These redirects use the same match pattern. Only one can redirect a matching URL.")
        }
    }
}

private func monospacedRedirectField(
    _ title: LocalizedStringKey, text: Binding<String>, prompt: LocalizedStringKey
) -> some View {
    TextField(title, text: text, prompt: Text(prompt))
        .labelsHidden()
        .font(.system(.body, design: .monospaced))
        .siteEntryField()
}

private func redirectPriorityRow(
    text: Binding<String>,
    defaultPriority: Int,
    onSubmit: @escaping () -> Void = {}
) -> some View {
    HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
            Text("Priority")
            Text("Higher numbers run first (1–999).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        Spacer(minLength: 8)
        TextField("Priority", text: text, prompt: Text(verbatim: "\(defaultPriority)"))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .font(.system(.body, design: .monospaced))
            .disableAutocorrection(true)
            #if os(iOS)
            .textFieldStyle(.plain)
            .keyboardType(.numberPad)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            #else
            .textFieldStyle(.roundedBorder)
            #endif
            .frame(width: 72)
            .onSubmit(onSubmit)
    }
}

private extension RegexRedirectPreference.KeywordPosition {
    var localizedTitle: LocalizedStringKey {
        switch self {
        case .prefix: return "Prefix"
        case .suffix: return "Suffix"
        case .both: return "Both"
        }
    }
}

/// Manages user-defined regex URL redirects backed by Safari DNR `regexSubstitution` (#1176, #1191).
struct RegexRedirectsView: View {
    private enum SyncStatus: Equatable {
        case idle
        case syncing
        case saved
        case failed
    }

    @ObservedObject var filterManager: AppFilterManager
    @State private var rules: [RegexRedirectPreference.Rule] = RegexRedirectPreference.rules()
    @State private var searchText = ""
    @State private var showingAddSheet = false
    @State private var pendingEnable: UUID?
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
            applySection
            let visibleRules = filteredRules
            Section {
                if !visibleRules.isEmpty {
                    ForEach(visibleRules) { rule in
                        ruleRow(rule)
                    }
                } else if rules.isEmpty {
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
                } else {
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
            } header: {
                if !filterManager.hasUnappliedChanges && !filterManager.pausedComponents.contains(.filters),
                   syncStatus == .syncing || syncStatus == .saved {
                    HStack {
                        Spacer()
                        if syncStatus == .syncing {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Applying to Safari…")
                        } else if syncStatus == .saved {
                            Label("Saved", systemImage: "checkmark")
                                .foregroundStyle(.green)
                                .textCase(nil)
                                .transition(.opacity)
                        }
                    }
                }
            } footer: {
                if !visibleRules.isEmpty {
                    Text("Redirects apply automatically in Safari using regular expressions and capture groups ($1, $2, …).")
                }
            }
        }
        .pageTitle("Regex Redirects")
        .task(id: syncStatus) {
            guard syncStatus == .saved else { return }
            try? await TaskSleep.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, syncStatus == .saved else { return }
            withMotion(.fade) { syncStatus = .idle }
        }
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
        .redirectWarning($pendingEnable) { setEnabled(true, id: $0) }
        .sheet(isPresented: $showingAddSheet) {
            AddRegexRedirectSheet(existingRules: rules) { added in
                guard !added.isEmpty else { return }
                Haptics.play(.success)
                commit(rules + added)
            }
        }
        .sheet(item: $editingRule) { rule in
            RegexRedirectRuleEditorSheet(rule: rule, existingRules: rules) { updated in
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
        syncStatus = .idle
        undoStack = []
        redoStack = []
    }

    private func ruleSubline(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2).foregroundStyle(.tertiary)
            Text(verbatim: text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func ruleIconButton(_ symbol: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .scaledSystemFont(size: 18)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .accessibilityLabel(label)
    }

    private func ruleRow(_ rule: RegexRedirectPreference.Rule) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: rule.pattern)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ruleSubline(icon: "arrow.turn.down.right", text: rule.replacement)
                if let exclude = rule.normalizedExcludePattern {
                    ruleSubline(icon: "nosign", text: exclude)
                }
                if rule.effectivePriority != RegexRedirectPreference.defaultPriority {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down").font(.caption2).foregroundStyle(.tertiary)
                        Text(String.localizedStringWithFormat(
                            NSLocalizedString("Priority %d", comment: "Redirect rule priority"),
                            rule.effectivePriority
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                ruleIconButton("pencil.circle.fill", label: "Edit") { editingRule = rule }
                ruleIconButton("xmark.circle.fill", label: "Delete") { commit(rules.filter { $0.id != rule.id }) }
            }
            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { enabled in
                    var candidate = rule
                    candidate.isEnabled = enabled
                    if RegexRedirectPreference.hasMatchConflict([candidate], existing: rules) {
                        pendingEnable = rule.id
                    } else {
                        setEnabled(enabled, id: rule.id)
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .fixedSize()
        }
    }

    private func setEnabled(_ enabled: Bool, id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        var next = rules
        next[index].isEnabled = enabled
        commit(next)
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

    @ViewBuilder
    private var applySection: some View {
        if filterManager.pausedComponents.contains(.filters) {
            if !rules.isEmpty || filterManager.hasUnappliedChanges {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Filtering is paused")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.orange)
                        Text("Resume filtering to apply redirect rules in Safari.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } else if filterManager.hasUnappliedChanges {
            Section {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Unapplied Changes")
                            .font(.subheadline.weight(.medium))
                        Text("Apply pending filter and redirect changes to Safari.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Apply Changes") {
                        Haptics.play(.toggle)
                        filterManager.checkAndEnableFilters(forceReload: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(filterManager.isLoading || filterManager.showingApplyProgressSheet)
                }
            }
        } else if syncStatus == .failed {
            Section {
                HStack {
                    Text("Could not save redirect rules")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.red)
                    Spacer()
                    Button("Retry") {
                        Haptics.play(.toggle)
                        Task { await refreshRedirectsNow() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(filterManager.isLoading)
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
        guard !BlockingPauseStore.isPaused(.filters) else { return }
        syncStatus = .syncing
        let saved = await filterManager.refreshDNRRules()
        syncStatus = BlockingPauseStore.isPaused(.filters) ? .idle : (saved ? .saved : .failed)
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

    enum SearchMode: String, CaseIterable, Identifiable {
        case defaultEngine
        case keyword

        var id: String { rawValue }
    }

    let existingRules: [RegexRedirectPreference.Rule]
    let onAdd: ([RegexRedirectPreference.Rule]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .custom
    @State private var patternInput = ""
    @State private var replacementInput = ""
    @State private var excludePatternInput = ""
    @State private var customPriorityInput = ""
    @State private var isDocumentOnly = true
    @State private var searchMode: SearchMode = .defaultEngine
    @State private var selectedSearchEngine: RegexRedirectPreference.SafariSearchEngine = .google
    @State private var searchURLInput = ""
    @State private var searchPriorityInput = ""
    @State private var keywordInput = ""
    @State private var keywordPosition: RegexRedirectPreference.KeywordPosition = .prefix
    @State private var keywordURLInput = ""
    @State private var keywordPriorityInput = ""
    @State private var pendingAdd: [RegexRedirectPreference.Rule]?
    @State private var selectedPresetIDs: Set<String> = []

    private var customPriorityError: String? {
        RegexRedirectPreference.priorityValidationError(customPriorityInput)
    }

    private var customValidationError: String? {
        let trimmedPattern = patternInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReplacement = replacementInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExclude = excludePatternInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPattern.isEmpty && trimmedReplacement.isEmpty && trimmedExclude.isEmpty { return nil }
        return RegexRedirectPreference.validationError(
            pattern: trimmedPattern,
            replacement: trimmedReplacement,
            excludePattern: trimmedExclude,
            isDocumentOnly: isDocumentOnly
        )
    }

    private var canSubmitCustom: Bool {
        RegexRedirectPreference.priorityValidationError(customPriorityInput) == nil
            && RegexRedirectPreference.validationError(
                pattern: patternInput,
                replacement: replacementInput,
                excludePattern: excludePatternInput,
                isDocumentOnly: isDocumentOnly
            ) == nil
    }

    private var searchEngineCandidateRule: RegexRedirectPreference.Rule? {
        guard RegexRedirectPreference.priorityValidationError(searchPriorityInput) == nil else { return nil }
        return RegexRedirectPreference.makeSearchEngineRule(
            engine: selectedSearchEngine,
            destinationTemplate: searchURLInput,
            priority: RegexRedirectPreference.parsedPriority(searchPriorityInput)
        )
    }

    private var isDuplicateSearchEngineRule: Bool {
        guard let candidate = searchEngineCandidateRule else { return false }
        return existingRules.contains { $0.matchesDefinition(of: candidate) }
    }

    private var searchEngineValidationError: String? {
        if let priorityError = RegexRedirectPreference.priorityValidationError(searchPriorityInput) {
            return priorityError
        }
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

    private var keywordSearchCandidateRule: RegexRedirectPreference.Rule? {
        guard RegexRedirectPreference.priorityValidationError(keywordPriorityInput) == nil else { return nil }
        return RegexRedirectPreference.makeKeywordSearchRule(
            engine: selectedSearchEngine,
            keyword: keywordInput,
            position: keywordPosition,
            destinationTemplate: keywordURLInput,
            priority: RegexRedirectPreference.parsedPriority(
                keywordPriorityInput,
                fallback: RegexRedirectPreference.keywordSearchDefaultPriority
            )
        )
    }

    private var isDuplicateKeywordSearchRule: Bool {
        guard let candidate = keywordSearchCandidateRule else { return false }
        return existingRules.contains { $0.matchesDefinition(of: candidate) }
    }

    private var keywordSearchValidationError: String? {
        if let priorityError = RegexRedirectPreference.priorityValidationError(keywordPriorityInput) {
            return priorityError
        }
        let trimmedKeyword = keywordInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = keywordURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKeyword.isEmpty && trimmedURL.isEmpty { return nil }
        if let error = RegexRedirectPreference.keywordSearchValidationError(
            engine: selectedSearchEngine,
            keyword: trimmedKeyword,
            position: keywordPosition,
            destinationTemplate: trimmedURL
        ) {
            return error
        }
        if isDuplicateKeywordSearchRule {
            return "This keyword search redirect is already added."
        }
        return nil
    }

    private var canSubmitKeywordSearch: Bool {
        keywordSearchCandidateRule != nil && !isDuplicateKeywordSearchRule
    }

    private var isSubmitDisabled: Bool {
        switch mode {
        case .custom: return !canSubmitCustom
        case .searchEngine:
            return searchMode == .defaultEngine ? !canSubmitSearchEngine : !canSubmitKeywordSearch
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
        .redirectWarning($pendingAdd, confirm: add)
    }

    @ViewBuilder
    private var customForm: some View {
        Section {
            monospacedRedirectField("Match pattern", text: $patternInput, prompt: "Match pattern")
            monospacedRedirectField("Redirect to", text: $replacementInput, prompt: "Redirect to")
            monospacedRedirectField("Exclude pattern", text: $excludePatternInput, prompt: "Exclude pattern (optional)")
                .onSubmit { if canSubmitCustom { submit() } }
        } header: {
            Text("Pattern")
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                AddContentNote(
                    text: "Use a regular expression (with or without /…/) and $1, $2, … for capture groups. Add an exclude pattern to skip URLs and avoid loops.",
                    error: customValidationError
                )
                AddContentNote(text: "Use ${decode:1} instead of $1 when the destination is percent-encoded inside the original URL.")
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
            redirectPriorityRow(
                text: $customPriorityInput,
                defaultPriority: RegexRedirectPreference.defaultPriority
            ) {
                if canSubmitCustom { submit() }
            }
        } footer: {
            if let customPriorityError {
                AddContentNote(error: customPriorityError)
            }
        }
    }

    @ViewBuilder
    private var searchEngineForm: some View {
        Section {
            Picker("Search redirect type", selection: $searchMode) {
                Text("Default Engine").tag(SearchMode.defaultEngine)
                Text("Keyword Search").tag(SearchMode.keyword)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Picker(selection: $selectedSearchEngine) {
                ForEach(RegexRedirectPreference.SafariSearchEngine.allCases) { engine in
                    Text(engine.displayName).tag(engine)
                }
            } label: {
                Text("Safari default")
            }
            .pickerStyle(.menu)

            if searchMode == .defaultEngine {
                TextField(
                    "Search URL",
                    text: $searchURLInput,
                    prompt: Text(verbatim: "https://searx.example/search?q=%s")
                )
                .labelsHidden()
                .font(.system(.body, design: .monospaced))
                .siteEntryField()
                .onSubmit {
                    if canSubmitSearchEngine { submit() }
                }

                redirectPriorityRow(
                    text: $searchPriorityInput,
                    defaultPriority: RegexRedirectPreference.defaultPriority
                ) {
                    if canSubmitSearchEngine { submit() }
                }
            } else {
                TextField("Keyword", text: $keywordInput, prompt: Text("Keyword (e.g. wiki)"))
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                    .disableAutocorrection(true)
                    #if os(iOS)
                    .textFieldStyle(.plain)
                    .textInputAutocapitalization(.never)
                    .padding(12)
                    .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    #else
                    .textFieldStyle(.roundedBorder)
                    #endif

                Picker(selection: $keywordPosition) {
                    ForEach(RegexRedirectPreference.KeywordPosition.allCases) { position in
                        Text(position.localizedTitle).tag(position)
                    }
                } label: {
                    Text("Keyword position")
                }
                .pickerStyle(.menu)

                TextField(
                    "Search URL",
                    text: $keywordURLInput,
                    prompt: Text(verbatim: "https://en.wikipedia.org/wiki/Special:Search?search=%s")
                )
                .labelsHidden()
                .font(.system(.body, design: .monospaced))
                .siteEntryField()
                .onSubmit {
                    if canSubmitKeywordSearch { submit() }
                }

                redirectPriorityRow(
                    text: $keywordPriorityInput,
                    defaultPriority: RegexRedirectPreference.keywordSearchDefaultPriority
                ) {
                    if canSubmitKeywordSearch { submit() }
                }
            }
        } header: {
            Text("Safari Address Bar")
        } footer: {
            if searchMode == .defaultEngine {
                AddContentNote(
                    text: "Redirects Safari address-bar searches to your chosen engine while still letting you visit the default engine directly. Use %s for the query, and turn off Search Engine Suggestions in Safari settings to stop typed queries from reaching the default engine.",
                    error: searchEngineValidationError
                )
            } else {
                AddContentNote(
                    text: "Redirects Safari address-bar searches that begin or end with the keyword (for example, wiki query or query wiki). Keyword rules default to priority 10 so they take precedence over a general search-engine redirect.",
                    error: keywordSearchValidationError
                )
            }
        }

        if searchMode == .defaultEngine {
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
        } else {
            Section {
                ForEach(RegexRedirectPreference.keywordSearchTemplates) { template in
                    let isSelected = keywordInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == template.keyword
                        && keywordURLInput.trimmingCharacters(in: .whitespacesAndNewlines) == template.urlTemplate
                    Button {
                        Haptics.play(.toggle)
                        keywordInput = template.keyword
                        keywordURLInput = template.urlTemplate
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(template.title)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                    Text(verbatim: template.keyword)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.12), in: Capsule())
                                }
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
                Text("Pick a site to fill the keyword and search URL, or enter your own.")
            }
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
            title: Text(LocalizedStringKey(preset.title)),
            subtitle: LocalizedStrings.text(preset.subtitle, comment: "Redirect preset description"),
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

    private func add(_ added: [RegexRedirectPreference.Rule]) {
        onAdd(added)
        dismiss()
    }

    private func submit() {
        let added: [RegexRedirectPreference.Rule]
        switch mode {
        case .custom:
            guard canSubmitCustom else { return }
            let newRule = RegexRedirectPreference.Rule(
                pattern: patternInput.trimmingCharacters(in: .whitespacesAndNewlines),
                replacement: replacementInput.trimmingCharacters(in: .whitespacesAndNewlines),
                excludePattern: excludePatternInput,
                isEnabled: true,
                isDocumentOnly: isDocumentOnly,
                priority: RegexRedirectPreference.parsedPriority(customPriorityInput)
            )
            added = [newRule]
        case .searchEngine:
            switch searchMode {
            case .defaultEngine:
                guard canSubmitSearchEngine, let newRule = searchEngineCandidateRule else { return }
                added = [newRule]
            case .keyword:
                guard canSubmitKeywordSearch, let newRule = keywordSearchCandidateRule else { return }
                added = [newRule]
            }
        case .presets:
            added = RegexRedirectPreference.presets.compactMap { preset -> RegexRedirectPreference.Rule? in
                guard selectedPresetIDs.contains(preset.id),
                      !existingRules.contains(where: { $0.matchesDefinition(of: preset.rule) })
                else { return nil }
                var rule = preset.rule
                rule.id = UUID()
                return rule
            }
            guard !added.isEmpty else { return }
        }
        if RegexRedirectPreference.hasMatchConflict(added, existing: existingRules) {
            pendingAdd = added
        } else {
            add(added)
        }
    }
}

private struct RegexRedirectRuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pattern: String
    @State private var replacement: String
    @State private var excludePattern: String
    @State private var priorityInput: String
    @State private var isDocumentOnly: Bool
    @State private var pendingEdit: RegexRedirectPreference.Rule?
    private let existingRules: [RegexRedirectPreference.Rule]
    private let original: RegexRedirectPreference.Rule
    private let onSave: (RegexRedirectPreference.Rule) -> Void

    init(rule: RegexRedirectPreference.Rule, existingRules: [RegexRedirectPreference.Rule], onSave: @escaping (RegexRedirectPreference.Rule) -> Void) {
        self.existingRules = existingRules
        self.original = rule
        self.onSave = onSave
        _pattern = State(initialValue: rule.pattern)
        _replacement = State(initialValue: rule.replacement)
        _excludePattern = State(initialValue: rule.excludePattern ?? "")
        _priorityInput = State(initialValue: rule.priority.map(String.init) ?? "")
        _isDocumentOnly = State(initialValue: rule.isDocumentOnly)
    }

    private var error: String? {
        if let priorityError = RegexRedirectPreference.priorityValidationError(priorityInput) {
            return priorityError
        }
        return RegexRedirectPreference.validationError(
            pattern: pattern,
            replacement: replacement,
            excludePattern: excludePattern,
            isDocumentOnly: isDocumentOnly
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
                updated.priority = RegexRedirectPreference.parsedPriority(priorityInput)
                if RegexRedirectPreference.hasMatchConflict([updated], existing: existingRules) {
                    pendingEdit = updated
                } else {
                    save(updated)
                }
            }
        ) {
            SettingsPage {
                SettingsGroup(header: "Redirect Rule") {
                    monospacedRedirectField("Match pattern", text: $pattern, prompt: "Match pattern")
                    monospacedRedirectField("Redirect to", text: $replacement, prompt: "Redirect to")
                    monospacedRedirectField("Exclude pattern", text: $excludePattern, prompt: "Exclude pattern (optional)")
                    Toggle("Pages only", isOn: $isDocumentOnly).settingsSwitch()
                    redirectPriorityRow(
                        text: $priorityInput,
                        defaultPriority: RegexRedirectPreference.defaultPriority
                    )
                    if let error {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
        .redirectWarning($pendingEdit, confirm: save)
    }

    private func save(_ updated: RegexRedirectPreference.Rule) {
        onSave(updated)
        dismiss()
    }
}
