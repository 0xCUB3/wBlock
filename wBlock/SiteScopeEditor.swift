import SwiftUI
import wBlockCoreService

/// Shared "Apply on: All matching sites / Only selected sites" editor used in
/// the Websites tab of `FilterInfoView` and `UserScriptInfoView` (#798, #1228).
struct SiteScopeEditor: View {
    let title: LocalizedStringKey
    let onlySelectedSites: Bool
    let selectedSites: [String]
    /// Nil hides the excluded sites while they don't apply.
    let excludedSites: [String]?
    let emptySelectionMessage: LocalizedStringKey
    let excludedMessage: LocalizedStringKey
    let footer: LocalizedStringKey
    var isSaving = false
    /// Optional search query applied to both site lists.
    var query = ""
    let updateMode: (Bool) -> Void
    let updateSelected: ([String]) -> Void
    let updateExcluded: ([String]) -> Void
    @Environment(\.isInSettingsForm) private var isInSettingsForm

    var body: some View {
        if isInSettingsForm {
            groups
        } else {
            VStack(alignment: .leading, spacing: 14) { groups }
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modePicker: some View {
        Picker(title, selection: Binding(get: { onlySelectedSites }, set: updateMode)) {
            Text("All matching sites").tag(false)
            Text("Only selected sites").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    @ViewBuilder
    private var labeledModePicker: some View {
        if isInSettingsForm {
            CompatibleLabeledContent {
                modePicker.fixedSize()
            } label: {
                Text(title)
            }
        } else if #available(iOS 16.0, macOS 13.0, *) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text(title)
                        .fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 8)
                    modePicker.fixedSize()
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                    modePicker
                }
            }
        } else {
            #if os(macOS)
            HStack(spacing: 12) {
                Text(title)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                modePicker.fixedSize()
            }
            #else
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                modePicker
            }
            #endif
        }
    }

    @ViewBuilder
    private var groups: some View {
        SettingsGroup {
            labeledModePicker.disabled(isSaving)
        }
        if onlySelectedSites {
            SettingsGroup(
                header: "Selected Sites",
                isBoxed: false,
                footer: (selectedSites.isEmpty ? [emptySelectionMessage] : []) + (excludedSites == nil ? [footer] : [])
            ) {
                StringListEditor(
                    title: nil,
                    items: selectedSites,
                    update: updateSelected,
                    isSaving: isSaving,
                    normalize: FilterListSiteExclusion.normalizedDomain,
                    query: query
                )
            }
        }
        if let excludedSites {
            SettingsGroup(header: "Excluded Sites", isBoxed: false, footer: [excludedMessage, footer]) {
                StringListEditor(
                    title: nil,
                    items: excludedSites,
                    update: updateExcluded,
                    isSaving: isSaving,
                    normalize: FilterListSiteExclusion.normalizedDomain,
                    query: query
                )
            }
        }
    }
}

/// Persisted per-script site scope editor backed by `UserScriptManager` and
/// `ProtobufDataManager`.
struct UserScriptSiteAccessEditor: View {
    let scriptID: UUID
    @ObservedObject var userScriptManager: UserScriptManager
    @ObservedObject private var dataManager = ProtobufDataManager.shared
    @State private var isSaving = false
    @State private var saveFailed = false

    var body: some View {
        let access = dataManager.userScriptSiteAccess(forScriptID: scriptID.uuidString)
        let disabledHosts = dataManager.getUserScriptDisabledHosts(forScriptID: scriptID.uuidString)
        SiteScopeEditor(
            title: "Apply on",
            onlySelectedSites: access.onlySelectedSites,
            selectedSites: access.hosts,
            excludedSites: access.onlySelectedSites && disabledHosts.isEmpty ? nil : disabledHosts,
            emptySelectionMessage: "No sites selected, so this script is off.",
            excludedMessage: "This script skips these sites, even selected ones.",
            footer: "Sites include their subdomains. Use * for any top-level domain, as in amazon.*. Reload the page after a change.",
            isSaving: isSaving,
            updateMode: { onlySelected in
                save {
                    await userScriptManager.setUserScriptSiteAccess(
                        UserScriptSiteAccess(onlySelectedSites: onlySelected, hosts: access.hosts),
                        for: scriptID
                    )
                }
            },
            updateSelected: { hosts in
                save {
                    await userScriptManager.setUserScriptSiteAccess(
                        UserScriptSiteAccess(onlySelectedSites: true, hosts: hosts),
                        for: scriptID
                    )
                }
            },
            updateExcluded: { hosts in
                save {
                    await dataManager.setUserScriptDisabledHosts(hosts, forScriptID: scriptID.uuidString)
                }
            }
        )
        .alert("Could not save site settings", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func save(_ operation: @escaping () async -> Bool) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            saveFailed = !(await operation())
            isSaving = false
        }
    }
}
