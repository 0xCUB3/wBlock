//
//  SheetDesignSystem.swift
//  wBlock
//
//  Created by Alexander Skula on 10/1/25.
//

import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Design System Constants

enum SheetDesign {
    static let contentHorizontalPadding: CGFloat = 20
}

#if os(macOS)
extension View {
    /// Clamps a macOS sheet's size to the host window so its footer actions
    /// never overhang or get clipped below the window edge.
    func macSheetSize(width: CGFloat, idealHeight: CGFloat, minHeight: CGFloat = 420) -> some View {
        modifier(MacClampedSheetSizeModifier(width: width, idealHeight: idealHeight, minHeight: minHeight))
    }
}

private struct MacClampedSheetSizeModifier: ViewModifier {
    let width: CGFloat
    let idealHeight: CGFloat
    let minHeight: CGFloat

    private var clampedSize: CGSize {
        let host = NSApp.keyWindow?.sheetParent
            ?? NSApp.mainWindow
            ?? NSApp.keyWindow
            ?? NSApp.windows.first(where: { $0.canBecomeMain && $0.sheetParent == nil && $0.frame.height >= 200 })
        let hostSize = host?.contentLayoutRect.size
        let maxHeight = hostSize.map { max(minHeight, $0.height - 24) } ?? idealHeight
        let maxWidth = hostSize.map { max(400, $0.width - 32) } ?? width
        return CGSize(width: min(width, maxWidth), height: min(idealHeight, maxHeight))
    }

    func body(content: Content) -> some View {
        let size = clampedSize
        content.frame(width: size.width, height: size.height)
    }
}
#endif

// MARK: - Reusable Sheet Close Button

/// The shared dismiss control for every sheet and popover. It renders as an X
/// rather than a "Done" label (#619): the sheets it closes are read-only or
/// autosave, so there is nothing to confirm. The `action` may still flush
/// pending work (the code editor hands its text back before dismissing).
struct SheetDoneButton: View {
    let action: () -> Void

    @ViewBuilder
    var body: some View {
        // The native glass X on both platforms; macOS drew a filled circle
        // beside its glass source controls (#1089).
        if #available(iOS 26.0, macOS 26.0, *) {
            // A bare glyph makes the glass capsule shorter than the neighboring
            // text buttons; sizing the label to a text line and asking for a
            // circle keeps the X round and level with Save (cameren, Discord).
            Button(action: action) {
                Image(systemName: "xmark")
                    .font(.body.weight(.medium))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Close")
            .keyboardShortcut(.cancelAction)
        } else {
            filledCloseButton
        }
    }

    private var filledCloseButton: some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.gray)
                .font(.title2)
        }
        .buttonStyle(.plain)
        .noFocusRingCompat()
        .accessibilityLabel("Close")
        .keyboardShortcut(.cancelAction)
    }
}

// MARK: - Info sheet chrome

extension View {
    /// iPhone info sheets scroll their content directly under the grabber. The
    /// close button sits in the heading row the callers draw, on every platform,
    /// so there is no empty navigation bar above the title (#793). The title
    /// wraps beside the X instead of squeezing it (cameren, Discord). macOS
    /// popovers follow the content height up to a cap, then scroll, so content
    /// that grows while open (adding regional languages) stays reachable.
    @ViewBuilder
    func infoSheetChromeCompat(onDismiss: @escaping () -> Void) -> some View {
        #if os(iOS)
        ScrollView {
            self.frame(maxWidth: .infinity, alignment: .leading)
        }
        .opaqueSheetBackgroundCompat()
        #else
        InfoContentScrollView { self }.frame(width: 420)
        #endif
    }
}

// MARK: - Fixed-header info sheets

/// An info sheet keeps its title and dismiss control outside the scroll view.
struct InfoSheetContainer<Header: View, Content: View>: View {
    var fixedHeight: CGFloat? = nil
    let header: () -> Header
    let content: () -> Content

