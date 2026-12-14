//
//  ApplyChangesViewModel.swift
//  wBlock
//
//  Created by Alexander Skula on 5/24/25.
//

import SwiftUI

enum ApplyChangesSheetMode: Equatable { case review, progress, result, failed }

enum ApplyChangesPhase: String, CaseIterable, Identifiable {
    case updating, reading, converting, reloading, saving

    var id: String { rawValue }
    var title: String {
        switch self {
        case .updating: String(localized: "Checking for Updates")
        case .reading: String(localized: "Reading Files")
        case .converting: String(localized: "Converting Rules")
        case .reloading: String(localized: "Reloading Extensions")
        case .saving: String(localized: "Saving & Building")
        }
    }
}

enum ApplyChangesPhaseStatus: Equatable { case pending, active, complete, failed }

struct ApplyChangesPhaseProgress: Equatable, Identifiable {
    let phase: ApplyChangesPhase
    var status: ApplyChangesPhaseStatus
    var id: ApplyChangesPhase { phase }
}

/// A list the over-limit failure offers to turn off. `size` and `detail`
/// stay nil until measured.
struct ApplyLimitFix: Equatable, Identifiable {
    let id: UUID
    let name: String
    var size: String?
    var detail: String?
    var fits = false
}

/// Consolidated state for the apply progress presentation.
struct ApplyChangesState: Equatable {
    var mode: ApplyChangesSheetMode = .progress
    var isLoading: Bool = false
    var statusMessage: String = ""
    var failureMessage: String = ""
    /// Lists in a blocker that went over a Safari limit, with what turning
    /// each one off was measured to give.
    var limitFixes: [ApplyLimitFix] = []
    var limitFixesMeasuring = false
    /// Non-fatal issues shown on the result screen (reload failures, etc.).
    var resultWarning: String = ""
    var currentFilterName: String = ""
    /// Script being downloaded during the scripts phase, shown like the filter name.
    var currentScriptName: String = ""
    var scriptsUpdatedCount: Int = 0
    var scriptsFailedCount: Int = 0
    /// Total number of blocker targets for the current platform (typically 5).
    var totalCount: Int = 0
    /// Per-phase progress for target-based phases.
    var convertingDone: Int = 0
    var reloadingDone: Int = 0
    var phaseProgress: Double = 0
    /// Lists checked so far during the updating phase, shown as "12/87".
    var filtersCheckedDone: Int = 0
    var filtersCheckedTotal: Int = 0
    /// Scripts checked or downloaded so far during the scripts phase, shown as "3/12".
    var scriptsCheckedDone: Int = 0
    var scriptsCheckedTotal: Int = 0
    var filterUpdatesFound: Int = 0
    var phases: [ApplyChangesPhaseProgress] = ApplyChangesPhase.allCases.map {
        ApplyChangesPhaseProgress(phase: $0, status: .pending)
    }

    /// A finished run only stays on screen when something needs a look.
    var resultNeedsAttention: Bool { !resultWarning.isEmpty || scriptsFailedCount > 0 }
}

private extension ClosedRange where Bound == Double {
    func clamp(_ value: Double) -> Double {
        Swift.min(Swift.max(lowerBound, value), upperBound)
    }
}

/// Dedicated ViewModel for the apply changes sheet.
/// Keeps the API surface identical to the existing manager while greatly simplifying state updates.
@MainActor
class ApplyChangesViewModel: ObservableObject {
    @Published private(set) var state = ApplyChangesState()
    /// Armed only for user-initiated runs so background auto-updates, sync,
    /// and pause/resume runs stay silent when their apply finishes.
    var announcesOutcome = false

    // MARK: - Public API expected by AppFilterManager

    func presentReview() { state = ApplyChangesState(mode: .review) }

    func beginProgressRun() {
        state = ApplyChangesState(mode: .progress, isLoading: true, statusMessage: String(localized: "Checking for updates..."))
        resetPhases()
    }

    func cancelProgressRun() {
        announcesOutcome = false
        state = ApplyChangesState(mode: .result, isLoading: false)
    }

    func updateIsLoading(_ isLoading: Bool) {
        state.isLoading = isLoading
        guard isLoading else { return }
        if state.mode != .progress { state.mode = .progress }
        state.failureMessage = ""
        state.limitFixes = []
        state.limitFixesMeasuring = false
        resetPhases()
    }

