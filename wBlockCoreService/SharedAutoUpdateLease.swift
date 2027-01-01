import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A kernel-backed, process-lifetime lease for shared auto-update work.
/// `flock` releases the lease automatically when the owning process exits.
public final class SharedAutoUpdateLease: @unchecked Sendable {
    private let lock: FileLock

    private init(lock: FileLock) {
        self.lock = lock
    }

    /// Blocks the calling thread while polling. Use from actors that own their
    /// executor thread (the agent and extension), never from the main actor.
    public static func acquire(
        groupIdentifier: String,
        timeout: TimeInterval = 0.25
    ) -> SharedAutoUpdateLease? {
        guard let lock = openLock(groupIdentifier: groupIdentifier),
              lock.lock(before: Date().addingTimeInterval(max(0, timeout)))
        else { return nil }
        return SharedAutoUpdateLease(lock: lock)
    }

    /// Suspends instead of blocking while polling, so the main actor stays
    /// responsive during a long wait on a running background update. Tests pass
    /// `containerURL` to stay out of the real app group.
    public static func acquire(
        groupIdentifier: String,
        timeout: TimeInterval,
        containerURL: URL? = nil
    ) async -> SharedAutoUpdateLease? {
        guard let lock = openLock(groupIdentifier: groupIdentifier, containerURL: containerURL) else { return nil }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        repeat {
            if lock.tryLock() { return SharedAutoUpdateLease(lock: lock) }
            if deadline.timeIntervalSinceNow <= 0 || Task.isCancelled { break }
            do {
                try await Task.sleep(nanoseconds: 10_000_000)
            } catch {
                break
            }
        } while true
        return nil
    }

    private static func openLock(groupIdentifier: String, containerURL: URL? = nil) -> FileLock? {
        guard let containerURL = containerURL ?? FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) else { return nil }
        try? FileManager.default.createDirectory(at: containerURL, withIntermediateDirectories: true)
        return FileLock(filePath: containerURL.appendingPathComponent("auto-update.run.lock").path)
    }
}
