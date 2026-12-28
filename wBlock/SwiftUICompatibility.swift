import SwiftUI
#if os(iOS)
import UIKit
#endif

/// On iOS 26 the tab-bar search field can close (the X in the field, or a tab
/// switch) while the keyboard it raised stays on screen with nothing focused,
/// the "ghost keyboard". Resign whatever is first responder when the search
/// presentation turns off, and let a scroll drag the keyboard away too.
struct SearchKeyboardDismissal: ViewModifier {
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .scrollDismissesKeyboardCompat()
            .onChangeCompat(of: isPresented) { presented in
                guard !presented else { return }
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        #else
        content
        #endif
    }
}

extension Binding where Value == Bool {
    init<T>(isPresented binding: Binding<T?>) {
        self.init(
            get: { binding.wrappedValue != nil },
            set: { if !$0 { binding.wrappedValue = nil } }
        )
    }
}

/// On iOS 18+ `AppTabView` wraps each tab in a `NavigationStack`; older iOS
/// and macOS wrap tab roots explicitly here.
struct CompatibleTabNavigationStack<Content: View>: View {
    let requiresNavigationView: Bool
    @ViewBuilder var content: () -> Content

    init(requiresNavigationView: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.requiresNavigationView = requiresNavigationView
        self.content = content
    }

    var body: some View {
        #if os(macOS)
        CompatibleNavigationStack(requiresNavigationView: requiresNavigationView, content: content)
        #else
        if #available(iOS 18.0, *) {
            content()
        } else {
            CompatibleNavigationStack(requiresNavigationView: requiresNavigationView, content: content)
        }
        #endif
    }
}

/// Grouped `Form` on macOS 13+ / iOS 16+, and a scrollable inset `List` on
/// macOS 12 Monterey where `Form` has no `.grouped` style (#1194).
struct CompatibleGroupedForm<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        #if os(macOS)
        if #available(macOS 13.0, *) { Form { content }.formStyle(.grouped) }
        else { List { content }.listStyle(.inset) }
        #else
        Form { content }
            .groupedFormStyleCompat()
            .scrollDismissesKeyboardCompat()
            .background(BlankTapKeyboardDismissal())
        #endif
    }
}

#if os(iOS)
/// Closes the keyboard when a tap lands outside a text field. The recognizer
/// sits on the page's own view and never cancels touches, so rows and buttons
/// still get their taps; a SwiftUI tap gesture on the form would swallow them.
private struct BlankTapKeyboardDismissal: UIViewRepresentable {
    func makeUIView(context: Context) -> TapView { TapView() }
    func updateUIView(_ view: TapView, context: Context) {}