    func showLimitFixes(_ fixes: [ApplyLimitFix]) {
        state.limitFixes = fixes
        state.limitFixesMeasuring = !fixes.isEmpty
    }

    func updateLimitFix(_ id: UUID, _ change: (inout ApplyLimitFix) -> Void) {
        guard let index = state.limitFixes.firstIndex(where: { $0.id == id }) else { return }
        change(&state.limitFixes[index])
    }

    func orderLimitFixes(_ ids: [UUID]) {
        let rank = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        state.limitFixes.sort { rank[$0.id, default: .max] < rank[$1.id, default: .max] }
    }

    func finishLimitFixes() { state.limitFixesMeasuring = false }

    func updatePhaseCompletion(
        updating: Bool? = nil, scripts: Bool? = nil, reading: Bool? = nil,
        converting: Bool? = nil, reloading: Bool? = nil, saving: Bool? = nil
    ) {
        if let scripts { setPhase(.updating, isComplete: scripts) }
        else if let updating { setPhase(.updating, isComplete: updating) }
        if let reading { setPhase(.reading, isComplete: reading) }
        if let converting { setPhase(.converting, isComplete: converting) }
        if let reloading { setPhase(.reloading, isComplete: reloading) }
        if let saving { setPhase(.saving, isComplete: saving) }
    }

    private func setIfChanged<T: Equatable>(_ keyPath: WritableKeyPath<ApplyChangesState, T>, _ value: T) {
        if state[keyPath: keyPath] != value { state[keyPath: keyPath] = value }
    }

    func updateCurrentFilter(_ name: String) { setIfChanged(\.currentFilterName, name) }
    func updateCurrentScript(_ name: String) { setIfChanged(\.currentScriptName, name) }
    func updateProcessedCount(_ processed: Int, total: Int) { setIfChanged(\.totalCount, max(0, total)) }
    func updateConvertingDone(_ done: Int) { setIfChanged(\.convertingDone, max(0, done)) }
    func updateReloadingDone(_ done: Int) { setIfChanged(\.reloadingDone, max(0, done)) }
    func updatePhaseProgress(_ progress: Double) { state.phaseProgress = (0...1).clamp(progress) }
    func updateStageDescription(_ description: String) { setIfChanged(\.statusMessage, description) }
    func updateFilterUpdatesFound(_ count: Int) { setIfChanged(\.filterUpdatesFound, max(0, count)) }

    func updateFiltersChecked(_ done: Int, total: Int) {
        let clampedTotal = max(0, total)
        state.filtersCheckedDone = min(max(0, done), clampedTotal)
        state.filtersCheckedTotal = clampedTotal
        updateCombinedUpdatingProgress()
    }

    func updateScriptsChecked(_ done: Int, total: Int) {
        let clampedTotal = max(0, total)
        state.scriptsCheckedDone = min(max(0, done), clampedTotal)
        state.scriptsCheckedTotal = clampedTotal
        updateCombinedUpdatingProgress()
    }

    private func updateCombinedUpdatingProgress() {
        let total = state.filtersCheckedTotal + state.scriptsCheckedTotal
        if total > 0 { state.phaseProgress = Double(state.filtersCheckedDone + state.scriptsCheckedDone) / Double(total) }
    }

    func updateScriptsUpdateResult(updated: Int, failed: Int) {
        state.scriptsUpdatedCount = max(0, updated)
        state.scriptsFailedCount = max(0, failed)
    }

    func markFinished(statusMessage: String? = nil, resultWarning: String? = nil) {
        state.isLoading = false

        // Never let a finished run overwrite a hard failure (e.g. advanced engine publish failed).
        if state.mode == .failed {
            announcesOutcome = false
            if let statusMessage, !statusMessage.isEmpty {
                state.statusMessage = statusMessage
            }
            return
        }

        markAllPhasesComplete()
        state.mode = .result
        state.failureMessage = ""
        state.resultWarning = resultWarning ?? ""
        if let statusMessage, !statusMessage.isEmpty {
            state.statusMessage = statusMessage
        }
        if announcesOutcome {
            Haptics.play(state.resultNeedsAttention ? .warning : .success)
            announcesOutcome = false
        }
    }

