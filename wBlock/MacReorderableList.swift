#if os(macOS)
import AppKit
import SwiftUI

/// Adjacent native cells share a material card without sharing a drag view.
struct MacListCardShape: Shape {
    var roundsTop: Bool
    var roundsBottom: Bool

    func path(in rect: CGRect) -> Path {
        let radius = min(12, min(rect.width, rect.height) / 2)
        var path = Path(roundedRect: rect, cornerRadius: radius)
        if !roundsTop { path.addRect(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: radius)) }
        if !roundsBottom { path.addRect(CGRect(x: rect.minX, y: rect.maxY - radius, width: rect.width, height: radius)) }
        return path
    }
}

@MainActor final class MacListRowPressState: ObservableObject {
    @Published var isPressed = false
}

private struct MacListRowPressStateKey: EnvironmentKey {
    static let defaultValue: MacListRowPressState? = nil
}

extension EnvironmentValues {
    var macListRowPressState: MacListRowPressState? {
        get { self[MacListRowPressStateKey.self] }
        set { self[MacListRowPressStateKey.self] = newValue }
    }
}

private struct MacListRowPressHighlightView<Content: View>: View {
    @ObservedObject var state: MacListRowPressState
    let content: Content

    var body: some View {
        content
            .opacity(state.isPressed ? 0.5 : 1)
            .motion(.micro, value: state.isPressed)
    }
}

private struct MacListRowPressHighlightModifier: ViewModifier {
    @Environment(\.macListRowPressState) private var pressState

    func body(content: Content) -> some View {
        if let pressState {
            MacListRowPressHighlightView(state: pressState, content: content)
        } else {
            content
        }
    }
}

extension View {
    /// Mirrors SwiftUI's `.buttonStyle(.plain)` press dimming on the text area
    /// of clickable `MacReorderableList` rows without interfering with drags.
    func macListRowPressHighlight() -> some View {
        modifier(MacListRowPressHighlightModifier())
    }
}

/// Give SwiftUI a finite width when AppKit asks for the row's intrinsic height.
/// An unconstrained hosting view reports a single-line height even when its text wraps.
final class MacListHostingView: NSHostingView<AnyView> {
    let pressState = MacListRowPressState()
    private var content = AnyView(EmptyView())

    func setContent(_ content: AnyView) {
        self.content = content
        updateWidth()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = frame.width != newSize.width
        super.setFrameSize(newSize)
        if widthChanged { updateWidth() }
    }

    private func updateWidth() {
        let sized = bounds.width > 0 ? AnyView(content.frame(width: bounds.width)) : content
        rootView = AnyView(sized.environment(\.macListRowPressState, pressState))
        invalidateIntrinsicContentSize()
    }
}

struct MacListRow {
    enum ID: Hashable { case item(UUID, String?), decoration(String) }
    let id: ID
    let movableID: UUID?
    /// False keeps the row in its own section, like a section that disallows cross-section moves.
    var leavesSection = true
    var onTap: (() -> Void)? = nil
    let content: AnyView

    init<Content: View>(_ id: UUID, movable: Bool = true, leavesSection: Bool = true, group: String? = nil,
                        onTap: (() -> Void)? = nil,
                        @ViewBuilder content: () -> Content) {
        self.id = .item(id, group)
        movableID = movable ? id : nil
        self.leavesSection = leavesSection
        self.onTap = onTap
        self.content = AnyView(content())
    }

    init<Content: View>(decoration id: String, @ViewBuilder content: () -> Content) {
        self.id = .decoration(id)
        movableID = nil
        self.onTap = nil
        self.content = AnyView(content())
    }
}

struct MacListSection {
    let id: String
    let header: AnyView
    var rows: [MacListRow]
    var acceptsMoves = true
    var allowsCrossSectionMoves = true
    /// An empty section keeps its drop target but shows its header only while a row is dragged.
    var revealsOnlyWhileDragging = false
}

/// Rows draw under the bottom content inset, but NSClipView stops hit testing
/// there, so the visible part of an edge row ignored clicks (#1006).
final class MacListClipView: NSClipView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let hit = super.hitTest(point) { return hit }
        guard frame.contains(point), let documentView else { return nil }
        return documentView.hitTest(convert(point, from: superview))
    }
}

/// Rows that cannot move never enter AppKit's drag machinery. Refusing only
/// in `pasteboardWriterForItem` is too late: by then the outline has hidden the
/// pressed row for its drag image, and with no session to end, nothing shows
/// it again until another drag finishes (#834).
final class MacReorderableOutlineView: NSOutlineView {
    var canDragRow: (Int) -> Bool = { _ in true }
    var canTapRow: (Int) -> Bool = { _ in false }
    var shouldIgnoreTapRow: (Int, Int) -> Bool = { _, _ in false }
    private var clampingScroll = false
    private var liveScrolling = false
    private var pressedRow: Int?
    private var ignoredTapEventNumber: Int?

    var isIgnoringCurrentTap: Bool { ignoredTapEventNumber != nil }

