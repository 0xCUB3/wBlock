//
//  LiquidGlassDesignSystem.swift
//  wBlock
//
//  Created by Alexander Skula on 10/9/25.
//

import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Surface Tokens

extension Color {
    /// The fill behind grouped rows. On iOS a flat 5% of the label color all
    /// but vanished on dark mode's black pages, so it uses the system fill
    /// for large shapes, which matches Settings cells in both appearances.
    static var groupFill: Color {
        #if os(iOS)
        Color(uiColor: .tertiarySystemFill)
        #else
        Color.primary.opacity(0.05)
        #endif
    }
}

// MARK: - Unified Motion & Geometry Tokens

/// Shared motion vocabulary across macOS, iOS, and iPadOS.
/// Spatial curves (`layout`, `accent`) automatically downgrade to `fade` under
/// Reduce Motion, and `spin` disables when `reduceMotion` is active.
enum Motion {
    enum Token {
        case micro
        case fade
        case layout
        case accent
        case spin

        var animation: Animation {
            switch self {
            case .micro: Motion.micro
            case .fade: Motion.fade
            case .layout: Motion.layout
            case .accent: Motion.accent
            case .spin: Motion.spin
            }
        }

        func resolved(reduceMotion: Bool) -> Animation? {
            guard reduceMotion else { return animation }
            switch self {
            case .micro, .fade: return Motion.fade
            case .layout, .accent: return Motion.fade
            case .spin: return nil
            }
        }
    }

    static let micro = Animation.easeOut(duration: 0.12)
    static let fade = Animation.easeInOut(duration: 0.2)
    static let layout = Animation.spring(response: 0.32, dampingFraction: 0.86)
    static let accent = Animation.spring(response: 0.46, dampingFraction: 0.82)
    static let spin = Animation.linear(duration: 1.05).repeatForever(autoreverses: false)
}

@discardableResult
func withMotion<Result>(
    _ token: Motion.Token,
    reduceMotion: Bool = false,
    _ body: () throws -> Result
) rethrows -> Result {
    try withAnimation(token.resolved(reduceMotion: reduceMotion), body)
}

private struct MotionAnimationModifier<V: Equatable>: ViewModifier {
    let token: Motion.Token
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(token.resolved(reduceMotion: reduceMotion), value: value)
    }
}

/// Platform-coherent continuous corner radius tokens enforcing `R_outer = R_inner + inset`.
enum DesignRadius {
    static var card: CGFloat {
        #if os(iOS)
        20
        #else
        14
        #endif
    }

    static var tile: CGFloat {
        #if os(iOS)
        20
        #else
        18
        #endif
    }

    static var control: CGFloat { 8 }

    static func concentric(outer: CGFloat, inset: CGFloat) -> CGFloat {
        max(0, outer - inset)
    }
}

/// Unified section header typography across Basic, Advanced, and Settings.
struct SectionHeaderText: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .textCase(nil)
    }
}

extension View {
    func motion<V: Equatable>(_ token: Motion.Token, value: V) -> some View {
        modifier(MotionAnimationModifier(token: token, value: value))
    }

    /// Cancels macOS grouped-Form section header padding so header cards align
    /// flush with the grouped cards below them.
    @ViewBuilder
    func formHeaderBleed() -> some View {
        #if os(macOS)
        self.padding(.horizontal, -10)
        #else
        self
        #endif
    }

    /// Caps content width on regular-width iPadOS displays so rows stay comfortably
    /// scannable instead of spanning 880+ pt edge-to-edge.
    @ViewBuilder
    func readableIPadContentWidth(maxWidth: CGFloat = 720) -> some View {
        #if os(iOS)
        modifier(ReadableIPadContentWidthModifier(maxWidth: maxWidth))
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct ReadableIPadContentWidthModifier: ViewModifier {
    let maxWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var containerWidth: CGFloat = 0

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *), horizontalSizeClass == .regular {
            let margin = containerWidth > maxWidth + 40
                ? ((containerWidth - maxWidth) / 2).rounded(.down)
                : 20
            content
                .contentMargins(.horizontal, margin, for: .scrollContent)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
        } else {
            content
        }
    }
}
#endif