    final class TapView: UIView, UIGestureRecognizerDelegate {
        private lazy var tap: UITapGestureRecognizer = {
            let tap = UITapGestureRecognizer(target: self, action: #selector(dismissKeyboard))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            return tap
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tap.view?.removeGestureRecognizer(tap)
            guard window != nil else { return }
            var responder: UIResponder? = next
            while let current = responder, !(current is UIViewController) { responder = current.next }
            (responder as? UIViewController)?.view.addGestureRecognizer(tap)
        }

        @objc private func dismissKeyboard() { tap.view?.endEditing(true) }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var view = touch.view
            while let current = view, current !== recognizer.view {
                if current is UITextInput || current is UIControl { return false }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
#endif

/// A labeled menu picker for `CompatibleGroupedForm` rows. Monterey disables SwiftUI
/// `Picker` items inside the inset list, so it gets a native pop-up button (#1259).
struct CompatibleMenuPicker<Value: Hashable>: View {
    let titleKey: LocalizedStringKey
    @Binding var selection: Value
    let options: [Value]
    let optionTitle: (Value) -> String

    init(_ titleKey: LocalizedStringKey, selection: Binding<Value>, options: [Value], optionTitle: @escaping (Value) -> String) {
        self.titleKey = titleKey
        _selection = selection
        self.options = options
        self.optionTitle = optionTitle
    }

    var body: some View {
        #if os(macOS)
        if #available(macOS 13.0, *) {
            picker
        } else {
            CompatibleLabeledContent {
                PopUpButtonPicker(selection: $selection, options: options, optionTitle: optionTitle)
                    .fixedSize()
                    .accessibilityLabel(Text(titleKey))
            } label: {
                Text(titleKey)
            }
        }
        #else
        picker
        #endif
    }

    private var picker: some View {
        Picker(titleKey, selection: $selection) {
            ForEach(options, id: \.self) { Text(optionTitle($0)).tag($0) }
        }
    }
}

#if os(macOS)
/// Always shows the bound value. A SwiftUI `Menu` is a pull-down button, which can
/// fall back to its first item's title when Settings is rebuilt.
struct PopUpButtonPicker<Value: Hashable>: NSViewRepresentable {
    @Binding var selection: Value
    let options: [Value]
    let optionTitle: (Value) -> String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.autoenablesItems = false
        button.target = context.coordinator
        button.action = #selector(Coordinator.selectionChanged(_:))
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        let titles = options.map(optionTitle)
        if button.itemTitles != titles {
            button.menu?.items = titles.map { NSMenuItem(title: $0, action: nil, keyEquivalent: "") }
        }
        button.selectItem(at: options.firstIndex(of: selection) ?? -1)
        button.isEnabled = context.environment.isEnabled
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: PopUpButtonPicker

        init(_ parent: PopUpButtonPicker) { self.parent = parent }

        @objc func selectionChanged(_ sender: NSPopUpButton) {
            guard parent.options.indices.contains(sender.indexOfSelectedItem) else { return }
            parent.selection = parent.options[sender.indexOfSelectedItem]
        }
    }
}
#endif

struct CompatibleNavigationStack<Content: View>: View {
    /// Pre-Tahoe non-navigation tabs must not own stacks because SwiftUI can
    /// duplicate their window toolbar contributions after closing panels.
    let requiresNavigationView: Bool
    @ViewBuilder var content: () -> Content

    init(requiresNavigationView: Bool = true, @ViewBuilder content: @escaping () -> Content) {
        self.requiresNavigationView = requiresNavigationView
        self.content = content
    }

    var body: some View {
        #if os(macOS)
        if !requiresNavigationView {
            if #unavailable(macOS 26.0) { content() } else { NavigationStack(root: content) }
        } else if #available(macOS 13.0, *) {
            NavigationStack(root: content)
        } else {
            NavigationView(content: content)
        }
        #else
        if #available(iOS 16.0, *) {
            NavigationStack(root: content)
        } else {
            NavigationView(content: content).navigationViewStyle(StackNavigationViewStyle())
        }
        #endif
    }
}

private struct OnChangeCompatModifier<Value: Equatable>: ViewModifier {
    let value: Value
    let action: (_ oldValue: Value, _ newValue: Value) -> Void
    @State private var previousValue: Value

    init(value: Value, action: @escaping (_ oldValue: Value, _ newValue: Value) -> Void) {
        self.value = value
        self.action = action
        _previousValue = State(initialValue: value)
    }

    func body(content: Content) -> some View {
        content.onChange(of: value) { newValue in
            let oldValue = previousValue
            previousValue = newValue
            action(oldValue, newValue)
        }
    }
}

/// Size class rather than idiom picks the search placement, so the
/// regular-width inner display of iPhone Duo gets the always-visible drawer
/// iPad uses and the compact outer display keeps the automatic field.
private struct SearchableCompatModifier: ViewModifier {
    let text: Binding<String>
    let isPresented: Binding<Bool>
    let prompt: LocalizedStringKey
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var placement: SearchFieldPlacement {
        #if os(iOS)
        horizontalSizeClass == .regular ? .navigationBarDrawer(displayMode: .always) : .automatic
        #else
        .automatic
        #endif
    }