    func setRowPressed(_ rowIndex: Int, _ pressed: Bool) {
        if pressed {
            guard rowIndex >= 0, canTapRow(rowIndex),
                  let hosted = view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? MacListHostingView
            else { return }
            if pressedRow != rowIndex { clearPressedRow() }
            pressedRow = rowIndex
            hosted.pressState.isPressed = true
        } else if pressedRow == rowIndex {
            clearPressedRow()
        }
    }

    func clearPressedRow() {
        guard let rowIndex = pressedRow else { return }
        pressedRow = nil
        if let hosted = view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? MacListHostingView {
            hosted.pressState.isPressed = false
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.control) else {
            super.mouseDown(with: event)
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        let rowIndex = row(at: point)
        if rowIndex >= 0, shouldIgnoreTapRow(rowIndex, event.eventNumber) {
            ignoredTapEventNumber = event.eventNumber
            defer { ignoredTapEventNumber = nil }
            super.mouseDown(with: event)
            return
        }
        if rowIndex >= 0, canTapRow(rowIndex) {
            setRowPressed(rowIndex, true)
        }
        defer { clearPressedRow() }
        super.mouseDown(with: event)
    }

    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        rowIndexes.allSatisfy(canDragRow)
            && super.canDragRows(with: rowIndexes, at: mouseDownPoint)
    }

    /// Automatic row heights can shrink the document after the user has
    /// already scrolled to its old end. Reconcile that asynchronous frame
    /// change without disturbing valid scrolling or drag tracking.
    override func layout() {
        super.layout()
        clampEnclosingScrollPosition()
    }

    var widthChanged: () -> Void = {}
    var appearanceChanged: () -> Void = {}

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        appearanceChanged()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        if oldSize.width != newSize.width { widthChanged() }
        guard newSize.height < oldSize.height else { return }
        DispatchQueue.main.async { [weak self] in
            self?.clampEnclosingScrollPosition()
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        widthChanged()
    }

    // Elastic bounce and momentum briefly sit outside the document; clamping
    // then fights AppKit and stutters. Reconcile once the gesture ends.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installKeyScrollMonitor()
        // Remove only these names: NSTableView registers its own observers on self.
        let names = [NSScrollView.willStartLiveScrollNotification, NSScrollView.didEndLiveScrollNotification]
        names.forEach { NotificationCenter.default.removeObserver(self, name: $0, object: nil) }
        guard let scroll = enclosingScrollView else { return }
        names.forEach {
            NotificationCenter.default.addObserver(self, selector: #selector(liveScrollChanged), name: $0, object: scroll)
        }
    }

    // Rows host SwiftUI controls, so the outline is rarely first responder and
    // the keyboard would not scroll the page. Arrow keys, Page Up/Down,
    // Home/End, and Command with Up/Down scroll it unless text is being edited.
    private var keyMonitor: Any?

    private func installKeyScrollMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.scroll(for: event) else { return event }
            return nil
        }
    }

    private func scroll(for event: NSEvent) -> Bool {
        guard let window, event.window === window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
              !(window.firstResponder is NSText || window.firstResponder is NSTextField),
              let scroll = enclosingScrollView else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.isSubset(of: [.command, .function, .numericPad]) else { return false }
        let command = flags.contains(.command)
        let clip = scroll.contentView
        let visible = clip.bounds
        let line = max(scroll.verticalLineScroll, 40)
        let page = max(visible.height - line, line)
        let far = (scroll.documentView?.frame.height ?? 0) + visible.height
        let delta: CGFloat
        switch (event.keyCode, command) {
        case (126, false): delta = -line
        case (125, false): delta = line
        case (116, false): delta = -page
        case (121, false): delta = page
        case (126, true), (115, false): delta = -far
        case (125, true), (119, false): delta = far
        default: return false
        }
        var target = visible
        target.origin.y += delta
        let origin = clip.constrainBoundsRect(target).origin
        guard abs(origin.y - visible.origin.y) > 0.5 else { return true }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            clip.animator().setBoundsOrigin(origin)
        }
        scroll.reflectScrolledClipView(clip)
        return true
    }

    @objc private func liveScrollChanged(_ note: Notification) {
        liveScrolling = note.name == NSScrollView.willStartLiveScrollNotification
        if !liveScrolling { clampEnclosingScrollPosition() }
    }

    private func clampEnclosingScrollPosition() {
        guard !clampingScroll, !liveScrolling, let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let current = clip.bounds
        let constrained = clip.constrainBoundsRect(current)
        guard abs(current.origin.y - constrained.origin.y) > 0.5 else { return }
        clampingScroll = true
        defer { clampingScroll = false }
        clip.scroll(to: constrained.origin)
        scroll.reflectScrolledClipView(clip)
    }
}

struct MacListMove: Equatable {
    let itemID: UUID
    let sectionID: String
    let orderedIDs: [UUID]

