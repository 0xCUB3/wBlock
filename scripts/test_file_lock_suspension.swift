import Foundation

// App group locks and suspension (0xDEAD10CC in 3.2.3 on iOS and macOS):
// a held lock keeps the process from suspending, imminent suspension refuses
// new locks, and the process suspends as soon as held ones are released.

/// Stands in for performExpiringActivity: runs each activity on its own
/// thread and lets the test expire it, as the system does before suspending.
final class FakeSystem: @unchecked Sendable {
    let condition = NSCondition()
    var bodies: [@Sendable (Bool) -> Void] = []
    var openActivities = 0
    var noBackgroundTime = false

    func begin(_ body: @escaping @Sendable (Bool) -> Void) {
        condition.lock()
        let expiredAtOnce = noBackgroundTime
        bodies.append(body)
        openActivities += 1
        condition.unlock()
        Thread.detachNewThread { [self] in
            body(expiredAtOnce)
            condition.lock(); openActivities -= 1; condition.broadcast(); condition.unlock()
        }
    }

    /// Calls the latest activity's expiration handler alongside its body.
    func expire() {
        condition.lock()
        let body = bodies.last!
        openActivities += 1
        condition.unlock()
        Thread.detachNewThread { [self] in
            body(true)
            condition.lock(); openActivities -= 1; condition.broadcast(); condition.unlock()
        }
    }

    func waitForActivities(_ count: Int, timeout: TimeInterval = 2) -> Bool {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while openActivities != count { if !condition.wait(until: deadline) { return false } }
        return true
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.lock(); count += 1; lock.unlock() }

    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

func expect(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL: \(message)"); exit(1) }
}

@main
struct FileLockSuspensionTest {
    static func main() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("file-lock-\(UUID())")
        try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("a.lock").path
        let otherPath = directory.appendingPathComponent("b.lock").path

        // A held lock keeps the activity open until it is released.
        let system = FakeSystem()
        let guardian = SuspensionGuard(beginActivity: system.begin)
        let lock = FileLock(filePath: path, suspension: guardian)!
        expect(lock.tryLock(), "takes a free lock")
        expect(system.waitForActivities(1), "holding a lock opens one activity")
        lock.unlock()
        expect(system.waitForActivities(0), "releasing the last lock ends the activity")

        // Imminent suspension refuses new locks and lets go once held ones are released.
        expect(lock.tryLock(), "locks again after the activity ended")
        system.expire()
        Thread.sleep(forTimeInterval: 0.1)
        let other = FileLock(filePath: otherPath, suspension: guardian)!
        expect(!other.tryLock(), "refuses a new lock once suspension is imminent")
        expect(!other.lock(before: Date().addingTimeInterval(5)), "a waiting lock gives up instead of polling on")
        let start = Date()
        lock.unlock()
        expect(system.waitForActivities(0), "releasing the held lock ends the expired activity")
        expect(Date().timeIntervalSince(start) < 1, "suspends as soon as the lock is released, not after the unwind timeout")

        // Without background time a lock is never taken.
        system.noBackgroundTime = true
        expect(!other.tryLock(), "no lock without background time")
        expect(system.waitForActivities(0), "the refused attempt leaves no activity open")

        // After resuming, locks work again.
        system.noBackgroundTime = false
        expect(other.tryLock(), "locks again after resuming")
        other.unlock()
        expect(system.waitForActivities(0), "and lets go again")

        // The kernel lock itself still excludes another holder.
        let first = FileLock(filePath: path, suspension: guardian)!
        let second = FileLock(filePath: path, suspension: guardian)!
        expect(first.tryLock(), "first holder")
        expect(!second.tryLock(), "second holder waits")
        first.unlock()
        expect(second.tryLock(), "second holder gets it after release")
        second.unlock()
        expect(system.waitForActivities(0), "every attempt was balanced")

        // A contended wait holds one activity for the whole wait, not one per poll.
        // The holder has no suspension guard, so only the contender opens activities.
        let holder = FileLock(filePath: path, suspension: nil)!
        expect(holder.tryLock(), "holder takes the kernel lock")
        let contender = FileLock(filePath: path, suspension: guardian)!
        let opened = system.bodies.count
        expect(!contender.lock(before: Date().addingTimeInterval(0.3)), "contended lock times out")
        expect(system.bodies.count - opened == 1, "a contended wait opens one activity, not one per poll")
        expect(system.waitForActivities(0), "the timed-out wait leaves no activity open")
        holder.unlock()