    /// iPhone search on iOS 26+ is `CompactToolbarSearchField` in
    /// `ListActionsToolbar`, not the system field.
    private var usesToolbarSearchField: Bool {
        #if os(iOS)
        return horizontalSizeClass != .regular
        #else
        return false
        #endif
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *), usesToolbarSearchField {
            content
                .modifier(SearchKeyboardDismissal(isPresented: isPresented))
        } else if #available(iOS 17.0, macOS 14.0, *) {
            content
                .searchable(text: text, isPresented: isPresented, placement: placement, prompt: prompt)
                .searchKeepsBarCompat()
                .modifier(SearchKeyboardDismissal(isPresented: isPresented))
        } else if usesToolbarSearchField {
            #if os(iOS)
            content
                .modifier(LegacyInlineSearchBarModifier(text: text, isPresented: isPresented, prompt: prompt))
                .modifier(SearchKeyboardDismissal(isPresented: isPresented))
            #else
            content
                .searchable(text: text, placement: placement, prompt: prompt)
                .modifier(SearchKeyboardDismissal(isPresented: isPresented))
            #endif
        } else {
            content
                .searchable(text: text, placement: placement, prompt: prompt)
                .modifier(SearchKeyboardDismissal(isPresented: isPresented))
        }
    }
}

#if os(iOS)
/// Compact iPhone search on iOS 15–16, where `.searchable` has no `isPresented`
/// binding and stays hidden at the top of a scrolled list when the toolbar
/// search button is tapped. Keeps `if isPresented` inside `safeAreaInset` so
/// the wrapped list never loses its identity or scroll position.
private struct LegacyInlineSearchBarModifier: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    let prompt: LocalizedStringKey

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if isPresented {
                    LegacyInlineSearchBar(text: $text, isPresented: $isPresented, prompt: prompt)
                        .background(.bar)
                        .overlay(alignment: .bottom) { Divider() }
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(Motion.fade, value: isPresented)
    }
}

private struct LegacyInlineSearchBar: View {
    @Binding var text: String
    @Binding var isPresented: Bool
    let prompt: LocalizedStringKey
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(prompt, text: $text)
                    .focused($isFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !text.isEmpty {
                    Button {
                        text = ""
                        isFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Clear"))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
            )

            Button("Cancel") {
                isFocused = false
                text = ""
                withAnimation(Motion.fade) { isPresented = false }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .onAppear {
            isFocused = true
            DispatchQueue.main.async {
                if isPresented { isFocused = true }
            }
        }
    }
}
#endif

extension View {
    @ViewBuilder
    func hideEditorBackgroundCompat() -> some View {
        if #available(macOS 13.0, iOS 16.0, *) { scrollContentBackground(.hidden) } else { self }
    }

    @ViewBuilder
    func onChangeCompat<Value: Equatable>(
        of value: Value,
        perform action: @escaping (_ oldValue: Value, _ newValue: Value) -> Void
    ) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            onChange(of: value, action)
        } else {
            modifier(OnChangeCompatModifier(value: value, action: action))
        }
    }

    @ViewBuilder
    func onChangeCompat<Value: Equatable>(
        of value: Value,
        perform action: @escaping (_ newValue: Value) -> Void
    ) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            onChange(of: value) { _, newValue in action(newValue) }
        } else {
            onChange(of: value, perform: action)
        }
    }

    /// Soft scroll-edge blur under the top navigation bar / iPadOS tab bar on iOS 26 (#1142).
    @ViewBuilder
    func topScrollEdgeEffectCompat() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) { scrollEdgeEffectStyle(.soft, for: .top) } else { self }
        #else
        self
        #endif
    }

    /// A strip under the top toolbar. iOS 26 blends it into the toolbar's
    /// scroll edge effect; older systems and macOS get the bar material (#1059, #1168).
    @ViewBuilder
    func topBarCompat<Bar: View>(isVisible: Bool = true, @ViewBuilder _ bar: () -> Bar) -> some View {
        if isVisible {
            #if os(iOS)
            if #available(iOS 26.0, *) {
                safeAreaBar(edge: .top, content: bar)
            } else {
                safeAreaInset(edge: .top, spacing: 0) {
                    bar().background(.bar).overlay(alignment: .bottom) { Divider() }
                }
            }
            #else
            safeAreaInset(edge: .top, spacing: 0) {
                bar().background(.bar).overlay(alignment: .bottom) { Divider() }
            }
            .background(MacTitlebarSeparatorSuppression(isSuppressed: true))
            #endif
        } else {
            #if os(macOS)
            background(MacTitlebarSeparatorSuppression(isSuppressed: false))
            #else
            self
            #endif
        }
    }

    /// The bar stays up while searching (#1100).
    @ViewBuilder
    func searchKeepsBarCompat() -> some View {
        if #available(iOS 17.1, macOS 14.1, *) { searchPresentationToolbarBehavior(.avoidHidingContent) } else { self }
    }

    func searchableCompat(text: Binding<String>, isPresented: Binding<Bool>, prompt: LocalizedStringKey) -> some View {
        modifier(SearchableCompatModifier(text: text, isPresented: isPresented, prompt: prompt))
    }

    /// Keeps a menu open while its toggles are flipped, where the OS allows it.
    @ViewBuilder
    func menuStaysOpenCompat() -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) { menuActionDismissBehavior(.disabled) } else { self }
        #else
        self
        #endif
    }

    @ViewBuilder
    func scrollDismissesKeyboardCompat() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) { scrollDismissesKeyboard(.interactively) } else { self }
    }

    @ViewBuilder
    func scrollBounceBasedOnSizeCompat() -> some View {
        if #available(iOS 16.4, macOS 13.3, *) { scrollBounceBehavior(.basedOnSize) } else { self }
    }

    @ViewBuilder
    func scrollBounceAlwaysCompat() -> some View {
        if #available(iOS 16.4, macOS 13.3, *) { scrollBounceBehavior(.always) } else { self }
    }
}