extension View {
    @ViewBuilder
    func liquidGlassCompat(
        cornerRadius: CGFloat = DesignRadius.card,
        material: Material = .regularMaterial
    ) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.background(material, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
        }
        #else
        self.background(Color.groupFill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        #endif
    }
}

extension View {
    /// Liquid Glass buttons on iOS 26; the bordered styles elsewhere.
    @ViewBuilder
    func glassButtonStyleCompat(prominent: Bool = false) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
        #else
        if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        #endif
    }
}

/// On macOS, Search leads the actions (see `InlineGlassSearchField`), then
/// Show Enabled and Add as system toolbar items with the system's own sizing.
/// On iOS and iPadOS, Update/Apply sits alone at the leading edge. That is a
/// settled decision: do not regroup it with the trailing actions again.
struct ListActionsToolbar<Primary: View, Apply: View, Leading: View>: ViewModifier {
    @Binding var searchText: String
    @Binding var focusRequest: Bool
    @Binding var showEnabledOnly: Bool
    let searchPrompt: LocalizedStringKey
    /// Pending changes give Apply a bubble of its own (#1087, #1098).
    var splitsApply = false
    @ViewBuilder let primary: () -> Primary
    @ViewBuilder let apply: () -> Apply
    /// Pause Blocking. It lives here so iPhone search can clear it with the
    /// rest of the bar; a separate leading item left the field no room.
    @ViewBuilder let leading: () -> Leading
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var contentWidth: CGFloat = 0

    /// Opening keeps the system's pace; closing runs at half of it.
    private func setSearching(_ searching: Bool) {
        withAnimation(.smooth(duration: searching ? 0.5 : 0.25)) { focusRequest = searching }
    }
    #else
    @State private var isSearchOpen = false
    #endif

    /// A button-style toggle, so the system draws the selected state.
    private var filter: some View {
        Toggle(isOn: Binding(
            get: { showEnabledOnly },
            set: { newValue in
                guard newValue != showEnabledOnly else { return }
                showEnabledOnly = newValue
                Haptics.play(.toggle)
            }
        )) {
            Label("Show Enabled Only", systemImage: "line.3.horizontal.decrease")
        }
        .toggleStyle(.button)
        .help("Show Enabled Only")
    }

    func body(content: Content) -> some View {
        #if os(macOS)
        // Update sits on the leading edge as on iOS. Search stands alone, then
        // Show Enabled Only and Add share one bubble (#999).
        if #available(macOS 26.0, *) {
            content.toolbar {
                // Pause and Update are plain toolbar items, so AppKit draws
                // them in one capsule with its own per-item hover, like Show
                // Enabled Only and Add. AppKit gives a menu a capsule of its
                // own, so Pause is a button here, and Apply, a menu, splits
                // off while changes are pending (#1087).
                ToolbarItem(placement: .navigation) { leading() }
                    .toolbarVisibilityPriorityCompat(.high)
                ToolbarItem(placement: .navigation) { apply() }
                    .toolbarVisibilityPriorityCompat(.high)
                ToolbarItem(placement: .primaryAction) {
                    InlineGlassSearchField(text: $searchText, focusRequest: $focusRequest, isOpen: $isSearchOpen, prompt: searchPrompt)
                }
                .sharedBackgroundVisibility(isSearchOpen ? .hidden : .automatic)
                .toolbarVisibilityPriorityCompat(.high)
                ToolbarSpacer(.fixed, placement: .primaryAction)
                // Plain items like Pause and Update, so both bubbles get the
                // same spacing and the overflow menu names each one. A
                // ControlGroup padded its buttons wider and showed only icons
                // in the overflow (#1091).
                ToolbarItem(placement: .primaryAction) { filter }
                ToolbarItem(placement: .primaryAction) { primary() }
            }
            .toolbarBackground(.visible, for: .windowToolbar)
        } else {
            content.toolbar {
                ToolbarItem(placement: .navigation) { leading() }
                ToolbarItem(placement: .navigation) { apply() }
                ToolbarItem(placement: .primaryAction) {
                    ToolbarSearchField(text: $searchText, isExpanded: $focusRequest, prompt: searchPrompt)
                }
                ToolbarItem(placement: .primaryAction) { filter }
                ToolbarItem(placement: .primaryAction) { primary() }
            }
        }
        #else
        if #available(iOS 26.0, *) {
            content
                .toolbar {
                    if horizontalSizeClass != .regular, focusRequest {
                        ToolbarItem(placement: .topBarLeading) {
                            CompactToolbarSearchField(text: $searchText, prompt: searchPrompt)
                                .frame(width: max(0, contentWidth - 104), height: 36, alignment: .leading)
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                // The keyboard goes first, and at once: a swap made
                                // while it animates away rides its slower curve.
                                UIView.performWithoutAnimation {
                                    UIApplication.shared.sendAction(
                                        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                                }
                                DispatchQueue.main.async {
                                    searchText = ""
                                    setSearching(false)
                                }
                            } label: {
                                Label("Close", systemImage: "xmark")
                            }
                        }
                    } else {
                        ToolbarItem(placement: .topBarLeading) { leading() }
                        if splitsApply {
                            ToolbarSpacer(.fixed, placement: .topBarLeading)
                        }
                        ToolbarItem(placement: .topBarLeading) { apply() }
                            .toolbarVisibilityPriorityCompat(.high)
                        // Search, Show Enabled Only, Add: the Mac order (#999).
                        if horizontalSizeClass != .regular {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { setSearching(true) } label: {
                                    Label("Search", systemImage: "magnifyingglass")
                                }
                            }
                            ToolbarSpacer(.fixed, placement: .topBarTrailing)
                        }
                        // Show Enabled Only and Add share one bubble, as on the Mac (#1021).
                        ToolbarItem(placement: .topBarTrailing) { filter }
                        ToolbarItem(placement: .topBarTrailing) { primary() }
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        } else {
            // No `if` here: ToolbarContentBuilder can't branch before iOS 16 and
            // crashes on iOS 15.
            content.toolbar {
                ToolbarItem(placement: .navigationBarLeading) { leading() }
                ToolbarItem(placement: .navigationBarLeading) { apply() }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if horizontalSizeClass != .regular {
                        Button { focusRequest = true } label: {
                            Label("Search", systemImage: "magnifyingglass")
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) { filter }
                ToolbarItem(placement: .navigationBarTrailing) { primary() }
            }
        }
        #endif
    }
}

