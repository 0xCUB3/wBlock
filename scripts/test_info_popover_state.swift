import Foundation
import CoreGraphics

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
        print("PASS: info popovers present from the clicked duplicate, otherwise from the topmost frame")
    }
}
