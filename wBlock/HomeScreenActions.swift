import Combine
#if os(iOS)
import UIKit
#endif

/// Keep a cold-launch shortcut until the foreground scene and filter manager are ready.
/// Remember the user's explicit intent so a stale "Pause" cannot resume protection.
@MainActor
final class HomeScreenActions: ObservableObject {
    enum Action: String {
        case checkUpdates, pause, resume, updateFilters

        static func protection(paused: Bool) -> Self { paused ? .resume : .pause }
    }

    static let shared = HomeScreenActions()
    @Published var pending: Action?

    func take(ready: Bool, onboarded: Bool, paused: Bool) -> Action? {
        guard ready, let action = pending else { return nil }
        pending = nil
        if action == .updateFilters { return action } // Existing URL action.
        guard onboarded else { return nil }
        return action == .checkUpdates || action == .protection(paused: paused) ? action : nil
    }

    #if os(iOS)
    func refresh(paused: Bool, onboarded: Bool) {
        let protection = Action.protection(paused: paused)
        UIApplication.shared.shortcutItems = onboarded ? [
            UIApplicationShortcutItem(
                type: Action.checkUpdates.rawValue, localizedTitle: String(localized: "Check for Updates"),
                localizedSubtitle: nil, icon: UIApplicationShortcutIcon(type: .update)
            ),
            UIApplicationShortcutItem(
                type: protection.rawValue,
                localizedTitle: paused ? String(localized: "Resume Blocking") : String(localized: "Pause Blocking"),
                localizedSubtitle: nil, icon: UIApplicationShortcutIcon(systemImageName: paused ? "play.fill" : "pause.fill")
            )
        ] : []
    }
    #endif
}

#if os(iOS)
final class ShortcutSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard let action = HomeScreenActions.Action(rawValue: shortcutItem.type) else {
            completionHandler(false)
            return
        }
        // Update progress and the paused state show on Filters. A cold launch already starts there.
        NotificationCenter.default.post(name: .wBlockSelectTabRequest, object: 0)
        HomeScreenActions.shared.pending = action
        completionHandler(true)
    }
}
#endif
