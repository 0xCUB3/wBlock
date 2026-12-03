import AppKit
import CoreGraphics
import Foundation

@MainActor
@main
struct InfoPopoverStateTests {
    static func main() {
        // Two rows of one regional list share an ID. Frames order them: the upper row is the topmost.
        let upper = UUID(), lower = UUID()
        let anchors: [InfoPopoverState.Anchor] = [
            .init(token: upper, id: "list", windowNumber: 1, frame: CGRect(x: 300, y: 400, width: 16, height: 16)),
            .init(token: lower, id: "list", windowNumber: 1, frame: CGRect(x: 300, y: 100, width: 16, height: 16)),
        ]
        var state = InfoPopoverState()
        precondition(state.anchor(for: "list", in: anchors) == upper, "without a click the topmost duplicate by frame must present")
        // A click presents from its own duplicate even when another duplicate sits higher.
        state.clicked(lower, id: "list")
        precondition(state.anchor(for: "list", in: anchors) == lower, "the clicked duplicate must present")
        state.clicked(lower, id: "list")
        precondition(state.anchor(for: "list", in: anchors, fromKeyboard: true) == upper, "a keyboard selection must show the topmost duplicate")

        // Issue #1190: clicking the same row while its popover is open records a closing click
        // for that token/event so MacReorderableList suppresses the duplicate tap.
        precondition(state.request(upper, mouseUp: nil), "initial request must present")
        precondition(state.dismiss(upper, mouseDown: 42), "dismissing the presented token must succeed")
        precondition(state.isClosingClick(upper, eventNumber: 42), "same token + event number must match closing click")
        precondition(!state.isClosingClick(lower, eventNumber: 42), "different token must not match closing click")
        precondition(!state.isClosingClick(upper, eventNumber: 43), "next event number must not match closing click")
        precondition(!state.request(upper, mouseUp: 42), "re-request on closing click must be suppressed")
        precondition(state.request(upper, mouseUp: 43), "subsequent click must reopen")

        // Issue #1192: InfoPopoverPresenter must retain its valid attachment rect
        // if the anchor transiently loses bounds/window during a row rebuild,
        // instead of falling back to .zero (top-left of the screen).
        let window = NSWindow(
            contentRect: CGRect(x: 100, y: 100, width: 600, height: 500),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let source = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 500))
        let anchorView = InfoPopoverAnchorView(frame: CGRect(x: 40, y: 220, width: 180, height: 24))
        source.addSubview(anchorView)
        window.contentView = source

        let presenter = InfoPopoverPresenter()
        presenter.sourceView = source
        let token = UUID()
        presenter.register(token, id: "row-1", view: anchorView)
        presenter.select("row-1")
        let initialRect = presenter.attachmentRect
        precondition(presenter.state.presented == token, "visible anchor must present")
        precondition(!initialRect.isEmpty && initialRect != .zero, "initial attachment rect must be non-zero")

        // Simulate transient row re-hosting clearing the anchor's bounds/window.
        anchorView.removeFromSuperview()
        let fallbackRect = presenter.attachmentRect
        precondition(fallbackRect == initialRect, "transiently detached anchor must keep its last valid rect instead of .zero")

        // Selecting an item when sourceView has empty bounds must not open at .zero.
        let emptyPresenter = InfoPopoverPresenter()
        emptyPresenter.sourceView = NSView(frame: .zero)
        let orphanAnchor = InfoPopoverAnchorView(frame: CGRect(x: 40, y: 220, width: 180, height: 24))
        source.addSubview(orphanAnchor)
        var cleared = false
        emptyPresenter.clearSelection = { cleared = true }
        emptyPresenter.register(UUID(), id: "row-2", view: orphanAnchor)
        emptyPresenter.select("row-2")
        precondition(emptyPresenter.state.presented == nil && cleared, "selection without a valid attachment rect must clear instead of opening at .zero")

        print("PASS: info popovers present from the clicked duplicate, otherwise from the topmost frame, and never fall back to .zero")
    }
}
