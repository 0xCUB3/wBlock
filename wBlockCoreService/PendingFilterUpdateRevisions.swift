//
//  PendingFilterUpdateRevisions.swift
//  wBlockCoreService
//

import Darwin
import CryptoKit
import Foundation

/// Persistent record of downloaded filter source files that have not yet been
/// acknowledged by a successful Safari apply. Each write receives a token;
/// acknowledgements remove only the exact tokens captured before apply so a
/// newer download racing with an older apply stays pending.
public enum PendingFilterUpdateRevisions {
    public struct Revision: Codable, Equatable, Sendable {
        public let filterID: String
        public let token: String
        public let downloadedAt: TimeInterval
        public let etag: String?
        public let lastModified: String?
        public let version: String?
        public let sourceSHA256: String?
        public let sourceFilename: String?
        public let stagedFilename: String?

        public init(
            filterID: String,
            token: String,
            downloadedAt: TimeInterval,
            etag: String?,
            lastModified: String?,
            version: String?,
            sourceSHA256: String? = nil,
            sourceFilename: String? = nil,
            stagedFilename: String? = nil
        ) {
            self.filterID = filterID
            self.token = token
            self.downloadedAt = downloadedAt
            self.etag = etag
            self.lastModified = lastModified
            self.version = version
            self.sourceSHA256 = sourceSHA256
            self.sourceFilename = sourceFilename
            self.stagedFilename = stagedFilename
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public let tokensByFilterID: [String: String]

        public init(tokensByFilterID: [String: String]) {
            self.tokensByFilterID = tokensByFilterID
        }

        public var isEmpty: Bool { tokensByFilterID.isEmpty }
    }

    private struct State: Codable, Equatable {
        var revisionsByFilterID: [String: Revision]
    }

    public static let filename = "pending-filter-update-revisions.json"

    private static let lock = NSLock()
    private static let fileLockTimeoutSeconds: TimeInterval = 5
    private static let digestCacheLock = NSLock()
    /// SHA-256 digests keyed by path, size, and mtime of the opened file.
    /// Writers replace files by rename, so a changed file has a new key.
    nonisolated(unsafe) private static var digestCache: [String: String] = [:]

