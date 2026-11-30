import Foundation
import os.log

/// Sidecar storage for high-frequency auto-update operational metadata
/// (`lastCheckTime`, `isRunning`, ETags, `Last-Modified`, per-filter/script
/// last-checked timestamps, and background task diagnostics).
///
/// Keeping these fields out of `wblock_data.pb` avoids rewriting the full user
/// configuration store, bumping `wblock_data.version`, waking `CloudSyncManager`,
/// and forcing Safari extensions to re-decode `wblock_data.pb` on every update tick.
enum AutoUpdateStateStore {
    typealias State = Wblock_Data_AutoUpdateMetadata

    static let filename = "auto-update-state.pb"
    static let lockFilename = "auto-update-state.pb.lock"

    private static let lockTimeout: TimeInterval = 5
    private static let logger = Logger(subsystem: "com.skula.wBlock", category: "AutoUpdateStateStore")

    struct Stamp: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    static func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(filename)
    }

    static func lockURL(in directory: URL) -> URL {
        directory.appendingPathComponent(lockFilename)
    }

    static func exists(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: fileURL(in: directory).path)
    }

    static func stamp(in directory: URL) -> Stamp? {
        var info = stat()
        guard stat(fileURL(in: directory).path, &info) == 0 else { return nil }
        return Stamp(
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec
        )
    }

    /// Returns a copy containing only the volatile operational fields,
    /// leaving synced user settings (`enabled`, `intervalHours`,
    /// `backgroundAgentDisabled`) at their proto defaults.
    static func volatileCopy(from source: State) -> State {
        var copy = State()
        copy.lastCheckTime = source.lastCheckTime
        copy.lastSuccessfulTime = source.lastSuccessfulTime
        copy.nextEligibleTime = source.nextEligibleTime
        copy.forceNext = source.forceNext
        copy.isRunning = source.isRunning
        copy.runningSinceTimestamp = source.runningSinceTimestamp
        copy.filterEtags = source.filterEtags
        copy.filterLastModified = source.filterLastModified
        copy.filterLastChecked = source.filterLastChecked
        copy.scriptLastChecked = source.scriptLastChecked
        if source.hasBgAppRefresh { copy.bgAppRefresh = source.bgAppRefresh }
        if source.hasBgProcessing { copy.bgProcessing = source.bgProcessing }
        if source.hasSilentPush { copy.silentPush = source.silentPush }
        copy.lastForegroundCatchUpTime = source.lastForegroundCatchUpTime
        copy.lastForegroundCatchUpReason = source.lastForegroundCatchUpReason
        return copy
    }

    /// Strips volatile operational fields from `appData.autoUpdate` while
    /// preserving synced settings (`enabled`, `intervalHours`,
    /// `backgroundAgentDisabled`, `unknownFields`).
    static func stripVolatileFields(from appData: inout Wblock_Data_AppData) {
        guard appData.hasAutoUpdate else { return }
        var stripped = State()
        stripped.enabled = appData.autoUpdate.enabled
        stripped.intervalHours = appData.autoUpdate.intervalHours
        stripped.backgroundAgentDisabled = appData.autoUpdate.backgroundAgentDisabled
        stripped.unknownFields = appData.autoUpdate.unknownFields
        appData.autoUpdate = stripped
    }

    /// Reads the sidecar without acquiring the write lock. Returns `nil` when
    /// the sidecar does not exist yet (pre-migration). If the file exists but
    /// cannot be decoded, returns default state so callers never re-seed from a
    /// stripped `wblock_data.pb`.
    static func read(in directory: URL) -> (state: State, stamp: Stamp)? {
        let url = fileURL(in: directory)
        guard let currentStamp = stamp(in: directory) else { return nil }
        guard let data = try? Data(contentsOf: url) else {
            return (State(), currentStamp)
        }
        do {
            let decoded = try State(serializedBytes: data)
            return (volatileCopy(from: decoded), currentStamp)
        } catch {
            logger.error("Failed to decode auto-update sidecar; using default state: \(error.localizedDescription, privacy: .public)")
            return (State(), currentStamp)
        }
    }

    /// Performs a locked read-modify-write on the sidecar. On first mutation
    /// when the sidecar does not exist, seeds it once from `seed()` under the
    /// lock so concurrent processes never double-seed or lose state.
    @discardableResult
    static func mutate(
        in directory: URL,
        seed: () -> State,
        _ body: (inout State) -> Void
    ) throws -> (state: State, stamp: Stamp?, didWrite: Bool) {
        let url = fileURL(in: directory)
        let lock = lockURL(in: directory)
        return try FileLock.withLock(at: lock, timeout: lockTimeout) {
            let existingData: Data?
            var working: State
            if FileManager.default.fileExists(atPath: url.path) {
                if let data = try? Data(contentsOf: url) {
                    existingData = data
                    if let decoded = try? State(serializedBytes: data) {
                        working = volatileCopy(from: decoded)
                    } else {
                        logger.error("Auto-update sidecar was corrupt during mutate; resetting to defaults")
                        working = State()
                    }
                } else {
                    existingData = nil
                    working = State()
                }
            } else {
                existingData = nil
                working = volatileCopy(from: seed())
            }

            body(&working)
            working = volatileCopy(from: working)
            let updatedData = try working.serializedData()
            if let existingData, existingData == updatedData {
                return (working, stamp(in: directory), false)
            }

            let tempURL = directory.appendingPathComponent(".\(filename).tmp-\(UUID().uuidString)")
            do {
                try updatedData.write(to: tempURL, options: [])
                guard rename(tempURL.path, url.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            } catch {
                try? FileManager.default.removeItem(at: tempURL)
                throw error
            }
            return (working, stamp(in: directory), true)
        }
    }

    static func reset(in directory: URL) throws {
        let fm = FileManager.default
        let url = fileURL(in: directory)
        let lock = lockURL(in: directory)
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        if fm.fileExists(atPath: lock.path) {
            try fm.removeItem(at: lock)
        }
    }
}