    init(
        fixedHeight: CGFloat? = nil,
        @ViewBuilder header: @escaping () -> Header,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.fixedHeight = fixedHeight
        self.header = header
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            header()
                .frame(maxWidth: .infinity, alignment: .leading)
            ScrollView {
                scrollContent
                    #if os(iOS)
                    .padding(.top, 4)
                    #endif
            }
            .scrollBounceAlwaysCompat()
            // An inset reserves space but still lets rows draw behind the
            // header. Clip top and sides (including Duo's side bars) while
            // letting the scroll viewport extend to the sheet's bottom edge.
            #if os(iOS)
            .clipShape(InfoSheetScrollClipShape())
            #else
            .clipped()
            #endif
        }
        #if os(macOS)
        .modifier(InfoPopoverHeightModifier(fixedHeight: fixedHeight))
        #else
        .opaqueSheetBackgroundCompat()
        #endif
    }

    private var scrollContent: some View {
        VStack(alignment: .leading, spacing: 16) { content() }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SheetDesign.contentHorizontalPadding)
            .padding(.bottom, SheetDesign.contentHorizontalPadding)
    }
}

#if os(iOS)
/// Clips the scroll viewport along its top and horizontal edges while leaving
/// the bottom open so rows flow cleanly through the bottom safe area into the
/// sheet's rounded lower edge instead of cutting off above it.
private struct InfoSheetScrollClipShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 512))
    }
}
#endif

#if os(macOS)
private struct InfoPopoverHeightModifier: ViewModifier {
    let fixedHeight: CGFloat?

    func body(content: Content) -> some View {
        if let fixedHeight {
            content.frame(height: fixedHeight)
        } else {
            content.infoPopoverHeightCap()
        }
    }
}
#endif

#if os(iOS)
extension View {
    /// iPad form sheets are glass on iOS 26, so the green toggles beneath tinted
    /// them in dark mode, and their text flashed from gray to its real color as
    /// the glass settled (cameren, Discord). Match the opaque iPhone sheet.
    @ViewBuilder
    func opaqueSheetBackgroundCompat() -> some View {
        if #available(iOS 16.4, *) {
            presentationBackground(Color(uiColor: .systemBackground))
        } else {
            self
        }
    }

    /// Presents filter and userscript info sheets at medium height first, then
    /// expands to large on drag or tap to reveal full details and actions (#1168).
    @ViewBuilder
    func expandableInfoSheetPresentationCompat(
        isExpanded: Binding<Bool>,
        allowsCompactScroll: Bool = false
    ) -> some View {
        if #available(iOS 16.0, *) {
            modifier(ExpandableInfoSheetDetentsModifier(
                isExpanded: isExpanded,
                allowsCompactScroll: allowsCompactScroll
            ))
        } else {
            self
        }
    }
}

@available(iOS 16.0, *)
private struct ExpandableInfoSheetDetentsModifier: ViewModifier {
    @Binding var isExpanded: Bool
    var allowsCompactScroll: Bool = false
    @State private var selectedDetent: PresentationDetent = .medium
    @State private var allowsDetentGestureExpand = false
    @State private var detentSyncNonce = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        Group {
            if #available(iOS 16.4, *) {
                content
                    .presentationContentInteraction(isExpanded || allowsCompactScroll ? .scrolls : .resizes)
            } else {
                content
            }
        }
        .background(SheetDetentSynchronizer(isExpanded: isExpanded, syncNonce: detentSyncNonce))
        .presentationDetents([.medium, .large], selection: $selectedDetent)
        .presentationDragIndicator(.visible)
        .onAppear {
            allowsDetentGestureExpand = false
            let initial: PresentationDetent = isExpanded ? .large : .medium
            if selectedDetent != initial {
                selectedDetent = initial
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                allowsDetentGestureExpand = true
            }
        }
        .onChangeCompat(of: isExpanded) { _, expanded in
            let target: PresentationDetent = expanded ? .large : .medium
            if selectedDetent != target {
                selectedDetent = target
            }
        }
        .onChangeCompat(of: selectedDetent) { _, detent in
            if detent == .large, !isExpanded {
                guard allowsDetentGestureExpand else {
                    selectedDetent = .medium
                    detentSyncNonce += 1
                    return
                }
                withMotion(.layout, reduceMotion: reduceMotion) {
                    isExpanded = true
                }
            } else if detent == .medium, isExpanded {
                withMotion(.layout, reduceMotion: reduceMotion) {
                    isExpanded = false
                }
            }
        }
    }
}