/// Basic mode toolbar: ONLY the leading `[Pause, Update]` capsule.
/// Kept as a separate modifier branched outside the toolbar builder so iOS 15
/// `ToolbarContentBuilder` never branches (#404).
struct BasicActionsToolbar<Apply: View, Leading: View>: ViewModifier {
    @ViewBuilder let apply: () -> Apply
    @ViewBuilder let leading: () -> Leading

    func body(content: Content) -> some View {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .navigation) { leading() }
                    .toolbarVisibilityPriorityCompat(.high)
                ToolbarItem(placement: .navigation) { apply() }
                    .toolbarVisibilityPriorityCompat(.high)
            }
            .toolbarBackground(.visible, for: .windowToolbar)
        } else {
            content.toolbar {
                ToolbarItem(placement: .navigation) { leading() }
                ToolbarItem(placement: .navigation) { apply() }
            }
        }
        #else
        if #available(iOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .topBarLeading) { leading() }
                ToolbarItem(placement: .topBarLeading) { apply() }
                    .toolbarVisibilityPriorityCompat(.high)
            }
        } else {
            content.toolbar {
                ToolbarItem(placement: .navigationBarLeading) { leading() }
                ToolbarItem(placement: .navigationBarLeading) { apply() }
            }
        }
        #endif
    }
}

#if os(iOS)
/// iPhone search on iOS 26 and later: a field that replaces the toolbar
/// buttons until Close. The system's minimized toolbar search can't be closed
/// reliably on iOS 27: its X loses taps to the neighboring buttons, and a
/// second open leaves a blank field with no X (#984).
private struct CompactToolbarSearchField: View {
    @Binding var text: String
    let prompt: LocalizedStringKey
    @FocusState private var isFocused: Bool

    var body: some View {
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
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Clear"))
            }
        }
        .padding(.horizontal, 12)
        .onAppear { isFocused = true }
    }
}
#endif

#if os(macOS)
/// Toolbar for pages pushed inside the navigation stack (Site Settings,
/// Element Zapper, Cosmetic Filtering, Logs); search is supplied separately by
/// `toolbarSearch`. Plain toolbar items, as on the list tabs (#1091): AppKit
/// gives neighbours one bubble with its own spacing and names each in the
/// overflow menu, where a ControlGroup padded the buttons wider (#1096).
struct MacPushedActionsToolbar<Actions: View>: ViewModifier {
    @ViewBuilder let actions: () -> Actions