    static func proposed(itemID: UUID, sectionID: String, childIndex: Int,
                         sections: [MacListSection]) -> Self? {
        guard let source = sections.first(where: { $0.rows.contains(where: { $0.movableID == itemID }) }),
              let row = source.rows.first(where: { $0.movableID == itemID }),
              let destination = sections.first(where: { $0.id == sectionID }),
              destination.acceptsMoves,
              source.id == destination.id
                || (row.leavesSection && source.allowsCrossSectionMoves && destination.allowsCrossSectionMoves)
        else { return nil }
        let rows = destination.rows
        let index = childIndex == NSOutlineViewDropOnItemIndex ? rows.count : childIndex
        guard (0...rows.count).contains(index), rows.allSatisfy({ $0.movableID != nil }) else { return nil }
        let oldIDs = rows.compactMap(\.movableID)
        let insertion = index - oldIDs.prefix(index).filter { $0 == itemID }.count
        var ids = oldIDs.filter { $0 != itemID }
        ids.insert(itemID, at: insertion)
        guard ids != oldIDs else { return nil }
        return Self(itemID: itemID, sectionID: sectionID, orderedIDs: ids)
    }
}

/// AppKit owns the drag session, row images, insertion gap, disclosure, and scrolling.
/// SwiftUI supplies cell content and commits a move only after an accepted drop.
struct MacReorderableList: NSViewRepresentable {
    /// Bottom clearance shared by every macOS tab's scroll surface.
    static let nativeListBottomInset: CGFloat = 16

    var sections: [MacListSection]
    let header: AnyView?
    var emptyContent: AnyView? = nil
    var scrollToTopToken: Int = 0
    let onMove: (MacListMove) -> Bool
    private var topContentInset: CGFloat? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    init(
        sections: [MacListSection], header: AnyView? = nil, emptyContent: AnyView? = nil,
        scrollToTopToken: Int = 0,
        onMove: @escaping (MacListMove) -> Bool
    ) {
        self.sections = sections
        self.header = header
        self.emptyContent = emptyContent
        self.scrollToTopToken = scrollToTopToken
        self.onMove = onMove
    }

