import SwiftUI

struct UndoRedoToolbar: ToolbarContent {
    let canUndo: Bool
    let canRedo: Bool
    let undo: () -> Void
    let redo: () -> Void

    private var placement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .automatic
        #endif
    }

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: placement) {
            UndoRedoButtons(canUndo: canUndo, canRedo: canRedo, undo: undo, redo: redo)
        }
    }
}

/// The two buttons without a toolbar wrapper, so macOS can place them in a
/// shared glass group apart from search (#771). A builder rather than a View
/// type: wrapped in its own view, AppKit read the first button's name for
/// every button in the toolbar group.
@ViewBuilder
func UndoRedoButtons(
    canUndo: Bool,
    canRedo: Bool,
    undo: @escaping () -> Void,
    redo: @escaping () -> Void
) -> some View {
    Button(action: undo) {
        Label("Undo", systemImage: "arrow.uturn.backward")
    }
    .labelStyle(.iconOnly)
    .help("Undo")
    .disabled(!canUndo)
    Button(action: redo) {
        Label("Redo", systemImage: "arrow.uturn.forward")
    }
    .labelStyle(.iconOnly)
    .help("Redo")
    .disabled(!canRedo)
}

/// Undo, Redo and Search for the site pages opened from Settings (Site
/// Overrides, Regex Redirects), placed the same way on each page (#1096).
struct SitePageToolbar<Trailing: View>: ViewModifier {
    let canUndo: Bool
    let canRedo: Bool
    let undo: () -> Void
    let redo: () -> Void
    @Binding var searchText: String
    private let hasTrailing: Bool
    @ViewBuilder let trailing: () -> Trailing
    #if os(macOS)
    @State private var showSearch = false
    #endif

    init(
        canUndo: Bool,
        canRedo: Bool,
        undo: @escaping () -> Void,
        redo: @escaping () -> Void,
        searchText: Binding<String>,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.canUndo = canUndo
        self.canRedo = canRedo
        self.undo = undo
        self.redo = redo
        self._searchText = searchText
        self.hasTrailing = Trailing.self != EmptyView.self
        self.trailing = trailing
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) {
            content
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        UndoRedoButtons(canUndo: canUndo, canRedo: canRedo, undo: undo, redo: redo)
                    }
                    if hasTrailing {
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                        ToolbarItem(placement: .topBarTrailing) {
                            trailing()
                        }
                    }
                }
                .searchable(text: $searchText, prompt: "Search")
                .searchKeepsBarCompat()
        } else {
            // No branching inside ToolbarContentBuilder for iOS 15 compatibility.
            content
                .toolbar {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        UndoRedoButtons(canUndo: canUndo, canRedo: canRedo, undo: undo, redo: redo)
                        trailing()
                    }
                }
                .searchable(text: $searchText, prompt: "Search")
                .searchKeepsBarCompat()
        }
        #else
        if #available(macOS 26.0, *) {
            content
                .toolbar {
                    ToolbarItemGroup(placement: .automatic) {
                        UndoRedoButtons(canUndo: canUndo, canRedo: canRedo, undo: undo, redo: redo)
                    }
                    if hasTrailing {
                        ToolbarSpacer(.fixed, placement: .automatic)
                        ToolbarItem(placement: .automatic) {
                            trailing()
                        }
                    }
                }
                .toolbarSearch(text: $searchText, focusRequest: $showSearch, prompt: "Search")
        } else {
            content
                .modifier(MacPushedActionsToolbar {
                    UndoRedoButtons(canUndo: canUndo, canRedo: canRedo, undo: undo, redo: redo)
                    trailing()
                })
                .toolbarSearch(text: $searchText, focusRequest: $showSearch, prompt: "Search")
        }
        #endif
    }
}

extension SitePageToolbar where Trailing == EmptyView {
    init(
        canUndo: Bool,
        canRedo: Bool,
        undo: @escaping () -> Void,
        redo: @escaping () -> Void,
        searchText: Binding<String>
    ) {
        self.init(
            canUndo: canUndo,
            canRedo: canRedo,
            undo: undo,
            redo: redo,
            searchText: searchText
        ) {
            EmptyView()
        }
    }
}