struct PendingItemDeletion {
    let title: LocalizedStringKey
    let message: String
    let confirm: () -> Void

    static func filterList(named name: String, confirm: @escaping () -> Void) -> Self {
        Self(
            title: "Delete List?",
            message: String.localizedStringWithFormat(
                NSLocalizedString(
                    "Delete \"%@\"? This removes the list and cannot be undone.",
                    comment: "Confirm deleting custom filter list"
                ),
                name
            ),
            confirm: confirm
        )
    }

    static func userScript(named name: String, isUserStyle: Bool, confirm: @escaping () -> Void) -> Self {
        Self(
            title: isUserStyle ? "Delete Style?" : "Delete Script?",
            message: String.localizedStringWithFormat(
                NSLocalizedString(
                    isUserStyle
                        ? "Delete \"%@\"? This removes the style and cannot be undone."
                        : "Delete \"%@\"? This removes the script and cannot be undone.",
                    comment: "Confirm deleting custom userscript or userstyle"
                ),
                name
            ),
            confirm: confirm
        )
    }
}

/// A destructive confirmation that closes when you click or tap outside it.
/// Attach it to the button that asks: on a whole page, iPadOS points the
/// popover at the top bar.
struct AnchoredConfirmation: ViewModifier {
    @Binding var isPresented: Bool
    let title: Text
    let message: Text
    let confirmLabel: Text
    var isDestructive = true
    let onConfirm: () -> Void

    func body(content: Content) -> some View {
        #if os(macOS)
        // A Mac confirmation dialog is a sheet that ignores outside clicks.
        content.popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                title.font(.headline)
                message.foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { isPresented = false }
                        .keyboardShortcut(.cancelAction)
                    Button(role: isDestructive ? .destructive : nil) {
                        isPresented = false
                        onConfirm()
                    } label: { confirmLabel.foregroundColor(isDestructive ? .red : nil) }
                }
                .padding(.top, 4)
            }
            .padding(16)
            .frame(width: 280)
        }
        #else
        content.confirmationDialog(title, isPresented: $isPresented, titleVisibility: .visible) {
            Button(role: isDestructive ? .destructive : nil, action: onConfirm) { confirmLabel }
            Button("Cancel", role: .cancel) {}
        } message: { message }
        #endif
    }
}

extension View {
    func deleteItemConfirmationAlert(_ pending: Binding<PendingItemDeletion?>) -> some View {
        alert(pending.wrappedValue?.title ?? "", isPresented: Binding(isPresented: pending), presenting: pending.wrappedValue) { item in
            Button("Delete", role: .destructive) {
                pending.wrappedValue = nil
                item.confirm()
            }
            Button("Cancel", role: .cancel) { pending.wrappedValue = nil }
        } message: { item in
            Text(item.message)
        }
    }

