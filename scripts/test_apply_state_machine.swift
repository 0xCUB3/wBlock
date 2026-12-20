import Foundation
import wBlockCoreService

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() {
        fputs("FAIL (line \(line)): \(message)\n", stderr)
        exit(1)
    }
}

@main
struct ApplyStateMachineTests {
    @MainActor
    static func main() {
        testRuleCountMerge()
        testRetryPolicy()
        testViewModelTerminalInvariants()
        print("PASS: apply state machine tests")
    }

    private static func testRuleCountMerge() {
        let all = ["a", "b", "c"]
        let merged = ApplyRuleCountMerge.merge(
            allTargetIDs: all,
            settledIDs: ["a", "b"],
            existingCounts: ["a": 10, "b": 20, "c": 30],
            existingApproaching: ["a", "c"],
            publishedCounts: ["a": 100, "b": 200, "c": 300],
            publishedApproaching: ["b"]
        )
        expect(merged.counts == ["a": 100, "b": 200, "c": 30], "failed target keeps previous count")
        expect(merged.approaching == ["b", "c"], "settled targets update approaching flags; failed target kept")
        expect(merged.total == 330, "total spans all platform targets, not just settled subset")

        let retry = ApplyRuleCountMerge.merge(
            allTargetIDs: all,
            settledIDs: ["c"],
            existingCounts: merged.counts,
            existingApproaching: merged.approaching,
            publishedCounts: ["a": 100, "b": 200, "c": 300],
            publishedApproaching: ["b"]
        )
        expect(retry.counts == ["a": 100, "b": 200, "c": 300], "retry commits previously failed count")
        expect(retry.approaching == ["b"], "retry clears approaching flag when no longer approaching")
        expect(retry.total == 600, "retry recomputes full total across all targets")
    }

    private static func testRetryPolicy() {
        expect(ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: true, pausedComponents: .all), "resume retry on all paused")
        expect(ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: true, pausedComponents: [.filters]), "resume retry on partial pause")
        expect(!ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: true, pausedComponents: []), "no resume retry when unpaused")
        expect(!ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: false, pausedComponents: [.filters]), "no resume retry for normal apply failure")

        expect(ApplyRetryPolicy.shouldCommitRetry(isCancelled: false, failedReloadCount: 0), "commit allowed when uncancelled and all settled")
        expect(!ApplyRetryPolicy.shouldCommitRetry(isCancelled: true, failedReloadCount: 0), "cancelled retry must never commit even with zero failures")
        expect(!ApplyRetryPolicy.shouldCommitRetry(isCancelled: false, failedReloadCount: 1), "partial retry failure must not commit")
        expect(!ApplyRetryPolicy.shouldCommitRetry(isCancelled: true, failedReloadCount: 2), "cancelled failed retry must not commit")
    }

    @MainActor
    private static func testViewModelTerminalInvariants() {
        let vm = ApplyChangesViewModel()
        vm.beginProgressRun()
        vm.announcesOutcome = true
        expect(vm.state.mode == .progress && vm.state.isLoading, "beginProgressRun enters active progress")

        // Terminal failure must never be overwritten by a subsequent markFinished.
        vm.markFailed(message: "Cleanup failed")
        expect(vm.state.mode == .failed && !vm.state.isLoading, "markFailed is terminal and stops loading")
        expect(vm.state.phases.filter { $0.status == .failed }.count == 1, "active phase marked failed")
        vm.markFinished(statusMessage: "Done")
        expect(vm.state.mode == .failed && !vm.state.isLoading, "markFinished cannot overwrite failed state")

        // Normal completion clears isLoading without a separate updateIsLoading(false) call.
        vm.beginProgressRun()
        vm.updateCurrentFilter("AdGuard Base")
        vm.updatePhaseCompletion(updating: true, reading: false)
        expect(vm.state.currentFilterName.isEmpty, "phase switch clears scoped filter name")
        expect(vm.state.phases.filter { $0.status == .active }.count == 1, "strictly one active phase")
        vm.markFinished(statusMessage: "Applied")
        expect(vm.state.mode == .result && !vm.state.isLoading, "markFinished exits progress and clears loading")

        // cancelProgressRun exits progress cleanly and disarms outcome announcement.
        vm.beginProgressRun()
        vm.announcesOutcome = true
        vm.cancelProgressRun()
        expect(vm.state.mode == .review && !vm.state.isLoading && !vm.announcesOutcome, "cancelProgressRun resets progress cleanly")
    }
}
