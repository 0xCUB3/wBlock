import Foundation

/// An exclusive `flock` on a file, shared across the app and its extensions
/// through the app group. Each instance is one lock holder, and every app
/// group lock goes through this type.
///
/// iOS kills a process that suspends while holding one (0xDEAD10CC). So on
/// iOS, while any lock is held, `SuspensionGuard.shared` keeps the process
/// from suspending. Once suspension is imminent it refuses new locks, and the
/// process suspends as soon as the held ones are released. macOS has no API
/// for this, so there the guard is nil.
enum FileLockError: Error, LocalizedError, Equatable {
    case openFailed(filename: String, code: POSIXErrorCode)
    case suspensionImminent(filename: String)
    case suspensionStartTimedOut(filename: String)
    case contendedTimedOut(filename: String)

    var errorDescription: String? {
        switch self {
        case let .openFailed(filename, code):
            return "Could not open lock \(filename): \(String(cString: strerror(code.rawValue)))"
        case .suspensionImminent(let filename):
            return "Lock \(filename) refused: suspension imminent"
        case .suspensionStartTimedOut(let filename):
            return "Lock \(filename) refused: expiring activity did not start in time"
        case .contendedTimedOut(let filename):
            return "Lock \(filename) timed out waiting for another holder"
        }
    }
}

final class FileLock {
    private let fileDescriptor: Int32
    private let suspension: SuspensionGuard?
    private var isLocked = false