/// Ensures programmatic `isExpanded` transitions animate the hosting
/// `UISheetPresentationController` to the matching detent even when SwiftUI
/// drops a `presentationDetents(selection:)` update alongside a
/// `presentationContentInteraction` change.
@available(iOS 16.0, *)
private struct SheetDetentSynchronizer: UIViewControllerRepresentable {
    let isExpanded: Bool
    let syncNonce: Int

    final class Coordinator {
        var lastRequestedExpanded: Bool
        var lastSyncNonce: Int
        init(isExpanded: Bool, syncNonce: Int) {
            lastRequestedExpanded = isExpanded
            lastSyncNonce = syncNonce
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isExpanded: isExpanded, syncNonce: syncNonce)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.isUserInteractionEnabled = false
        controller.view.backgroundColor = .clear
        return controller
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        guard context.coordinator.lastRequestedExpanded != isExpanded
            || context.coordinator.lastSyncNonce != syncNonce else { return }
        context.coordinator.lastRequestedExpanded = isExpanded
        context.coordinator.lastSyncNonce = syncNonce
        let target: UISheetPresentationController.Detent.Identifier = isExpanded ? .large : .medium
        DispatchQueue.main.async {
            var current: UIViewController? = uiViewController
            while let vc = current {
                if let sheet = vc.sheetPresentationController {
                    if sheet.selectedDetentIdentifier != target {
                        sheet.animateChanges {
                            sheet.selectedDetentIdentifier = target
                        }
                    }
                    break
                }
                current = vc.parent
            }
        }
    }
}

/// Compact prompt shown at medium detent to reveal full metadata and actions.
struct InfoSheetExpandButton: View {
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.play(.tap)
            action()
        } label: {
            HStack {
                Text("More Details & Actions")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

#endif

struct InfoSheetHeader<Title: View>: View {
    let title: () -> Title
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            title()
                .frame(maxWidth: .infinity, alignment: .leading)
            SheetDoneButton(action: onDismiss)
                .fixedSize()
        }
        .padding(.horizontal, SheetDesign.contentHorizontalPadding)
        .padding(.top, SheetDesign.contentHorizontalPadding)
        .padding(.bottom, 12)
    }
}

struct InfoSheetTabOption<Selection: Hashable>: Identifiable {
    let value: Selection
    let title: LocalizedStringKey

    var id: Selection { value }

    init(_ title: LocalizedStringKey, value: Selection) {
        self.title = title
        self.value = value
    }
}

/// Full-width segmented page switcher for info popovers and sheets.
/// Renders a full-width interactive Liquid Glass capsule control on macOS 26+
/// with a persistent sliding glass thumb and drag-to-scrub gesture matching iOS.
struct InfoSheetTabPicker<Selection: Hashable>: View {
    @Binding var selection: Selection
    let options: [InfoSheetTabOption<Selection>]

    #if os(macOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragThumbX: CGFloat?
    @State private var isThumbLifted = false
    @State private var liftResetTask: Task<Void, Never>?
    #endif