    public static func storeURL(groupIdentifier: String = GroupIdentifier.shared.value) -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupIdentifier)?
            .appendingPathComponent(filename, isDirectory: false)
    }

    @discardableResult
    public static func markDownloaded(
        filterID: String,
        etag: String? = nil,
        lastModified: String? = nil,
        version: String? = nil,
        sourceSHA256: String? = nil,
        sourceFilename: String? = nil,
        stagedFilename: String? = nil,
        groupIdentifier: String = GroupIdentifier.shared.value,
        publish: () throws -> Void = {}
    ) -> Revision? {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return nil }
        return markDownloaded(
            filterID: filterID,
            etag: etag,
            lastModified: lastModified,
            version: version,
            sourceSHA256: sourceSHA256,
            sourceFilename: sourceFilename,
            stagedFilename: stagedFilename,
            storeURL: url,
            publish: publish
        )
    }

    @discardableResult
    public static func markDownloaded(
        filterID: String,
        etag: String? = nil,
        lastModified: String? = nil,
        version: String? = nil,
        sourceSHA256: String? = nil,
        sourceFilename: String? = nil,
        stagedFilename: String? = nil,
        token: String = UUID().uuidString,
        now: TimeInterval = Date().timeIntervalSince1970,
        storeURL: URL,
        publish: () throws -> Void = {}
    ) -> Revision? {
        try? markDownloadedThrowing(
            filterID: filterID,
            etag: etag,
            lastModified: lastModified,
            version: version,
            sourceSHA256: sourceSHA256,
            sourceFilename: sourceFilename,
            stagedFilename: stagedFilename,
            token: token,
            now: now,
            storeURL: storeURL,
            publish: publish
        )
    }

    @discardableResult
    public static func markDownloadedThrowing(
        filterID: String,
        etag: String? = nil,
        lastModified: String? = nil,
        version: String? = nil,
        sourceSHA256: String? = nil,
        sourceFilename: String? = nil,
        stagedFilename: String? = nil,
        token: String = UUID().uuidString,
        now: TimeInterval = Date().timeIntervalSince1970,
        storeURL: URL,
        publish: () throws -> Void = {}
    ) throws -> Revision {
        let revision = Revision(
            filterID: filterID,
            token: token,
            downloadedAt: now,
            etag: etag,
            lastModified: lastModified,
            version: version,
            sourceSHA256: sourceSHA256,
            sourceFilename: sourceFilename,
            stagedFilename: stagedFilename
        )
        lock.lock()
        defer { lock.unlock() }
        try withFileLock(for: storeURL) {
            let previous = loadStateUnlocked(from: storeURL)
            var next = previous
            next.revisionsByFilterID[filterID] = revision
            try saveStateUnlocked(next, to: storeURL)
            do {
                // Keep apply snapshots blocked until the matching source is visible.
                try publish()
            } catch {
                try? saveStateUnlocked(previous, to: storeURL)
                throw error
            }
        }
        return revision
    }

    public static func contains(
        filterID: String,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> Bool {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return false }
        return contains(filterID: filterID, storeURL: url)
    }

    /// Whether any downloaded revision is still waiting for an apply. Reads the
    /// store without the file lock: writers replace it by rename, so a read never
    /// sees a partial file, and the check stays cheap for a foreground caller.
    public static func hasPendingRevisions(groupIdentifier: String = GroupIdentifier.shared.value) -> Bool {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return false }
        return hasPendingRevisions(storeURL: url)
    }

    public static func hasPendingRevisions(storeURL: URL) -> Bool {
        !loadStateUnlocked(from: storeURL).revisionsByFilterID.isEmpty
    }

    public static func contains(filterID: String, storeURL: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return (try? withFileLock(for: storeURL) {
            loadStateUnlocked(from: storeURL).revisionsByFilterID[filterID] != nil
        }) ?? false
    }

    public static func pendingFilterIDs(
        selectedFilterIDs: Set<String>,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> Set<String> {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return [] }
        return pendingFilterIDs(selectedFilterIDs: selectedFilterIDs, storeURL: url)
    }

    public static func pendingFilterIDs(selectedFilterIDs: Set<String>, storeURL: URL) -> Set<String> {
        guard !selectedFilterIDs.isEmpty else { return [] }
        prewarmDigests(for: selectedFilterIDs, storeURL: storeURL)
        lock.lock()
        defer { lock.unlock() }
        return (try? withFileLock(for: storeURL) {
            var state = loadStateUnlocked(from: storeURL)
            var pending = Set(state.revisionsByFilterID.keys).intersection(selectedFilterIDs)
            // A revision whose source and staged copy both no longer match its
            // digest (e.g. the list was renamed) can never publish; drop it so it
            // stops reporting an update on every check.
            let dead = pending.filter { id in
                state.revisionsByFilterID[id].map {
                    hasSourceIdentity($0) && !ensurePublishedUnlocked($0, storeURL: storeURL)
                } ?? false
            }
            if !dead.isEmpty {
                dead.forEach { state.revisionsByFilterID.removeValue(forKey: $0) }
                pending.subtract(dead)
                try saveStateUnlocked(state, to: storeURL)
            }
            return pending
        }) ?? []
    }

    public static func snapshot(
        filterIDs: Set<String>,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> Snapshot {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else {
            return Snapshot(tokensByFilterID: [:])
        }
        return snapshot(filterIDs: filterIDs, storeURL: url)
    }

    public static func snapshot(filterIDs: Set<String>, storeURL: URL) -> Snapshot {
        guard !filterIDs.isEmpty else { return Snapshot(tokensByFilterID: [:]) }
        lock.lock()
        defer { lock.unlock() }
        return (try? withFileLock(for: storeURL) {
            let revisions = loadStateUnlocked(from: storeURL).revisionsByFilterID
            let captured = revisions.reduce(into: [String: String]()) { result, item in
                guard filterIDs.contains(item.key) else { return }
                result[item.key] = item.value.token
            }
            return Snapshot(tokensByFilterID: captured)
        }) ?? Snapshot(tokensByFilterID: [:])
    }

    /// Captures only revisions whose published source matches the revision digest.
    /// If a process died after journaling but before source replacement, a matching
    /// staged file is atomically promoted before the token is captured.
    public static func snapshotPublished(
        filterIDs: Set<String>,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> Snapshot {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else {
            return Snapshot(tokensByFilterID: [:])
        }
        return snapshotPublished(filterIDs: filterIDs, storeURL: url)
    }

    public static func snapshotPublished(filterIDs: Set<String>, storeURL: URL) -> Snapshot {
        guard !filterIDs.isEmpty else { return Snapshot(tokensByFilterID: [:]) }
        prewarmDigests(for: filterIDs, storeURL: storeURL)
        lock.lock()
        defer { lock.unlock() }
        return (try? withFileLock(for: storeURL) {
            var state = loadStateUnlocked(from: storeURL)
            var captured: [String: String] = [:]
            var prunedLegacyRevision = false
            for filterID in filterIDs {
                guard let revision = state.revisionsByFilterID[filterID] else { continue }
                guard hasSourceIdentity(revision) else {
                    state.revisionsByFilterID.removeValue(forKey: filterID)
                    prunedLegacyRevision = true
                    continue
                }
                guard ensurePublishedUnlocked(revision, storeURL: storeURL) else { continue }
                captured[filterID] = revision.token
            }
            if prunedLegacyRevision {
                try saveStateUnlocked(state, to: storeURL)
            }
            return Snapshot(tokensByFilterID: captured)
        }) ?? Snapshot(tokensByFilterID: [:])
    }

    public static func isPublished(
        filterID: String,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> Bool {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return false }
        return isPublished(filterID: filterID, storeURL: url)
    }

    public static func isPublished(filterID: String, storeURL: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return false }
        prewarmDigests(for: [filterID], storeURL: storeURL)
        lock.lock()
        defer { lock.unlock() }
        return (try? withFileLock(for: storeURL) {
            var state = loadStateUnlocked(from: storeURL)
            guard let revision = state.revisionsByFilterID[filterID] else {
                return false
            }
            guard hasSourceIdentity(revision) else {
                state.revisionsByFilterID.removeValue(forKey: filterID)
                try saveStateUnlocked(state, to: storeURL)
                return false
            }
            return ensurePublishedUnlocked(revision, storeURL: storeURL)
        }) ?? false
    }

    public static func publishedRevision(
        filterID: String,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) -> Revision? {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return nil }
        return publishedRevision(filterID: filterID, storeURL: url)
    }

    public static func publishedRevision(filterID: String, storeURL: URL) -> Revision? {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return nil }
        prewarmDigests(for: [filterID], storeURL: storeURL)
        lock.lock()
        defer { lock.unlock() }
        return try? withFileLock(for: storeURL) {
            var state = loadStateUnlocked(from: storeURL)
            guard let revision = state.revisionsByFilterID[filterID] else { return nil }
            guard hasSourceIdentity(revision) else {
                state.revisionsByFilterID.removeValue(forKey: filterID)
                try saveStateUnlocked(state, to: storeURL)
                return nil
            }
            guard ensurePublishedUnlocked(revision, storeURL: storeURL) else { return nil }
            return revision
        }
    }

    public static func acknowledge(
        _ snapshot: Snapshot,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return }
        acknowledge(snapshot, storeURL: url)
    }

    public static func acknowledge(_ snapshot: Snapshot, storeURL: URL) {
        guard !snapshot.isEmpty else { return }
        try? lockedUpdate(storeURL: storeURL) { state in
            for (filterID, token) in snapshot.tokensByFilterID {
                guard state.revisionsByFilterID[filterID]?.token == token else { continue }
                state.revisionsByFilterID.removeValue(forKey: filterID)
            }
        }
    }

    public static func remove(
        filterIDs: Set<String>,
        groupIdentifier: String = GroupIdentifier.shared.value
    ) {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return }
        remove(filterIDs: filterIDs, storeURL: url)
    }

    public static func remove(filterIDs: Set<String>, storeURL: URL) {
        guard !filterIDs.isEmpty else { return }
        try? lockedUpdate(storeURL: storeURL) { state in
            for filterID in filterIDs {
                state.revisionsByFilterID.removeValue(forKey: filterID)
            }
        }
    }

    public static func load(storeURL: URL) -> [String: Revision] {
        lock.lock()
        defer { lock.unlock() }
        return (try? withFileLock(for: storeURL) {
            loadStateUnlocked(from: storeURL).revisionsByFilterID
        }) ?? [:]
    }

    public static func clear(groupIdentifier: String = GroupIdentifier.shared.value) {
        guard let url = storeURL(groupIdentifier: groupIdentifier) else { return }
        clear(storeURL: url)
    }

    public static func clear(storeURL: URL) {
        lock.lock()
        defer { lock.unlock() }
        try? withFileLock(for: storeURL) {
            try? FileManager.default.removeItem(at: storeURL)
        }
    }

    private static func lockedUpdate(storeURL: URL, update: (inout State) -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try withFileLock(for: storeURL) {
            var state = loadStateUnlocked(from: storeURL)
            update(&state)
            try saveStateUnlocked(state, to: storeURL)
        }
    }

    private static func withFileLock<T>(for storeURL: URL, _ body: () throws -> T) throws -> T {
        let lockURL = storeURL.deletingLastPathComponent()
            .appendingPathComponent(".\(filename).lock", isDirectory: false)
        return try FileLock.withLock(at: lockURL, timeout: fileLockTimeoutSeconds, body)
    }

    private static func loadStateUnlocked(from url: URL) -> State {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(State.self, from: data)
        else {
            return State(revisionsByFilterID: [:])
        }
        return state
    }

    private static func saveStateUnlocked(_ state: State, to url: URL) throws {
        if state.revisionsByFilterID.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(state)
        try data.write(to: url, options: .atomic)
    }

    /// Hashes the source and staged copies of `filterIDs` before the file lock is
    /// taken, so the locked check finds their digests in the cache. The state is
    /// read without the lock; a stale read only costs a cache miss.
    private static func prewarmDigests(for filterIDs: Set<String>, storeURL: URL) {
        let directory = storeURL.deletingLastPathComponent()
        for revision in loadStateUnlocked(from: storeURL).revisionsByFilterID.values where filterIDs.contains(revision.filterID) {
            for name in [revision.sourceFilename, revision.stagedFilename] {
                guard let name = safeFilename(name) else { continue }
                _ = sha256Hex(of: directory.appendingPathComponent(name, isDirectory: false))
            }
        }
    }

    private static func ensurePublishedUnlocked(_ revision: Revision, storeURL: URL) -> Bool {
        guard let expectedDigest = revision.sourceSHA256?.lowercased(), !expectedDigest.isEmpty,
              let sourceFilename = safeFilename(revision.sourceFilename) else {
            return false
        }
        let directory = storeURL.deletingLastPathComponent()
        let sourceURL = directory.appendingPathComponent(sourceFilename, isDirectory: false)
        if sha256Hex(of: sourceURL) == expectedDigest {
            return true
        }

        guard let stagedFilename = safeFilename(revision.stagedFilename) else { return false }
        let stagedURL = directory.appendingPathComponent(stagedFilename, isDirectory: false)
        guard sha256Hex(of: stagedURL) == expectedDigest else { return false }
        guard rename(stagedURL.path, sourceURL.path) == 0 else { return false }
        let baselineURL = directory.appendingPathComponent(
            "diff-baseline-\(sourceFilename)",
            isDirectory: false
        )
        try? FileManager.default.removeItem(at: baselineURL)
        return sha256Hex(of: sourceURL) == expectedDigest
    }

    private static func hasSourceIdentity(_ revision: Revision) -> Bool {
        revision.sourceSHA256?.isEmpty == false && safeFilename(revision.sourceFilename) != nil
    }

    private static func safeFilename(_ value: String?) -> String? {
        guard let value, !value.isEmpty,
              value == URL(fileURLWithPath: value).lastPathComponent,
              !value.contains("/") else { return nil }
        return value
    }

    private static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // The key comes from the opened file, so it describes the bytes hashed below.
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else { return nil }
        let key = "\(url.path)|\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        digestCacheLock.lock()
        let cached = digestCache[key]
        digestCacheLock.unlock()
        if let cached { return cached }

        var hasher = SHA256()
        do {
            while true {
                let data = try handle.read(upToCount: 1024 * 1024) ?? Data()
                if data.isEmpty { break }
                hasher.update(data: data)
            }
        } catch {
            return nil
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        digestCacheLock.lock()
        if digestCache.count >= 64 { digestCache.removeAll() }
        digestCache[key] = digest
        digestCacheLock.unlock()
        return digest
    }
}