    init?(filePath: String, suspension: SuspensionGuard? = SuspensionGuard.shared) {
        fileDescriptor = open(filePath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        if fileDescriptor == -1 { return nil }
        self.suspension = suspension
    }

    deinit {
        unlock()
        close(fileDescriptor)
    }

    /// One attempt; false when another holder has it or suspension is imminent.
    func tryLock() -> Bool {
        if isLocked { return true }
        guard suspension?.enter(before: nil) ?? .acquired == .acquired else { return false }
        guard acquireKernelLock() else {
            suspension?.leave()
            return false
        }
        isLocked = true
        return true
    }

    /// Waits for the lock until `limit`; false when it was not acquired. The
    /// suspension count is taken once for the whole wait, not on every poll.
    func lock(before limit: Date) -> Bool {
        (try? acquire(before: limit, filename: "")) != nil
    }

    private func acquire(before limit: Date, filename: String) throws {
        if isLocked { return }
        if let suspension {
            switch suspension.enter(before: limit) {
            case .acquired:
                break
            case .suspensionImminent:
                throw FileLockError.suspensionImminent(filename: filename)
            case .startTimedOut:
                throw FileLockError.suspensionStartTimedOut(filename: filename)
            }
        }
        while !acquireKernelLock() {
            if suspension?.isRefusing == true {
                suspension?.leave()
                throw FileLockError.suspensionImminent(filename: filename)
            }
            guard Date() < limit else {
                suspension?.leave()
                throw FileLockError.contendedTimedOut(filename: filename)
            }
            usleep(10_000)
        }
        isLocked = true
    }

    private func acquireKernelLock() -> Bool {
        var result: Int32
        repeat { result = flock(fileDescriptor, LOCK_EX | LOCK_NB) } while result == -1 && errno == EINTR
        guard result == 0 else { return false }
        // Expiration can race a successful flock, especially during the retry sleep.
        // Give the lock back before the caller can start any protected work.
        if suspension?.isRefusing == true {
            _ = flock(fileDescriptor, LOCK_UN)
            return false
        }
        return true
    }

    func unlock() {
        guard isLocked else { return }
        isLocked = false
        _ = flock(fileDescriptor, LOCK_UN)
        suspension?.leave()
    }

    /// Runs `body` holding the lock at `url`, creating its directory if needed.
    static func withLock<T>(
        at url: URL,
        timeout: TimeInterval,
        suspension: SuspensionGuard? = SuspensionGuard.shared,
        _ body: () throws -> T
    ) throws -> T {
        let filename = url.lastPathComponent
        let lock: FileLock
        if let opened = FileLock(filePath: url.path, suspension: suspension) {
            lock = opened
        } else if errno == ENOENT {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard let retried = FileLock(filePath: url.path, suspension: suspension) else {
                throw FileLockError.openFailed(filename: filename, code: POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            lock = retried
        } else {
            throw FileLockError.openFailed(filename: filename, code: POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let limit = timeout.isFinite ? Date().addingTimeInterval(timeout) : .distantFuture
        try lock.acquire(before: limit, filename: filename)
        defer { lock.unlock() }
        return try body()
    }
}

/// Counts the app group locks and suspension shields this process holds and
/// keeps a single suspension-deferring activity open while any holder is active.
///
/// Foundation's `performExpiringActivity` runs callbacks on a serial queue on
/// iOS, so opening a second activity while a long-lived shield already blocks
/// that queue deadlocks every nested `FileLock`. Sharing one ref-counted
/// activity across both locks and shields avoids that deadlock completely.
public final class SuspensionGuard: @unchecked Sendable {
    enum EnterResult: Equatable {
        case acquired
        case suspensionImminent
        case startTimedOut
    }

    /// Starts an expiring activity and calls `body(false)` on another thread,
    /// holding its assertion until that call returns. `body(true)` comes
    /// instead, or concurrently, when suspension is imminent.
    public typealias BeginActivity = @Sendable (_ body: @escaping @Sendable (_ expired: Bool) -> Void) -> Void

    #if os(iOS)
    private static let providerLock = NSLock()
    nonisolated(unsafe) private static var customProcessActivityProvider: BeginActivity?

    /// Allows the iOS host app to back `SuspensionGuard.shared` with
    /// `UIApplication.beginBackgroundTask` instead of `performExpiringActivity`,
    /// which RunningBoard can still suspend across in a UIApplication process (0xdead10cc).
    public static func installProcessActivityProvider(_ provider: @escaping BeginActivity) {
        providerLock.lock()
        customProcessActivityProvider = provider
        providerLock.unlock()
    }

    static let shared: SuspensionGuard? = SuspensionGuard { body in
        providerLock.lock()
        let custom = customProcessActivityProvider
        providerLock.unlock()
        if let custom {
            custom(body)
        } else {
            ProcessInfo.processInfo.performExpiringActivity(withReason: "wBlock app group lock", using: body)
        }
    }
    #else
    static let shared: SuspensionGuard? = nil
    #endif

    /// Default start wait for non-blocking `tryLock()` calls and shields.
    private static let defaultStartTimeout: TimeInterval = 1
    /// Upper bound for waiting on `performExpiringActivity` during a timed lock.
    private static let defaultMaxStartTimeout: TimeInterval = 5
    /// How long an expired activity waits for held locks and shields before letting go.
    private static let unwindTimeout: TimeInterval = 3

    private let startTimeout: TimeInterval
    private let maxStartTimeout: TimeInterval
    private let beginActivity: BeginActivity
    private let condition = NSCondition()
    private var heldLocks = 0
    private var shields: [UUID: @Sendable () -> Void] = [:]
    private var activityOpen = false
    private var activityStarted = false
    private var expired = false
    /// Bumped whenever an activity is opened or abandoned, so a callback from an
    /// abandoned activity that starts late does nothing.
    private var generation = 0

    private var totalHeld: Int { heldLocks + shields.count }

    init(
        startTimeout: TimeInterval = defaultStartTimeout,
        maxStartTimeout: TimeInterval = defaultMaxStartTimeout,
        beginActivity: @escaping BeginActivity
    ) {
        self.startTimeout = startTimeout
        self.maxStartTimeout = maxStartTimeout
        self.beginActivity = beginActivity
    }

    /// Whether new locks are refused because suspension is imminent.
    var isRefusing: Bool {
        condition.lock()
        defer { condition.unlock() }
        return expired
    }

    /// Counts a lock about to be taken. Fails when suspension is imminent, or
    /// when the activity did not start before the caller's deadline.
    func enter(before limit: Date? = nil) -> EnterResult {
        condition.lock()
        defer { condition.unlock() }
        // Counted first, so a newly started activity sees the lock it covers.
        heldLocks += 1
        let maxDeadline = Date().addingTimeInterval(maxStartTimeout)
        let deadline = limit.map { min($0, maxDeadline) }
            ?? Date().addingTimeInterval(startTimeout)

        let result = waitForActivityLocked(deadline: deadline)
        if result != .acquired {
            heldLocks -= 1
            condition.broadcast()
        }
        return result
    }

    func leave() {
        condition.lock()
        heldLocks -= 1
        condition.broadcast()
        condition.unlock()
    }

    /// Registers a long-lived shield on the shared activity. Returns `.acquired`
    /// while the activity is live, `.suspensionImminent` if suspension is already
    /// in progress, or `.startTimedOut` if the activity did not start in time.
    func enterShield(
        id: UUID,
        timeout: TimeInterval? = nil,
        onExpiration: @escaping @Sendable () -> Void
    ) -> EnterResult {
        condition.lock()
        defer { condition.unlock() }
        shields[id] = onExpiration
        let deadline = Date().addingTimeInterval(timeout ?? startTimeout)
        let result = waitForActivityLocked(deadline: deadline)
        if result != .acquired {
            shields.removeValue(forKey: id)
            condition.broadcast()
        }
        return result
    }

    func leaveShield(id: UUID) {
        condition.lock()
        if shields.removeValue(forKey: id) != nil {
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Must be called with `condition` locked and the caller already counted in `totalHeld`.
    private func waitForActivityLocked(deadline: Date) -> EnterResult {
        while true {
            let watched: Int
            if !activityOpen {
                activityOpen = true
                activityStarted = false
                expired = false
                generation += 1
                watched = generation
                condition.unlock()
                beginActivity { [self] isExpired in activity(expired: isExpired, generation: watched) }
                condition.lock()
            } else {
                watched = generation
            }

            while !activityStarted && activityOpen && generation == watched && condition.wait(until: deadline) {}

            if activityStarted && generation == watched {
                guard !expired, activityOpen else {
                    return .suspensionImminent
                }
                return .acquired
            }

            if deadline.timeIntervalSinceNow <= 0 {
                if !activityStarted && activityOpen && generation == watched {
                    activityOpen = false
                    generation += 1
                }
                return .startTimedOut
            }
            // Another waiter abandoned `watched` before our deadline; retry with a fresh activity.
        }
    }

    private func activity(expired isExpired: Bool, generation opened: Int) {
        condition.lock()
        defer { condition.unlock() }
        guard opened == generation else { return }
        activityStarted = true
        var expirationHandlers: [@Sendable () -> Void] = []
        if isExpired && !expired {
            expired = true
            expirationHandlers = Array(shields.values)
        } else if isExpired {
            expired = true
        }
        condition.broadcast()

        if !expirationHandlers.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async {
                for handler in expirationHandlers {
                    handler()
                }
            }
        }

        // The assertion lasts as long as this call. Before expiry it waits for
        // the last holder; after it, it gives held locks and shields a moment to unwind.
        let deadline = isExpired ? Date().addingTimeInterval(Self.unwindTimeout) : .distantFuture
        while totalHeld > 0 && (isExpired || !expired) && condition.wait(until: deadline) {}
        if totalHeld == 0 || isExpired { activityOpen = false }
    }
}

/// Defers suspension while long-running work (apply, auto-update, extension
/// staging) runs, sharing `SuspensionGuard.shared` so nested `FileLock`s never
/// deadlock behind a second `performExpiringActivity` on Foundation's serial queue.
public final class SuspensionShield: @unchecked Sendable {
    private let id = UUID()
    private let suspension: SuspensionGuard?
    private let stateLock = NSLock()
    private var expired = false
    private var notifiedExpiration = false
    private var released = false

    public convenience init(reason: String, onExpiration: @escaping @Sendable () -> Void = {}) {
        self.init(reason: reason, suspension: SuspensionGuard.shared, onExpiration: onExpiration)
    }

    init(
        reason: String,
        suspension: SuspensionGuard?,
        onExpiration: @escaping @Sendable () -> Void = {}
    ) {
        self.suspension = suspension
        guard let suspension else { return }
        let result = suspension.enterShield(id: id) { [weak self] in
            self?.notifyExpiration(onExpiration)
        }
        if result == .suspensionImminent {
            stateLock.lock()
            released = true
            stateLock.unlock()
            notifyExpiration(onExpiration)
        } else if result == .startTimedOut {
            stateLock.lock()
            released = true
            stateLock.unlock()
        }
    }

    deinit {
        release()
    }

    public var isExpired: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return expired
    }

    public func release() {
        stateLock.lock()
        guard !released else {
            stateLock.unlock()
            return
        }
        released = true
        stateLock.unlock()
        suspension?.leaveShield(id: id)
    }

    private func notifyExpiration(_ onExpiration: @Sendable () -> Void) {
        stateLock.lock()
        guard !notifiedExpiration else {
            stateLock.unlock()
            return
        }
        notifiedExpiration = true
        expired = true
        stateLock.unlock()
        onExpiration()
    }
}