    init(@ViewBuilder actions: @escaping () -> Actions) {
        self.actions = actions
    }

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup(placement: .automatic) { actions() }
        }
    }
}

/// Compact inline glass search on macOS 26 and the original toolbar field on older systems.
/// Requests are one-shot so menu and notification commands can focus the field repeatedly.
struct ToolbarSearchModifier: ViewModifier {
    @Binding var text: String
    @Binding var focusRequest: Bool
    let prompt: LocalizedStringKey
    @State private var isOpen = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .primaryAction) {
                    InlineGlassSearchField(text: $text, focusRequest: $focusRequest, isOpen: $isOpen, prompt: prompt)
                }
                .sharedBackgroundVisibility(isOpen ? .hidden : .automatic)
                // Its own bubble, as on the list tabs, not merged into the page's actions.
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
        } else {
            content.toolbar {
                ToolbarItem(placement: .automatic) {
                    ToolbarSearchField(text: $text, isExpanded: $focusRequest, prompt: prompt)
                }
            }
        }
    }
}

extension View {
    #if os(macOS)
    func toolbarSearch(
        text: Binding<String>,
        focusRequest: Binding<Bool>,
        prompt: LocalizedStringKey
    ) -> some View {
        modifier(ToolbarSearchModifier(text: text, focusRequest: focusRequest, prompt: prompt))
    }
    #endif
}

@available(macOS 26.0, *)
struct InlineGlassSearchField: View {
    @Binding var text: String
    @Binding var focusRequest: Bool
    /// True from the moment the field starts opening until it has fully closed.
    /// While closed, search is a plain toolbar button with the system's own
    /// bubble, hover, press, and spacing (#1014); the toolbar hides that bubble
    /// while this is true, since the field draws its own growing capsule.
    /// The toolbar resizes its item without animating, so the slot stays at full width
    /// until the capsule finishes collapsing and the capsule is pinned to its trailing edge.
    @Binding var isOpen: Bool
    let prompt: LocalizedStringKey