    /// Sub-sheets open expanded so forms and lists have full height.
    func infoSheetPresentationCompat() -> some View { largeSheetPresentationCompat() }

    @ViewBuilder
    func largeSheetPresentationCompat() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            presentationDetents([.large]).presentationDragIndicator(.visible)
        } else {
            self
        }
    }

    /// Fits iPad form sheets to their content on iOS 18+ (#612).
    @ViewBuilder
    func fittedFormSheetSizingCompat(fitsHorizontally: Bool = true) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            presentationSizing(.form.fitted(horizontal: fitsHorizontally, vertical: true))
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func applySheetPresentationCompat(
        prefersLarge: Bool,
        contentHeight: CGFloat? = nil,
        fitsHorizontally: Bool = true
    ) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            #if os(iOS)
            applySheetDetentsCompat(prefersLarge: prefersLarge, contentHeight: contentHeight, fitsHorizontally: fitsHorizontally)
            #else
            applySheetDetentsCompat(prefersLarge: prefersLarge)
            #endif
        } else {
            self
        }
    }

    @available(iOS 16.0, macOS 13.0, *)
    @ViewBuilder
    private func applySheetDetentsCompat(
        prefersLarge: Bool,
        contentHeight: CGFloat? = nil,
        fitsHorizontally: Bool = true
    ) -> some View {
        if prefersLarge {
            presentationDetents([.large]).presentationDragIndicator(.visible)
        } else if let contentHeight {
            presentationDetents([.height(max(1, contentHeight))])
                .presentationDragIndicator(.visible)
                .fittedFormSheetSizingCompat(fitsHorizontally: fitsHorizontally)
        } else {
            presentationDetents([.medium]).presentationDragIndicator(.visible)
        }
    }

    /// Plain-styled card and icon buttons on macOS otherwise keep a blue focus ring after a click.
    @ViewBuilder
    func noFocusRingCompat() -> some View {
        #if os(macOS)
        if #available(macOS 14.0, *) { focusEffectDisabled() } else { focusable(false) }
        #else
        self
        #endif
    }

    @ViewBuilder
    func groupedFormStyleCompat() -> some View {
        if #available(iOS 16.0, macOS 13.0, *) { formStyle(.grouped) } else { self }
    }

    @ViewBuilder
    func hiddenListRowSeparatorCompat() -> some View {
        if #available(iOS 15.0, macOS 13.0, *) { listRowSeparator(.hidden) } else { self }
    }

    @ViewBuilder
    func insetListRowSeparatorCompat(leading inset: CGFloat) -> some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + inset }
        } else {
            self
        }
    }
}

struct CompatibleLabeledContent<Label: View, Content: View>: View {
    private let label: Label
    private let content: Content

    init(@ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.content = content()
        self.label = label()
    }

    var body: some View {
        if #available(iOS 16.0, macOS 13.0, *) {
            LabeledContent { content } label: { label }
        } else {
            HStack(alignment: .firstTextBaseline) {
                label
                Spacer(minLength: 12)
                content.multilineTextAlignment(.trailing)
            }
        }
    }
}

extension CompatibleLabeledContent where Label == Text, Content == Text {
    init(_ titleKey: LocalizedStringKey, value: String) {
        self.init { Text(value) } label: { Text(titleKey) }
    }

    init(_ title: String, value: String) {
        self.init { Text(value) } label: { Text(title) }
    }
}

extension CompatibleLabeledContent where Label == Text {
    init(_ titleKey: LocalizedStringKey, @ViewBuilder content: () -> Content) {
        self.init(content: content) { Text(titleKey) }
    }
}

/// Toolbar overflow order; a no-op before iOS 27 and macOS 26.1.
enum ToolbarVisibilityPriorityCompat {
    case high, low
}

@available(iOS 16.0, macOS 13.0, *)
extension ToolbarContent {
    func toolbarVisibilityPriorityCompat(_ priority: ToolbarVisibilityPriorityCompat) -> some ToolbarContent {
        ToolbarVisibilityPriorityContent(base: self, priority: priority)
    }
}

