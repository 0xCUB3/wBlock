import SwiftUI

private struct SelectableRowUsesSwitchKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Draws `SelectableRow` with a trailing toggle switch on macOS too
    /// (matching iOS and icon-bearing rows in onboarding, #1172).
    var selectableRowUsesSwitch: Bool {
        get { self[SelectableRowUsesSwitchKey.self] }
        set { self[SelectableRowUsesSwitchKey.self] = newValue }
    }
}

/// Subtle gray checkmark marking a recommended default list or choice.
/// Hovering on macOS shows a tooltip; clicking or tapping opens a compact
/// popover explaining what the checkmark means.
struct RecommendedIndicator: View {
    let message: LocalizedStringKey
    @State private var showingInfo = false

    init(_ message: LocalizedStringKey = "Recommended by default") {
        self.message = message
    }

    var body: some View {
        Button {
            Haptics.play(.tap)
            showingInfo.toggle()
        } label: {
            Image(systemName: "checkmark.circle")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle().inset(by: -6))
        }
        .buttonStyle(.plain)
        .tint(.secondary)
        .noFocusRingCompat()
        .accessibilityLabel(Text("Recommended"))
        .accessibilityHint(Text(message))
        .help(Text(message))
        .popover(isPresented: $showingInfo, arrowEdge: .top) {
            RecommendedPopoverText(message: message)
        }
    }

    static var inlineCheckmarkText: Text {
        Text(verbatim: " ") + Text(Image(systemName: "checkmark.circle"))
            .font(.footnote.weight(.medium))
            .foregroundColor(.secondary)
    }
}

/// Compact stock text popover explaining a recommended checkmark.
struct RecommendedPopoverText: View {
    let message: LocalizedStringKey

    var body: some View {
        let label = Text(message)
            .font(.footnote)
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

        if #available(iOS 16.4, macOS 13.3, *) {
            label.presentationCompactAdaptation(.popover)
        } else {
            label
        }
    }
}

/// Title text with an inline gray recommended checkmark flowing right at the
/// end of the last word. Tapping or hovering explains what the checkmark means.
struct RecommendedInlineTitle: View {
    let title: String
    let isRecommended: Bool
    let message: LocalizedStringKey
    @State private var showingInfo = false

    var body: some View {
        let titleText: Text = isRecommended
            ? Text(title) + RecommendedIndicator.inlineCheckmarkText
            : Text(title)

        if isRecommended {
            Button {
                Haptics.play(.tap)
                showingInfo.toggle()
            } label: {
                titleText
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.plain)
            .noFocusRingCompat()
            .accessibilityHint(Text(message))
            .help(Text(message))
            .popover(isPresented: $showingInfo, arrowEdge: .top) {
                RecommendedPopoverText(message: message)
            }
        } else {
            titleText
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One choice in a pick list, drawn with the native control as in the
/// available-updates review (#1088): a checkbox on macOS (or switch when
/// `selectableRowUsesSwitch` is set), a switch on iOS.
/// Onboarding, Annoyances Info, and the review share it.
struct SelectableRow: View {
    @Environment(\.selectableRowUsesSwitch) private var usesSwitch
    let title: Text
    /// A short line under the title, such as the languages a list covers.
    var caption: String = ""
    var subtitle: String = ""
    var badge: String? = nil
    var isRecommended: Bool = false
    let isSelected: Bool
    let action: () -> Void

    private var toggleControl: some View {
        Toggle(isOn: Binding(get: { isSelected }, set: { _ in action() })) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    title
                        .fontWeight(.medium)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                    if let badge {
                        Badge(text: badge, color: .orange)
                    }
                    if isRecommended {
                        Image(systemName: "checkmark.circle")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text("Recommended"))
                            .help(Text("Recommended by default"))
                    }
                }
                if !caption.isEmpty {
                    Text(caption)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
        }
    }

    var body: some View {
        #if os(macOS)
        if usesSwitch {
            toggleControl.toggleStyle(MacTrailingSwitchToggleStyle())
        } else {
            toggleControl.toggleStyle(RowCheckboxStyle())
        }
        #else
        toggleControl
        #endif
    }
}

/// Rows in one grouped box, divided like a Form section, for pick lists
/// that sit in a scroll view rather than a Form.
struct SelectableRowGroup<Data: RandomAccessCollection, Row: View>: View where Data.Element: Identifiable {
    let data: Data
    @ViewBuilder let row: (Data.Element) -> Row

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(data.enumerated()), id: \.element.id) { index, element in
                row(element)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 12)
                if index < data.count - 1 {
                    Divider().padding(.leading, 12)
                }
            }
        }
        .background {
            #if os(macOS)
            RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
                .fill(Color.groupFill)
            #else
            RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
                .fill(.regularMaterial)
            #endif
        }
    }
}

#if os(macOS)
/// A checkbox centered on its label, toggled by a click anywhere on the row (#1034).
struct RowCheckboxStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.checkbox)
                .labelsHidden()
            configuration.label.accessibilityHidden(true)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
    }
}
#endif