    @State private var isExpanded = false
    /// True only while the capsule is fully open. The toolbar magnifier stays where
    /// the button was and fades as the capsule moves; the field's own magnifier and
    /// placeholder fade in once it stops, so no glyph slides or resizes (#1027).
    @State private var isSettled = false
    @State private var focusRequests = 0
    @State private var isVisible = false
    @State private var fieldWidth: CGFloat = 140
    /// Search is the leftmost list action on macOS, and in a narrow window it moves
    /// to the far left and grows rightward. Both are deliberate and settled, chosen
    /// so the expand animation stays simple; do not "fix" either.
    ///
    /// Once the window is too narrow for the tab picker, AppKit moves this item to
    /// the leading edge of the toolbar and owns that slot. The slot then widens
    /// toward the trailing side, so the capsule has to grow from its leading edge
    /// to stay inside it. Keeping the field anchored on the right (where the button
    /// sits in a wide window) would mean animating against AppKit's placement: the
    /// toolbar resizes the item without animating, so a right-anchored capsule
    /// either jumps on the first frame, overruns its slot until layout catches up,
    /// or fights the toolbar's own relayout. Every attempt to fake it has done one
    /// of those. Growing from where AppKit already put the item is the only
    /// version that stays smooth, and smooth beats symmetric here.
    @State private var growsTrailing = false
    @State private var anchor = ToolbarItemAnchor()
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if isOpen {
                capsule
            } else {
                Button(action: expandAndFocus) {
                    Label(prompt, systemImage: "magnifyingglass")
                }
                .accessibilityValue(text)
                .help(prompt)
            }
        }
        .background(ToolbarItemAnchorReader(anchor: anchor))
        .onAppear {
            isVisible = true
            if !text.isEmpty { expand() }
            handleFocusRequest()
        }
        .onChangeCompat(of: text) { _, value in
            if !value.isEmpty { expand() }
        }
        .onChangeCompat(of: focusRequest) { _, requested in
            if requested { handleFocusRequest() }
        }
        .onChangeCompat(of: isFocused) { _, focused in
            if !focused && isVisible && isExpanded && text.isEmpty { collapse() }
        }
        .onDisappear {
            isVisible = false
            collapse()
        }
    }

    private var capsule: some View {
        HStack(spacing: 0) {
            // Keep the last field width during the capsule animation, but remove
            // the native text field while collapsed so it cannot install I-beam cursor rects.
            if isExpanded {
                HStack(spacing: 6) {
                    TextField(prompt, text: $text)
                        .font(.system(size: 13))
                        .textFieldStyle(.plain)
                        .focused($isFocused)
                        .onExitCommand {
                            text = ""
                            collapse()
                        }
                        .frame(maxWidth: .infinity)
                    if !text.isEmpty {
                        Button { text = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .noFocusRingCompat()
                        .help(String(localized: "Clear"))
                        .accessibilityLabel(Text("Clear"))
                        .transition(.opacity)
                    }
                }
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in
                    fieldWidth = width
                }
                .padding(.leading, 36)
                .padding(.trailing, 8)
                .opacity(isSettled || !text.isEmpty ? 1 : 0)
                .motion(.micro, value: isSettled)
            } else {
                Color.clear.frame(width: fieldWidth + 44)
            }
        }
        .frame(width: isExpanded ? Self.expandedWidth : 36, height: 36, alignment: buttonEdge)
        .clipShape(.capsule)
        .background {
            if isExpanded {
                ToolbarFieldFocuser(request: focusRequests, onClickOutside: {
                    guard isVisible, isExpanded, text.isEmpty else { return }
                    collapse()
                })
                    .frame(height: 36)
            }
        }
        .glassEffect(.regular.interactive(), in: .capsule)
        // The open field's magnifier sits on the leading edge in front of the text,
        // the way Notes and Mail place it. The toolbar one stays on the edge the
        // capsule is pinned to, where the button is.
        .overlay(alignment: .leading) {
            searchButton.buttonStyle(.plain)
        }
        .overlay(alignment: buttonEdge) {
            Image(systemName: "magnifyingglass")
                .imageScale(.large)
                .frame(width: 36, height: 36)
                .opacity(isExpanded ? 0 : 1)
                .motion(.micro, value: isExpanded)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .motion(.layout, value: isExpanded)
        .motion(.fade, value: text.isEmpty)
        .frame(width: Self.expandedWidth, alignment: buttonEdge)
    }

    private var searchButton: some View {
        Button(action: expandAndFocus) {
            Label(prompt, systemImage: "magnifyingglass")
                .labelStyle(.iconOnly)
                // Sized and tinted like the magnifier in a system search field.
                .imageScale(.large)
                .scaleEffect(0.78)
                .fixedSize()
                .foregroundStyle(.secondary)
                .opacity(isSettled ? 1 : 0)
                .motion(.micro, value: isSettled)
                .frame(width: 20, height: 36)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
        }
        .accessibilityValue(text)
        .help(prompt)
    }

    private static let expandedWidth: CGFloat = 180
    private static let duration = 0.32

    private var buttonEdge: Alignment { growsTrailing ? .leading : .trailing }

    private func handleFocusRequest() {
        guard focusRequest, isVisible else { return }
        expand()
        focusRequests += 1
        focusRequest = false
        DispatchQueue.main.async {
            guard isVisible, isExpanded else { return }
            isFocused = true
        }
    }

    /// Widens the slot first, without animation, so the capsule starts at the trailing
    /// edge and grows toward the leading side on the next pass.
    private func expand() {
        guard !isOpen else {
            isExpanded = true
            settle()
            return
        }
        growsTrailing = anchor.isInLeadingHalf
        isOpen = true
        DispatchQueue.main.async {
            guard isOpen else { return }
            isExpanded = true
            settle()
        }
    }

    private func settle() {
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0 : Self.duration)) {
            if isExpanded { isSettled = true }
        }
    }

    private func expandAndFocus() {
        expand()
        focusRequests += 1
        DispatchQueue.main.async {
            guard isVisible, isExpanded else { return }
            isFocused = true
        }
    }

    private func collapse() {
        isSettled = false
        isExpanded = false
        isFocused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduceMotion ? 0 : Self.duration)) {
            if !isExpanded { isOpen = false }
        }
    }
}

