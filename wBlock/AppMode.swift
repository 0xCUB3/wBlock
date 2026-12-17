import Foundation
import SwiftUI
import wBlockCoreService

/// Pure presentation mode for wBlock (#404).
///
/// Stored device-locally in `UserDefaults.standard` (never in the shared app
/// group or iCloud Sync payload; included in local backups). Switching modes
/// never mutates filter lists or userscripts.
enum AppMode: String, CaseIterable, Identifiable, Sendable {
    /// Default streamlined layout; raw value stays `"basic"` for stored
    /// preference compatibility.
    case basic
    /// Full filter-list and userscript layout ("Show All Lists").
    case advanced

    static let storageKey = "wBlock.appMode"

    var id: String { rawValue }

    /// True when the install has user-added custom filter lists or user-added
    /// scripts that require Advanced mode to manage directly.
    /// Retired built-in lists that wBlock converted to custom copies during an
    /// upgrade (for example Adblock Warning Removal List) do not count as
    /// user-added custom content.
    @MainActor
    static func detectCustomContent(
        filterLists: [FilterList]? = nil,
        isRetiredBuiltInURL: (URL) -> Bool = { _ in false }
    ) -> Bool {
        let lists = filterLists ?? ProtobufDataManager.shared.getFilterLists()
        if lists.contains(where: { $0.isCustom && !isRetiredBuiltInURL($0.url) }) {
            return true
        }
        return UserScriptManager.shared.userScripts.contains {
            UserScriptManager.shared.builtInTier(for: $0) == nil
        }
    }

    /// Persists the initial default once if no explicit choice has been stored yet.
    /// Existing installs with custom lists or user-added scripts stay in `.advanced`;
    /// everyone else starts in Standard (`.basic`).
    @discardableResult
    static func seedIfNeeded(
        hasCompletedOnboarding: Bool,
        hasCustomContent: Bool = false,
        defaults: UserDefaults = .standard
    ) -> AppMode {
        if let raw = defaults.string(forKey: storageKey),
           let stored = AppMode(rawValue: raw) {
            return stored
        }
        let resolved: AppMode = (hasCompletedOnboarding && hasCustomContent) ? .advanced : .basic
        defaults.set(resolved.rawValue, forKey: storageKey)
        return resolved
    }
}

/// Pure transition state machine shared by all mode-switch entry points
/// (Settings toggle, menu bar command, and Upgrade Notice).
struct AppModeSwitchState: Equatable, Sendable {
    var activeMode: AppMode = .basic
    var pendingMode: AppMode? = nil
    var generation: Int = 0
    var searchActive: Bool = false
    var popoversOpen: Bool = false
    var hasFlushedForPending: Bool = false
}

enum AppModeSwitchEvent: Equatable, Sendable {
    case requestSwitch(target: AppMode, needsFlush: Bool)
    case commit(generation: Int)
    case openTransientUI(search: Bool, popover: Bool)
}

struct AppModeSwitchTransition: Equatable, Sendable {
    var state: AppModeSwitchState
    var shouldFlush: Bool
    var didCommit: Bool
}

enum AppModeSwitchReducer {
    static func reduce(_ current: AppModeSwitchState, event: AppModeSwitchEvent) -> AppModeSwitchTransition {
        var next = current
        switch event {
        case let .requestSwitch(target, needsFlush):
            if target == next.activeMode {
                if next.pendingMode != nil {
                    next.generation += 1
                    next.pendingMode = nil
                    next.hasFlushedForPending = false
                }
                if target == .basic {
                    next.searchActive = false
                }
                return AppModeSwitchTransition(state: next, shouldFlush: false, didCommit: false)
            }
            next.generation += 1
            next.pendingMode = target
            next.searchActive = false
            next.popoversOpen = false
            let shouldFlush = needsFlush && !next.hasFlushedForPending
            if shouldFlush {
                next.hasFlushedForPending = true
            }
            return AppModeSwitchTransition(state: next, shouldFlush: shouldFlush, didCommit: false)

        case let .commit(generation):
            guard generation == next.generation, let target = next.pendingMode else {
                return AppModeSwitchTransition(state: next, shouldFlush: false, didCommit: false)
            }
            next.activeMode = target
            next.pendingMode = nil
            next.hasFlushedForPending = false
            next.searchActive = false
            next.popoversOpen = false
            return AppModeSwitchTransition(state: next, shouldFlush: false, didCommit: true)

        case let .openTransientUI(search, popover):
            guard next.pendingMode == nil else {
                return AppModeSwitchTransition(state: next, shouldFlush: false, didCommit: false)
            }
            next.searchActive = (next.activeMode == .advanced) ? search : false
            next.popoversOpen = popover
            return AppModeSwitchTransition(state: next, shouldFlush: false, didCommit: false)
        }
    }
}

/// Shared onboarding step enum and pure flow reducer.
enum OnboardingFlowStep: Int, CaseIterable, Identifiable, Sendable {
    case quickReview
    case extras
    case regional
    case annoyances
    case userscripts
    case sync
    case setup

    var id: Int { rawValue }
}

struct OnboardingFlowState: Equatable, Sendable {
    var mode: AppMode = .basic
    var step: OnboardingFlowStep = .quickReview
    var hasAdvancedOnlySelections: Bool = false
    var extrasAvailable: Bool = false
    var cloudKitAvailable: Bool = false

    func activeSteps() -> [OnboardingFlowStep] {
        Self.activeSteps(mode: mode, extrasAvailable: extrasAvailable, cloudKitAvailable: cloudKitAvailable)
    }

    static func activeSteps(
        mode: AppMode,
        extrasAvailable: Bool,
        cloudKitAvailable: Bool
    ) -> [OnboardingFlowStep] {
        switch mode {
        case .basic:
            var steps: [OnboardingFlowStep] = [.quickReview]
            if extrasAvailable { steps.append(.extras) }
            if cloudKitAvailable { steps.append(.sync) }
            steps.append(.setup)
            return steps
        case .advanced:
            var steps: [OnboardingFlowStep] = [.regional, .annoyances, .userscripts]
            if cloudKitAvailable { steps.append(.sync) }
            steps.append(.setup)
            return steps
        }
    }
}

enum OnboardingFlowEvent: Equatable, Sendable {
    case chooseAdvanced
    case advance
    case retreat
    case setAdvancedOnlySelections(Bool)
    case updateCapabilities(extrasAvailable: Bool, cloudKitAvailable: Bool)
}

enum OnboardingFlowReducer {
    static func reduce(_ current: OnboardingFlowState, event: OnboardingFlowEvent) -> OnboardingFlowState {
        var next = current
        switch event {
        case .chooseAdvanced:
            if next.mode == .basic && next.step == .quickReview {
                next.mode = .advanced
                next.step = .regional
            }
        case .advance:
            let steps = next.activeSteps()
            if let index = steps.firstIndex(of: next.step), index < steps.index(before: steps.endIndex) {
                next.step = steps[steps.index(after: index)]
            }
        case .retreat:
            if next.mode == .advanced && next.step == .regional {
                next.mode = .basic
                next.step = .quickReview
                next.hasAdvancedOnlySelections = false
            } else {
                let steps = next.activeSteps()
                if let index = steps.firstIndex(of: next.step), index > steps.startIndex {
                    next.step = steps[steps.index(before: index)]
                }
            }
        case let .setAdvancedOnlySelections(selected):
            if next.mode == .advanced {
                next.hasAdvancedOnlySelections = selected
            }
        case let .updateCapabilities(extrasAvailable, cloudKitAvailable):
            next.extrasAvailable = extrasAvailable
            next.cloudKitAvailable = cloudKitAvailable
            let steps = next.activeSteps()
            if !steps.contains(next.step) {
                switch next.step {
                case .extras:
                    next.step = .quickReview
                case .sync:
                    next.step = .setup
                default:
                    next.step = steps.first ?? .quickReview
                }
            }
        }
        return next
    }
}