    var body: some View {
        #if os(macOS)
        if #available(macOS 26.0, *) {
            macGlassPicker
        } else {
            nativePicker
                .frame(maxWidth: .infinity)
        }
        #else
        nativePicker
        #endif
    }

    private var nativePicker: some View {
        Picker("Section", selection: $selection) {
            ForEach(options) { option in
                Text(option.title).tag(option.value)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    #if os(macOS)
    @available(macOS 26.0, *)
    private var macGlassPicker: some View {
        let count = max(options.count, 1)
        let selectedIndex = options.firstIndex(where: { $0.value == selection }) ?? 0

        return GeometryReader { geo in
            let inset: CGFloat = 3
            let innerWidth = max(0, geo.size.width - inset * 2)
            let segmentWidth = innerWidth / CGFloat(count)
            let thumbHeight = max(0, geo.size.height - inset * 2)
            let restingX = inset + CGFloat(selectedIndex) * segmentWidth
            let currentX = dragThumbX ?? restingX
            let visualIndex: Int = {
                guard let dragThumbX, segmentWidth > 0 else { return selectedIndex }
                let center = dragThumbX - inset + segmentWidth * 0.5
                return min(max(Int(floor(center / segmentWidth)), 0), count - 1)
            }()
            let lifted = !reduceMotion && (dragThumbX != nil || isThumbLifted)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.07))

                GlassEffectContainer(spacing: 0) {
                    Color.clear
                        .frame(width: segmentWidth, height: thumbHeight)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .scaleEffect(x: lifted ? 1.05 : 1.0, y: lifted ? 1.12 : 1.0)
                        .offset(x: currentX)
                        .animation(
                            (dragThumbX != nil ? Motion.Token.micro : Motion.Token.layout).resolved(reduceMotion: reduceMotion),
                            value: currentX
                        )
                        .motion(.layout, value: lifted)
                }
                .allowsHitTesting(false)

                HStack(spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                        let isSelected = index == visualIndex
                        if index > 0 {
                            let prevSelected = (index - 1) == visualIndex
                            Capsule()
                                .fill(Color.primary.opacity(0.14))
                                .frame(width: 1, height: 14)
                                .opacity(isSelected || prevSelected ? 0 : 1)
                                .motion(.fade, value: visualIndex)
                        }
                        Button {
                            selectOption(option.value)
                        } label: {
                            Text(option.title)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .padding(.horizontal, 10)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .noFocusRingCompat()
                        .accessibilityAddTraits(option.value == selection ? .isSelected : [])
                    }
                }
                .padding(inset)
                .zIndex(1)
            }
            .contentShape(Capsule())
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .local)
                    .onChanged { value in
                        guard segmentWidth > 0 else { return }
                        let minX = inset
                        let maxX = inset + CGFloat(count - 1) * segmentWidth
                        let rawX = value.location.x - segmentWidth * 0.5
                        dragThumbX = min(max(rawX, minX), maxX)
                    }
                    .onEnded { value in
                        guard segmentWidth > 0 else {
                            dragThumbX = nil
                            return
                        }
                        let idx = min(max(Int(floor((value.location.x - inset) / segmentWidth)), 0), count - 1)
                        let target = options[idx].value
                        dragThumbX = nil
                        selectOption(target)
                    }
            )
        }
        .frame(height: 34)
        .frame(maxWidth: .infinity)
        .onDisappear {
            liftResetTask?.cancel()
            liftResetTask = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Section"))
    }

    @available(macOS 26.0, *)
    private func selectOption(_ target: Selection) {
        guard selection != target else { return }
        if !reduceMotion {
            liftResetTask?.cancel()
            isThumbLifted = true
            liftResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 170_000_000)
                guard !Task.isCancelled else { return }
                isThumbLifted = false
            }
        }
        withMotion(.layout, reduceMotion: reduceMotion) {
            selection = target
        }
    }
    #endif
}

// MARK: - Reusable Sheet Header

struct SheetHeader: View {
    let title: Text
    let isLoading: Bool
    let onDismiss: () -> Void

    init(title: String, isLoading: Bool = false, onDismiss: @escaping () -> Void) {
        self.init(Text(LocalizedStringKey(title)), isLoading: isLoading, onDismiss: onDismiss)
    }