/// A toolbar search field in the shape the HIG expects on the Mac: the
/// magnifier sits inside an always-visible field, with a clear button once
/// there is text. Setting `isExpanded` moves keyboard focus into the field
/// (⌘F); it flips back to false once focus has been requested, so repeated
/// requests keep working.
struct ToolbarSearchField: View {
    @Binding var text: String
    @Binding var isExpanded: Bool
    var prompt: LocalizedStringKey = "Search"

    @FocusState private var isFocused: Bool
    @State private var focusRequests = 0
    @State private var usesCompactLayout = false
    @State private var isPopoverPresented = false

    @ViewBuilder
    var body: some View {
        if #available(macOS 13.0, *) {
            ViewThatFits(in: .horizontal) {
                searchField
                    .onAppear { usesCompactLayout = false }
                Button {
                    isExpanded = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .frame(width: 36, height: fieldHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(prompt)
                .help(prompt)
                .onAppear { usesCompactLayout = true }
            }
            .modifier(ToolbarSearchFieldChrome())
            .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
                searchField
                    .padding(8)
            }
            .onAppear { if isExpanded { requestFocus() } }
            .onChangeCompat(of: isExpanded) { _, wantsFocus in
                if wantsFocus { requestFocus() }
            }
        } else {
            searchField
                .modifier(ToolbarSearchFieldChrome())
                .onAppear { if isExpanded { requestFocus() } }
                .onChangeCompat(of: isExpanded) { _, wantsFocus in
                    if wantsFocus { requestFocus() }
                }
        }
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)

            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onExitCommand { dismissSearch() }

            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .noFocusRingCompat()
                .help(String(localized: "Clear"))
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 10)
        .frame(width: 200, height: fieldHeight)
        .contentShape(Rectangle())
        .background(ToolbarFieldFocuser(request: focusRequests))
        .motion(.micro, value: text.isEmpty)
    }

    private var fieldHeight: CGFloat {
        if #available(macOS 26.0, *) { return 36 }
        return 28
    }

    private func requestFocus() {
        focusRequests += 1
        if usesCompactLayout {
            isPopoverPresented = true
        }
        DispatchQueue.main.async { isExpanded = false }
    }

    private func dismissSearch() {
        text = ""
        isFocused = false
        isPopoverPresented = false
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}

/// The glass effect is applied to the field itself rather than to a shape in
/// its background. A glass shape placed in `.background` renders above the
/// field's text on macOS 26, hiding what the user types.
private struct ToolbarSearchFieldChrome: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .capsule)
        } else {
            content.background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
            )
        }
    }
}

/// Toolbar items live in AppKit's toolbar view hierarchy, where SwiftUI's
/// `@FocusState` does not reliably move the caret (#613). Each new focus
/// request makes the sibling NSTextField the first responder directly.
/// Where the collapsed search item sits in its window, read before it widens.
final class ToolbarItemAnchor {
    weak var view: NSView?

    var isInLeadingHalf: Bool {
        guard let view, let window = view.window else { return false }
        let midX = view.convert(view.bounds, to: nil).midX
        let leading = midX < window.frame.width / 2
        return window.windowTitlebarLayoutDirection == .rightToLeft ? !leading : leading
    }
}

private struct ToolbarItemAnchorReader: NSViewRepresentable {
    let anchor: ToolbarItemAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { anchor.view = nsView }
}

private struct ToolbarFieldFocuser: NSViewRepresentable {
    let request: Int
    let onClickOutside: (() -> Void)?

    init(request: Int, onClickOutside: (() -> Void)? = nil) {
        self.request = request
        self.onClickOutside = onClickOutside
    }

    final class Coordinator {
        var handledRequest = 0
        var pendingFocus: DispatchWorkItem?
        var eventMonitor: Any?
        var pendingOutsideClick: DispatchWorkItem?
        var onClickOutside: (() -> Void)?

        func installMouseMonitor(for view: NSView) {
            guard onClickOutside != nil, eventMonitor == nil else { return }
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak view, weak self] event in
                guard let view, let self else { return event }
                guard self.isOutside(event, view: view) else {
                    self.pendingOutsideClick?.cancel()
                    self.pendingOutsideClick = nil
                    return event
                }