        // An activity that never starts must not let a lock through without its assertion.
        let stalledBegins = Counter()
        let stalled = SuspensionGuard { _ in stalledBegins.increment() }
        let stalledLock = FileLock(filePath: otherPath, suspension: stalled)!
        expect(!stalledLock.tryLock(), "no lock when the activity never starts")
        let bare = FileLock(filePath: otherPath, suspension: nil)!
        expect(bare.tryLock(), "the kernel lock was not taken by the refused attempt")
        bare.unlock()
        expect(!stalledLock.tryLock(), "a second attempt is refused the same way")
        expect(stalledBegins.value == 2, "an abandoned activity is reopened on the next attempt")

        // A timed lock waits past the short tryLock start timeout up to its own deadline.
        let slowGuardian = SuspensionGuard(startTimeout: 0.15, maxStartTimeout: 2) { body in
            Thread.detachNewThread {
                Thread.sleep(forTimeInterval: 0.35)
                body(false)
            }
        }
        let slowLock = FileLock(filePath: otherPath, suspension: slowGuardian)!
        expect(!slowLock.tryLock(), "tryLock still respects the short start timeout")
        expect(slowLock.lock(before: Date().addingTimeInterval(1.5)), "timed lock waits for a slow activity start up to its deadline")
        slowLock.unlock()

        // When one waiter abandons a stalled activity, a concurrent waiter with time left retries and succeeds.
        let attemptCount = Counter()
        let retryGuardian = SuspensionGuard(startTimeout: 0.15, maxStartTimeout: 2) { body in
            attemptCount.increment()
            let attempt = attemptCount.value
            if attempt == 1 { return }
            Thread.detachNewThread { body(false) }
        }
        let shortWaiterDone = DispatchSemaphore(value: 0)
        var longWaiterSucceeded = false
        let longWaiterDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            let shortLock = FileLock(filePath: path, suspension: retryGuardian)!
            expect(!shortLock.lock(before: Date().addingTimeInterval(0.15)), "first waiter times out on stalled attempt")
            shortWaiterDone.signal()
        }
        Thread.sleep(forTimeInterval: 0.03)
        Thread.detachNewThread {
            let longLock = FileLock(filePath: otherPath, suspension: retryGuardian)!
            longWaiterSucceeded = longLock.lock(before: Date().addingTimeInterval(1.5))
            longLock.unlock()
            longWaiterDone.signal()
        }
        expect(shortWaiterDone.wait(timeout: .now() + 2) == .success, "short waiter finishes")
        expect(longWaiterDone.wait(timeout: .now() + 2) == .success, "long waiter finishes")
        expect(longWaiterSucceeded, "concurrent waiter recovers after an abandoned activity")
        expect(attemptCount.value == 2, "second attempt opened after the stalled first was abandoned")

        // FileLock.withLock distinguishes suspension refusal, slow activity start, and flock contention.
        let lockFileURL = directory.appendingPathComponent("typed.lock")
        system.noBackgroundTime = true
        do {
            try FileLock.withLock(at: lockFileURL, timeout: 0.5, suspension: guardian) {}
            expect(false, "withLock must fail when suspension is imminent")
        } catch let error as FileLockError {
            expect(error == .suspensionImminent(filename: "typed.lock"), "reports suspensionImminent, got \(error)")
        } catch {
            expect(false, "unexpected error: \(error)")
        }
        system.noBackgroundTime = false

        let fastStalled = SuspensionGuard(startTimeout: 0.1, maxStartTimeout: 0.1) { _ in }
        do {
            try FileLock.withLock(at: lockFileURL, timeout: 0.5, suspension: fastStalled) {}
            expect(false, "withLock must fail when activity never starts")
        } catch let error as FileLockError {
            expect(error == .suspensionStartTimedOut(filename: "typed.lock"), "reports suspensionStartTimedOut, got \(error)")
        } catch {
            expect(false, "unexpected error: \(error)")
        }

        let contendedHolder = FileLock(filePath: lockFileURL.path, suspension: nil)!
        expect(contendedHolder.tryLock(), "holder acquires typed lock")
        do {
            try FileLock.withLock(at: lockFileURL, timeout: 0.15, suspension: guardian) {}
            expect(false, "withLock must fail on contention")
        } catch let error as FileLockError {
            expect(error == .contendedTimedOut(filename: "typed.lock"), "reports contendedTimedOut, got \(error)")
        } catch {
            expect(false, "unexpected error: \(error)")
        }
        contendedHolder.unlock()
        expect(system.waitForActivities(0), "typed error tests leave no activity open")

