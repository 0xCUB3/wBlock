import AppKit
import SwiftUI

// Consolidated macOS AppKit/SwiftUI suite: MacReorderableList reordering/layout/appearance,
// off-screen header heights & centering, InfoPopover presentation/shield/state,
// ListDisplayOrder + StableSnapshot sync, AppTabView selection isolation,
// MainWindowFrameRestorer, and SwipeBackNavigation.

private func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }
private extension NSView { var allDescendants: [NSView] { [self] + subviews.flatMap(\.allDescendants) } }
@MainActor private func pumpRunLoop(_ seconds: TimeInterval = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
@MainActor private func settle(_ host: NSView) async throws {
    host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 80_000_000); host.layoutSubtreeIfNeeded()
}

@MainActor private final class DragInfo: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?; var draggingSourceOperationMask: NSDragOperation = .move
    var draggingLocation = NSPoint.zero; var draggedImageLocation = NSPoint.zero
    nonisolated var draggedImage: NSImage? { nil }
    let draggingPasteboard = NSPasteboard.withUniqueName(); var draggingSource: Any?; var draggingSequenceNumber = 1
    var draggingFormation = NSDraggingFormation.none; var animatesToDestination = false
    let draggingItem = NSDraggingItem(pasteboardWriter: NSPasteboardItem())
    var numberOfValidItemsForDrop = 1; var springLoadingHighlight = NSSpringLoadingHighlight.none
    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop = ObjCBool(false); block(draggingItem, 0, &stop)
    }
    func setID(_ id: UUID) { draggingPasteboard.clearContents(); draggingPasteboard.setString(id.uuidString, forType: MacReorderableList.Coordinator.dragType) }
}

private struct PopoverItem: Identifiable { let id: Int }
private final class PopoverModel: ObservableObject { @Published var selected: PopoverItem? }
private final class PopoverBox { var buttons: [Int: NSView] = [:]; let rowIDs = (0..<8).map { _ in UUID() } }
private struct AnchorMarker: NSViewRepresentable {
    let id: Int; let box: PopoverBox
    func makeNSView(context: Context) -> NSView { let v = NSView(); box.buttons[id] = v; return v }
    func updateNSView(_ view: NSView, context: Context) { box.buttons[id] = view }
}
private struct PopoverFixture: View {
    @ObservedObject var model: PopoverModel; let box: PopoverBox
    var body: some View {
        HStack(spacing: 120) {
            ForEach([1, 2], id: \.self) { id in
                Button("Info \(id)") { model.selected = PopoverItem(id: id) }.background(AnchorMarker(id: id, box: box)).infoPopoverAnchor(id)
            }
        }.padding(40).infoPresentation(item: $model.selected) { Text("Info \($0.id)").frame(width: 160, height: 80) }
    }
}
private struct ClippedPopoverFixture: View {
    @ObservedObject var model: PopoverModel; let box: PopoverBox
    var body: some View {
        MacReorderableList(sections: [MacListSection(id: "rows", header: AnyView(Text("Lists")), rows: box.rowIDs.enumerated().map { idx, id in
            MacListRow(id) {
                HStack {
                    Text("Row \(idx)"); Spacer()
                    Button { model.selected = PopoverItem(id: idx) } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.plain).background(AnchorMarker(id: idx, box: box)).infoPopoverAnchor(idx)
                }.padding(16).frame(height: 70)
            }
        })], header: AnyView(EmptyView()), onMove: { _ in false }).scrollingUnderToolbar()
            .infoPresentation(item: $model.selected) { _ in Text("Details").frame(width: 420, height: 640) }
    }
}
private struct NameAnchoredRowFixture: View {
    @ObservedObject var model: PopoverModel
    var body: some View {
        VStack {
            Spacer()
            HStack {
                VStack(alignment: .leading) { Text("Wide Filter Row").infoPopoverAnchor(1, capturesClicks: false); Text("Secondary description spanning across the row") }
                Spacer(minLength: 0); Toggle("", isOn: .constant(true)).labelsHidden()
            }.padding(.horizontal, 32)
            Spacer()
        }.frame(maxWidth: .infinity, maxHeight: .infinity).infoPresentation(item: $model.selected) { _ in Text("Filter Info").frame(width: 460, height: 640) }
    }
}
private struct HeaderPopoverFixture: View {
    @ObservedObject var model: PopoverModel
    var body: some View {
        MacReorderableList(sections: [MacListSection(id: "s1", header: AnyView(Text("Ads")), rows: [MacListRow(UUID()) { Text("Row").padding(16) }])],
                           header: AnyView(HStack { Button("Safari Rules") { model.selected = PopoverItem(id: 99) }.buttonStyle(.plain).padding(12).infoPopoverAnchor(99) }.padding(.vertical, 16)),
                           onMove: { _ in false }).scrollingUnderToolbar()
            .infoPresentation(item: $model.selected, arrowEdge: .bottom) { _ in Text("Safari Rule Capacity").frame(width: 340, height: 420) }
    }
}

@MainActor private final class TabCounts { var parents = 0; var bannerTab = -1; var pages: [String: Int] = [:]; var values: [String: Int] = [:]; var identities: [String: UUID] = [:] }
@MainActor private final class TabContentModel: ObservableObject { @Published var value = 0 }
private struct TabPage: View {
    let name: String; let value: Int; let counts: TabCounts; @State private var identity = UUID()
    var body: some View {
        let _ = { counts.pages[name, default: 0] += 1; counts.values[name] = value; counts.identities[name] = identity }()
        Text("\(name) \(value)")
    }
}
private struct TabFixture: View {
    @State var selection: AppTabSelection; @ObservedObject var model: TabContentModel; let counts: TabCounts
    var body: some View {
        let _ = { counts.parents += 1 }()
        AppTabView(selection: selection, filters: TabPage(name: "Filters", value: model.value, counts: counts),
                   userscripts: TabPage(name: "Userscripts", value: model.value, counts: counts), settings: TabPage(name: "Settings", value: model.value, counts: counts),
                   showsBottomAccessory: { counts.bannerTab = $0; return $0 != 0 }) { Text("Banner") }
    }
}
private final class NavModel: ObservableObject { @Published var pushed = false }
private struct SwipeBackFixtureView: View {
    @ObservedObject var model: NavModel
    var body: some View {
        NavigationStack {
            Form { Section("Websites") { Text("Site Settings"); Text("Element Zapper") }; Section("Advanced") { Text("View Logs"); Text("Background Diagnostics") } }
                .formStyle(.grouped).swipeBackRootCompat()
                .navigationDestination(isPresented: $model.pushed) {
                    Form { Section("Site Settings") { Text("example.com"); Text("improving.duckduckgo.com") } }
                        .formStyle(.grouped).navigationTitle("Site Settings").swipeBackNavigationCompat()
                }
        }
    }
}