    /// For user-supplied names, which must not be read as keys or Markdown.
    init(verbatim title: String, isLoading: Bool = false, onDismiss: @escaping () -> Void) {
        self.init(Text(verbatim: title), isLoading: isLoading, onDismiss: onDismiss)
    }

    private init(_ title: Text, isLoading: Bool, onDismiss: @escaping () -> Void) {
        self.title = title
        self.isLoading = isLoading
        self.onDismiss = onDismiss
    }

    var body: some View {
        HStack {
            title
                .font(.title2)
                .fontWeight(.semibold)
                .lineLimit(1)
            Spacer()
            dismissControl
                .disabled(isLoading)
                .opacity(isLoading ? 0 : 1)
                .accessibilityHidden(isLoading)
                .transaction { $0.animation = nil }
        }
        .padding(.horizontal, SheetDesign.contentHorizontalPadding)
        .padding(.top, SheetDesign.contentHorizontalPadding)
        // Keeps the form's edge off the title and X, like InfoSheetHeader (Strawberry, Discord).
        .padding(.bottom, 12)
    }

    private var dismissControl: some View {
        SheetDoneButton(action: onDismiss)
    }
}

// MARK: - Reusable Bottom Toolbar

struct SheetBottomToolbar<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 12) {
            content
        }
        .padding(.horizontal, SheetDesign.contentHorizontalPadding)
        .padding(.top, 12)
        .padding(.bottom, SheetDesign.contentHorizontalPadding)
        .background(Color.clear)
    }
}

// MARK: - Sheet Container

enum SheetFill {
    /// Form-style sheets: gray grouped canvas with inset white cards.
    case grouped
    /// Apply Changes-style sheets: one continuous systemBackground card.
    case system
    /// No opaque fill — system sheet chrome (liquid glass) shows through.
    case clear
}

struct SheetContainer<Content: View>: View {
    typealias Fill = SheetFill

    var fill: Fill = .grouped
    let content: Content

    init(fill: Fill = .grouped, @ViewBuilder content: () -> Content) {
        self.fill = fill
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        #if os(iOS)
        .background { fillBackground }
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private var fillBackground: some View {
        switch fill {
        case .grouped:
            Color(.systemGroupedBackground).ignoresSafeArea()
        case .system:
            Color(uiColor: .systemBackground).ignoresSafeArea()
        case .clear:
            EmptyView()
        }
    }
    #endif
}

// MARK: - Form Action Sheet

/// Modal form sheet with Cancel and a primary confirmation action. Uses a
/// navigation bar on iOS and the same borderless top title + bottom action bar
/// chrome as `AddContentSheet` on macOS (avoiding NavigationStack's leading
/// title inset and bottom toolbar divider line).
struct FormActionSheet<Content: View>: View {
    let title: LocalizedStringKey
    let submitTitle: LocalizedStringKey
    let isSubmitDisabled: Bool
    let onCancel: () -> Void
    let onSubmit: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(iOS)
        CompatibleNavigationStack {
            content()
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(submitTitle, action: onSubmit)
                            .disabled(isSubmitDisabled)
                    }
                }
        }
        #else
        SheetContainer {
            Text(title)
                .font(.headline)
                .padding([.horizontal, .top], SheetDesign.contentHorizontalPadding)
                .padding(.bottom, 12)
            content()
            SheetBottomToolbar {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(submitTitle, action: onSubmit)
                    .primaryActionButtonStyle()
                    .disabled(isSubmitDisabled)
                    .keyboardShortcut(.defaultAction)
            }
        }
        #endif
    }
}

// MARK: - Standard Button Styles

extension View {
    /// Large on iOS. macOS keeps the regular size, which draws a rounded
    /// rectangle like its other buttons; large ones are capsules (#1092).
    func primaryActionButtonStyle() -> some View {
        #if os(iOS)
        self.buttonStyle(.borderedProminent).controlSize(.large)
        #else
        self.buttonStyle(.borderedProminent)
        #endif
    }
}