        // Serial performExpiringActivity queue (mirrors iOS Foundation's serial queue):
        // a long-lived SuspensionShield and nested FileLocks share ONE activity so
        // locks inside apply or auto-update never deadlock behind the shield.
        final class SerialSystem: @unchecked Sendable {
            private let queue = DispatchQueue(label: "test.serial.expiring-activity")
            let condition = NSCondition()
            var bodies: [@Sendable (Bool) -> Void] = []
            var openActivities = 0
            var totalStarted = 0
            var noBackgroundTime = false

            func begin(_ body: @escaping @Sendable (Bool) -> Void) {
                condition.lock()
                let expiredAtOnce = noBackgroundTime
                bodies.append(body)
                openActivities += 1
                totalStarted += 1
                condition.unlock()
                queue.async { [self] in
                    body(expiredAtOnce)
                    condition.lock(); openActivities -= 1; condition.broadcast(); condition.unlock()
                }
            }

            func expire() {
                condition.lock()
                let body = bodies.last!
                openActivities += 1
                condition.unlock()
                Thread.detachNewThread { [self] in
                    body(true)
                    condition.lock(); openActivities -= 1; condition.broadcast(); condition.unlock()
                }
            }

            func waitForActivities(_ count: Int, timeout: TimeInterval = 2) -> Bool {
                condition.lock(); defer { condition.unlock() }
                let deadline = Date().addingTimeInterval(timeout)
                while openActivities != count { if !condition.wait(until: deadline) { return false } }
                return true
            }
        }

        let serialSystem = SerialSystem()
        let sharedGuard = SuspensionGuard(startTimeout: 0.5, maxStartTimeout: 0.5, beginActivity: serialSystem.begin)
        let shieldExpirations = Counter()
        let shield = SuspensionShield(reason: "apply", suspension: sharedGuard) {
            shieldExpirations.increment()
        }
        expect(!shield.isExpired, "shield starts active")
        expect(serialSystem.totalStarted == 1, "shield opens one activity")

        // Nested FileLock.withLock and a nested SuspensionShield must succeed immediately
        // on the serial queue without submitting a second expiring activity.
        let nestedShieldExpirations = Counter()
        let nestedShield = SuspensionShield(reason: "nested", suspension: sharedGuard) {
            nestedShieldExpirations.increment()
        }
        let nestedLockResult: Int = try! FileLock.withLock(at: lockFileURL, timeout: 0.5, suspension: sharedGuard) { 42 }
        expect(nestedLockResult == 42, "nested FileLock succeeds immediately inside active SuspensionShield on serial queue")
        expect(serialSystem.totalStarted == 1, "nested shield and FileLock reuse the single open activity")

        // Expiring the shared activity notifies both shields once and refuses new locks.
        serialSystem.expire()
        let expireWaitDeadline = Date().addingTimeInterval(1)
        while (shieldExpirations.value < 1 || nestedShieldExpirations.value < 1) && Date() < expireWaitDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        expect(shield.isExpired && nestedShield.isExpired, "both shields observe expiration")
        expect(shieldExpirations.value == 1, "outer shield expiration fires exactly once")
        expect(nestedShieldExpirations.value == 1, "nested shield expiration fires exactly once")
        do {
            try FileLock.withLock(at: lockFileURL, timeout: 0.5, suspension: sharedGuard) {}
            expect(false, "locks refused while shared shield activity is expiring")
        } catch let error as FileLockError {
            expect(error == .suspensionImminent(filename: "typed.lock"), "refused with suspensionImminent, got \(error)")
        } catch {
            expect(false, "unexpected error: \(error)")
        }
        nestedShield.release()
        shield.release()
        expect(serialSystem.waitForActivities(0), "releasing both shields closes the shared activity")

        // Creating a shield when no background time is available notifies expiration once and leaves 0 activities.
        serialSystem.noBackgroundTime = true
        let immediateExpirations = Counter()
        let immediateShield = SuspensionShield(reason: "no-time", suspension: sharedGuard) {
            immediateExpirations.increment()
        }
        Thread.sleep(forTimeInterval: 0.05)
        expect(immediateShield.isExpired, "shield created with no background time is immediately expired")
        expect(immediateExpirations.value == 1, "immediate expiration callback fires exactly once, got \(immediateExpirations.value)")
        immediateShield.release()
        expect(serialSystem.waitForActivities(0), "immediately expired shield leaves no activity open")

        print("file lock suspension: ok")
    }
}