@main @MainActor
struct MacOSUISuite {
    private static func runAsync(_ body: @escaping @MainActor () async throws -> Void) throws {
        var done = false, thrown: Error?
        Task { @MainActor in do { try await body() } catch { thrown = error }; done = true }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        if let thrown { throw thrown }
    }

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try runAsync { try await testNativeListReordering(); try await testNativeListHeaderHeightsAndCentering(); await testListDisplayOrderSync() }
        testInfoPopoverState(); testPopoverWindowShield(); testTabSelectionIsolation(); testTabReselectScrollsToTop(); testMainWindowFrameRestore(); testSwipeBackNavigation(); testPopUpButtonPicker(); testAnchoredConfirmation()
        print("PASS: macOS UI suite (10 sections)")
    }

    // MARK: - Monterey pop-up picker (#1259)

    private static func testPopUpButtonPicker() {
        var stored = 168
        func show() -> (NSWindow, NSPopUpButton) {
            let row = List {
                HStack {
                    Text("Update Interval"); Spacer()
                    PopUpButtonPicker(selection: Binding(get: { stored }, set: { stored = $0 }), options: [1, 6, 168]) { "Every \($0)" }.fixedSize()
                }
            }.listStyle(.inset)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: row); window.layoutIfNeeded(); pumpRunLoop()
            guard let button = window.contentView?.allDescendants.compactMap({ $0 as? NSPopUpButton }).first else { fail("pop-up button missing") }
            return (window, button)
        }
        var (window, button) = show()
        expect(button.titleOfSelectedItem == "Every 168" && stored == 168, "shows the stored value and writes nothing on creation")
        expect(!button.pullsDown && button.itemArray.allSatisfy(\.isEnabled), "every choice can be picked")
        button.selectItem(at: 1); button.sendAction(button.action, to: button.target)
        expect(stored == 6, "picking a row stores its own value")
        window.close(); (window, button) = show()
        expect(button.titleOfSelectedItem == "Every 6" && stored == 6, "a rebuilt picker shows the stored value, not the first item")
        window.close()
    }

    // MARK: - Confirmations close on an outside click

    /// A sheet or alert ignores clicks outside it; a popover doesn't.
    private static func testAnchoredConfirmation() {
        final class Model: ObservableObject { @Published var shown = false }
        struct Fixture: View {
            @ObservedObject var model: Model
            var body: some View {
                Button("Clear") { model.shown = true }
                    .modifier(AnchoredConfirmation(isPresented: $model.shown, title: Text("Clear Logs?"), message: Text("Message"), confirmLabel: Text("Clear")) {})
                    .frame(width: 400, height: 200)
            }
        }
        let model = Model()
        let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Fixture(model: model)); window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func popups() -> Int { NSApp.windows.filter { $0 !== window && $0.isVisible }.count }
        pumpRunLoop(0.35)
        let before = popups()
        model.shown = true; pumpRunLoop(0.5)
        expect(popups() == before + 1 && window.attachedSheet == nil, "confirmation opens as a popover, not a sheet")
        model.shown = false; pumpRunLoop(0.5)
        expect(popups() == before, "confirmation closes")
    }

    // MARK: - 1. MacReorderableList Reordering, Layout, Press & Appearance

    private static func makeRow(_ id: UUID, movable: Bool = true, height: CGFloat? = nil) -> MacListRow {
        MacListRow(id, movable: movable) {
            HStack {
                VStack(alignment: .leading) {
                    Text(id.uuidString).font(.headline)
                    Text("A wrapping row description used to exercise real native cell layout.").font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Toggle("Enabled", isOn: .constant(true)).labelsHidden().toggleStyle(.switch)
            }.padding(16).frame(height: height)
        }
    }

    private static func makeSection(_ name: String, _ ids: [UUID], accepts: Bool = true, heights: [CGFloat]? = nil, concealable: Bool = false) -> MacListSection {
        let rows = ids.enumerated().map { idx, id in makeRow(id, movable: accepts, height: heights.map { $0[idx % $0.count] }) }
        return MacListSection(id: name, header: AnyView(Text(name)), rows: rows, acceptsMoves: accepts, revealsOnlyWhileDragging: concealable)
    }

    private static func testNativeListReordering() async throws {
        struct IDItem: Identifiable { let id: UUID }
        let ids = (0..<6).map { _ in UUID() }
        let base = [makeSection("a", Array(ids.prefix(4))), makeSection("b", Array(ids.suffix(2))), makeSection("empty", [])]
        for source in 0..<4 {
            for index in 0...4 {
                let move = MacListMove.proposed(itemID: ids[source], sectionID: "a", childIndex: index, sections: base)
                var expected = Array(ids.prefix(4)); let item = expected.remove(at: source)
                expected.insert(item, at: index > source ? index - 1 : index)
                expect(move?.orderedIDs == (expected == Array(ids.prefix(4)) ? nil : expected), "intra-section move")
            }
            for index in 0...2 {
                var expected = Array(ids.suffix(2)); expected.insert(ids[source], at: index)
                expect(MacListMove.proposed(itemID: ids[source], sectionID: "b", childIndex: index, sections: base)?.orderedIDs == expected, "cross-section move")
            }
        }
        expect(MacListMove.proposed(itemID: ids[0], sectionID: "empty", childIndex: -1, sections: base)?.orderedIDs == [ids[0]]
               && MacListMove.proposed(itemID: ids[0], sectionID: "b", childIndex: -1, sections: base)?.orderedIDs == [ids[4], ids[5], ids[0]], "append drop")
        for idx in [-2, 5, Int.max] { expect(MacListMove.proposed(itemID: ids[0], sectionID: "a", childIndex: idx, sections: base) == nil, "OOB drop") }
        expect(MacListMove.proposed(itemID: UUID(), sectionID: "a", childIndex: 0, sections: base) == nil
               && MacListMove.proposed(itemID: ids[0], sectionID: "missing", childIndex: 0, sections: base) == nil, "unknown item/section")

        let fixedID = UUID(), fixed = makeSection("foreign", [fixedID], accepts: false)
        expect(MacListMove.proposed(itemID: ids[0], sectionID: "foreign", childIndex: 0, sections: base + [fixed]) == nil
               && MacListMove.proposed(itemID: fixedID, sectionID: "a", childIndex: 0, sections: base + [fixed]) == nil, "fixed section blocks moves")

        var reg = makeSection("regional", [ids[0], ids[1]]); reg.allowsCrossSectionMoves = false
        let regSecs = [reg, makeSection("ads", [ids[2]])]
        expect(MacListMove.proposed(itemID: ids[0], sectionID: "regional", childIndex: 2, sections: regSecs)?.orderedIDs == [ids[1], ids[0]]
               && MacListMove.proposed(itemID: ids[0], sectionID: "ads", childIndex: 0, sections: regSecs) == nil
               && MacListMove.proposed(itemID: ids[2], sectionID: "regional", childIndex: 0, sections: regSecs) == nil, "regional intra-only")

        let items = ids.map(IDItem.init)
        let encoded = ListDisplayOrder.saving([items[3], items[0]], in: items)
        expect(ListDisplayOrder.sorted(items, order: encoded).map(\.id) == [ids[3], ids[1], ids[2], ids[0], ids[4], ids[5]], "filtered order")

        var commits: [MacListMove] = []
        func list(_ sections: [MacListSection]) -> MacReorderableList {
            MacReorderableList(sections: sections, header: AnyView(Text("Statistics").padding(16)), onMove: { commits.append($0); return true })
        }
        let concealed = makeSection("concealed", [], concealable: true)
        let model = list(base + [fixed, concealed])
        let host = NSHostingView(rootView: model)
        host.frame = NSRect(x: 0, y: 0, width: 540, height: 480)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }
        try await settle(host)

        let outline = host.allDescendants.compactMap { $0 as? NSOutlineView }.first!
        let coord = outline.delegate as! MacReorderableList.Coordinator
        expect(outline.enclosingScrollView != nil && outline.draggingDestinationFeedbackStyle == .gap
               && outline.verticalMotionCanBeginDrag && !outline.allowsMultipleSelection
               && outline.registeredDraggedTypes.contains(MacReorderableList.Coordinator.dragType), "outline config")

        let parentA = coord.outlineView(outline, child: 1, ofItem: nil), parentB = coord.outlineView(outline, child: 2, ofItem: nil)
        let emptyP = coord.outlineView(outline, child: 3, ofItem: nil), foreignP = coord.outlineView(outline, child: 4, ofItem: nil)
        let firstRow = coord.outlineView(outline, child: 0, ofItem: parentA), foreignRow = coord.outlineView(outline, child: 0, ofItem: foreignP)
        expect(coord.outlineView(outline, pasteboardWriterForItem: parentA) == nil && coord.outlineView(outline, pasteboardWriterForItem: foreignRow) == nil
               && coord.outlineView(outline, pasteboardWriterForItem: firstRow) != nil && outline.isItemExpanded(parentA) && outline.isItemExpanded(foreignP), "pasteboard & expansion")

        let mouseDown = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        let rowIdx = outline.row(forItem: firstRow)
        var offset = NSPoint.zero
        let dragImg = outline.dragImageForRows(with: IndexSet(integer: rowIdx), tableColumns: outline.tableColumns, event: mouseDown, offset: &offset)
        let cell = outline.view(atColumn: 0, row: rowIdx, makeIfNecessary: true)!
        expect(dragImg.size.width >= cell.bounds.width - 1 && dragImg.size.height >= cell.bounds.height - 1 && dragImg.tiffRepresentation != nil, "drag image")

        let firstNode = firstRow as! MacReorderableList.Coordinator.Node
        let secondNode = coord.outlineView(outline, child: 1, ofItem: parentA) as! MacReorderableList.Coordinator.Node
        let lastNode = coord.outlineView(outline, child: 3, ofItem: parentA) as! MacReorderableList.Coordinator.Node
        expect(firstNode.cardShape?.roundsTop == true && firstNode.cardShape?.roundsBottom == false
               && secondNode.cardShape?.roundsTop == false && secondNode.cardShape?.roundsBottom == false
               && lastNode.cardShape?.roundsTop == false && lastNode.cardShape?.roundsBottom == true
               && firstNode.showsSeparator && !lastNode.showsSeparator, "card shapes & separators")
        outline.selectRowIndexes(IndexSet(integer: rowIdx), byExtendingSelection: false)
        expect(outline.selectedRow == rowIdx, "selection")

        let info = DragInfo(); defer { info.draggingPasteboard.releaseGlobally() }
        info.draggingSource = outline; info.setID(ids[0])
        let concealedP = coord.outlineView(outline, child: 5, ofItem: nil)
        func concealedH() -> CGFloat { outline.rect(ofRow: outline.row(forItem: concealedP)).height }
        expect(concealedH() < 1, "concealed outside drag")
        coord.beginDragging()
        expect(concealedH() > 20 && coord.outlineView(outline, validateDrop: info, proposedItem: concealedP, proposedChildIndex: -1) == .move, "concealed reveals in drag")
        coord.endDragging(); expect(concealedH() < 1, "re-hides after drag")
        outline.scrollRowToVisible(outline.row(forItem: concealedP))
        let retained = outline.view(atColumn: 0, row: outline.row(forItem: concealedP), makeIfNecessary: true)
        expect(retained?.isHidden == true, "retained hidden header")
        host.rootView = list(base + [fixed, makeSection("concealed", [UUID()])]); try await settle(host)
        expect(retained?.isHidden == false, "reappears with row")
        host.rootView = model; try await settle(host)

        coord.beginDragging()
        expect(coord.outlineView(outline, validateDrop: info, proposedItem: parentB, proposedChildIndex: 0) == .move
               && coord.outlineView(outline, validateDrop: info, proposedItem: emptyP, proposedChildIndex: -1) == .move
               && commits.isEmpty && info.animatesToDestination
               && coord.outlineView(outline, validateDrop: info, proposedItem: foreignP, proposedChildIndex: 0).isEmpty
               && coord.outlineView(outline, validateDrop: info, proposedItem: nil, proposedChildIndex: 0).isEmpty, "drop validation")
        info.draggingSource = NSOutlineView(); expect(coord.outlineView(outline, validateDrop: info, proposedItem: parentB, proposedChildIndex: 0).isEmpty, "foreign source rejected")
        info.draggingSource = nil; expect(!coord.outlineView(outline, acceptDrop: info, item: parentB, childIndex: 0), "nil source rejected")
        info.draggingSource = outline
        let destRow = coord.outlineView(outline, child: 0, ofItem: parentB)
        let destFrame = outline.rect(ofRow: outline.row(forItem: destRow))
        info.draggingLocation = outline.convert(NSPoint(x: 30, y: destFrame.minY + 1), to: nil)
        expect(coord.proposal(info, item: destRow, index: -1)?.orderedIDs == [ids[0], ids[4], ids[5]], "top half drop")
        info.draggingLocation = outline.convert(NSPoint(x: 30, y: destFrame.maxY - 1), to: nil)
        expect(coord.proposal(info, item: destRow, index: -1)?.orderedIDs == [ids[4], ids[0], ids[5]], "bottom half drop")
        coord.endDragging(); try await settle(host); expect(commits.isEmpty, "cancel leaves untouched")

        coord.beginDragging()
        expect(coord.outlineView(outline, acceptDrop: info, item: parentB, childIndex: 0)
               && commits == [MacListMove(itemID: ids[0], sectionID: "b", orderedIDs: [ids[0], ids[4], ids[5]])]
               && coord.outlineView(outline, numberOfChildrenOfItem: parentA) == 3 && coord.outlineView(outline, numberOfChildrenOfItem: parentB) == 3
               && info.draggingItem.draggingFrame == outline.rect(ofRow: outline.row(forItem: firstRow))
               && info.draggingItem.draggingFrame != outline.rect(ofRow: rowIdx)
               && !coord.outlineView(outline, acceptDrop: info, item: parentB, childIndex: 0)
               && secondNode.cardShape?.roundsTop == true && firstNode.cardShape?.roundsTop == true
               && outline.item(atRow: outline.selectedRow) as? MacReorderableList.Coordinator.Node === firstNode, "acceptDrop commit & frame")
        coord.endDragging(); try await settle(host)
        expect(!coord.outlineView(outline, acceptDrop: info, item: parentB, childIndex: 0), "no replay after end")

        coord.beginDragging()
        expect(coord.outlineView(outline, validateDrop: info, proposedItem: parentB, proposedChildIndex: 3) == .move
               && coord.outlineView(outline, acceptDrop: info, item: parentB, childIndex: 3)
               && commits.last?.orderedIDs == [ids[4], ids[5], ids[0]] && firstNode.cardShape?.roundsBottom == true, "move to bottom")
        coord.endDragging(); try await settle(host)

        // Deletion during drag invalidates drop
        coord.beginDragging(); let oldCount = outline.numberOfRows
        host.rootView = list([makeSection("a", Array(ids[1..<4])), base[1], base[2], fixed, concealed]); try await settle(host)
        expect(outline.numberOfRows == oldCount && !coord.outlineView(outline, acceptDrop: info, item: parentB, childIndex: 0), "stale drag invalidated")
        coord.endDragging(); try await settle(host)
        expect(outline.numberOfRows == oldCount - 1 && outline.selectedRow == -1 && commits.count == 2, "deferred delete applied")

        // Mixed-height scrolling, bottom gap clamping, viewport preservation, cell reuse & rapid replacements
        let many = (0..<120).map { _ in UUID() }
        host.rootView = list([makeSection("long", many, heights: [120, 82, 48, 120, 82])]); try await settle(host)
        outline.scrollRowToVisible(outline.numberOfRows - 1); try await settle(host)
        let scrollView = outline.enclosingScrollView!
        func bottomGap() -> CGFloat {
            outline.convert(outline.rect(ofRow: outline.numberOfRows - 1), to: nil).minY
                - scrollView.contentView.convert(scrollView.contentView.bounds, to: nil).minY
        }
        expect(outline.visibleRect.minY > 0 && scrollView.contentView.contentInsets.bottom == 16 && abs(bottomGap() - 16) <= 1, "initial bottom gap")
        host.rootView = list([makeSection("long", many, heights: [48, 82, 120])]); try await settle(host)
        expect(abs(bottomGap() - 16) <= 1, "shrunk bottom gap")
        let bottomWriter = coord.outlineView(outline, pasteboardWriterForItem: outline.item(atRow: outline.numberOfRows - 1)!) as! NSPasteboardItem
        expect(bottomWriter.string(forType: MacReorderableList.Coordinator.dragType) == many.last!.uuidString, "bottom writer")

        let few = Array(many.prefix(3))
        host.rootView = list([makeSection("long", few)]); try await settle(host)
        let o1 = scrollView.contentView.bounds.origin, c1 = scrollView.contentView.constrainBoundsRect(scrollView.contentView.bounds).origin
        expect(abs(o1.y - c1.y) < 1, "shrink clamps origin")
        host.rootView = list([makeSection("long", [UUID()] + many)]); try await settle(host)
        expect(abs(scrollView.contentView.bounds.origin.y - o1.y) < 1, "expand preserves viewport")

        host.rootView = list([makeSection("long", few)]); try await settle(host)
        let keptCells = (2..<5).map { outline.view(atColumn: 0, row: $0, makeIfNecessary: false) }
        host.rootView = list([makeSection("long", few + [UUID()])]); try await settle(host)
        expect(keptCells.allSatisfy { $0 != nil } && keptCells.enumerated().allSatisfy { outline.view(atColumn: 0, row: $0.offset + 2, makeIfNecessary: false) === $0.element }, "untouched cells reused")

        for r in [Array(many.prefix(1)), [], Array(many.suffix(2)), []] {
            host.rootView = list([makeSection("long", r)]); try await settle(host)
            let cur = scrollView.contentView.bounds
            expect(abs(cur.origin.y - scrollView.contentView.constrainBoundsRect(cur).origin.y) < 1, "rapid replace clip origin")
        }

        // Duplicate regional IDs in distinct groups + wrapping row resize
        let multiID = UUID()
        let regional = MacListSection(id: "regional", header: AnyView(Text("Regional")), rows: [
            MacListRow(decoration: "en") { Text("English") }, MacListRow(multiID, movable: false, group: "en") { Text("M") },
            MacListRow(decoration: "fr") { Text("French") }, MacListRow(multiID, movable: false, group: "fr") { Text("M") },
        ], acceptsMoves: false)
        host.rootView = list([regional]); try await settle(host)
        expect(outline.numberOfRows == 6 && outline.item(atRow: 3) as? MacReorderableList.Coordinator.Node !== outline.item(atRow: 5) as? MacReorderableList.Coordinator.Node, "distinct regional group nodes")

        let wrapRows = [MacListRow(UUID()) {
            HStack { Text(String(repeating: "A long custom filter description must wrap without clipping. ", count: 14)).font(.caption).fixedSize(horizontal: false, vertical: true); Toggle("", isOn: .constant(true)).labelsHidden().toggleStyle(.switch) }.padding(16)
        }, makeRow(UUID())]
        host.rootView = list([MacListSection(id: "wrap", header: AnyView(Text("Wrap")), rows: wrapRows)])
        var hs: [CGFloat] = []
        for w: CGFloat in [480, 900, 480] {
            host.setFrameSize(NSSize(width: w, height: 600)); try await settle(host)
            let r2 = outline.rect(ofRow: 2), c2 = outline.view(atColumn: 0, row: 2, makeIfNecessary: true)!
            expect(r2.height > outline.rect(ofRow: 3).height && abs(r2.height - c2.fittingSize.height) < 1 && outline.rect(ofRow: 3).minY >= r2.maxY, "wrap fit")
            hs.append(r2.height)
        }
        expect(hs[0] > hs[1] && abs(hs[0] - hs[2]) < 1, "wrap height tracks width")

        // Press highlight
        var tapped = false
        host.rootView = list([MacListSection(id: "press", header: AnyView(Text("Press")), rows: [
            MacListRow(UUID(), onTap: { tapped = true }) { Text("T").macListRowPressHighlight().padding(16) },
            MacListRow(UUID()) { Text("S").macListRowPressHighlight().padding(16) },
        ])]); try await settle(host)
        let ro = outline as! MacReorderableOutlineView
        let tc = outline.view(atColumn: 0, row: 2, makeIfNecessary: true) as! MacListHostingView
        let sc = outline.view(atColumn: 0, row: 3, makeIfNecessary: true) as! MacListHostingView
        expect(ro.canTapRow(2) && !ro.canTapRow(3), "canTapRow")
        ro.setRowPressed(3, true); expect(!sc.pressState.isPressed, "static not pressed")
        ro.setRowPressed(2, true); expect(tc.pressState.isPressed, "tappable pressed")
        _ = (outline.dataSource as! MacReorderableList.Coordinator).outlineView(outline, pasteboardWriterForItem: outline.item(atRow: 2)!)
        expect(!tc.pressState.isPressed, "drag clears press")
        ro.setRowPressed(2, true); ro.clearPressedRow(); expect(!tc.pressState.isPressed && !tapped, "clearPressedRow")

        // Live appearance switching inside TabView + scrollingUnderToolbar()
        struct AppearanceTabView: View {
            @State var tab = 1; let rowID = UUID()
            var body: some View {
                TabView(selection: $tab) {
                    Text("Filters").tag(0).tabItem { Label("Filters", systemImage: "shield") }
                    MacReorderableList(
                        sections: [MacListSection(id: "app", header: AnyView(Text("Protection")), rows: [
                            MacListRow(rowID) { Text("AdGuard Popup Blocker").font(.headline).foregroundStyle(.primary).padding(16) }
                        ])],
                        header: AnyView(Text("Scripts 12").font(.title2.bold()).foregroundStyle(.primary).padding(16)),
                        onMove: { _ in false }
                    ).scrollingUnderToolbar().tag(1).tabItem { Label("Userscripts", systemImage: "puzzlepiece") }
                }.preferredColorScheme(nil)
            }
        }
        func sampleContrast(_ view: NSView) -> (dark: Int, light: Int) {
            let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!; view.cacheDisplay(in: view.bounds, to: rep)
            let scale = max(1, Int(round(Double(rep.pixelsWide) / max(1, Double(view.bounds.width)))))
            var dark = 0, light = 0
            for y in stride(from: 30 * scale, to: Int(rep.pixelsHigh) - 10 * scale, by: scale) {
                for x in stride(from: 10 * scale, to: Int(rep.pixelsWide) - 10 * scale, by: scale) {
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let lum = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
                    if lum < 0.35 { dark += 1 } else if lum > 0.75 { light += 1 }
                }
            }
            return (dark, light)
        }
        let savedAppearance = NSApp.appearance; defer { NSApp.appearance = savedAppearance }
        NSApp.appearance = NSAppearance(named: .aqua)
        let tabHost = NSHostingView(rootView: AppearanceTabView()); tabHost.frame = NSRect(x: 0, y: 0, width: 540, height: 480)
        let tabWin = NSWindow(contentRect: tabHost.frame, styleMask: [.titled], backing: .buffered, defer: false)
        tabWin.contentView = tabHost; tabWin.orderFrontRegardless(); defer { tabWin.orderOut(nil); tabWin.contentView = nil }
        try await settle(tabHost)
        expect(sampleContrast(tabHost).dark > 100, "light mode dark text")
        NSApp.appearance = NSAppearance(named: .darkAqua); try await settle(tabHost); try await Task.sleep(nanoseconds: 120_000_000)
        expect(sampleContrast(tabHost).light > 100, "dark mode light text")
        NSApp.appearance = NSAppearance(named: .aqua); try await settle(tabHost); try await Task.sleep(nanoseconds: 120_000_000)
        expect(sampleContrast(tabHost).dark > 100, "back to light mode dark text")
    }

    // MARK: - 2. Off-Screen Header Heights & Centering

    private static func testNativeListHeaderHeightsAndCentering() async throws {
        struct HeaderProbe: NSViewRepresentable {
            func makeNSView(context: Context) -> NSView { let v = NSView(); v.identifier = .init("header-center"); return v }
            func updateNSView(_ view: NSView, context: Context) {}
        }
        let ads = (0..<12).map { _ in UUID() }, privacy = [UUID()], annoyance = UUID(), multi = UUID()
        func model(annoyances: [UUID], privacy: [UUID]) -> MacReorderableList {
            MacReorderableList(sections: [
                makeSection("ads", ads), makeSection("multi", [multi]),
                makeSection("annoyances", annoyances, concealable: true), makeSection("privacy", privacy, concealable: true),
            ], header: AnyView(Text("Statistics")), onMove: { _ in false })
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        let outline = MacReorderableOutlineView(), col = NSTableColumn(identifier: .init("content"))
        outline.addTableColumn(col); outline.outlineTableColumn = col; outline.headerView = nil; outline.intercellSpacing = .zero
        scroll.documentView = outline
        let initial = model(annoyances: [], privacy: privacy)
        let coord = MacReorderableList.Coordinator(initial)
        outline.dataSource = coord; outline.delegate = coord; coord.outline = outline
        func update(_ l: MacReorderableList) { coord.update(l, environment: EnvironmentValues()); scroll.layoutSubtreeIfNeeded() }
        func headerH(_ idx: Int) -> CGFloat {
            let row = outline.row(forItem: coord.outlineView(outline, child: idx, ofItem: nil))
            expect(row >= 0 && !outline.rows(in: outline.visibleRect).contains(row), "off-screen header")
            return outline.rect(ofRow: row).height
        }
        update(initial); expect(headerH(3) < 1, "starts concealed")
        update(model(annoyances: [annoyance], privacy: privacy)); expect(headerH(3) > 20 && headerH(4) > 20, "reappears with row")
        update(model(annoyances: [annoyance], privacy: [])); expect(headerH(4) < 1, "conceals when emptied")
        update(model(annoyances: [annoyance], privacy: privacy)); expect(headerH(4) > 20, "reappears when refilled")

        // Header centering across LTR/RTL, widths, overlay/legacy scrollbars
        for dir in [LayoutDirection.leftToRight, .rightToLeft] {
            let header = AnyView(HeaderProbe().frame(width: 240, height: 40))
            func m(_ n: Int) -> MacReorderableList { MacReorderableList(sections: [makeSection("rows", (0..<n).map { _ in UUID() })], header: header, onMove: { _ in false }) }
            let host = NSHostingView(rootView: m(20).environment(\.layoutDirection, dir))
            let win = NSWindow(contentRect: .init(x: 0, y: 0, width: 480, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
            win.contentView = host; defer { win.contentView = nil }
            for w: CGFloat in [480, 360, 720] {
                win.setContentSize(.init(width: w, height: 300))
                for style in [NSScroller.Style.overlay, .legacy] {
                    for count in [20, 1] {
                        host.rootView = m(count).environment(\.layoutDirection, dir); host.layoutSubtreeIfNeeded()
                        host.allDescendants.compactMap { $0 as? NSScrollView }.first!.scrollerStyle = style
                        for _ in 0..<2 { host.layoutSubtreeIfNeeded(); try await Task.sleep(nanoseconds: 60_000_000) }
                        let probe = host.allDescendants.first { $0.identifier?.rawValue == "header-center" }!
                        expect(abs(probe.convert(probe.bounds, to: host).midX - host.bounds.midX) <= 0.5, "header centered")
                    }
                }
            }
        }
    }

    // MARK: - 3. InfoPopoverState (#1190, #1192)

    private static func testInfoPopoverState() {
        let upper = UUID(), lower = UUID()
        let anchors: [InfoPopoverState.Anchor] = [
            .init(token: upper, id: "list", windowNumber: 1, frame: CGRect(x: 300, y: 400, width: 16, height: 16)),
            .init(token: lower, id: "list", windowNumber: 1, frame: CGRect(x: 300, y: 100, width: 16, height: 16)),
        ]
        var state = InfoPopoverState()
        expect(state.anchor(for: "list", in: anchors) == upper, "topmost default")
        state.clicked(lower, id: "list"); expect(state.anchor(for: "list", in: anchors) == lower, "clicked duplicate wins")
        state.clicked(lower, id: "list"); expect(state.anchor(for: "list", in: anchors, fromKeyboard: true) == upper, "keyboard uses topmost")

        expect(state.request(upper, mouseUp: nil) && state.dismiss(upper, mouseDown: 42)
               && state.isClosingClick(upper, eventNumber: 42) && !state.isClosingClick(lower, eventNumber: 42)
               && !state.isClosingClick(upper, eventNumber: 43) && !state.request(upper, mouseUp: 42)
               && state.request(upper, mouseUp: 43), "closing click suppression (#1190)")

        let win = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        let src = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        let anchor = InfoPopoverAnchorView(frame: CGRect(x: 40, y: 220, width: 180, height: 24))
        src.addSubview(anchor); win.contentView = src
        let presenter = InfoPopoverPresenter(); presenter.sourceView = src
        let tok = UUID(); presenter.register(tok, id: "row-1", view: anchor); presenter.select("row-1")
        let initialRect = presenter.attachmentRect
        expect(presenter.state.presented == tok && !initialRect.isEmpty && initialRect != .zero, "initial rect")
        anchor.removeFromSuperview(); expect(presenter.attachmentRect == initialRect, "detached retains rect (#1192)")

        let emptySource = NSView(frame: .zero)
        let emptyP = InfoPopoverPresenter(); emptyP.sourceView = emptySource
        let orphan = InfoPopoverAnchorView(frame: CGRect(x: 40, y: 220, width: 180, height: 24)); src.addSubview(orphan)
        var cleared = false; emptyP.clearSelection = { cleared = true }
        emptyP.register(UUID(), id: "row-2", view: orphan); emptyP.select("row-2")
        expect(emptyP.state.presented == nil && cleared, "empty bounds clears selection")

        // Keyboard navigation: focus on a control scrolled off screen moves to the
        // source view, or closing the popover scrolls the page back to it.
        final class Focusable: NSView { override var acceptsFirstResponder: Bool { true } }
        let page = NSView(frame: src.bounds), source = InfoPopoverSourceView(frame: src.bounds)
        let scroll = NSScrollView(frame: src.bounds), document = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 1500))
        let bottom = Focusable(frame: CGRect(x: 20, y: 60, width: 100, height: 30)), top = Focusable(frame: CGRect(x: 20, y: 1400, width: 100, height: 30))
        let row = InfoPopoverAnchorView(frame: CGRect(x: 40, y: 220, width: 180, height: 24))
        [bottom, top, row].forEach(document.addSubview); scroll.documentView = document
        page.addSubview(source); page.addSubview(scroll); win.contentView = page
        scroll.contentView.scroll(to: .zero)
        let focusP = InfoPopoverPresenter(); focusP.sourceView = source; focusP.register(UUID(), id: "row-3", view: row)
        win.makeFirstResponder(bottom); focusP.select("row-3")
        expect(win.firstResponder === bottom, "visible focus is kept")
        focusP.select(nil); win.makeFirstResponder(top); focusP.select("row-3")
        expect(win.firstResponder === source && !source.canBecomeKeyView, "off-screen focus is parked")
    }

    // MARK: - 4. PopoverWindowShield & Live Popover Geometry

    private static func testPopoverWindowShield() {
        let model = PopoverModel(), box = PopoverBox()
        let host = NSHostingView(rootView: PopoverFixture(model: model, box: box))
        let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 540, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host; window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        pumpRunLoop(0.35)

        func shields() -> [PopoverWindowShieldView] { host.allDescendants.compactMap { $0 as? PopoverWindowShieldView } }
        func popups() -> [NSWindow] { NSApp.windows.filter { $0 !== window && $0.isVisible } }
        expect(shields().isEmpty && popups().isEmpty, "idle empty")

        model.selected = PopoverItem(id: 1); model.selected = PopoverItem(id: 2); model.selected = PopoverItem(id: 1)
        pumpRunLoop(0.35)
        expect(model.selected?.id == 1 && shields().count == 1 && popups().count == 1, "rapid A->B->A")
        let shield = shields()[0], btn1 = box.buttons[1]!
        expect(shield.bounds.contains(shield.convert(btn1.bounds, from: btn1)), "shield contains anchor")

        let dismissFirst = shield.dismiss
        model.selected = PopoverItem(id: 2); pumpRunLoop(0.35)
        expect(model.selected?.id == 2 && popups().count == 1, "retarget")
        dismissFirst(); pumpRunLoop(0.35)
        expect(model.selected?.id == 2 && popups().count == 1, "stale dismiss ignored")
        model.selected = nil; pumpRunLoop(0.35)
        expect(shields().isEmpty && popups().isEmpty, "dismissed")

        model.selected = PopoverItem(id: 2); model.selected = nil; pumpRunLoop(0.35)
        expect(shields().isEmpty && popups().isEmpty, "pre-readiness cancel")
        model.selected = PopoverItem(id: 2); pumpRunLoop(0.35)
        expect(model.selected?.id == 2 && shields().count == 1 && popups().count == 1, "reopen after cancel")
        model.selected = nil; pumpRunLoop(0.35)

        // Clipped row popover at bottom & top viewport edge
        let cModel = PopoverModel(), cBox = PopoverBox()
        let cHost = NSHostingView(rootView: ClippedPopoverFixture(model: cModel, box: cBox))
        window.contentView = cHost; pumpRunLoop(0.35)
        let outline = cHost.allDescendants.compactMap { $0 as? NSOutlineView }.first!, listScroll = outline.enclosingScrollView!
        for topEdge in [false, true] {
            outline.scrollRowToVisible(7); pumpRunLoop(0.3)
            let marker = cBox.buttons[5]!, rect = marker.convert(marker.bounds, to: outline)
            let y = topEdge ? rect.minY + 4 : rect.maxY - 4 - listScroll.contentView.bounds.height
            listScroll.contentView.scroll(to: NSPoint(x: 0, y: y)); listScroll.reflectScrolledClipView(listScroll.contentView); pumpRunLoop(0.3)
            let btn = cBox.buttons[5]!, vis = btn.bounds.intersection(btn.visibleRect)
            expect(!vis.isEmpty && vis.height < btn.bounds.height, "clipped fixture")
            let pt = btn.convert(NSPoint(x: vis.midX, y: vis.midY), to: nil)
            expect(listScroll.hitTest(listScroll.superview!.convert(pt, from: nil))?.isDescendant(of: outline) == true, "clipped hitTest")
            cModel.selected = PopoverItem(id: 5); pumpRunLoop(0.35)
            expect(cModel.selected?.id == 5 && popups().count == 1, "clipped popover opens (topEdge=\(topEdge) sel=\(String(describing: cModel.selected?.id)) popups=\(popups().count))")
            let pop = popups()[0], f = pop.frame; pumpRunLoop(0.3)
            expect(pop.frame == f, "settled placement")
            cModel.selected = nil; pumpRunLoop(0.35); expect(popups().isEmpty, "clipped dismisses")
        }

        // Standalone shield event filtering & offscreen anchor rejection
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let popup = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let sShield = PopoverWindowShieldView(); var dismissals = 0; sShield.dismiss = { dismissals += 1 }
        expect(!sShield.consume(.leftMouseDown, in: parent), "unmounted shield")
        parent.contentView = sShield
        for ev in [NSEvent.EventType.leftMouseDown, .rightMouseDown, .otherMouseDown] {
            expect(!sShield.consume(ev, in: parent) && !sShield.consume(ev, in: popup), "mouse dismisses")
        }
        expect(dismissals == 3 && sShield.consume(.scrollWheel, in: parent) && dismissals == 3
               && !sShield.consume(.scrollWheel, in: popup) && !sShield.consume(.leftMouseDown, in: nil)
               && !sShield.consume(.keyDown, in: parent), "shield scroll/key rules")
        parent.contentView = NSView(); expect(sShield.window == nil && !sShield.consume(.leftMouseDown, in: parent), "removed shield")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let doc = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 600)); scroll.documentView = doc; parent.contentView = scroll
        let visA = InfoPopoverAnchorView(frame: NSRect(x: 100, y: 40, width: 16, height: 16))
        let offA = InfoPopoverAnchorView(frame: NSRect(x: 100, y: 340, width: 16, height: 16))
        doc.addSubview(visA); doc.addSubview(offA); scroll.contentView.scroll(to: .zero); parent.layoutIfNeeded()
        let p = InfoPopoverPresenter(); let visT = UUID(), offT = UUID()
        p.register(visT, id: "shared", view: visA); p.register(offT, id: "shared", view: offA); p.sourceView = scroll
        p.select("shared"); expect(p.state.presented == visT && p.attachmentRect == CGRect(x: 100, y: scroll.bounds.height - 56, width: 16, height: 16), "visible anchor wins")
        visA.frame.origin.y = -8; p.select("shared")
        expect(p.state.presented == visT && p.attachmentRect == CGRect(x: 100, y: scroll.bounds.height - 8, width: 16, height: 8), "partial anchor rect")
        visA.frame.origin.y = -40; var clearedSel = false; p.clearSelection = { [weak p] in clearedSel = true; p?.select(nil) }
        p.select("shared"); expect(clearedSel && p.state.presented == nil, "no visible clears")

        // Side-fitting geometry
        let s1440 = CGRect(x: 0, y: 0, width: 1440, height: 900), titleR = CGRect(x: 32, y: 300, width: 140, height: 20)
        expect(InfoPopoverPresenter.sideFittingRect(titleR, screenRect: titleR, screenVisible: s1440) == titleR, "normal title rect kept")
        let wide = CGRect(x: 32, y: 400, width: 1340, height: 60)
        expect(InfoPopoverPresenter.sideFittingRect(wide, screenRect: wide, screenVisible: s1440) == CGRect(x: 32, y: 400, width: 1, height: 60), "wide collapses")
        let s1000 = CGRect(x: 0, y: 0, width: 1000, height: 640), w1000 = CGRect(x: 32, y: 300, width: 900, height: 60)
        let tight = InfoPopoverPresenter.sideFittingRect(w1000, screenRect: w1000, screenVisible: s1000)
        expect(tight.width == 1 && (s1000.maxX - tight.minX) >= InfoPopoverPresenter.requiredSideClearance, "tight side clearance")

        // Live maximized window: name-anchored side arrow & page-hosted header bottom arrow
        if let visScreen = NSScreen.main?.visibleFrame {
            let nModel = PopoverModel(); window.setFrame(visScreen, display: true)
            window.contentView = NSHostingView(rootView: NameAnchoredRowFixture(model: nModel)); window.makeKeyAndOrderFront(nil); pumpRunLoop(0.35)
            nModel.selected = PopoverItem(id: 1); pumpRunLoop(0.35)
            let edge = popups().first?.contentView?.superview?.value(forKey: "anchorEdge") as? UInt
            expect(popups().count == 1 && (edge == 0 || edge == 2), "side arrow (got \(String(describing: edge)))")
            nModel.selected = nil; pumpRunLoop(0.35); expect(popups().isEmpty, "name dismiss")

            let hModel = PopoverModel()
            window.contentView = NSHostingView(rootView: HeaderPopoverFixture(model: hModel)); window.makeKeyAndOrderFront(nil); pumpRunLoop(0.35)
            hModel.selected = PopoverItem(id: 99); pumpRunLoop(0.35)
            let hEdge = popups().first?.contentView?.superview?.value(forKey: "anchorEdge") as? UInt
            expect(popups().count == 1 && hEdge == 3, "header top arrow (got \(String(describing: hEdge)))")
            hModel.selected = nil; pumpRunLoop(0.35); expect(popups().isEmpty, "header dismiss")
        }
    }

    // MARK: - 5. ListDisplayOrder & StableSnapshot Sync

    private static func testListDisplayOrderSync() async {
        struct SyncItem: Identifiable { let id = UUID(); let key: String }
        let key: (SyncItem) -> String? = \.key
        let devB = ["a", "b", "c", "d", "e"].map { SyncItem(key: $0) }, none = Data()
        let remote = ["d", "b", "c", "a"], midSync = ListDisplayOrder.saving([devB[2], devB[0]], in: devB)
        expect(ListDisplayOrder.applying(remote, to: devB, current: midSync, baseline: none, key: key) == nil, "in-flight reorder kept")
        let followed = ListDisplayOrder.applying(remote, to: devB, current: none, baseline: none, key: key)!
        expect(ListDisplayOrder.sorted(devB, order: followed).compactMap(key) == ["d", "b", "c", "a", "e"]
               && ListDisplayOrder.applying(nil, to: devB, current: none, baseline: none, key: key) == nil, "untouched follows remote")

        let devA = Array(devB.dropLast())
        let sentReorder = ListDisplayOrder.exportedKeys(devA, order: ListDisplayOrder.saving([devA[3], devA[0]], in: devA), key: key)
        let onB = ListDisplayOrder.applying(sentReorder, to: devB, current: none, baseline: none, key: key)!
        let sentReset = ListDisplayOrder.exportedKeys(devA, order: ListDisplayOrder.cleared, key: key)
        let resetOnB = ListDisplayOrder.applying(sentReset, to: devB, current: onB, baseline: onB, key: key)
        expect(ListDisplayOrder.sorted(devB, order: onB).first?.key == "d" && sentReset == []
               && resetOnB == ListDisplayOrder.cleared && ListDisplayOrder.exportedKeys(devB, order: resetOnB!, key: key) == []
               && ListDisplayOrder.sorted(devB, order: resetOnB!).compactMap(key) == ["a", "b", "c", "d", "e"], "reset syncs")

        let suiteName = "wblock.list-order-sync.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        ListDisplayOrder.adopt(sentReorder, to: devB, key: "order", baseline: ListDisplayOrder.synced("order", defaults: suite), defaults: suite, itemKey: key)
        expect(suite.data(forKey: "order") == onB && ListDisplayOrder.synced("order", defaults: suite) == onB, "adopt reorder")
        for start in [onB, none] {
            suite.set(start, forKey: "order"); suite.set(start, forKey: "orderSynced")
            ListDisplayOrder.adopt(sentReset, to: devB, key: "order", baseline: ListDisplayOrder.synced("order", defaults: suite), defaults: suite, itemKey: key)
            let uploaded = ListDisplayOrder.exportedKeys(devB, order: suite.data(forKey: "order") ?? none, key: key)
            expect(uploaded == [] && ListDisplayOrder.applying(uploaded, to: devB, current: onB, baseline: onB, key: key) == ListDisplayOrder.cleared, "reset propagates")
        }
        suite.set(midSync, forKey: "order"); suite.set(onB, forKey: "orderSynced")
        ListDisplayOrder.adopt(sentReset, to: devB, key: "order", baseline: ListDisplayOrder.synced("order", defaults: suite), defaults: suite, itemKey: key)
        expect(suite.data(forKey: "order") == midSync, "unsynced reorder survives")
        ListDisplayOrder.markSynced(ListDisplayOrder.exportedKeys(devB, order: midSync, key: key), items: devB, key: "order", defaults: suite, itemKey: key)
        expect(ListDisplayOrder.synced("order", defaults: suite) == midSync, "markSynced")

        var order = ["a", "b"], dragged = false
        let final = await StableSnapshot.build(state: { order }) {
            let cap = order; await Task.yield(); if !dragged { dragged = true; order = ["b", "a"] }; return cap
        }
        expect(final.value == ["b", "a"], "StableSnapshot catches mid-build reorder")
        let shared = SyncItem(key: "x")
        expect(!ListDisplayOrder.merging(["x", "a"], into: [shared, devB[0], shared], key: key).isEmpty, "duplicate IDs safe")
    }

    // MARK: - 6. AppTabView Selection Isolation (macOS 26+)

    private static func testTabSelectionIsolation() {
        guard #available(macOS 26.0, *) else { return }
        let selection = AppTabSelection(), model = TabContentModel(), counts = TabCounts()
        let host = NSHostingView(rootView: TabFixture(selection: selection, model: model, counts: counts))
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        func step() { host.layoutSubtreeIfNeeded(); pumpRunLoop(0.15); host.layoutSubtreeIfNeeded() }
        step()
        for t in [1, 2, 0] { selection.value = t; step() }
        let p0 = counts.parents, pages0 = counts.pages, ids0 = counts.identities
        expect(Set(pages0.keys) == ["Filters", "Userscripts", "Settings"], "all tabs realized")
        for t in [1, 2, 0, 2, 1, 0] {
            selection.value = t; step()
            expect(counts.bannerTab == t, "bottom banner follows the selected tab")
        }
        expect(counts.parents == p0 && counts.pages == pages0 && counts.identities == ids0, "tab switching isolated")
        model.value = 1; step()
        for t in [1, 2, 0] { selection.value = t; step() }
        expect(counts.values.values.allSatisfy { $0 == 1 } && counts.identities == ids0, "model updates preserve page state")
    }

    private static func testTabReselectScrollsToTop() {
        guard #available(macOS 26.0, *) else { return }
        func page(_ name: String) -> some View { Form { ForEach(0..<80, id: \.self) { Text("\(name) \($0)") } }.formStyle(.grouped) }
        let selection = AppTabSelection()
        let host = NSHostingController(rootView: AppTabView(selection: selection, filters: page("Filters"), userscripts: page("Userscripts"), settings: page("Settings")))
        host.sceneBridgingOptions = [.toolbars]
        let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 700, height: 640), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        win.contentViewController = host; win.makeKeyAndOrderFront(nil)
        defer { win.orderOut(nil); win.contentViewController = nil }
        pumpRunLoop(1)
        let content = win.contentView!
        guard let tabs = content.superview!.allDescendants.compactMap({ $0 as? NSSegmentedControl }).first else { fail("tab control not found") }
        func pageScroll() -> NSScrollView { content.allDescendants.compactMap { $0 as? NSScrollView }.first { !$0.isHiddenOrHasHiddenAncestor }! }
        func scrollDown() { let s = pageScroll(); s.contentView.scroll(to: NSPoint(x: 0, y: 900)); s.reflectScrolledClipView(s.contentView) }
        func offset() -> CGFloat { pageScroll().contentView.bounds.minY }
        func click(_ index: Int, times: Int = 1) {
            let frame = tabs.convert(tabs.bounds, to: nil), point = NSPoint(x: frame.minX + frame.width * (CGFloat(index) + 0.5) / 3, y: frame.midY)
            for count in 1...times {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    NSApp.postEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
                                                       context: nil, eventNumber: count, clickCount: count, pressure: type == .leftMouseDown ? 1 : 0)!, atStart: false)
                }
            }
            let end = Date().addingTimeInterval(0.8)
            while Date() < end { if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) { NSApp.sendEvent(event) } }
        }
        scrollDown(); click(2)
        expect(selection.value == 2, "clicking another tab selects it")
        click(0); expect(selection.value == 0 && offset() > 800, "returning to a tab keeps its scroll position")
        click(0); expect(selection.value == 0 && offset() <= 0, "clicking the selected tab scrolls to the top")
        click(2); scrollDown(); click(2, times: 2)
        expect(selection.value == 2 && offset() <= 0, "double-clicking a tab scrolls to the top")
    }

    // MARK: - 7. MainWindowFrameRestorer

    private static func testMainWindowFrameRestore() {
        let key = MainWindowFrameRestorer.frameDefaultsKey
        let prev = UserDefaults.standard.object(forKey: key)
        defer {
            if let prev { UserDefaults.standard.set(prev, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        UserDefaults.standard.removeObject(forKey: key)
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { fail("no screen") }
        let vf = screen.visibleFrame
        func makeWin(_ rect: NSRect) -> NSWindow {
            let w = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.orderFront(nil); w.setIsVisible(true); return w
        }
        func persisted() -> NSRect { NSRectFromString(UserDefaults.standard.string(forKey: key)!) }
        func framesMatch(_ a: NSRect, _ b: NSRect) -> Bool {
            abs(a.origin.x - b.origin.x) <= 1 && abs(a.origin.y - b.origin.y) <= 1
                && abs(a.size.width - b.size.width) <= 1 && abs(a.size.height - b.size.height) <= 1
        }

        let savedFrame = NSRect(x: vf.minX + vf.width * 0.12, y: vf.minY + vf.height * 0.12, width: vf.width * 0.7, height: vf.height * 0.7)
        let w1 = makeWin(NSRect(x: 20, y: 20, width: 500, height: 400)); defer { w1.orderOut(nil) }
        let r1 = MainWindowFrameRestorer()
        expect(r1.adopt(w1), "adopts normal window")
        w1.setFrame(savedFrame, display: true); r1.saveFrame(for: w1)
        let pSaved = persisted()

        let w2 = makeWin(NSRect(x: 400, y: 300, width: 320, height: 240)); defer { w2.orderOut(nil) }
        let r2 = MainWindowFrameRestorer()
        expect(r2.adopt(w2) && framesMatch(w2.frame, pSaved), "restores saved frame")

        let shrink = NSRect(x: vf.midX - 180, y: vf.midY - 140, width: 360, height: 280)
        w2.setFrame(shrink, display: true); r2.saveFrame(for: w2)
        expect(framesMatch(persisted(), pSaved), "ignores SwiftUI shrink")
        pumpRunLoop(0.35)
        expect(framesMatch(w2.frame, pSaved) && framesMatch(persisted(), pSaved), "re-applies after settle")

        let userFrame = NSRect(x: vf.minX + vf.width * 0.18, y: vf.minY + vf.height * 0.16, width: vf.width * 0.62, height: vf.height * 0.6)
        w2.setFrame(userFrame, display: true); r2.saveFrame(for: w2)
        let pUser = persisted()
        let w3 = makeWin(shrink); defer { w3.orderOut(nil) }
        expect(MainWindowFrameRestorer().adopt(w3) && framesMatch(w3.frame, pUser), "later launch restores user frame")

        let panel = NSPanel(contentRect: NSRect(x: 10, y: 10, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        expect(!MainWindowFrameRestorer().adopt(panel), "ignores NSPanel")
    }

    private static func testSwipeBackNavigation() {
        var s = SwipeBackGestureState()
        func scroll(_ phase: NSEvent.Phase, momentum: Bool = false, dx: CGFloat = 0, dy: CGFloat = 0, enabled: Bool = true, rm: Bool = false) -> SwipeBackGestureState.ScrollOutcome {
            s.handleScroll(phase: phase, hasMomentum: momentum, dx: dx, dy: dy, swipeEnabled: enabled, reduceMotion: rm)
        }
        func track(_ amount: CGFloat, _ phase: NSEvent.Phase, complete: Bool = false) -> SwipeBackGestureState.TrackAction {
            s.handleTrackUpdate(amount: amount, phase: phase, isComplete: complete)
        }
        expect(scroll(.began, momentum: true, dx: 24) == .passThrough && s.mode == .idle
               && scroll(.began, dx: 2, dy: 3) == .passThrough && s.mode == .pendingAxis(dx: 2, dy: 3)
               && scroll(.changed, dx: 1, dy: 10) == .passThrough && s.mode == .idle
               && scroll(.began, dx: -12) == .passThrough && s.mode == .idle
               && scroll(.began, dx: 12, enabled: false) == .passThrough && s.mode == .idle, "swipe rejection gates")
        expect(scroll(.began, dx: 10, dy: 1) == .startTracking && s.isActiveTracking
               && track(0.4, .changed) == .update(progress: 0.4) && track(1.0, .changed) == .update(progress: 1.0)
               && track(0.996, .ended) == .commit(stop: true) && s.mode == .committing && track(1.0, [], complete: true) == .ignore, "commit once")
        s.finishCommit(); expect(s.mode == .idle, "finishCommit")
        expect(scroll(.mayBegin) == .passThrough && scroll(.changed, dx: 9) == .startTracking
               && track(-0.35, .changed) == .update(progress: 0.35) && track(0.0, [], complete: true) == .cancel(stop: false) && s.mode == .idle, "cancel settles")
        expect(scroll(.began, dx: 12, rm: true) == .startTracking && track(0.4, .changed) == .update(progress: 0) && track(0.4, .ended) == .commit(stop: true), "reduce motion commits")
        s.finishCommit()
        expect(scroll(.began, dx: 12, rm: true) == .startTracking && track(0.15, .ended) == .cancel(stop: true) && s.mode == .idle, "reduce motion below threshold cancels")

        let model = NavModel(), host = NSHostingView(rootView: SwipeBackFixtureView(model: model))
        let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 420), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua); win.contentView = host; win.makeKeyAndOrderFront(nil)
        defer { win.orderOut(nil); win.contentView = nil }
        pumpRunLoop(0.3)
        host.allDescendants.compactMap { $0 as? SwipeBackRootSnapshotView }.first!.captureCurrentContent()
        expect(abs((SwipeBackSnapshotCache.shared.snapshot(for: win)?.size.width ?? 0) - host.bounds.width) < 1, "root snapshot cached")
        model.pushed = true; pumpRunLoop(0.35)
        let backMon = host.allDescendants.compactMap { $0 as? SwipeBackMonitorView }.first!
        backMon.beginTestingInteractiveSwipe(reduceMotion: false)
        let overlay = backMon.overlayView!, w = overlay.bounds.width
        expect(overlay.superview === host && overlay.underlayLayer.contents != nil && overlay.foregroundContentLayer.contents != nil && overlay.foregroundLayer.backgroundColor != nil, "overlay layers")
        backMon.applyTrackUpdate(amount: 0.4, phase: .changed, isComplete: false)
        expect(abs(overlay.foregroundLayer.position.x - w * 0.4) < 0.5 && abs(overlay.underlayLayer.position.x - (-w * 0.25 * 0.6)) < 0.5 && model.pushed, "1:1 tracking & parallax")
        backMon.applyTrackUpdate(amount: 0.2, phase: .ended, isComplete: false); backMon.applyTrackUpdate(amount: 0.0, phase: [], isComplete: true)
        expect(backMon.overlayView == nil && overlay.superview == nil && model.pushed, "cancel removes overlay")
        win.setContentSize(NSSize(width: 760, height: 460)); pumpRunLoop(0.15); backMon.beginTestingInteractiveSwipe(reduceMotion: false)
        expect(backMon.overlayView?.underlayLayer.contents == nil, "mismatched snapshot skipped")
        backMon.applyTrackUpdate(amount: 0.0, phase: .cancelled, isComplete: true)
        win.setContentSize(NSSize(width: 640, height: 420)); pumpRunLoop(0.15); backMon.beginTestingInteractiveSwipe(reduceMotion: false)
        expect(backMon.overlayView?.underlayLayer.contents != nil, "restored size uses snapshot")
        var stop: ObjCBool = false
        backMon.applyTrackUpdate(amount: 0.55, phase: .changed, isComplete: false, stop: &stop); expect(!stop.boolValue && model.pushed, "mid-drag no stop")
        backMon.applyTrackUpdate(amount: 0.996, phase: .ended, isComplete: false, stop: &stop); expect(stop.boolValue, "tail snap stops")
        pumpRunLoop(0.35)
        expect(!model.pushed && host.subviews.allSatisfy { !($0 is SwipeBackTransitionOverlayView) } && SwipeBackSnapshotCache.shared.snapshot(for: win) == nil, "commit pops & cleans up")
        model.pushed = true; pumpRunLoop(0.35)
        let rmMon = host.allDescendants.compactMap { $0 as? SwipeBackMonitorView }.first!
        rmMon.beginTestingInteractiveSwipe(reduceMotion: true); expect(rmMon.overlayView == nil, "RM no overlay")
        stop = false; rmMon.applyTrackUpdate(amount: 0.4, phase: .ended, isComplete: false, stop: &stop)
        pumpRunLoop(0.35); expect(stop.boolValue && !model.pushed, "RM commits")
    }
}