                if event.type == .leftMouseDown {
                    // A blank click can omit mouseUp when the toolbar resizes;
                    // keep a deferred fallback, but give normal controls time
                    // to receive their mouseUp first.
                    self.pendingOutsideClick?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        self?.onClickOutside?()
                        self?.pendingOutsideClick = nil
                    }
                    self.pendingOutsideClick = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
                } else {
                    self.pendingOutsideClick?.cancel()
                    self.pendingOutsideClick = nil
                    // Let the clicked control finish its action before the toolbar resizes.
                    DispatchQueue.main.async { [weak self] in
                        self?.onClickOutside?()
                    }
                }
                return event
            }
        }

        private func isOutside(_ event: NSEvent, view: NSView) -> Bool {
            guard let window = view.window else { return false }
            let pointInWindow: NSPoint
            if let eventWindow = event.window {
                guard eventWindow === window || event.windowNumber == window.windowNumber else { return false }
                pointInWindow = event.locationInWindow
            } else {
                // Nil-window events are only trusted while this window is active,
                // and their location is interpreted in screen coordinates.
                guard window.isKeyWindow || window.isMainWindow,
                      window.frame.contains(event.locationInWindow) else { return false }
                pointInWindow = window.convertPoint(fromScreen: event.locationInWindow)
            }
            return !view.bounds.contains(view.convert(pointInWindow, from: nil))
        }

        func cancelPendingFocus() {
            pendingFocus?.cancel()
            pendingFocus = nil
        }

        func cancel() {
            cancelPendingFocus()
            pendingOutsideClick?.cancel()
            pendingOutsideClick = nil
            if let eventMonitor {
                NSEvent.removeMonitor(eventMonitor)
                self.eventMonitor = nil
            }
            onClickOutside = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.onClickOutside = onClickOutside
        context.coordinator.installMouseMonitor(for: view)
        if request > 0 {
            context.coordinator.handledRequest = request
            focusSibling(of: view, coordinator: context.coordinator, attemptsLeft: 10)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.onClickOutside = onClickOutside
        context.coordinator.installMouseMonitor(for: nsView)
        guard request != context.coordinator.handledRequest else { return }
        context.coordinator.handledRequest = request
        focusSibling(of: nsView, coordinator: context.coordinator, attemptsLeft: 10)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.cancel()
    }

    private func focusSibling(of view: NSView, coordinator: Coordinator, attemptsLeft: Int) {
        coordinator.cancelPendingFocus()
        let work = DispatchWorkItem { [weak view, weak coordinator] in
            guard let view, let coordinator,
                  coordinator.pendingFocus?.isCancelled == false else { return }
            guard let window = view.window else {
                if attemptsLeft > 0 {
                    self.focusSibling(of: view, coordinator: coordinator, attemptsLeft: attemptsLeft - 1)
                }
                return
            }
            guard window.isVisible, !view.isHiddenOrHasHiddenAncestor else { return }
            if let field = Self.textField(near: view) {
                window.makeFirstResponder(field)
            } else if attemptsLeft > 0 {
                self.focusSibling(of: view, coordinator: coordinator, attemptsLeft: attemptsLeft - 1)
            }
        }
        coordinator.pendingFocus = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60), execute: work)
    }

    private static func textField(near view: NSView) -> NSTextField? {
        var ancestor = view.superview
        while let current = ancestor {
            if let field = editableTextField(in: current) { return field }
            ancestor = current.superview
        }
        return nil
    }

    private static func editableTextField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews {
            if let field = editableTextField(in: subview) { return field }
        }
        return nil
    }
}

#endif

extension View {
    /// The title of a page pushed inside a tab. macOS hides the window title
    /// behind the tab picker, so it sits in the toolbar beside Back, the way
    /// System Settings shows it (#999).
    func pageTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .macToolbarTitle(title)
    }

    @ViewBuilder
    func macToolbarTitle(_ title: LocalizedStringKey) -> some View {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            toolbar {
                ToolbarItem(placement: .navigation) {
                    Text(title).font(.headline).fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
                // The first thing to go in a narrow window, ahead of the tabs.
                .toolbarVisibilityPriorityCompat(.low)
            }
        } else {
            toolbar {
                ToolbarItem(placement: .navigation) {
                    Text(title).font(.headline).fixedSize()
                }
            }
        }
        #else
        self
        #endif
    }
}
