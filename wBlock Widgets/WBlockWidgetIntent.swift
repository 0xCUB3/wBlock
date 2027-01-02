import AppIntents
#if os(macOS) && !WBLOCK_WIDGETS
import AppKit
#endif

/// A widget button. Pausing and updating reload Safari's content blockers, which takes longer
/// than a widget may run, so the button opens wBlock and the app does the work.
/// Compiled into both the app and the widget; only the app's copy performs.
@available(iOS 17.0, macOS 14.0, *)
struct WBlockWidgetIntent: AppIntent {
    static let title: LocalizedStringResource = "wBlock"
    static let isDiscoverable = false
    static let openAppWhenRun = true

    /// A `HomeScreenActions.Action` raw value.
    @Parameter(title: "wBlock") var action: String

    init() {}

    init(action: String) {
        self.action = action
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WBLOCK_WIDGETS
        if let action = HomeScreenActions.Action(rawValue: action) {
            #if os(macOS)
            // The app can be running with its window closed.
            if !NSApp.windows.contains(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) {
                AppDelegate.current?.openNewTabHandler?()
            }
            #endif
            HomeScreenActions.shared.request(action)
        }
        #endif
        return .result()
    }
}
