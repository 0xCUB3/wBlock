import SwiftUI

struct ReorderableRows<Item: Identifiable, Row: View>: View where Item.ID == UUID {
    let items: [Item]
    let allItems: () -> [Item]
    @Binding var order: Data
    @ViewBuilder let row: (Item) -> Row

    private func move(_ source: IndexSet, to destination: Int) {
        guard source.allSatisfy({ items.indices.contains($0) }),
              (0...items.count).contains(destination) else { return }
        var moved = items
        moved.move(fromOffsets: source, toOffset: destination)
        order = ListDisplayOrder.saving(moved, in: allItems())
    }

    var body: some View {
        ForEach(items) { item in row(item) }
            .onMove(perform: move)
    }
}

struct ContentListSection<Header: View, Content: View>: View {
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: () -> Content

    var body: some View {
        Section(content: content, header: header)
    }
}

/// A smaller heading inside a category, for a group of its lists.
struct ListTopicHeader: View {
    let title: String

    var body: some View {
        Text(LocalizedStringKey(title))
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .textCase(.none)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

struct ListCategoryHeader: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    var isExpanded: Binding<Bool>? = nil
    var trailingActionTitle: LocalizedStringKey? = nil
    var trailingAction: (() -> Void)? = nil
    var trailingAnchorID: AnyHashable? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                // macOS draws the disclosure where the other category titles start,
                // with the title after it; iOS keeps the trailing chevron so every
                // section header keeps the same chrome. The whole header toggles on
                // either platform, which also gives the disclosure a real hit area.
                // The glyph matches AppKit's disclosure triangle in size and sits
                // tight against the title (#823).
                #if os(macOS)
                if let isExpanded {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                        .frame(width: 10)
                        .padding(.trailing, -2)
                        .accessibilityHidden(true)
                }
                #endif
                Text(title).foregroundStyle(.primary).textCase(.none)
                if trailingActionTitle != nil || isExpanded != nil {
                    Spacer(minLength: 8)
                }
                if let trailingActionTitle, let trailingAction {
                    Button {
                        Haptics.play(.tap)
                        trailingAction()
                    } label: {
                        Text(trailingActionTitle)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .textCase(.none)
                    }
                    .buttonStyle(.plain)
                    .noFocusRingCompat()
                    .infoPopoverAnchor(trailingAnchorID)
                }
                #if os(iOS)
                if let isExpanded {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded.wrappedValue ? 0 : -90))
                        .accessibilityHidden(true)
                }
                #endif
            }
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textCase(.none)
                    .fixedSize(horizontal: false, vertical: true)
                    #if os(macOS)
                    .padding(.leading, isExpanded != nil ? 14 : 0)
                    #endif
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        #if os(macOS)
        // Hang the disclosure chevron in the leading margin so collapsible titles
        // like Regional line up with non-collapsible category headers (#1190).
        .padding(.leading, isExpanded != nil ? -14 : 0)
        #endif
        .onTapGesture {
            guard let isExpanded else { return }
            Haptics.play(.toggle)
            withMotion(.fade) { isExpanded.wrappedValue.toggle() }
        }
        .accessibilityAddTraits(isExpanded == nil ? [] : .isButton)
    }
}