    /// Extend the native scroll surface under the toolbar while preserving
    /// SwiftUI's content clearance, including any pause banner above the list.
    func scrollingUnderToolbar() -> some View {
        GeometryReader { geometry in
            var list = self
            list.topContentInset = geometry.safeAreaInsets.top
            return list.ignoresSafeArea(.container, edges: .top)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// The list fills what it is offered. Without this SwiftUI asks the scroll
    /// view for its fitting size on every layout, which loads Auto Layout
    /// constraints for every hosted row and took about a third of the main
    /// thread while scrolling and switching tabs.
    @available(macOS 13.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.contentView = MacListClipView()
        let outline = MacReorderableOutlineView()
        outline.canDragRow = { [weak coordinator = context.coordinator, weak outline] row in
            guard let coordinator, let outline, let item = outline.item(atRow: row) else { return false }
            return coordinator.movableID(for: item) != nil
        }
        outline.canTapRow = { [weak coordinator = context.coordinator, weak outline] row in
            guard let coordinator, let outline, let item = outline.item(atRow: row) else { return false }
            return coordinator.hasTapAction(for: item)
        }
        outline.shouldIgnoreTapRow = { [weak coordinator = context.coordinator, weak outline] row, eventNumber in
            guard let coordinator, let outline, let item = outline.item(atRow: row) else { return false }
            return coordinator.isClosingPopoverClick(for: item, eventNumber: eventNumber)
        }
        let column = NSTableColumn(identifier: .init("content"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .plain
        outline.backgroundColor = .clear
        outline.indentationPerLevel = 0
        outline.intercellSpacing = .zero
        outline.selectionHighlightStyle = .none
        outline.allowsEmptySelection = true
        outline.allowsMultipleSelection = false
        // Rows are measured up front: automatic heights start from an estimate
        // and resize the document as each row scrolls in, which stutters.
        outline.widthChanged = { [weak coordinator = context.coordinator] in coordinator?.widthChanged() }
        outline.appearanceChanged = { [weak coordinator = context.coordinator] in coordinator?.appearanceChanged() }
        outline.floatsGroupRows = false
        outline.verticalMotionCanBeginDrag = true
        outline.draggingDestinationFeedbackStyle = .gap
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        outline.registerForDraggedTypes([Coordinator.dragType])
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.action = #selector(Coordinator.rowClicked(_:))
        scroll.documentView = outline
        context.coordinator.outline = outline
        context.coordinator.update(self, environment: context.environment)
        // Standalone lists use AppKit insets; toolbar callers supply SwiftUI's safe area.
        scroll.additionalSafeAreaInsets.bottom = Self.nativeListBottomInset
        updateContentInsets(scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        updateContentInsets(scroll)
        context.coordinator.update(self, environment: context.environment)
        if scrollToTopToken != context.coordinator.lastScrollToTopToken {
            context.coordinator.lastScrollToTopToken = scrollToTopToken
            let origin = scroll.contentView.bounds.origin
            scroll.contentView.scroll(to: NSPoint(x: origin.x, y: -scroll.contentInsets.top))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    private func updateContentInsets(_ scroll: NSScrollView) {
        guard let topContentInset,
              scroll.automaticallyAdjustsContentInsets
                || scroll.contentInsets.top != topContentInset
                || scroll.contentInsets.bottom != Self.nativeListBottomInset else { return }
        let oldTop = scroll.contentInsets.top
        let origin = scroll.contentView.bounds.origin
        let wasAtTop = origin.y <= -oldTop + 1
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: topContentInset, left: 0, bottom: Self.nativeListBottomInset, right: 0)
        if wasAtTop {
            scroll.contentView.scroll(to: NSPoint(x: origin.x, y: -topContentInset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        static let dragType = NSPasteboard.PasteboardType("app.wblock.native-list-row")

        final class Node {
            enum ID: Hashable { case header, empty, section(String), row(MacListRow.ID) }
            let id: ID
            var content: AnyView
            var children: [Node] = []
            var cardShape: MacListCardShape?
            var showsSeparator = false
            init(_ id: ID, content: AnyView) { self.id = id; self.content = content }
        }

        var model: MacReorderableList
        weak var outline: NSOutlineView?
        var lastScrollToTopToken: Int
        private var environment = EnvironmentValues()
        private var roots: [Node] = []
        private var structure: [[Node.ID]] { roots.map { [$0.id] + $0.children.map(\.id) } }
        private var dragging = false
        /// Drags confined to their own section (Regional) reveal no other drop targets.
        private var revealsDropTargets = false
        private var accepted = false
        private var updating = false
        private var heights: [Node.ID: CGFloat] = [:]
        /// Rows whose content changed while off screen; only these are re-measured as they scroll in.
        private var unverified: Set<Node.ID> = []
        /// Height still measured synchronously in an update; rows past it get an
        /// estimate and are measured a few at a time between frames.
        private var syncBudget: CGFloat = 0
        private var mustMeasure: Set<Node.ID> = []
        private var deferred: [Node] = []
        private var measuringDeferred = false
        /// fittingSize on a hosting view loads Auto Layout constraints for the
        /// whole row; a controller asks SwiftUI's layout directly.
        private let sizer = NSHostingController(rootView: AnyView(EmptyView()))

        init(_ model: MacReorderableList) {
            self.model = model
            self.lastScrollToTopToken = model.scrollToTopToken
        }

        func update(_ model: MacReorderableList, environment: EnvironmentValues) {
            self.model = model
            self.environment = environment
            // Never invalidate AppKit's shadow rows during its drag tracking loop.
            // Drop validation still consults the latest model, including deletions.
            guard !dragging, let outline else { return }
            updating = true
            defer { updating = false; syncBudget = 0 }
            unverified.formUnion(heights.keys)
            syncBudget = (outline.enclosingScrollView?.contentView.bounds.height ?? 0) * 1.5
            let previous = structure
            let existing = Dictionary(uniqueKeysWithValues: roots.flatMap { [$0] + $0.children }.map { ($0.id, $0) })
            func node(_ id: Node.ID, _ content: AnyView) -> Node {
                let value = existing[id] ?? Node(id, content: content)
                value.content = content
                return value
            }
            roots = model.header.map { [node(.header, $0)] } ?? []
            for section in model.sections {
                let parent = node(.section(section.id), AnyView(section.header
                    .font(.headline).padding(.horizontal, 32).padding(.top, 16).padding(.bottom, 12)))
                parent.children = section.rows.map { node(.row($0.id), $0.content) }
                updateCardEdges(in: parent)
                roots.append(parent)
            }
            if let empty = model.emptyContent { roots.append(node(.empty, empty)) }

            var reloaded = false
            if previous != structure {
                reloaded = true
                let selected = outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) as? Node : nil
                let preservedScrollOrigin = outline.enclosingScrollView?.contentView.bounds.origin
                // Patch only what changed. reloadData would rebuild every
                // visible cell, and each rebuilt switch flickers or flashes as
                // a blue oval while it settles.
                let oldChildren = Dictionary(uniqueKeysWithValues: previous.map { ($0[0], Array($0.dropFirst())) })
                // AppKit animates the row and cell frames it adjusts when the
                // outline width changed since the last layout; those animated
                // widths leave wrapped text measured against a stale frame.
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    outline.beginUpdates()
                    patch(old: previous.map { $0[0] }, new: roots.map(\.id), in: nil)
                    for parent in roots {
                        if let old = oldChildren[parent.id] { patch(old: old, new: parent.children.map(\.id), in: parent) }
                    }
                    outline.endUpdates()
                    // Inserted sections arrive collapsed, and AppKit refuses
                    // collapseItem once the outline cell is hidden, so the
                    // rows a section exposes are exactly the rows it gets.
                    for section in model.sections {
                        guard let node = sectionNode(section.id) else { continue }
                        outline.expandItem(node)
                    }
                }
                // A drag-only header that gained or lost its rows may sit outside
                // the visible rows refreshed below; AppKit keeps its old height.
                noteConcealableSections()
                if let selected {
                    let row = outline.row(forItem: selected)
                    if row >= 0 { outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
                }
                // Rebuilding the outline otherwise scrolls the first expansion
                // back to the top. Refresh hosted rows before preserving the
                // viewport: noteHeightOfRows can change the document frame, so
                // clamping before this reflow leaves the clip view past EOF.
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    outline.noteHeightOfRows(withIndexesChanged: refreshVisibleRows())
                }
                if let preservedScrollOrigin, let scroll = outline.enclosingScrollView {
                    // Row heights and the document frame are valid only after the
                    // reload, expansion, and hosted-row reflow have laid out.
                    // Clamp a shrink/collapse to AppKit's real document bounds.
                    outline.layoutSubtreeIfNeeded()
                    scroll.layoutSubtreeIfNeeded()
                    let proposed = NSRect(origin: preservedScrollOrigin, size: scroll.contentView.bounds.size)
                    let constrained = scroll.contentView.constrainBoundsRect(proposed)
                    scroll.contentView.scroll(to: constrained.origin)
                    scroll.reflectScrolledClipView(scroll.contentView)
                }
            }
            // AppKit animates row-height changes by default; after a drop the
            // settling rows should snap so separators do not trail behind.
            if !reloaded {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    outline.noteHeightOfRows(withIndexesChanged: refreshVisibleRows())
                }
            }
        }

        private func patch(old: [Node.ID], new: [Node.ID], in parent: Node?) {
            var removed = IndexSet(), inserted = IndexSet()
            for change in new.difference(from: old) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
            if !removed.isEmpty { outline?.removeItems(at: removed, inParent: parent, withAnimation: []) }
            if !inserted.isEmpty { outline?.insertItems(at: inserted, inParent: parent, withAnimation: []) }
        }

        @discardableResult
        private func refreshVisibleRows() -> IndexSet {
            guard let outline else { return [] }
            let visible = outline.rows(in: outline.visibleRect)
            guard visible.location != NSNotFound else { return [] }
            let indexes = IndexSet(integersIn: visible.location..<NSMaxRange(visible))
            for row in indexes {
                guard let node = outline.item(atRow: row) as? Node else { continue }
                heights[node.id] = nil
                unverified.remove(node.id)
                mustMeasure.insert(node.id)
                guard let view = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? MacListHostingView else { continue }
                view.isHidden = isConcealed(node)
                view.setContent(hosted(node))
            }
            return indexes
        }

        /// Keep hosted cells in sync when macOS switches Light/Dark mode in place.
        func appearanceChanged() {
            guard !dragging, let outline else { return }
            let isDark = outline.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let liveScheme: ColorScheme = isDark ? .dark : .light
            guard environment.colorScheme != liveScheme else { return }
            environment.colorScheme = liveScheme
            refreshVisibleRows()
        }

        /// A live resize re-measures only visible rows; the rest follow once it ends.
        func widthChanged() {
            guard let outline else { return }
            if let header = roots.first, case .header = header.id,
               let view = outline.view(atColumn: 0, row: 0, makeIfNecessary: false) as? MacListHostingView {
                view.setContent(hosted(header))
            }
            guard !heights.isEmpty else { return }
            let visible = outline.rows(in: outline.visibleRect)
            guard visible.location != NSNotFound else { return }
            let rows = IndexSet(integersIn: visible.location..<NSMaxRange(visible))
            for row in 0..<outline.numberOfRows {
                guard let node = outline.item(atRow: row) as? Node else { continue }
                if rows.contains(row) {
                    heights[node.id] = nil
                    mustMeasure.insert(node.id)
                } else if !outline.inLiveResize {
                    // The old height stays as the estimate until the idle pass.
                    deferMeasuring(node)
                }
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                outline.noteHeightOfRows(withIndexesChanged: rows)
            }
        }

        private func deferMeasuring(_ node: Node) {
            unverified.insert(node.id)
            deferred.append(node)
            guard !measuringDeferred else { return }
            measuringDeferred = true
            DispatchQueue.main.async { [weak self] in self?.measureDeferred() }
        }

        /// Measure estimated rows in short slices so scrolling and tab switches
        /// never wait for rows the user cannot see yet.
        private func measureDeferred() {
            measuringDeferred = false
            guard let outline else { return }
            if dragging || updating {
                measuringDeferred = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.measureDeferred() }
                return
            }
            let deadline = Date().addingTimeInterval(0.004)
            var changed = IndexSet()
            while !deferred.isEmpty, Date() < deadline {
                let node = deferred.removeFirst()
                let row = outline.row(forItem: node)
                guard row >= 0, unverified.remove(node.id) != nil, !isConcealed(node) else { continue }
                let height = measure(node, width: outline.bounds.width)
                if heights[node.id].map({ abs($0 - height) > 0.5 }) ?? true { changed.insert(row) }
                heights[node.id] = height
            }
            noteHeightsKeepingViewport(changed)
            if !deferred.isEmpty {
                measuringDeferred = true
                DispatchQueue.main.async { [weak self] in self?.measureDeferred() }
            }
        }

        /// Rows above the viewport that change height must not move what the user is looking at,
        /// and a viewport at the end of the list stays there while estimated rows settle.
        private func noteHeightsKeepingViewport(_ rows: IndexSet) {
            guard !rows.isEmpty, let outline, let clip = outline.enclosingScrollView?.contentView else { return }
            func endOrigin() -> NSPoint {
                // A finite target: constrainBoundsRect sends an infinite one to the top.
                clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: outline.frame.maxY), size: clip.bounds.size)).origin
            }
            let last = outline.numberOfRows - 1
            if clip.bounds.minY > 0, last >= 0, outline.rect(ofRow: last).maxY <= clip.bounds.maxY + 1 {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    outline.noteHeightOfRows(withIndexesChanged: rows)
                }
                outline.layoutSubtreeIfNeeded()
                clip.scroll(to: endOrigin())
                outline.enclosingScrollView?.reflectScrolledClipView(clip)
                return
            }
            let visible = outline.rows(in: outline.visibleRect)
            let anchor = visible.location == NSNotFound ? nil
                : (visible.location..<NSMaxRange(visible)).first { !rows.contains($0) }
            let offset = anchor.map { outline.rect(ofRow: $0).minY - clip.bounds.minY }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                outline.noteHeightOfRows(withIndexesChanged: rows)
            }
            guard let anchor, let offset, rows.contains(where: { $0 < anchor }) else { return }
            outline.layoutSubtreeIfNeeded()
            let target = NSPoint(x: clip.bounds.minX, y: outline.rect(ofRow: anchor).minY - offset)
            clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: target, size: clip.bounds.size)).origin)
            outline.enclosingScrollView?.reflectScrolledClipView(clip)
        }

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let node = item as? Node else { return 1 }
            if isConcealed(node) { return Self.concealedHeight }
            if let height = heights[node.id] { return height }
            guard mustMeasure.remove(node.id) != nil || syncBudget > 0 else {
                let estimate = heights.isEmpty ? 60 : heights.values.reduce(0, +) / CGFloat(heights.count)
                heights[node.id] = estimate
                deferMeasuring(node)
                return estimate
            }
            let height = measure(node, width: outlineView.bounds.width)
            heights[node.id] = height
            syncBudget -= height
            return height
        }

        /// Unkeyed content lets one sizer diff between rows instead of rebuilding each.
        private func measure(_ node: Node, width: CGFloat) -> CGFloat {
            sizer.rootView = hosted(node, keyed: false)
            return max(1, ceil(sizer.sizeThatFits(in: NSSize(width: max(width, 1), height: .greatestFiniteMagnitude)).height))
        }

        private func updateCardEdges(in parent: Node) {
            for (index, child) in parent.children.enumerated() {
                child.cardShape = MacListCardShape(roundsTop: index == 0, roundsBottom: index == parent.children.count - 1)
                // Regional language headings have breathing room on both sides.
                child.showsSeparator = index + 1 < parent.children.count
                    && isContentRow(child) && isContentRow(parent.children[index + 1])
            }
        }

        private func isContentRow(_ node: Node) -> Bool {
            if case .row(.item) = node.id { return true }
            return false
        }

        // Reused cells host a different row each time they scroll in. Keying
        // the content by row identity makes SwiftUI rebuild the switch instead
        // of animating it from the previous row's state (#831).
        private func hosted(_ node: Node, keyed: Bool = true) -> AnyView {
            let content = Group {
                if let shape = node.cardShape {
                    node.content
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.groupFill, in: shape)
                        .overlay(alignment: .bottom) {
                            if node.showsSeparator { Divider().padding(.horizontal, 16) }
                        }
                        .padding(.horizontal, 16)
                } else if case .header = node.id, let scroll = outline?.enclosingScrollView {
                    // Center on the whole scroll surface, not the clip view that
                    // narrows when a legacy scrollbar appears on a longer tab.
                    let right = max(0, scroll.bounds.maxX - scroll.contentView.frame.maxX)
                    let left = max(0, scroll.contentView.frame.minX - scroll.bounds.minX)
                    node.content
                        .padding(.leading, environment.layoutDirection == .leftToRight ? right : left)
                        .padding(.trailing, environment.layoutDirection == .leftToRight ? left : right)
                } else {
                    node.content
                }
            }
            .environment(\.self, environment)
            return keyed ? AnyView(content.id(node.id)) : AnyView(content)
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            (item as? Node)?.children.count ?? roots.count
        }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            ((item as? Node)?.children ?? roots)[index]
        }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? Node else { return false }
            if case .section = node.id { return true }
            return false
        }
        func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
            guard let node = item as? Node else { return false }
            if case .section = node.id { return true }
            return false
        }
        // The disclosure lives in the SwiftUI header (ListCategoryHeader) where
        // it lines up with the other category titles. AppKit's own outline cell
        // would pin a triangle to the row's leading edge, half outside the
        // padded content and nearly impossible to hit.
        func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
            false
        }

        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            guard let node = item as? Node, case .row = node.id else { return false }
            return true
        }
        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? Node else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("hosted-row")
            let view = outlineView.makeView(withIdentifier: identifier, owner: nil) as? MacListHostingView
                ?? MacListHostingView(rootView: AnyView(EmptyView()))
            view.identifier = identifier
            view.isHidden = isConcealed(node)
            if view.isHidden { return view }
            // Measuring forces a full layout, so only rows whose content changed
            // off screen since they were measured pay for it while scrolling.
            view.setFrameSize(NSSize(width: max(outlineView.bounds.width, 1), height: view.frame.height))
            view.setContent(hosted(node))
            guard unverified.remove(node.id) != nil else { return view }
            let height = measure(node, width: outlineView.bounds.width)
            if let cached = heights[node.id], abs(height - cached) > 0.5 {
                heights[node.id] = height
                DispatchQueue.main.async { [weak self, weak outlineView] in
                    guard let self, let row = outlineView?.row(forItem: node), row >= 0 else { return }
                    self.noteHeightsKeepingViewport(IndexSet(integer: row))
                }
            }
            return view
        }

        /// AppKit rejects zero-height rows; this keeps a concealed header's drop target in place.
        static let concealedHeight: CGFloat = 0.01

        /// Concealing by height keeps row indexes stable, so revealing never disturbs a drag in progress.
        private func isConcealed(_ node: Node) -> Bool {
            !(dragging && revealsDropTargets) && node.children.isEmpty && section(for: node)?.revealsOnlyWhileDragging == true
        }

        /// Sections drawn concealed at the last note. A section that just
        /// gained rows is no longer drag-only, but AppKit still holds its
        /// concealed height until told, which left Other's rows under the
        /// section above with no heading (#1092, #1097).
        private var concealedSections: Set<Node.ID> = []

        private func noteConcealableSections() {
            guard let outline else { return }
            let concealed = Set(roots.filter(isConcealed).map(\.id))
            let changed = concealed.symmetricDifference(concealedSections)
            concealedSections = concealed
            let rows = IndexSet(roots.filter { changed.contains($0.id) || section(for: $0)?.revealsOnlyWhileDragging == true }
                .map { outline.row(forItem: $0) }.filter { $0 >= 0 })
            guard !rows.isEmpty else { return }
            for row in rows {
                guard let node = outline.item(atRow: row) as? Node else { continue }
                if let view = outline.view(atColumn: 0, row: row, makeIfNecessary: false) {
                    view.isHidden = isConcealed(node)
                    if !view.isHidden, let hostedView = view as? MacListHostingView { hostedView.setContent(hosted(node)) }
                }
            }
            noteHeightsKeepingViewport(rows)
        }

        private func sectionNode(_ id: String) -> Node? { roots.first { $0.id == .section(id) } }

        private func section(for item: Any?) -> MacListSection? {
            guard let node = item as? Node, case .section(let id) = node.id else { return nil }
            return model.sections.first { $0.id == id }
        }
        private func row(for item: Any) -> MacListRow? {
            guard let node = item as? Node, case .row(let id) = node.id else { return nil }
            return model.sections.lazy.flatMap(\.rows).first { $0.id == id }
        }
        @objc func rowClicked(_ sender: NSOutlineView) {
            if (sender as? MacReorderableOutlineView)?.isIgnoringCurrentTap == true { return }
            let rowIndex = sender.clickedRow
            guard rowIndex >= 0,
                  let node = sender.item(atRow: rowIndex) as? Node,
                  let tap = row(for: node)?.onTap else { return }
            tap()
        }
        func hasTapAction(for item: Any) -> Bool { row(for: item)?.onTap != nil }
        func isClosingPopoverClick(for item: Any, eventNumber: Int) -> Bool {
            guard let node = item as? Node, case .row(.item(let id, _)) = node.id else { return false }
            let key = AnyHashable(id)
            return environment.infoPopoverEntries.contains { $0.isClosingClick(for: key, eventNumber: eventNumber) }
        }
        func movableID(for item: Any) -> UUID? { row(for: item)?.movableID }
        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let id = movableID(for: item) else { return nil }
            (outlineView as? MacReorderableOutlineView)?.clearPressedRow()
            let writer = NSPasteboardItem()
            writer.setString(id.uuidString, forType: Self.dragType)
            return writer
        }
        func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                         willBeginAt screenPoint: NSPoint, forItems draggedItems: [Any]) {
            beginDragging(draggedItems)
        }
        func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession,
                         endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            endDragging()
        }

        private var lastDropTarget: (Node.ID, Int)?

        func beginDragging(_ items: [Any] = []) {
            (outline as? MacReorderableOutlineView)?.clearPressedRow()
            dragging = true
            accepted = false
            lastDropTarget = nil
            // Rows that stay put (Regional, or built-ins #1034) reveal no other drop targets.
            revealsDropTargets = items.allSatisfy {
                (section(for: outline?.parent(forItem: $0))?.allowsCrossSectionMoves ?? true) && (row(for: $0)?.leavesSection ?? true)
            }
            noteConcealableSections()
        }
        func endDragging() {
            dragging = false
            accepted = false
            lastDropTarget = nil
            noteConcealableSections()
            appearanceChanged()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.update(self.model, environment: self.environment)
            }
        }

        private func destination(_ info: NSDraggingInfo, item: Any?, index: Int) -> (node: Node, index: Int)? {
            guard let node = item as? Node else { return nil }
            if let section = section(for: node) {
                return (node, index == NSOutlineViewDropOnItemIndex ? section.rows.count : index)
            }
            // A drop over a leaf means insertion beside it, never making that row a parent.
            guard index == NSOutlineViewDropOnItemIndex, let outline,
                  case .row(let id) = node.id, let parent = outline.parent(forItem: node) as? Node,
                  let section = section(for: parent),
                  let childIndex = section.rows.firstIndex(where: { $0.id == id }) else { return nil }
            let row = outline.row(forItem: node)
            guard row >= 0 else { return nil }
            let point = outline.convert(info.draggingLocation, from: nil)
            return (parent, childIndex + (point.y > outline.rect(ofRow: row).midY ? 1 : 0))
        }

        func proposal(_ info: NSDraggingInfo, item: Any?, index: Int) -> MacListMove? {
            guard dragging, !accepted, let outline, info.draggingSource as? NSOutlineView === outline,
                  let value = info.draggingPasteboard.string(forType: Self.dragType),
                  let id = UUID(uuidString: value),
                  let source = model.sections.first(where: { $0.rows.contains(where: { $0.movableID == id }) }),
                  source.rows.map({ Node.ID.row($0.id) }) == sectionNode(source.id)?.children.map(\.id),
                  let target = destination(info, item: item, index: index),
                  let section = section(for: target.node),
                  section.rows.map({ Node.ID.row($0.id) }) == target.node.children.map(\.id) else { return nil }
            return MacListMove.proposed(itemID: id, sectionID: section.id, childIndex: target.index, sections: model.sections)
        }
        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                         proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
            guard proposal(info, item: item, index: index) != nil,
                  let target = destination(info, item: item, index: index) else {
                lastDropTarget = nil
                return []
            }
            if lastDropTarget?.0 != target.node.id || lastDropTarget?.1 != target.index {
                lastDropTarget = (target.node.id, target.index)
                Haptics.alignment()
            }
            info.animatesToDestination = true
            outlineView.setDropItem(target.node, dropChildIndex: target.index)
            return .move
        }
        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                         item: Any?, childIndex index: Int) -> Bool {
            guard let move = proposal(info, item: item, index: index),
                  let sourceIndex = model.sections.firstIndex(where: { $0.rows.contains(where: { $0.movableID == move.itemID }) }),
                  let destinationIndex = model.sections.firstIndex(where: { $0.id == move.sectionID }),
                  let oldIndex = model.sections[sourceIndex].rows.firstIndex(where: { $0.movableID == move.itemID }),
                  let newIndex = move.orderedIDs.firstIndex(of: move.itemID),
                  let source = sectionNode(model.sections[sourceIndex].id),
                  let destination = sectionNode(move.sectionID),
                  model.onMove(move) else { return false }
            let node = source.children[oldIndex]
            accepted = true
            let row = model.sections[sourceIndex].rows.remove(at: oldIndex)
            model.sections[destinationIndex].rows.insert(row, at: newIndex)
            source.children.removeAll { $0 === node }
            destination.children.insert(node, at: newIndex)
            updateCardEdges(in: source)
            updateCardEdges(in: destination)
            // The drag image owns the landing animation. Animating the underlying
            // row again exposes its old position for a frame when the image disappears.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                outlineView.moveItem(at: oldIndex, inParent: source, to: newIndex, inParent: destination)
                refreshVisibleRows()
                outlineView.layoutSubtreeIfNeeded()
            }
            let landingRow = outlineView.row(forItem: node)
            let frame = outlineView.rect(ofRow: landingRow)
            info.enumerateDraggingItems(options: [], for: outlineView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
                item.draggingFrame = frame
            }
            // The row already sits at its destination while the drag image is
            // still flying there, which reads as a duplicate card behind the
            // drop. Keep the row transparent until the image lands, then show
            // it at once so its separator does not lag the drop (#817).
            if landingRow >= 0,
               let landingView = outlineView.view(atColumn: 0, row: landingRow, makeIfNecessary: false) {
                landingView.alphaValue = 0
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.06
                        landingView.animator().alphaValue = 1
                    }
                }
            }
            return true
        }
    }
}
#endif