@available(iOS 16.0, macOS 13.0, *)
extension CustomizableToolbarContent {
    func toolbarVisibilityPriorityCompat(_ priority: ToolbarVisibilityPriorityCompat) -> some CustomizableToolbarContent {
        CustomizableToolbarVisibilityPriorityContent(base: self, priority: priority)
    }
}

@available(iOS 16.0, macOS 13.0, *)
private struct CustomizableToolbarVisibilityPriorityContent<Base: CustomizableToolbarContent>: CustomizableToolbarContent {
    let base: Base
    let priority: ToolbarVisibilityPriorityCompat

    var body: some CustomizableToolbarContent {
        #if os(iOS) && compiler(>=6.4)
        if #available(iOS 27.0, *) { base.visibilityPriority(priority == .high ? .high : .low) } else { base }
        #elseif os(macOS) && compiler(>=6.2.1)
        if #available(macOS 26.1, *) { base.visibilityPriority(priority == .high ? .high : .low) } else { base }
        #else
        base
        #endif
    }
}

/// Availability check lives in a wrapper body because ToolbarContentBuilder
/// cannot branch before iOS 16.
@available(iOS 16.0, macOS 13.0, *)
private struct ToolbarVisibilityPriorityContent<Base: ToolbarContent>: ToolbarContent {
    let base: Base
    let priority: ToolbarVisibilityPriorityCompat

    var body: some ToolbarContent {
        #if os(iOS) && compiler(>=6.4)
        if #available(iOS 27.0, *) { base.visibilityPriority(priority == .high ? .high : .low) } else { base }
        #elseif os(macOS) && compiler(>=6.2.1)
        if #available(macOS 26.1, *) { base.visibilityPriority(priority == .high ? .high : .low) } else { base }
        #else
        base
        #endif
    }
}

#if os(iOS)
/// Pending changes read as the word Apply on a horizontal bar. When iPhone Duo
/// stacks the bar vertically only symbols are shown, so the label carries a
/// symbol there and keeps the word everywhere else.
struct ApplyChangesToolbarLabel: View {
    let hasPendingChanges: Bool
    let symbolName: String

    var body: some View {
        // toolbarVerticalEdge ships with SwiftUI 8.1 (the iOS 27.1 SDK); older
        // SDKs compile the horizontal label only.
        #if canImport(SwiftUI, _version: 8.1)
        if #available(iOS 27.1, *) {
            VerticalBarAwareApplyLabel(hasPendingChanges: hasPendingChanges, symbolName: symbolName)
        } else {
            horizontalLabel
        }
        #else
        horizontalLabel
        #endif
    }

    @ViewBuilder
    private var horizontalLabel: some View {
        if hasPendingChanges {
            ApplyText()
        } else {
            Image(systemName: symbolName)
        }
    }

    #if canImport(SwiftUI, _version: 8.1)
    @available(iOS 27.1, *)
    private struct VerticalBarAwareApplyLabel: View {
        let hasPendingChanges: Bool
        let symbolName: String
        @Environment(\.toolbarVerticalEdge) private var verticalEdge

        var body: some View {
            if verticalEdge != nil {
                Label(
                    "Apply",
                    systemImage: hasPendingChanges ? "checkmark.arrow.trianglehead.counterclockwise" : symbolName
                )
            } else if hasPendingChanges {
                ApplyText()
            } else {
                Image(systemName: symbolName)
            }
        }
    }
    #endif
}

/// UIKit grays toolbar symbols through tint dimming while a sheet or alert is
/// up, but SwiftUI text ignores it, so Apply stayed black beside the grayed
/// icons (#931). The text follows UIKit's dimming state instead.
private struct ApplyText: View {
    @State private var isDimmed = false

    var body: some View {
        Text("Apply").fontWeight(.semibold)
            .fixedSize()
            .foregroundStyle(isDimmed ? .secondary : .primary)
            .background(TintDimmingReader(isDimmed: $isDimmed))
    }
}

