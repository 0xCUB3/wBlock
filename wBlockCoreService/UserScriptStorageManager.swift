import Foundation
import os.log

actor UserScriptStorageManager {
    static let shared = UserScriptStorageManager()

    private let fileManager = FileManager.default
    private let logger = Logger(subsystem: "com.skula.wBlock", category: "UserScriptStorage")
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    private let decoder = JSONDecoder()
    private let maximumKeyBytes = 4096
    private let maximumValueBytes = 1024 * 1024
    private let maximumKeysPerScript = 1024
    private let maximumStorageBytesPerScript = 5 * 1024 * 1024
    private let maximumStorageFileBytes = 25 * 1024 * 1024
    #if os(iOS)
    private let maximumCachedStorageBytes = 1 * 1024 * 1024
    #else
    private let maximumCachedStorageBytes = 25 * 1024 * 1024
    #endif
    // The same limits popupBlockerHosts in userscript-injector.js applies when it reads a host list.
    private let maximumHostListLength = 65536
    private let maximumHostListEntries = 2000
    private let hostListCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")

    private var cachedStorage: [String: [String: String]] = [:]
    private var lastLoadedModificationDate: Date?
    private var lastLoadedVersion: Int64 = 0

    private let dataDirectoryURL: URL
    private let storageFileURL: URL
    private let versionFileURL: URL

    init(directoryURL: URL? = nil) {
        let fm = FileManager.default
        let resolved = directoryURL
            ?? GroupIdentifier.shared.containerURL(for: GroupIdentifier.shared.value, fileManager: fm)?
                .appendingPathComponent("ProtobufData", isDirectory: true)
            ?? (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)
                .appendingPathComponent("wBlock").appendingPathComponent("ProtobufData", isDirectory: true)
        dataDirectoryURL = resolved
        storageFileURL = resolved.appendingPathComponent("userscript_gm_storage.json")
        versionFileURL = resolved.appendingPathComponent("userscript_gm_storage.version")
        try? fm.createDirectory(at: resolved, withIntermediateDirectories: true)
    }

    func snapshot(for scriptID: String) async -> [String: String] {
        guard let canonicalID = UUID(uuidString: scriptID)?.uuidString else { return [:] }
        return (await loadStorageFromDiskIfModified() ?? cachedStorage)[canonicalID] ?? [:]
    }

    func setSerializedValue(_ rawValue: String, forKey key: String, scriptID: String) async -> (ok: Bool, error: String?) {
        guard let scriptID = UUID(uuidString: scriptID)?.uuidString else { return (false, "Invalid userscript ID") }
        guard !key.isEmpty else { return (false, "Userscript storage key is empty") }
        guard key.utf8.count <= maximumKeyBytes else { return (false, "Userscript storage key is too large") }
        guard rawValue.utf8.count <= maximumValueBytes else { return (false, "Userscript storage value is too large") }
        return runMutation { try self.store(rawValue, forKey: key, scriptID: scriptID, in: &$0) }
    }

    /// Lists or unlists a single host in a value that holds a JSON string of
    /// comma-separated hosts, mutating the stored list atomically so stale tabs
    /// cannot undo edits made elsewhere or grow the list past reader limits.
    func setHost(_ host: String, listed: Bool, inListForKey key: String, scriptID: String) async -> (ok: Bool, error: String?) {
        guard let scriptID = UUID(uuidString: scriptID)?.uuidString else { return (false, "Invalid userscript ID") }
        guard isHostListEntry(host) else { return (false, "Invalid host") }
        return runMutation { storage in
            var hosts = self.hostList(fromSerializedValue: storage[scriptID]?[key])
            guard hosts.contains(host) != listed else { return }
            if listed { hosts.append(host) } else { hosts.removeAll { $0 == host } }
            let list = hosts.joined(separator: ",")
            guard hosts.count <= self.maximumHostListEntries, list.utf16.count <= self.maximumHostListLength else {
                throw self.storageLimitError("Userscript host list is full")
            }
            let rawValue = try String(decoding: self.encoder.encode(list), as: UTF8.self)
            try self.store(rawValue, forKey: key, scriptID: scriptID, in: &storage)
        }
    }

    func deleteValue(forKey key: String, scriptID: String) async -> (ok: Bool, error: String?) {
        guard let scriptID = UUID(uuidString: scriptID)?.uuidString else { return (false, "Invalid userscript ID") }
        guard !key.isEmpty else { return (false, "Userscript storage key is empty") }
        guard key.utf8.count <= maximumKeyBytes else { return (false, "Userscript storage key is too large") }
        return runMutation { storage in
            guard var values = storage[scriptID] else { return }
            values.removeValue(forKey: key)
            storage[scriptID] = values.isEmpty ? nil : values
        }
    }

    /// Removes all GM storage entries belonging to deleted scripts so they do not
    /// stay on disk or consume the shared storage cap.
    @discardableResult
    func removeValues(forScriptIDs scriptIDs: Set<UUID>) async -> (ok: Bool, error: String?) {
        guard !scriptIDs.isEmpty, fileManager.fileExists(atPath: storageFileURL.path) else { return (true, nil) }
        let result = runMutation(allowOversizedExisting: true) { storage in
            storage = storage.filter { UUID(uuidString: $0.key).map { !scriptIDs.contains($0) } ?? true }
        }
        if let err = result.error { logger.error("Failed to drop storage left by removed userscripts: \(err)") }
        return result
    }

    func reset() async -> (ok: Bool, error: String?) {
        do {
            try withExclusiveFileLock(for: storageFileURL) {
                for url in [storageFileURL, versionFileURL] where fileManager.fileExists(atPath: url.path) {
                    try fileManager.removeItem(at: url)
                }
            }
            updateCache(nil)
            return (true, nil)
        } catch { return (false, error.localizedDescription) }
    }

    private func runMutation(allowOversizedExisting: Bool = false, _ mutate: (inout [String: [String: String]]) throws -> Void) -> (ok: Bool, error: String?) {
        do {
            try mutateStorageAtomically(allowOversizedExisting: allowOversizedExisting, mutate)
            return (true, nil)
        } catch { return (false, error.localizedDescription) }
    }

    private func modificationDate(for url: URL) -> Date? {
        fileManager.fileExists(atPath: url.path) ? (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date : nil
    }

    private func writeData(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: dataDirectoryURL, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func dataVersion(for url: URL) -> Int64 {
        guard let raw = try? Data(contentsOf: url),
              let version = Int64(String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        else { return 0 }
        return max(version, 0)
    }

    private func withExclusiveFileLock<T>(for dataURL: URL, _ operation: () throws -> T) throws -> T {
        try CoordinatedDiskAccess.withWriteAccess(
            for: dataURL, fileManager: fileManager, logger: logger,
            fallbackError: NSError(domain: "UserScriptStorageManager", code: CocoaError.fileWriteUnknown.rawValue,
                                   userInfo: [NSLocalizedDescriptionKey: "File coordination failed before userscript storage write"]),
            operation
        )
    }

    private func decodeStorage(from data: Data?) throws -> [String: [String: String]] {
        guard let data, !data.isEmpty else { return [:] }
        // Drop non-canonical UUID spellings so case variants cannot reclaim extra quota.
        return try decoder.decode([String: [String: String]].self, from: data)
            .filter { UUID(uuidString: $0.key)?.uuidString == $0.key }
    }

    private func updateCache(_ storage: [String: [String: String]]?, version: Int64 = 0, modified: Date? = nil) {
        cachedStorage = storage ?? [:]
        lastLoadedModificationDate = storage == nil ? nil : modified
        lastLoadedVersion = storage == nil ? 0 : version
    }

    private func loadStorageFromDiskIfModified() async -> [String: [String: String]]? {
        let currentModDate = modificationDate(for: storageFileURL)
        let currentVersion = dataVersion(for: versionFileURL)
        if currentModDate == lastLoadedModificationDate, currentVersion == lastLoadedVersion { return nil }
        guard let currentModDate else { updateCache(nil); return nil }
        do {
            let rawData = try Data(contentsOf: storageFileURL)
            guard rawData.count <= maximumStorageFileBytes else { throw storageLimitError("Userscript storage is too large", code: 1) }
            let decoded = try decodeStorage(from: rawData)
            guard rawData.count <= maximumCachedStorageBytes else { updateCache(nil); return decoded }
            updateCache(decoded, version: currentVersion, modified: currentModDate)
            return nil
        } catch {
            #if DEBUG
            logger.error("Failed to refresh userscript storage from disk: \(error.localizedDescription)")
            #endif
            return nil
        }
    }

    private func storageLimitError(_ message: String, code: Int = 2) -> NSError {
        NSError(domain: "UserScriptStorageManager", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func store(_ rawValue: String, forKey key: String, scriptID: String, in storage: inout [String: [String: String]]) throws {
        var values = storage[scriptID] ?? [:]
        values[key] = rawValue
        guard values.count <= maximumKeysPerScript else { throw storageLimitError("Userscript storage has too many keys") }
        guard try encoder.encode(values).count <= maximumStorageBytesPerScript else {
            throw storageLimitError("Userscript storage for this script is too large")
        }
        storage[scriptID] = values
    }

    private func isHostListEntry(_ host: String) -> Bool {
        (1...253).contains(host.utf8.count) && host.unicodeScalars.allSatisfy { hostListCharacters.contains($0) }
    }

    /// Parses a stored list the way the extension does: a value that is missing, is
    /// not a JSON string, or is too long counts as an empty list.
    private func hostList(fromSerializedValue rawValue: String?) -> [String] {
        guard let rawValue,
              let value = try? decoder.decode(String.self, from: Data(rawValue.utf8)),
              value.utf16.count <= maximumHostListLength else { return [] }
        var seen = Set<String>()
        return Array(value.lowercased().utf8.split(separator: UInt8(ascii: ","))
            .map { String(decoding: $0, as: UTF8.self) }
            .filter { isHostListEntry($0) && seen.insert($0).inserted }
            .prefix(maximumHostListEntries))
    }

    private func mutateStorageAtomically(
        allowOversizedExisting: Bool = false,
        _ mutate: (inout [String: [String: String]]) throws -> Void
    ) throws {
        try withExclusiveFileLock(for: storageFileURL) {
            let persistedRawData = try? Data(contentsOf: storageFileURL)
            if !allowOversizedExisting, let persistedRawData, persistedRawData.count > maximumStorageFileBytes {
                throw storageLimitError("Total userscript storage is too large")
            }
            var storage = try decodeStorage(from: persistedRawData)
            try mutate(&storage)

            let updatedRawData = try encoder.encode(storage)
            if (!allowOversizedExisting || updatedRawData.count >= (persistedRawData?.count ?? 0)),
               updatedRawData.count > maximumStorageFileBytes {
                throw storageLimitError("Total userscript storage is too large")
            }
            let currentVersion = dataVersion(for: versionFileURL)
            let retainCache = updatedRawData.count <= maximumCachedStorageBytes
            let nextVersion: Int64
            if persistedRawData == updatedRawData {
                nextVersion = currentVersion
            } else {
                try writeData(updatedRawData, to: storageFileURL)
                nextVersion = currentVersion + 1
                try writeData(Data(String(max(nextVersion, 0)).utf8), to: versionFileURL)
            }
            updateCache(retainCache ? storage : nil, version: nextVersion, modified: retainCache ? modificationDate(for: storageFileURL) : nil)
        }
    }
}