    func markFailed(message: String) {
        state.mode = .failed
        state.isLoading = false
        state.failureMessage = message
        state.statusMessage = message
        state.resultWarning = ""

        if let activeIndex = state.phases.firstIndex(where: { $0.status == .active }) {
            var phases = state.phases
            phases[activeIndex].status = .failed
            state.phases = phases
        }
        if announcesOutcome {
            Haptics.play(.failure)
            announcesOutcome = false
        }
    }

    // MARK: - Helpers

    private func resetPhases() {
        state.phases = ApplyChangesPhase.allCases.map { phase in
            ApplyChangesPhaseProgress(phase: phase, status: phase == .updating ? .active : .pending)
        }
    }

    private func markAllPhasesComplete() {
        state.phases = state.phases.map { phase in
            var updated = phase
            if updated.status != .failed {
                updated.status = .complete
            }
            return updated
        }
    }

    // The rail is a strict sequence: exactly one phase spins at a time, every
    // phase before it is done, and every phase after it is pending. Callers
    // report transitions out of order occasionally (a download pass that
    // finishes after the next stage started, a retry that re-enters the
    // pipeline mid-way), so this normalizes the whole array on every change
    // instead of trusting call order.
    private func setPhase(_ phase: ApplyChangesPhase, isComplete: Bool) {
        guard let index = state.phases.firstIndex(where: { $0.phase == phase }) else { return }
        var phases = state.phases

        for position in phases.indices where phases[position].status != .failed {
            if position < index {
                phases[position].status = .complete
            } else if position == index {
                phases[position].status = isComplete ? .complete : .active
            } else if !isComplete {
                phases[position].status = .pending
            }
        }

        if isComplete {
            let hasLaterActive = phases[index...].dropFirst().contains { $0.status == .active }
            if !hasLaterActive,
               let next = phases[index...].dropFirst().firstIndex(where: { $0.status == .pending }) {
                phases[next].status = .active
            }
            state.phaseProgress = 0
        }

        let activeBefore = state.phases.first { $0.status == .active }?.phase
        state.phases = phases
        let activeAfter = phases.first { $0.status == .active }?.phase
        if activeBefore != activeAfter {
            // Names are scoped to the phase that set them. A list name from
            // the download pass must not linger under Converting Rules.
            state.currentFilterName = ""
            state.currentScriptName = ""
        }
    }
}


/// Derived, testable snapshot of the apply sheet's live progress field.
struct ApplyProgressPresentation: Equatable {
    struct Node: Equatable, Identifiable {
        let phase: ApplyChangesPhase
        let status: ApplyChangesPhaseStatus
        let detail: String?
        let accessory: String?
        var id: ApplyChangesPhase { phase }

        var accessibilityValue: String {
            if status == .failed {
                return String(localized: "Failed")
            }
            switch (detail, accessory) {
            case let (detail?, accessory?)
                where !detail.isEmpty && !accessory.isEmpty && detail != accessory:
                return "\(detail) · \(accessory)"
            case let (detail?, _) where !detail.isEmpty:
                return detail
            case let (_, accessory?):
                return accessory
            default:
                return ""
            }
        }
    }

    let nodes: [Node]
    let title: String
    let detail: String?
    let fractionLabel: String?
    let progress: Double
    let isFailed: Bool

    var progressLabel: String {
        Self.percentString(progress)
    }

    static func appliedBannerTitle(filterUpdates: Int, scriptUpdates: Int) -> String {
        let total = max(0, filterUpdates) + max(0, scriptUpdates)
        if total == 1 { return String(localized: "1 Update Applied") }
        if total > 1 { return String.localizedStringWithFormat(String(localized: "%d Updates Applied"), total) }
        return String(localized: "Changes Applied")
    }

    static func make(from state: ApplyChangesState) -> ApplyProgressPresentation {
        let focused = focusedStep(in: state)
        return ApplyProgressPresentation(
            nodes: state.phases.map {
                Node(phase: $0.phase, status: $0.status,
                     detail: $0.status == .failed ? nil : detail(for: $0, state: state),
                     accessory: fractionLabel(for: $0, state: state))
            },
            title: focused?.phase.title ?? String(localized: "Apply Changes"),
            detail: focused.flatMap { detail(for: $0, state: state) },
            fractionLabel: focused.flatMap { fractionLabel(for: $0, state: state) },
            progress: progress(from: state),
            isFailed: state.mode == .failed || focused?.status == .failed
        )
    }

    static func focusedStep(in state: ApplyChangesState) -> ApplyChangesPhaseProgress? {
        state.phases.first { $0.status == .failed }
            ?? state.phases.first { $0.status == .active }
            ?? state.phases.last { $0.status == .complete }
            ?? state.phases.first
    }

    static func progress(from state: ApplyChangesState) -> Double {
        let phases = state.phases
        if phases.allSatisfy({ $0.status == .complete }) { return 1 }
        guard let focused = focusedStep(in: state),
              let index = phases.firstIndex(where: { $0.phase == focused.phase }) else { return 0 }
        let count = Double(max(phases.count, 1))
        let local = focused.status == .complete ? 1.0 : localProgress(for: focused, state: state)
        return (0...1).clamp((Double(index) + local) / count)
    }

    static func localProgress(for step: ApplyChangesPhaseProgress, state: ApplyChangesState) -> Double {
        switch step.phase {
        case .updating: (0...1).clamp(state.phaseProgress)
        case .converting: state.totalCount > 0 ? (0...1).clamp(Double(state.convertingDone) / Double(state.totalCount)) : 0
        case .reloading: state.totalCount > 0 ? (0...1).clamp(Double(state.reloadingDone) / Double(state.totalCount)) : 0
        case .reading, .saving: 0.2
        }
    }

    static func percentString(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .percent
        formatter.maximumFractionDigits = 0
        let clamped = (0...1).clamp(value)
        return formatter.string(from: NSNumber(value: clamped)) ?? "\(Int((clamped * 100).rounded()))%"
    }

    private static func fractionLabel(for step: ApplyChangesPhaseProgress, state: ApplyChangesState) -> String? {
        guard step.status == .active else { return nil }
        switch step.phase {
        case .updating:
            let total = state.filtersCheckedTotal + state.scriptsCheckedTotal
            if total > 0 { return "\(state.filtersCheckedDone + state.scriptsCheckedDone)/\(total)" }
            let value = (0...1).clamp(state.phaseProgress)
            return value > 0 ? percentString(value) : nil
        case .converting: return state.totalCount > 0 ? "\(state.convertingDone)/\(state.totalCount)" : nil
        case .reloading: return state.totalCount > 0 ? "\(state.reloadingDone)/\(state.totalCount)" : nil
        case .reading, .saving: return nil
        }
    }

    private static func detail(for step: ApplyChangesPhaseProgress, state: ApplyChangesState) -> String? {
        if step.status == .failed {
            return !state.failureMessage.isEmpty ? state.failureMessage : (state.statusMessage.isEmpty ? nil : state.statusMessage)
        }
        switch step.phase {
        case .updating:
            if step.status == .active {
                if !state.currentFilterName.isEmpty { return state.currentFilterName }
                if !state.currentScriptName.isEmpty { return state.currentScriptName }
                return state.statusMessage.isEmpty ? nil : state.statusMessage
            }
            guard step.status == .complete else { return nil }
            var parts: [String] = []
            if state.filterUpdatesFound > 0 { parts.append(localizedCount("Updated %d filters", count: state.filterUpdatesFound)) }
            if state.scriptsUpdatedCount > 0 { parts.append(localizedCount("Updated %d scripts", count: state.scriptsUpdatedCount)) }
            if state.scriptsFailedCount > 0 { parts.append(localizedCount("%d script update(s) failed", count: state.scriptsFailedCount)) }
            return parts.isEmpty ? String(localized: "No updates available") : parts.joined(separator: " · ")
        case .reading:
            return state.totalCount > 0 ? localizedCount("Preparing %d extensions", count: state.totalCount) : nil
        case .converting, .reloading:
            return (step.status == .active && !state.currentFilterName.isEmpty) ? state.currentFilterName : nil
        case .saving:
            return nil
        }
    }

    private static func localizedCount(_ key: String, count: Int) -> String {
        String.localizedStringWithFormat(NSLocalizedString(key, comment: "Apply changes detail"), count)
    }
}