private struct TintDimmingReader: UIViewRepresentable {
    @Binding var isDimmed: Bool

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = { dimmed in
            if isDimmed != dimmed { isDimmed = dimmed }
        }
    }

    final class ReaderView: UIView {
        var onChange: (Bool) -> Void = { _ in }

        // Reads the effective mode, inherited from the nearest ancestor that sets one.
        override func tintColorDidChange() {
            super.tintColorDidChange()
            onChange(tintAdjustmentMode == .dimmed)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onChange(tintAdjustmentMode == .dimmed)
        }
    }
}
#endif

/// Toolbar Apply control: applies pending changes or checks for updates.
/// While busy it shows a spinner, and a tap calls `onBusyTap` instead.
/// Applying without a check lives in the No Updates Found banner and the
/// Updates menu rather than a hidden 3-second hold (#999).
struct ApplyChangesButton<Label: View>: View {
    let isDisabled: Bool
    let hasPendingChanges: Bool
    var showsSpinner: Bool = true
    let onTap: () -> Void
    let onBusyTap: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button {
            isDisabled ? onBusyTap() : onTap()
        } label: {
            // Swap immediately without inheriting the toolbar glass-morph spring
            // so "Apply" never clips into "App" over the spinner as the capsule shrinks.
            Group {
                if isDisabled && showsSpinner {
                    ProgressView().controlSize(.small)
                } else {
                    label.opacity(isDisabled ? 0.4 : 1)
                }
            }
            .transaction { $0.animation = nil }
        }
        .accessibilityLabel(isDisabled ? Text("Updating…") : hasPendingChanges ? Text("Apply Changes") : Text("Check for Updates"))
        .help(isDisabled ? Text("Updating…") : hasPendingChanges ? Text("Apply your pending changes") : Text("Check for Updates"))
    }
}

/// A point-sized system font that still follows Dynamic Type, scaling with
/// the text style it sits beside.
private struct ScaledSystemFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    private let weight: Font.Weight

    init(size: CGFloat, weight: Font.Weight, relativeTo style: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

extension View {
    func scaledSystemFont(size: CGFloat, weight: Font.Weight = .regular, relativeTo style: Font.TextStyle = .body) -> some View {
        modifier(ScaledSystemFont(size: size, weight: weight, relativeTo: style))
    }
}

#if os(macOS)
/// Suppresses NSWindow's automatic titlebar bottom separator while a top banner
/// (such as PauseBlockingBanner) is mounted directly under the toolbar so
/// scrolling never shows two stacked horizontal rules (#1190).
private struct MacTitlebarSeparatorSuppression: NSViewRepresentable {
    let isSuppressed: Bool

    func makeNSView(context: Context) -> SeparatorSuppressorView {
        let view = SeparatorSuppressorView()
        view.isSuppressed = isSuppressed
        return view
    }

    func updateNSView(_ view: SeparatorSuppressorView, context: Context) {
        view.isSuppressed = isSuppressed
    }

    static func dismantleNSView(_ view: SeparatorSuppressorView, coordinator: ()) {
        view.releaseSuppression()
    }

    final class SeparatorSuppressorView: NSView {
        private static var activeTokensByWindow: [ObjectIdentifier: Set<UUID>] = [:]
        private let token = UUID()
        private weak var trackedWindow: NSWindow?

        var isSuppressed: Bool = false {
            didSet { reconcile() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reconcile()
        }

        func releaseSuppression() {
            if let trackedWindow {
                Self.setToken(token, active: false, for: trackedWindow)
                self.trackedWindow = nil
            }
        }

        private func reconcile() {
            let currentWindow = window
            if let trackedWindow, trackedWindow !== currentWindow {
                Self.setToken(token, active: false, for: trackedWindow)
                self.trackedWindow = nil
            }
            guard let currentWindow else { return }
            trackedWindow = currentWindow
            Self.setToken(token, active: isSuppressed, for: currentWindow)
        }

        private static func setToken(_ token: UUID, active: Bool, for window: NSWindow) {
            let key = ObjectIdentifier(window)
            var tokens = activeTokensByWindow[key] ?? []
            if active { tokens.insert(token) } else { tokens.remove(token) }
            activeTokensByWindow[key] = tokens.isEmpty ? nil : tokens
            window.titlebarSeparatorStyle = tokens.isEmpty ? .automatic : .none
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif
