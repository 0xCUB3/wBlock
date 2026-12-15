import Foundation
import os.log

actor UserScriptStorageManager {
    static let shared = UserScriptStorageManager()

    private let fileManager = FileManager.default
    private let logger = Logger(subsystem: "com.skula.wBlock", category: "UserScriptStorage")
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private let decoder = JSONDecoder()
    private let storageFileName = "userscript_gm_storage.json"
    private let versionFileName = "userscript_gm_storage.version"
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

    private let directoryOverride: URL?

    init(directoryURL: URL? = nil) {
        directoryOverride = directoryURL
        let manager = FileManager.default
        let directoryURL = directoryURL ?? Self.makeDataDirectoryURL(fileManager: manager)
        try? manager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    func snapshot(for scriptID: String) async -> [String: String] {
        guard let canonicalID = UUID(uuidString: scriptID)?.uuidString else { return [:] }
        if let uncached = await loadStorageFromDiskIfModified() {
            return uncached[canonicalID] ?? [:]
        }
        return cachedStorage[canonicalID] ?? [:]
    }

    func setSerializedValue(_ rawValue: String, forKey key: String, scriptID: String) async -> (ok: Bool, error: String?) {
        guard let scriptID = UUID(uuidString: scriptID)?.uuidString else {
            return (false, "Invalid userscript ID")
        }
        guard !key.isEmpty else { return (false, "Userscript storage key is empty") }
        guard key.utf8.count <= maximumKeyBytes else {
            return (false, "Userscript storage key is too large")
        }
        guard rawValue.utf8.count <= maximumValueBytes else {
            return (false, "Userscript storage value is too large")
        }

        do {
            try mutateStorageAtomically { storage in
                try store(rawValue, forKey: key, scriptID: scriptID, in: &storage)
            }
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Lists or unlists a single host in a value that holds a JSON string of
    /// comma-separated hosts, mutating the stored list atomically so stale tabs
    /// cannot undo edits made elsewhere or grow the list past reader limits.
    func setHost(_ host: String, listed: Bool, inListForKey key: String, scriptID: String) async -> (ok: Bool, error: String?) {
        guard let scriptID = UUID(uuidString: scriptID)?.uuidString else {
            return (false, "Invalid userscript ID")
        }
        guard isHostListEntry(host) else { return (false, "Invalid host") }

        do {
            try mutateStorageAtomically { storage in
                var hosts = hostList(fromSerializedValue: storage[scriptID]?[key])
                guard hosts.contains(host) != listed else { return }
                if listed {
                    hosts.append(host)
                } else {
                    hosts.removeAll { $0 == host }
                }
                let list = hosts.joined(separator: ",")
                guard hosts.count <= maximumHostListEntries, list.utf16.count <= maximumHostListLength else {
                    throw storageLimitError("Userscript host list is full")
                }
                let rawValue = try String(decoding: encoder.encode(list), as: UTF8.self)
                try store(rawValue, forKey: key, scriptID: scriptID, in: &storage)
            }
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func deleteValue(forKey key: String, scriptID: String) async -> (ok: Bool, error: String?) {
        guard let scriptID = UUID(uuidString: scriptID)?.uuidString else {
            return (false, "Invalid userscript ID")
        }
        guard !key.isEmpty else { return (false, "Userscript storage key is empty") }
        guard key.utf8.count <= maximumKeyBytes else {
            return (false, "Userscript storage key is too large")
        }

        do {
            try mutateStorageAtomically { storage in
                guard var values = storage[scriptID] else { return }
                values.removeValue(forKey: key)
                if values.isEmpty {
                    storage.removeValue(forKey: scriptID)
                } else {
                    storage[scriptID] = values
                }
            }
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Removes all GM storage entries belonging to deleted scripts so they do not
    /// stay on disk or consume the shared storage cap.
    @discardableResult
    func removeValues(forScriptIDs scriptIDs: Set<UUID>) async -> (ok: Bool, error: String?) {
        guard !scriptIDs.isEmpty, fileExists(at: storageFileURL) else { return (true, nil) }
        do {
            try mutateStorageAtomically(allowOversizedExisting: true) { storage in
                storage = storage.filter { entry in
                    guard let scriptID = UUID(uuidString: entry.key) else { return true }
                    return !scriptIDs.contains(scriptID)
                }
            }
            return (true, nil)
        } catch {
            logger.error("Failed to drop storage left by removed userscripts: \(error.localizedDescription)")
            return (false, error.localizedDescription)
        }
    }

    func reset() async -> (ok: Bool, error: String?) {
        do {
            try withExclusiveFileLock(for: storageFileURL) {
                try removeItemIfExists(at: storageFileURL)
                try removeItemIfExists(at: versionFileURL)
            }
            updateCache(nil)
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private var dataDirectoryURL: URL {
        directoryOverride ?? Self.makeDataDirectoryURL(fileManager: fileManager)
    }

    private static func makeDataDirectoryURL(fileManager: FileManager) -> URL {
        if let containerURL = GroupIdentifier.shared.containerURL(for: GroupIdentifier.shared.value, fileManager: fileManager) {
            return containerURL.appendingPathComponent("ProtobufData", isDirectory: true)
        }

        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return appSupport.appendingPathComponent("wBlock").appendingPathComponent("ProtobufData", isDirectory: true)
    }

    private var storageFileURL: URL {
        dataDirectoryURL.appendingPathComponent(storageFileName)
    }

    private var versionFileURL: URL {
        dataDirectoryURL.appendingPathComponent(versionFileName)
    }

    private func fileExists(at url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }

    private func modificationDate(for url: URL) -> Date? {
        guard fileExists(at: url) else { return nil }
        return (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    private func writeData(_ data: Data, to url: URL) throws {
        try fileManager.createDirectory(at: dataDirectoryURL, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func dataVersion(for url: URL) -> Int64 {
        guard fileExists(at: url),
              let rawVersion = try? Data(contentsOf: url),
              let stringVersion = String(data: rawVersion, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let version = Int64(stringVersion) else {
            return 0
        }
        return max(version, 0)
    }

    private func writeDataVersion(_ version: Int64, to url: URL) throws {
        let rawVersion = Data(String(max(version, 0)).utf8)
        try writeData(rawVersion, to: url)
    }

    private func withExclusiveFileLock<T>(for dataURL: URL, _ operation: () throws -> T) throws -> T {
        try CoordinatedDiskAccess.withWriteAccess(
            for: dataURL,
            fileManager: fileManager,
            logger: logger,
            fallbackError: NSError(
                domain: "UserScriptStorageManager",
                code: CocoaError.fileWriteUnknown.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "File coordination failed before userscript storage write"]
            ),
            operation
        )
    }

    private func decodeStorage(from data: Data?) throws -> [String: [String: String]] {
        guard let data, !data.isEmpty else { return [:] }
        // Drop non-canonical UUID spellings so case variants cannot reclaim extra quota.
        return try decoder.decode([String: [String: String]].self, from: data)
            .filter { UUID(uuidString: $0.key)?.uuidString == $0.key }
    }

    private func removeItemIfExists(at url: URL) throws {
        guard fileExists(at: url) else { return }
        try fileManager.removeItem(at: url)
    }

    private func updateCache(_ storage: [String: [String: String]]?, version: Int64 = 0, modified: Date? = nil) {
        cachedStorage = storage ?? [:]
        lastLoadedModificationDate = storage == nil ? nil : modified
        lastLoadedVersion = storage == nil ? 0 : version
    }

    private func loadStorageFromDiskIfModified() async -> [String: [String: String]]? {
        let currentModDate = modificationDate(for: storageFileURL)
        let currentVersion = dataVersion(for: versionFileURL)

        if currentModDate == lastLoadedModificationDate,
           currentVersion == lastLoadedVersion {
            return nil
        }

        guard let currentModDate else {
            updateCache(nil)
            return nil
        }

        do {
            let rawData = try Data(contentsOf: storageFileURL)
            guard rawData.count <= maximumStorageFileBytes else {
                throw NSError(domain: "UserScriptStorageManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Userscript storage is too large"])
            }
            let decoded = try decodeStorage(from: rawData)
            guard rawData.count <= maximumCachedStorageBytes else {
                updateCache(nil)
                return decoded
            }
            updateCache(decoded, version: currentVersion, modified: currentModDate)
            return nil
        } catch {
            #if DEBUG
            Logger(subsystem: "com.skula.wBlock", category: "UserScriptStorage").error("Failed to refresh userscript storage from disk: \(error.localizedDescription)")
            #endif
            return nil
        }
    }

    private func storageLimitError(_ message: String) -> NSError {
        NSError(domain: "UserScriptStorageManager", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func encodedByteCount<T: Encodable>(_ value: T) throws -> Int {
        try encoder.encode(value).count
    }

    private func store(_ rawValue: String, forKey key: String, scriptID: String, in storage: inout [String: [String: String]]) throws {
        var values = storage[scriptID] ?? [:]
        values[key] = rawValue
        guard values.count <= maximumKeysPerScript else {
            throw storageLimitError("Userscript storage has too many keys")
        }
        let perScriptBytes = try encodedByteCount(values)
        guard perScriptBytes <= maximumStorageBytesPerScript else {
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
        let hosts = value.lowercased().utf8.split(separator: UInt8(ascii: ","))
            .map { String(decoding: $0, as: UTF8.self) }
            .filter { isHostListEntry($0) && seen.insert($0).inserted }
        return Array(hosts.prefix(maximumHostListEntries))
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
            if !allowOversizedExisting || updatedRawData.count >= (persistedRawData?.count ?? 0) {
                guard updatedRawData.count <= maximumStorageFileBytes else {
                    throw storageLimitError("Total userscript storage is too large")
                }
            }
            let currentVersion = dataVersion(for: versionFileURL)

            let retainCache = updatedRawData.count <= maximumCachedStorageBytes
            if persistedRawData == updatedRawData {
                updateCache(retainCache ? storage : nil, version: currentVersion, modified: retainCache ? modificationDate(for: storageFileURL) : nil)
                return
            }

            try writeData(updatedRawData, to: storageFileURL)
            let nextVersion = currentVersion + 1
            try writeDataVersion(nextVersion, to: versionFileURL)

            updateCache(retainCache ? storage : nil, version: nextVersion, modified: retainCache ? modificationDate(for: storageFileURL) : nil)
        }
    }
}
