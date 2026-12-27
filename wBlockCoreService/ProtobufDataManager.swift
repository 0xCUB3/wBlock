//
//  ProtobufDataManager.swift
//  wBlockCoreService
//
//  Created by Alexander Skula on 8/13/25.
//

import Foundation
import CryptoKit
internal import SwiftProtobuf
import Combine
import os.log

private final class ZapperReplacementOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var replaced = false
    func markReplaced() { lock.lock(); defer { lock.unlock() }; replaced = true }
    var wasReplaced: Bool { lock.lock(); defer { lock.unlock() }; return replaced }
}

private func normalizeAppDataIdentifiers(_ data: inout Wblock_Data_AppData) -> Bool {
    var changed = false
    // Normalize baselines as well as current snapshots so repair cannot resurrect an old ID during merge.
    for index in data.filterLists.indices {
        let record = data.filterLists[index]
        let id = StableRecordIdentifier.uuid(rawValue: record.id, namespace: "filter", source: record.url.isEmpty ? record.name : record.url).uuidString
        guard record.id != id else { continue }
        changed = true
        data.filterLists[index].id = id
        if let value = data.autoUpdate.filterEtags.removeValue(forKey: record.id) { data.autoUpdate.filterEtags[id] = value }
        if let value = data.autoUpdate.filterLastModified.removeValue(forKey: record.id) { data.autoUpdate.filterLastModified[id] = value }
        if let value = data.autoUpdate.filterLastChecked.removeValue(forKey: record.id) { data.autoUpdate.filterLastChecked[id] = value }
    }
    var filterIDs = Set<String>()
    let filtersByID = Dictionary(data.filterLists.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    let uniqueFilters = data.filterLists.filter { filterIDs.insert($0.id).inserted }.map { filtersByID[$0.id]! }
    if uniqueFilters.count != data.filterLists.count { data.filterLists = uniqueFilters; changed = true }
    for index in data.userScripts.indices {
        let record = data.userScripts[index]
        let id = StableRecordIdentifier.uuid(rawValue: record.id, namespace: "script", source: record.url.isEmpty ? record.name : record.url).uuidString
        guard record.id != id else { continue }
        changed = true
        data.userScripts[index].id = id
        if let value = data.userScriptDisabledHosts.removeValue(forKey: record.id) { data.userScriptDisabledHosts[id] = value }
        if let value = data.userScriptAllowedHosts.removeValue(forKey: record.id) { data.userScriptAllowedHosts[id] = value }
        if let value = data.autoUpdate.scriptLastChecked.removeValue(forKey: record.id) { data.autoUpdate.scriptLastChecked[id] = value }
    }
    let uniqueScripts = UserScriptPersistence.uniqueRecords(data.userScripts)
    if uniqueScripts.count != data.userScripts.count { data.userScripts = uniqueScripts; changed = true }
    func normalizeSites(_ array: inout [String], using normalize: ([String]) -> [String] = DisabledSitesNormalizer.normalizedDomains(from:)) {
        let normalized = normalize(array)
        if normalized != array { array = normalized; changed = true }
    }
    func normalizeHostMap(_ map: inout [String: Wblock_Data_HostList]) {
        for (id, var hostList) in map {
            let normalized = DisabledSitesNormalizer.normalizedDomains(from: hostList.hosts)
            if normalized != hostList.hosts { hostList.hosts = normalized; map[id] = hostList; changed = true }
        }
    }
    normalizeSites(&data.whitelist.disabledSites)
    normalizeSites(&data.whitelist.filterDisabledSites)
    normalizeSites(&data.whitelist.noAutoplayAllowedSites)
    normalizeSites(&data.whitelist.noAutoplayBlockedSites)
    normalizeSites(&data.whitelist.userScriptsDisabledSites)
    normalizeHostMap(&data.userScriptDisabledHosts)
    normalizeHostMap(&data.userScriptAllowedHosts)
    for index in data.filterLists.indices {
        normalizeSites(&data.filterLists[index].excludedSites, using: FilterListSiteExclusion.normalizedDomains(from:))
        if data.filterLists[index].hasSelectedSites {
            normalizeSites(&data.filterLists[index].selectedSites.hosts, using: FilterListSiteExclusion.normalizedDomains(from:))
        }
    }
    if !data.extensionData.zapperRulesByHost.isEmpty {
        var mergedZapper: [String: Wblock_Data_ZapperRuleList] = [:]
        var zapperChanged = false
        for key in data.extensionData.zapperRulesByHost.keys.sorted() {
            guard let incoming = data.extensionData.zapperRulesByHost[key] else { continue }
            let canonical = ProtobufDataManager.normalizedZapperHost(key)
            if canonical != key { zapperChanged = true }
            if var existing = mergedZapper[canonical] {
                zapperChanged = true
                var seen = Set(existing.selectors)
                for selector in incoming.selectors where seen.insert(selector).inserted { existing.selectors.append(selector) }
                existing.pendingDeletions = Array(Set(existing.pendingDeletions + incoming.pendingDeletions)).sorted()
                existing.disabled = existing.disabled || incoming.disabled
                mergedZapper[canonical] = existing
            } else {
                mergedZapper[canonical] = incoming
            }
        }
        if zapperChanged { data.extensionData.zapperRulesByHost = mergedZapper; changed = true }
    }
    return changed
}

private final class AppDataDecodeCache: @unchecked Sendable {
    static let shared = AppDataDecodeCache()
    private struct Key: Equatable { let byteCount: Int; let digest: SHA256.Digest }
    private struct Entry { let key: Key; let appData: Wblock_Data_AppData; let repaired: Bool }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let capacity = 2

    func decode(_ bytes: Data) throws -> (appData: Wblock_Data_AppData, repaired: Bool) {
        guard !bytes.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        let key = Key(byteCount: bytes.count, digest: SHA256.hash(data: bytes))
        if let cached = lookup(key) { return (cached.appData, cached.repaired) }
        var data = try Wblock_Data_AppData(serializedBytes: bytes)
        let repaired = normalizeAppDataIdentifiers(&data)
        store(Entry(key: key, appData: data, repaired: repaired))
        return (data, repaired)
    }

    func remember(_ bytes: Data, appData: Wblock_Data_AppData) {
        guard !bytes.isEmpty else { return }
        let key = Key(byteCount: bytes.count, digest: SHA256.hash(data: bytes))
        if lookup(key) == nil { store(Entry(key: key, appData: appData, repaired: false)) }
    }

    private func lookup(_ key: Key) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry
    }

    private func store(_ entry: Entry) {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll { $0.key == entry.key }
        entries.append(entry)
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }
}

private func decodeAppData(_ bytes: Data) throws -> Wblock_Data_AppData {
    try AppDataDecodeCache.shared.decode(bytes).appData
}

private func merge<Root, Value: Equatable>(_ local: inout Root, _ base: Root, _ theirs: Root, _ kp: WritableKeyPath<Root, Value>) {
    if local[keyPath: kp] == base[keyPath: kp] { local[keyPath: kp] = theirs[keyPath: kp] }
}

private func mergeOptional<Root, Value: Equatable>(
    _ local: inout Root, _ base: Root, _ theirs: Root,
    has: KeyPath<Root, Bool>, get: WritableKeyPath<Root, Value>, clear: (inout Root) -> Void
) {
    guard local[keyPath: has] == base[keyPath: has],
          !local[keyPath: has] || local[keyPath: get] == base[keyPath: get] else { return }
    if theirs[keyPath: has] { local[keyPath: get] = theirs[keyPath: get] } else { clear(&local) }
}

private func mergeMap<Key: Hashable, Value: Equatable>(_ local: inout [Key: Value], baseline: [Key: Value], persisted: [Key: Value]) {
    for key in Set(baseline.keys).union(local.keys).union(persisted.keys) where local[key] == baseline[key] {
        local[key] = persisted[key]
    }
}

private func mergeStringSet(_ local: inout [String], baseline: [String], persisted: [String]) {
    let baselineSet = Set(baseline), localSet = Set(local)
    var merged = Set(persisted)
    merged.subtract(baselineSet.subtracting(localSet))
    merged.formUnion(localSet.subtracting(baselineSet))
    local = merged.sorted()
}

private func mergeSettings(_ local: inout Wblock_Data_AppSettings, baseline b: Wblock_Data_AppSettings, persisted p: Wblock_Data_AppSettings) {
    merge(&local, b, p, \.hasCompletedOnboarding_p)
    merge(&local, b, p, \.selectedBlockingLevel)
    merge(&local, b, p, \.lastUpdateCheck)
    merge(&local, b, p, \.showAdvancedFeatures)
    merge(&local, b, p, \.appVersion)
    merge(&local, b, p, \.hasEnabledContentBlockers_p)
    merge(&local, b, p, \.hasEnabledPlatformExtension_p)
    merge(&local, b, p, \.hasSetAllWebsitesPermission_p)
    merge(&local, b, p, \.userscriptShowEnabledOnly)
    mergeStringSet(&local.excludedDefaultUserscriptUrls, baseline: b.excludedDefaultUserscriptUrls, persisted: p.excludedDefaultUserscriptUrls)
    merge(&local, b, p, \.isForeignFiltersExpanded)
    merge(&local, b, p, \.isBadgeCounterEnabled)
    merge(&local, b, p, \.blockedRequestCountEnabled)
    merge(&local, b, p, \.unknownFields)
}

// Key paths retained in this merge contract: \.filterLists, \.userScripts, \.userScriptDisabledHosts.
func mergeFilterListsForPersistence(
    _ local: inout [Wblock_Data_FilterListData],
    baseline: [Wblock_Data_FilterListData],
    persisted: [Wblock_Data_FilterListData],
    deletedIDs: Set<String>
) {
    let baselineByID = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    let localByID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    let persistedByID = Dictionary(persisted.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    var seenIDs = Set<String>()
    let ids = (persisted + local).map(\.id).filter { seenIDs.insert($0).inserted }
    local = ids.compactMap { id in
        if deletedIDs.contains(id) { return nil }
        guard let mine = localByID[id] else { return persistedByID[id] }
        guard let base = baselineByID[id] else { return mine }
        guard let theirs = persistedByID[id] else { return mine == base ? nil : mine }
        var m = mine
        merge(&m, base, theirs, \.name)
        merge(&m, base, theirs, \.url)
        merge(&m, base, theirs, \.category)
        merge(&m, base, theirs, \.isSelected)
        mergeOptional(&m, base, theirs, has: \.hasUpdatesAutomatically, get: \.updatesAutomatically) { $0.clearUpdatesAutomatically() }
        merge(&m, base, theirs, \.autoUpdateOptIn)
        if m.hasUpdatesAutomatically && !m.updatesAutomatically { m.autoUpdateOptIn = false }
        merge(&m, base, theirs, \.description_p)
        merge(&m, base, theirs, \.version)
        mergeOptional(&m, base, theirs, has: \.hasSourceRuleCount, get: \.sourceRuleCount) { $0.clearSourceRuleCount() }
        merge(&m, base, theirs, \.lastUpdated)
        merge(&m, base, theirs, \.isCustom)
        merge(&m, base, theirs, \.localFilePath)
        merge(&m, base, theirs, \.excludedSites)
        merge(&m, base, theirs, \.languages)
        mergeOptional(&m, base, theirs, has: \.hasSelectedSites, get: \.selectedSites) { $0.clearSelectedSites() }
        mergeOptional(&m, base, theirs, has: \.hasOnlySelectedSites, get: \.onlySelectedSites) { $0.clearOnlySelectedSites() }
        mergeOptional(&m, base, theirs, has: \.hasAnnoyanceTopic, get: \.annoyanceTopic) { $0.clearAnnoyanceTopic() }
        mergeOptional(&m, base, theirs, has: \.hasAdmittedSourceRuleCount, get: \.admittedSourceRuleCount) { $0.clearAdmittedSourceRuleCount() }
        mergeOptional(&m, base, theirs, has: \.hasUserProvidedName, get: \.userProvidedName) { $0.clearUserProvidedName() }
        mergeOptional(&m, base, theirs, has: \.hasUserProvidedDescription, get: \.userProvidedDescription) { $0.clearUserProvidedDescription() }
        merge(&m, base, theirs, \.unknownFields)
        return m
    }
}

private func mergePersistedChanges(
    in snapshot: inout Wblock_Data_AppData,
    comparedTo previous: Wblock_Data_AppData,
    from persisted: Wblock_Data_AppData,
    explicitlyDeletedFilterIDs: Set<String> = []
) {
    mergeSettings(&snapshot.settings, baseline: previous.settings, persisted: persisted.settings)
    mergeFilterListsForPersistence(&snapshot.filterLists, baseline: previous.filterLists, persisted: persisted.filterLists, deletedIDs: explicitlyDeletedFilterIDs)
    snapshot.userScripts = UserScriptPersistence.rebase(persisted: persisted.userScripts, incoming: snapshot.userScripts, baseline: previous.userScripts)

    let bw = previous.whitelist, pw = persisted.whitelist
    mergeStringSet(&snapshot.whitelist.disabledSites, baseline: bw.disabledSites, persisted: pw.disabledSites)
    mergeStringSet(&snapshot.whitelist.filterDisabledSites, baseline: bw.filterDisabledSites, persisted: pw.filterDisabledSites)
    merge(&snapshot.whitelist, bw, pw, \.noAutoplayEnabled)
    mergeStringSet(&snapshot.whitelist.noAutoplayAllowedSites, baseline: bw.noAutoplayAllowedSites, persisted: pw.noAutoplayAllowedSites)
    mergeStringSet(&snapshot.whitelist.userScriptsDisabledSites, baseline: bw.userScriptsDisabledSites, persisted: pw.userScriptsDisabledSites)
    mergeStringSet(&snapshot.whitelist.noAutoplayBlockedSites, baseline: bw.noAutoplayBlockedSites, persisted: pw.noAutoplayBlockedSites)
    merge(&snapshot.whitelist, bw, pw, \.globalPrivacyControlEnabled)
    snapshot.whitelist.lastUpdated = max(snapshot.whitelist.lastUpdated, pw.lastUpdated)
    merge(&snapshot.whitelist, bw, pw, \.unknownFields)

    let bc = previous.ruleCounts, pc = persisted.ruleCounts
    merge(&snapshot.ruleCounts, bc, pc, \.lastRuleCount)
    mergeMap(&snapshot.ruleCounts.ruleCountsByCategory, baseline: bc.ruleCountsByCategory, persisted: pc.ruleCountsByCategory)
    merge(&snapshot.ruleCounts, bc, pc, \.categoriesApproachingLimit)
    merge(&snapshot.ruleCounts, bc, pc, \.lastUpdated)
    merge(&snapshot.ruleCounts, bc, pc, \.revision)
    merge(&snapshot.ruleCounts, bc, pc, \.unknownFields)

    let bp = previous.performance, pp = persisted.performance
    merge(&snapshot.performance, bp, pp, \.lastConversionTime)
    merge(&snapshot.performance, bp, pp, \.lastReloadTime)
    merge(&snapshot.performance, bp, pp, \.lastFastUpdateTime)
    merge(&snapshot.performance, bp, pp, \.fastUpdateCount)
    merge(&snapshot.performance, bp, pp, \.sourceRulesCount)
    merge(&snapshot.performance, bp, pp, \.conversionStageDescription)
    merge(&snapshot.performance, bp, pp, \.currentFilterName)
    merge(&snapshot.performance, bp, pp, \.processedFiltersCount)
    merge(&snapshot.performance, bp, pp, \.totalFiltersCount)
    merge(&snapshot.performance, bp, pp, \.currentPlatform)
    merge(&snapshot.performance, bp, pp, \.unknownFields)

    let be = previous.extensionData, pe = persisted.extensionData
    mergeMap(&snapshot.extensionData.tabBlockedRequests, baseline: be.tabBlockedRequests, persisted: pe.tabBlockedRequests)
    merge(&snapshot.extensionData, be, pe, \.zapperRules)
    mergeMap(&snapshot.extensionData.zapperRulesByHost, baseline: be.zapperRulesByHost, persisted: pe.zapperRulesByHost)
    snapshot.extensionData.lastUpdated = max(snapshot.extensionData.lastUpdated, pe.lastUpdated)
    merge(&snapshot.extensionData, be, pe, \.unknownFields)

    mergeMap(&snapshot.userScriptDisabledHosts, baseline: previous.userScriptDisabledHosts, persisted: persisted.userScriptDisabledHosts)
    mergeMap(&snapshot.userScriptAllowedHosts, baseline: previous.userScriptAllowedHosts, persisted: persisted.userScriptAllowedHosts)

    let ba = previous.autoUpdate, pa = persisted.autoUpdate
    merge(&snapshot.autoUpdate, ba, pa, \.enabled)
    merge(&snapshot.autoUpdate, ba, pa, \.filtersDisabled)
    merge(&snapshot.autoUpdate, ba, pa, \.userScriptsDisabled)
    merge(&snapshot.autoUpdate, ba, pa, \.intervalHours)
    merge(&snapshot.autoUpdate, ba, pa, \.backgroundAgentDisabled)
    merge(&snapshot.autoUpdate, ba, pa, \.unknownFields)
    merge(&snapshot, previous, persisted, \.unknownFields)
}

// MARK: - Disk I/O (off MainActor)

private actor ProtobufDiskStore {
    private let fileManager = FileManager.default
    private let logger = Logger(subsystem: "com.skula.wBlock", category: "ProtobufDiskStore")

    func fileExists(at url: URL) -> Bool { fileManager.fileExists(atPath: url.path) }

    func readAppData(from url: URL) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, identitiesRepaired: Bool) {
        let stamp = FileStamp.capture(atPath: url.path)
        let rawData = try Data(contentsOf: url)
        let decoded = try AppDataDecodeCache.shared.decode(rawData)
        return (decoded.appData, rawData, stamp, decoded.repaired)
    }

    func writeData(_ data: Data, to url: URL) throws { try data.write(to: url, options: .atomic) }

    private func bumpVersion(at url: URL) throws {
        let current: Int64
        if fileExists(at: url),
           let raw = try? Data(contentsOf: url),
           let text = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Int64(text) {
            current = max(parsed, 0)
        } else {
            current = 0
        }
        try writeData(Data(String(current + 1).utf8), to: url)
    }

    private func withExclusiveFileLock<T>(for dataURL: URL, _ operation: () throws -> T) throws -> T {
        try CoordinatedDiskAccess.withWriteAccess(
            for: dataURL,
            fileManager: fileManager,
            logger: logger,
            fallbackError: NSError(
                domain: "ProtobufDiskStore",
                code: CocoaError.fileWriteUnknown.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "File coordination failed before protobuf write"]
            ),
            operation
        )
    }

    private func readCurrentAppData(from dataURL: URL, backupURL: URL) throws -> (rawData: Data?, appData: Wblock_Data_AppData, recoveredFromBackup: Bool) {
        guard fileExists(at: dataURL) else { return (nil, Wblock_Data_AppData(), false) }
        let rawData = try Data(contentsOf: dataURL)
        do {
            return (rawData, try decodeAppData(rawData), false)
        } catch {
            guard fileExists(at: backupURL),
                  let backupRawData = try? Data(contentsOf: backupURL),
                  let backup = try? decodeAppData(backupRawData) else { throw error }
            try writeData(rawData, to: dataURL.appendingPathExtension("corrupt"))
            return (backupRawData, backup, true)
        }
    }

    private func preserveLastKnownGood(currentRawData: Data?, recoveredFromBackup: Bool, dataURL: URL, newRawData: Data, backupURL: URL) throws {
        guard let currentRawData else { try writeData(newRawData, to: backupURL); return }
        guard !recoveredFromBackup else { return }
        if cloneFile(from: dataURL, to: backupURL) { return }
        try writeData(currentRawData, to: backupURL)
    }

    private func cloneFile(from sourceURL: URL, to destinationURL: URL) -> Bool {
        let temporaryPath = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp").path
        defer { unlink(temporaryPath) }
        return clonefile(sourceURL.path, temporaryPath, 0) == 0 && rename(temporaryPath, destinationURL.path) == 0
    }

    private func commitIfChanged(
        _ candidate: inout Wblock_Data_AppData,
        current: (rawData: Data?, appData: Wblock_Data_AppData, recoveredFromBackup: Bool),
        dataURL: URL,
        backupURL: URL,
        versionURL: URL
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, didWrite: Bool) {
        if AutoUpdateStateStore.exists(in: dataURL.deletingLastPathComponent()) {
            AutoUpdateStateStore.stripVolatileFields(from: &candidate)
        }
        let rawData = try candidate.serializedData()
        AppDataDecodeCache.shared.remember(rawData, appData: candidate)
        if !current.recoveredFromBackup, current.rawData == rawData {
            return (candidate, rawData, FileStamp.capture(atPath: dataURL.path), false)
        }
        try preserveLastKnownGood(currentRawData: current.rawData, recoveredFromBackup: current.recoveredFromBackup, dataURL: dataURL, newRawData: rawData, backupURL: backupURL)
        try writeData(rawData, to: dataURL)
        try bumpVersion(at: versionURL)
        return (candidate, rawData, FileStamp.capture(atPath: dataURL.path), true)
    }

    func mutateAppDataAtomically<Result: Sendable>(
        at dataURL: URL,
        backupURL: URL,
        versionURL: URL,
        mutate: @Sendable (inout Wblock_Data_AppData) -> Result
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, didWrite: Bool, result: Result) {
        try withExclusiveFileLock(for: dataURL) {
            let current = try readCurrentAppData(from: dataURL, backupURL: backupURL)
            var workingData = current.appData
            let result = mutate(&workingData)
            let committed = try commitIfChanged(&workingData, current: current, dataURL: dataURL, backupURL: backupURL, versionURL: versionURL)
            return (committed.appData, committed.rawData, committed.stamp, committed.didWrite, result)
        }
    }

    func writeAppDataIfChanged(
        appData: Wblock_Data_AppData,
        previousData: Data?,
        explicitlyDeletedFilterIDs: Set<String> = [],
        to dataURL: URL,
        backupURL: URL,
        versionURL: URL
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, didWrite: Bool)? {
        try withExclusiveFileLock(for: dataURL) {
            let current = try readCurrentAppData(from: dataURL, backupURL: backupURL)
            var mergedSnapshot = appData
            if let persistedRawData = current.rawData, let previousData, previousData != persistedRawData {
                let previousSnapshot = try decodeAppData(previousData)
                mergePersistedChanges(in: &mergedSnapshot, comparedTo: previousSnapshot, from: current.appData, explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs)
            }
            return try commitIfChanged(&mergedSnapshot, current: current, dataURL: dataURL, backupURL: backupURL, versionURL: versionURL)
        }
    }

    func recoverCorruptMain(
        dataURL: URL,
        backupURL: URL,
        versionURL: URL,
        fallbackAppData: Wblock_Data_AppData
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, recoveredFromBackup: Bool)? {
        try withExclusiveFileLock(for: dataURL) {
            guard fileExists(at: dataURL) else { return nil }
            let currentStamp = FileStamp.capture(atPath: dataURL.path)
            let currentRawData = try Data(contentsOf: dataURL)
            do {
                let decoded = try AppDataDecodeCache.shared.decode(currentRawData)
                return (decoded.appData, currentRawData, currentStamp, false)
            } catch {
                var replacementData = fallbackAppData
                var replacementRawData: Data?
                var recoveredFromBackup = false
                if fileExists(at: backupURL) {
                    let backupRawData = try Data(contentsOf: backupURL)
                    if let decodedBackup = try? AppDataDecodeCache.shared.decode(backupRawData) {
                        replacementData = decodedBackup.appData
                        replacementRawData = backupRawData
                        recoveredFromBackup = true
                    }
                }
                let finalRawData = try replacementRawData ?? replacementData.serializedData()
                try writeData(currentRawData, to: dataURL.appendingPathExtension("corrupt"))
                if !recoveredFromBackup { try writeData(finalRawData, to: backupURL) }
                try writeData(finalRawData, to: dataURL)
                try bumpVersion(at: versionURL)
                return (replacementData, finalRawData, FileStamp.capture(atPath: dataURL.path), recoveredFromBackup)
            }
        }
    }

    func initializeIfAbsent(
        appData proposed: Wblock_Data_AppData,
        dataURL: URL,
        backupURL: URL,
        versionURL: URL
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, created: Bool) {
        try withExclusiveFileLock(for: dataURL) {
            if fileExists(at: dataURL) {
                let existing = try readAppData(from: dataURL)
                return (existing.appData, existing.rawData, existing.stamp, false)
            }
            if fileExists(at: backupURL) {
                let backupRawData = try Data(contentsOf: backupURL)
                if let decoded = try? AppDataDecodeCache.shared.decode(backupRawData) {
                    try writeData(backupRawData, to: dataURL)
                    try bumpVersion(at: versionURL)
                    return (decoded.appData, backupRawData, FileStamp.capture(atPath: dataURL.path), false)
                }
            }
            let rawData = try proposed.serializedData()
            AppDataDecodeCache.shared.remember(rawData, appData: proposed)
            try writeData(rawData, to: backupURL)
            try writeData(rawData, to: dataURL)
            try bumpVersion(at: versionURL)
            return (proposed, rawData, FileStamp.capture(atPath: dataURL.path), true)
        }
    }

    func resetFiles(dataURL: URL, backupURL: URL, versionURL: URL) throws {
        try withExclusiveFileLock(for: dataURL) {
            for url in [dataURL, backupURL, versionURL, dataURL.appendingPathExtension("corrupt")] where fileExists(at: url) {
                try fileManager.removeItem(at: url)
            }
            try AutoUpdateStateStore.reset(in: dataURL.deletingLastPathComponent())
        }
    }

    func readAutoUpdateState(in directory: URL) -> (state: AutoUpdateStateStore.State, stamp: AutoUpdateStateStore.Stamp)? {
        AutoUpdateStateStore.read(in: directory)
    }

    func mutateAutoUpdateState(
        in directory: URL,
        seed: @Sendable () -> AutoUpdateStateStore.State,
        _ body: @Sendable (inout AutoUpdateStateStore.State) -> Void
    ) throws -> (state: AutoUpdateStateStore.State, stamp: AutoUpdateStateStore.Stamp?, didWrite: Bool) {
        try AutoUpdateStateStore.mutate(in: directory, seed: seed, body)
    }
}

/// Centralized data manager using Protocol Buffers for efficient, type-safe data storage
/// Replaces UserDefaults and SwiftData
public enum AutoUpdateDiagnosticTaskKind: Sendable {
    case appRefresh
    case processing
}

public enum AutoUpdateDiagnosticResult: String, Sendable {
    case registered = "registered"
    case failed = "failed"
    case submitted = "submitted"
    case infoPlistMissing = "info_plist_missing"
    case tooManyPending = "too_many_pending"
    case unavailable = "unavailable"
    case schedulerError = "scheduler_error"
    case submitFailed = "submit_failed"
    case completed = "completed"
    case timedOut = "timed_out"
    case deferred = "deferred"
    case overdue = "overdue"
    case dueSoon = "due_soon"
    case recorded = "recorded"
}

public struct BackgroundTaskDiagnosticsSnapshot: Sendable {
    public let lastScheduleAttemptTime: Int64
    public let lastScheduleResult: String
    public let lastScheduleError: String
    public let lastStartTime: Int64
    public let lastCompletionTime: Int64
    public let lastCompletionResult: String
    public let lastExpirationTime: Int64
}

public struct AutoUpdateDiagnosticsSnapshot: Sendable {
    public let bgAppRefresh: BackgroundTaskDiagnosticsSnapshot
    public let bgProcessing: BackgroundTaskDiagnosticsSnapshot
    public let lastForegroundCatchUpTime: Int64
    public let lastForegroundCatchUpReason: String
}

@MainActor
public class ProtobufDataManager: ObservableObject {
    public var didSaveData: AnyPublisher<Void, Never> { didSaveDataSubject.eraseToAnyPublisher() }
    public var lastRuleCount: Int { Int(appData.ruleCounts.lastRuleCount) }
    public var ruleCountsByCategory: [String: Int32] { appData.ruleCounts.ruleCountsByCategory }
    public var categoriesApproachingLimit: [String] { appData.ruleCounts.categoriesApproachingLimit }
    public var ruleCountsRevision: Int64 { appData.ruleCounts.revision }
    public var disabledSites: [String] { appData.whitelist.disabledSites }
    public var filterDisabledSites: [String] { appData.whitelist.filterDisabledSites }
    public var selectedBlockingLevel: String { appData.settings.selectedBlockingLevel }

    @MainActor @discardableResult
    public func setHasCompletedOnboarding(_ value: Bool) async -> Bool {
        guard await saveDataImmediately() else { return false }
        return await updateDataImmediately { $0.settings.hasCompletedOnboarding_p = value }
    }

    public var hasCompletedOnboarding: Bool { appData.settings.hasCompletedOnboarding_p }
    public var hasEnabledContentBlockers: Bool { appData.settings.hasEnabledContentBlockers_p }
    public var hasEnabledPlatformExtension: Bool { appData.settings.hasEnabledPlatformExtension_p }
    public var hasSetAllWebsitesPermission: Bool { appData.settings.hasSetAllWebsitesPermission_p }
    public var isForeignFiltersExpanded: Bool { appData.settings.isForeignFiltersExpanded }
    public var isBadgeCounterEnabled: Bool { appData.settings.isBadgeCounterEnabled }
    public var isBlockedRequestCountEnabled: Bool { appData.settings.blockedRequestCountEnabled }
    public var autoUpdateEnabled: Bool { appData.autoUpdate.enabled }
    public var autoUpdateFiltersDisabled: Bool { appData.autoUpdate.filtersDisabled }
    public var autoUpdateUserScriptsDisabled: Bool { appData.autoUpdate.userScriptsDisabled }
    public var autoUpdateFiltersEnabled: Bool { appData.autoUpdate.enabled && !appData.autoUpdate.filtersDisabled }
    public var autoUpdateUserScriptsEnabled: Bool { appData.autoUpdate.enabled && !appData.autoUpdate.userScriptsDisabled }
    public var autoUpdateIntervalHours: Double { BackgroundUpdateSchedule.intervalHours(appData.autoUpdate.intervalHours) }
    public var hasOptedInAutoUpdateFilters: Bool { appData.filterLists.contains(where: Self.isOptedInAutoUpdateFilter) }
    public var hasOptedInAutoUpdateUserScripts: Bool { appData.userScripts.contains(where: Self.isOptedInAutoUpdateUserScript) }
    public var hasEffectiveFilterAutoUpdate: Bool { autoUpdateFiltersEnabled || hasOptedInAutoUpdateFilters }
    public var hasEffectiveUserScriptAutoUpdate: Bool { autoUpdateUserScriptsEnabled || hasOptedInAutoUpdateUserScripts }
    public var isAutoUpdateScheduleActive: Bool { hasEffectiveFilterAutoUpdate || hasEffectiveUserScriptAutoUpdate }

    public var activePerItemAutoUpdateOptInCount: Int {
        (autoUpdateFiltersEnabled ? 0 : appData.filterLists.filter(Self.isOptedInAutoUpdateFilter).count)
            + (autoUpdateUserScriptsEnabled ? 0 : appData.userScripts.filter(Self.isOptedInAutoUpdateUserScript).count)
    }

    private static func isHTTPURL(_ raw: String) -> Bool {
        guard let scheme = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func isOptedInAutoUpdateFilter(_ filter: Wblock_Data_FilterListData) -> Bool {
        filter.isSelected && filter.autoUpdateOptIn && (!filter.hasUpdatesAutomatically || filter.updatesAutomatically) && isHTTPURL(filter.url)
    }

    private static func isOptedInAutoUpdateUserScript(_ script: Wblock_Data_UserScriptData) -> Bool {
        guard script.isEnabled, !script.isLocal, script.autoUpdateOptIn,
              !script.hasUpdatesAutomatically || script.updatesAutomatically,
              script.updateURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "none" else { return false }
        return isHTTPURL(script.downloadURL) || isHTTPURL(script.url)
    }

    public var backgroundAgentDisabled: Bool { appData.autoUpdate.backgroundAgentDisabled }
    public var autoUpdateLastCheckTime: Int64 { autoUpdateState.lastCheckTime }
    public var autoUpdateLastSuccessfulTime: Int64 { autoUpdateState.lastSuccessfulTime }
    public var autoUpdateNextEligibleTime: Int64 { autoUpdateState.nextEligibleTime }
    public var autoUpdateForceNext: Bool { autoUpdateState.forceNext }
    public var autoUpdateIsRunning: Bool { autoUpdateState.isRunning }
    public var autoUpdateRunningSinceTimestamp: Int64 { autoUpdateState.runningSinceTimestamp }
    public var filterLastModified: [String: String] { autoUpdateState.filterLastModified }

    public private(set) lazy var isForeignFiltersExpandedChanges = appDataChanges(\.settings.isForeignFiltersExpanded)
    public private(set) lazy var filterLastModifiedChanges: AnyPublisher<[String: String], Never> =
        $autoUpdateState.map(\.filterLastModified).removeDuplicates().eraseToAnyPublisher()

    private func appDataChanges<Value: Equatable>(_ keyPath: KeyPath<Wblock_Data_AppData, Value>) -> AnyPublisher<Value, Never> {
        $appData.map(keyPath).removeDuplicates().eraseToAnyPublisher()
    }

    @MainActor public func setSelectedBlockingLevel(_ value: String) async { await updateData { $0.settings.selectedBlockingLevel = value } }
    @MainActor public func setHasEnabledContentBlockers(_ value: Bool) async { await updateData { $0.settings.hasEnabledContentBlockers_p = value } }
    @MainActor public func setHasEnabledPlatformExtension(_ value: Bool) async { await updateData { $0.settings.hasEnabledPlatformExtension_p = value } }
    @MainActor public func setHasSetAllWebsitesPermission(_ value: Bool) async { await updateData { $0.settings.hasSetAllWebsitesPermission_p = value } }
    @MainActor public func setIsForeignFiltersExpanded(_ value: Bool) async { await updateData { $0.settings.isForeignFiltersExpanded = value } }
    @MainActor public func setIsBadgeCounterEnabled(_ value: Bool) async { await updateData { $0.settings.isBadgeCounterEnabled = value } }
    @MainActor @discardableResult public func setBlockedRequestCountEnabled(_ enabled: Bool) async -> Bool { await updateDataImmediately { $0.settings.blockedRequestCountEnabled = enabled } }
    @MainActor public func setAutoUpdateEnabled(_ value: Bool) async {
        await updateData { data in
            data.autoUpdate.enabled = value
            if value && data.autoUpdate.filtersDisabled && data.autoUpdate.userScriptsDisabled {
                data.autoUpdate.filtersDisabled = false
                data.autoUpdate.userScriptsDisabled = false
            }
        }
    }
    @MainActor public func setAutoUpdateFiltersDisabled(_ value: Bool) async { await updateData { $0.autoUpdate.filtersDisabled = value } }
    @MainActor public func setAutoUpdateUserScriptsDisabled(_ value: Bool) async { await updateData { $0.autoUpdate.userScriptsDisabled = value } }
    @MainActor public func setAutoUpdateCategories(filtersEnabled: Bool, userScriptsEnabled: Bool) async {
        await updateData { data in
            data.autoUpdate.filtersDisabled = !filtersEnabled
            data.autoUpdate.userScriptsDisabled = !userScriptsEnabled
            data.autoUpdate.enabled = filtersEnabled || userScriptsEnabled
        }
    }
    @MainActor public func setAutoUpdateIntervalHours(_ value: Double) async {
        let hours = BackgroundUpdateSchedule.intervalHours(value)
        await updateData { $0.autoUpdate.intervalHours = hours }
    }
    @MainActor public func setBackgroundAgentDisabled(_ value: Bool) async { await updateData { $0.autoUpdate.backgroundAgentDisabled = value } }
    @MainActor func recordAutoUpdateAttempt(at timestamp: Int64, staging: Bool, consumeForce: Bool = false) async {
        await updateAutoUpdateState { state in
            if state.nextEligibleTime <= 0 { state.nextEligibleTime = timestamp }
            state.lastCheckTime = timestamp
            if !staging {
                state.isRunning = true
                state.runningSinceTimestamp = timestamp
                if consumeForce { state.forceNext = false }
            }
        }
    }
    @MainActor public func setAutoUpdateLastSuccessfulTime(_ value: Int64) async { await updateAutoUpdateState { $0.lastSuccessfulTime = value } }
    @MainActor public func setAutoUpdateNextEligibleTime(_ value: Int64) async { await updateAutoUpdateState { $0.nextEligibleTime = value } }
    @MainActor public func setAutoUpdateForceNext(_ value: Bool) async { await updateAutoUpdateState { $0.forceNext = value } }
    @MainActor public func setAutoUpdateIsRunning(_ value: Bool) async {
        let nowTimestamp = Self.currentUnixTimestamp()
        await updateAutoUpdateState { $0.isRunning = value; $0.runningSinceTimestamp = value ? nowTimestamp : 0 }
    }

    public func getFilterEtag(_ uuid: String) -> String? { autoUpdateState.filterEtags[uuid] }
    public func getFilterLastModified(_ uuid: String) -> String? { autoUpdateState.filterLastModified[uuid] }
    public func getFilterLastChecked(_ uuid: String) -> Int64? { autoUpdateState.filterLastChecked[uuid].flatMap { $0 > 0 ? $0 : nil } }
    public func getScriptLastChecked(_ uuid: String) -> Int64? { autoUpdateState.scriptLastChecked[uuid].flatMap { $0 > 0 ? $0 : nil } }

    @MainActor public func setFilterValidators(_ uuid: String, etag: String?, lastModified: String?) async {
        await recordFilterCheckProgress(validators: [uuid: (etag, lastModified)], checkedTimes: [:])
    }
    @MainActor public func setFilterValidators(_ updates: [String: (etag: String?, lastModified: String?)]) async {
        await recordFilterCheckProgress(validators: updates, checkedTimes: [:])
    }
    @MainActor public func setFilterLastChecked(_ times: [String: Int64]) async {
        await recordFilterCheckProgress(validators: [:], checkedTimes: times)
    }
    @MainActor public func setScriptLastChecked(_ times: [String: Int64]) async {
        guard !times.isEmpty else { return }
        await updateAutoUpdateState { state in for (uuid, time) in times { state.scriptLastChecked[uuid] = time } }
    }
    @MainActor func removeScriptLastChecked(ids: Set<String>) async {
        guard !ids.isEmpty else { return }
        await updateAutoUpdateState { state in for id in ids { state.scriptLastChecked.removeValue(forKey: id) } }
    }

    /// Batch-updates validators and last-checked timestamps with one persisted write.
    @MainActor
    public func recordFilterCheckProgress(
        validators: [String: (etag: String?, lastModified: String?)],
        checkedTimes: [String: Int64]
    ) async {
        guard !validators.isEmpty || !checkedTimes.isEmpty else { return }
        await updateAutoUpdateState { state in
            for (uuid, update) in validators {
                state.filterEtags[uuid] = update.etag
                state.filterLastModified[uuid] = update.lastModified
            }
            for (uuid, time) in checkedTimes { state.filterLastChecked[uuid] = time }
        }
    }

    public var autoUpdateDiagnostics: AutoUpdateDiagnosticsSnapshot {
        AutoUpdateDiagnosticsSnapshot(
            bgAppRefresh: backgroundTaskDiagnosticsSnapshot(from: autoUpdateState.bgAppRefresh),
            bgProcessing: backgroundTaskDiagnosticsSnapshot(from: autoUpdateState.bgProcessing),
            lastForegroundCatchUpTime: autoUpdateState.lastForegroundCatchUpTime,
            lastForegroundCatchUpReason: autoUpdateState.lastForegroundCatchUpReason
        )
    }

    @MainActor public func recordAutoUpdateTaskScheduleAttempt(_ kind: AutoUpdateDiagnosticTaskKind, result: AutoUpdateDiagnosticResult, error: String? = nil) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) {
            $0.lastScheduleAttemptTime = timestamp; $0.lastScheduleResult = result.rawValue; $0.lastScheduleError = error ?? ""
        }
    }
    @MainActor public func recordAutoUpdateTaskStart(_ kind: AutoUpdateDiagnosticTaskKind) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) { $0.lastStartTime = timestamp }
    }
    @MainActor public func recordAutoUpdateTaskCompletion(_ kind: AutoUpdateDiagnosticTaskKind, result: AutoUpdateDiagnosticResult) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) { $0.lastCompletionTime = timestamp; $0.lastCompletionResult = result.rawValue }
    }
    @MainActor public func recordAutoUpdateForegroundCatchUp(reason: AutoUpdateDiagnosticResult) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateAutoUpdateState { $0.lastForegroundCatchUpTime = timestamp; $0.lastForegroundCatchUpReason = reason.rawValue }
    }

    private static func currentUnixTimestamp() -> Int64 { Int64(Date().timeIntervalSince1970) }

    private func backgroundTaskDiagnosticsSnapshot(from d: Wblock_Data_BackgroundTaskDiagnostics) -> BackgroundTaskDiagnosticsSnapshot {
        BackgroundTaskDiagnosticsSnapshot(
            lastScheduleAttemptTime: d.lastScheduleAttemptTime, lastScheduleResult: d.lastScheduleResult,
            lastScheduleError: d.lastScheduleError, lastStartTime: d.lastStartTime,
            lastCompletionTime: d.lastCompletionTime, lastCompletionResult: d.lastCompletionResult,
            lastExpirationTime: d.lastExpirationTime
        )
    }

    @MainActor
    private func updateBackgroundTaskDiagnostics(
        _ kind: AutoUpdateDiagnosticTaskKind,
        mutate: @escaping @Sendable (inout Wblock_Data_BackgroundTaskDiagnostics) -> Void
    ) async {
        await updateAutoUpdateState { state in
            switch kind {
            case .appRefresh: mutate(&state.bgAppRefresh)
            case .processing: mutate(&state.bgProcessing)
            }
        }
    }

    @MainActor
    private func updateAutoUpdateState(
        _ body: @escaping @Sendable (inout Wblock_Data_AutoUpdateMetadata) -> Void
    ) async {
        await waitUntilLoaded()
        let generation = storageGeneration
        let directory = resolvedDataDirectoryURL
        let seedSnapshot = appData.autoUpdate
        do {
            let outcome = try await diskStore.mutateAutoUpdateState(
                in: directory,
                seed: { seedSnapshot },
                body
            )
            guard storageGeneration == generation else { return }
            setAutoUpdateStateIfChanged(outcome.state)
            lastLoadedAutoUpdateStamp = outcome.stamp
        } catch {
            guard storageGeneration == generation else { return }
            // Keep in-memory state responsive even if the sidecar lock fails transiently.
            var fallback = autoUpdateState
            body(&fallback)
            setAutoUpdateStateIfChanged(AutoUpdateStateStore.volatileCopy(from: fallback))
            logger.error("⚠️ Failed to persist auto-update sidecar: \(error.localizedDescription)")
        }
    }

    @MainActor
    private func refreshAutoUpdateStateFromDiskIfNeeded(forceRead: Bool = false) async {
        let currentStamp = AutoUpdateStateStore.stamp(atPath: autoUpdateFilePath)
        if !forceRead, currentStamp == lastLoadedAutoUpdateStamp {
            return
        }
        if let loaded = await diskStore.readAutoUpdateState(in: resolvedDataDirectoryURL) {
            setAutoUpdateStateIfChanged(loaded.state)
            lastLoadedAutoUpdateStamp = loaded.stamp
        } else {
            setAutoUpdateStateIfChanged(AutoUpdateStateStore.volatileCopy(from: appData.autoUpdate))
            lastLoadedAutoUpdateStamp = nil
        }
    }

    // MARK: - Zapper Rules

    nonisolated static func normalizedZapperHost(_ host: String) -> String {
        DisabledSitesNormalizer.normalizedDomain(host) ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func getZapperDomains() -> [String] {
        appData.extensionData.zapperRulesByHost.filter { !$0.value.selectors.isEmpty || $0.value.disabled }.map(\.key).sorted()
    }

    public func getZapperRules(forHost host: String) -> [String] {
        guard let ruleList = appData.extensionData.zapperRulesByHost[Self.normalizedZapperHost(host)] else { return [] }
        return ruleList.selectors.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public func getInheritedZapperRules(forHost host: String) -> [String] {
        let host = Self.normalizedZapperHost(host)
        let selectors = appData.extensionData.zapperRulesByHost
            .filter { $0.key != host && !$0.value.disabled && ZapperContentBlockerRuleGenerator.applies(storedHost: $0.key, toHost: host) }
            .values.flatMap(\.selectors)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(Set(selectors)).sorted()
    }

    @MainActor public func setZapperRules(forHost host: String, rules: [String]) async {
        await applyZapperRulesBatch(rulesByHost: [host: rules])
    }

    @MainActor
    public func applyZapperRulesBatch(hostsToDelete: [String] = [], rulesByHost: [String: [String]], disabledByHost: [String: Bool]? = nil) async {
        let normalizedHostsToDelete = Array(Set(hostsToDelete.map(Self.normalizedZapperHost)))
        var filteredRules: [String: [String]] = [:]
        for rawHost in rulesByHost.keys.sorted() {
            let host = Self.normalizedZapperHost(rawHost)
            let cleaned = (rulesByHost[rawHost] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if var existing = filteredRules[host] {
                var seen = Set(existing)
                for rule in cleaned where seen.insert(rule).inserted { existing.append(rule) }
                filteredRules[host] = existing
            } else {
                filteredRules[host] = cleaned
            }
        }
        let normalizedDisabledByHost: [String: Bool]? = disabledByHost.map { map in
            var result: [String: Bool] = [:]
            for rawHost in map.keys.sorted() {
                let host = Self.normalizedZapperHost(rawHost)
                result[host] = (result[host] ?? false) || (map[rawHost] ?? false)
            }
            return result
        }
        await updateDataImmediately { data in
            var changed = false
            for host in normalizedHostsToDelete {
                guard var ruleList = data.extensionData.zapperRulesByHost[host] else { continue }
                ruleList.pendingDeletions.append(contentsOf: ruleList.selectors)
                ruleList.selectors.removeAll()
                Self.storeZapperRuleList(ruleList, forHost: host, in: &data)
                changed = true
            }
            for (host, filtered) in filteredRules {
                let existing = data.extensionData.zapperRulesByHost[host]
                if filtered.isEmpty {
                    guard existing != nil else { continue }
                    var empty = Wblock_Data_ZapperRuleList()
                    empty.disabled = existing?.disabled ?? false
                    Self.storeZapperRuleList(empty, forHost: host, in: &data)
                } else {
                    if let existing, existing.selectors == filtered, existing.pendingDeletions.isEmpty { continue }
                    var ruleList = Wblock_Data_ZapperRuleList()
                    ruleList.selectors = filtered
                    ruleList.disabled = existing?.disabled ?? false
                    data.extensionData.zapperRulesByHost[host] = ruleList
                }
                changed = true
            }
            if let normalizedDisabledByHost {
                for (host, disabled) in normalizedDisabledByHost {
                    var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
                    guard ruleList.disabled != disabled else { continue }
                    ruleList.disabled = disabled
                    Self.storeZapperRuleList(ruleList, forHost: host, in: &data)
                    changed = true
                }
            }
            if changed { data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970) }
        }
    }

    @MainActor
    public func replaceZapperRule(_ original: String, with replacement: String, forHost host: String) async -> Bool {
        let host = Self.normalizedZapperHost(host)
        let replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty, replacement != original else { return false }
        let outcome = ZapperReplacementOutcome()
        let saved = await updateDataImmediately { data in
            guard var rules = data.extensionData.zapperRulesByHost[host],
                  let index = rules.selectors.firstIndex(of: original),
                  !rules.selectors.contains(replacement) else { return }
            outcome.markReplaced()
            rules.selectors[index] = replacement
            rules.pendingDeletions.removeAll { $0 == replacement }
            if !rules.pendingDeletions.contains(original) { rules.pendingDeletions.append(original) }
            data.extensionData.zapperRulesByHost[host] = rules
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
        let rules = getZapperRules(forHost: host)
        return saved && outcome.wasReplaced && rules.contains(replacement) && !rules.contains(original)
    }

    @MainActor
    public func synchronizeZapperRules(forHost host: String, rules incoming: [String]) async -> [String]? {
        let host = Self.normalizedZapperHost(host)
        let maxLength = ZapperContentBlockerRuleGenerator.maxSelectorLength
        let maxCount = ZapperContentBlockerRuleGenerator.maxSelectorsPerHost
        let incoming = incoming.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.unicodeScalars.count <= maxLength }
        let saved = await updateDataImmediately { data in
            var rules = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            let deleted = Set(rules.pendingDeletions)
            var seen = Set<String>()
            let candidates = deleted.isEmpty ? incoming : rules.selectors + incoming
            rules.selectors = Array(candidates.filter { !deleted.contains($0) && seen.insert($0).inserted }.prefix(maxCount))
            rules.pendingDeletions.removeAll()
            Self.storeZapperRuleList(rules, forHost: host, in: &data)
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
        return saved ? getZapperRules(forHost: host) : nil
    }

    @MainActor
    public func applyZapperRuleDelta(forHost host: String, added: [String], removed: [String]) async -> [String]? {
        let host = Self.normalizedZapperHost(host)
        let maxLength = ZapperContentBlockerRuleGenerator.maxSelectorLength
        let maxCount = ZapperContentBlockerRuleGenerator.maxSelectorsPerHost
        let added = added.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && $0.unicodeScalars.count <= maxLength }
        let removed = removed.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let saved = await updateDataImmediately { data in
            var rules = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            let original = rules
            // Set lookups keep the merge O(N) while holding the store's exclusive disk lock.
            let removedSet = Set(removed)
            rules.selectors.removeAll { removedSet.contains($0) }
            var pending = Set(rules.pendingDeletions)
            for selector in removed where selector.unicodeScalars.count <= maxLength && pending.insert(selector).inserted {
                rules.pendingDeletions.append(selector)
            }
            let addedSet = Set(added)
            rules.pendingDeletions.removeAll { addedSet.contains($0) }
            var stored = Set(rules.selectors)
            for selector in added where rules.selectors.count < maxCount && stored.insert(selector).inserted {
                rules.selectors.append(selector)
            }
            if rules.pendingDeletions.count > maxCount { rules.pendingDeletions = Array(rules.pendingDeletions.suffix(maxCount)) }
            guard rules != original else { return }
            Self.storeZapperRuleList(rules, forHost: host, in: &data)
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
        return saved ? getZapperRules(forHost: host) : nil
    }

    @MainActor public func deleteZapperRule(_ selector: String, forHost host: String) async {
        let host = Self.normalizedZapperHost(host)
        await updateDataImmediately { data in
            guard var rules = data.extensionData.zapperRulesByHost[host], rules.selectors.contains(selector) else { return }
            rules.selectors.removeAll { $0 == selector }
            if !rules.pendingDeletions.contains(selector) { rules.pendingDeletions.append(selector) }
            Self.storeZapperRuleList(rules, forHost: host, in: &data)
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    @MainActor public func deleteAllZapperRules(forHost host: String) async {
        let host = Self.normalizedZapperHost(host)
        await updateDataImmediately { data in
            var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            guard !ruleList.selectors.isEmpty else { return }
            ruleList.pendingDeletions = Array(Set(ruleList.pendingDeletions + ruleList.selectors)).sorted()
            ruleList.selectors.removeAll()
            Self.storeZapperRuleList(ruleList, forHost: host, in: &data)
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    public func isZapperDisabled(forHost host: String) -> Bool {
        appData.extensionData.zapperRulesByHost[Self.normalizedZapperHost(host)]?.disabled ?? false
    }

    public func getDisabledZapperDomains() -> [String] {
        appData.extensionData.zapperRulesByHost.filter(\.value.disabled).map(\.key).sorted()
    }

    @MainActor public func setZapperRulesDisabled(_ disabled: Bool, forHost host: String) async {
        await updateDataImmediately { Self.setZapperRulesDisabled(disabled, forHost: host, in: &$0) }
    }

    nonisolated static func setZapperRulesDisabled(_ disabled: Bool, forHost host: String, in data: inout Wblock_Data_AppData) {
        let host = Self.normalizedZapperHost(host)
        var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
        guard ruleList.disabled != disabled else { return }
        ruleList.disabled = disabled
        storeZapperRuleList(ruleList, forHost: host, in: &data)
        data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
    }

    nonisolated static func storeZapperRuleList(_ ruleList: Wblock_Data_ZapperRuleList, forHost host: String, in data: inout Wblock_Data_AppData) {
        if ruleList.selectors.isEmpty && ruleList.pendingDeletions.isEmpty && !ruleList.disabled {
            data.extensionData.zapperRulesByHost.removeValue(forKey: host)
        } else {
            data.extensionData.zapperRulesByHost[host] = ruleList
        }
    }

    public func getActiveZapperRulesByHost() -> [String: [String]] {
        appData.extensionData.zapperRulesByHost.compactMapValues { ruleList in
            guard !ruleList.disabled else { return nil }
            let selectors = ruleList.selectors.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return selectors.isEmpty ? nil : selectors
        }
    }

    public func getUserScriptAllowedHosts() -> [String: [String]] { appData.userScriptAllowedHosts.mapValues(\.hosts) }

    public func userScriptSiteAccess(forScriptID id: String) -> UserScriptSiteAccess {
        let list = appData.userScriptAllowedHosts[id]
        return UserScriptSiteAccess(onlySelectedSites: list != nil, hosts: list?.hosts ?? [])
    }

    nonisolated private static func hostList(_ hosts: [String]?) -> Wblock_Data_HostList? {
        hosts.map {
            var list = Wblock_Data_HostList()
            list.hosts = DisabledSitesNormalizer.normalizedDomains(from: $0).sorted()
            return list
        }
    }

    @MainActor
    private func updateUserScriptSites(_ mutation: @escaping @Sendable (inout Wblock_Data_AppData) -> Void) async -> Bool {
        let saved = await updateDataImmediately(with: mutation)
        if saved { UserScriptManager.invalidateDocumentStartExecutionCache() }
        return saved
    }

    @MainActor @discardableResult
    public func setUserScriptSiteAccess(_ access: UserScriptSiteAccess, forScriptID id: String) async -> Bool {
        await updateUserScriptSites { data in
            guard data.userScripts.contains(where: { $0.id == id }) else { return }
            data.userScriptAllowedHosts[id] = Self.hostList(access.onlySelectedSites ? access.hosts : nil)
        }
    }

    @MainActor @discardableResult
    public func applyCloudUserScriptSiteAccess(desired: [String: UserScriptSiteAccess], baseline: [String: [String]]) async -> Bool {
        guard !desired.isEmpty else { return true }
        return await updateUserScriptSites { data in
            let survivingIDs = Set(data.userScripts.map(\.id))
            for (id, access) in desired where survivingIDs.contains(id) && data.userScriptAllowedHosts[id]?.hosts == baseline[id] {
                data.userScriptAllowedHosts[id] = Self.hostList(access.onlySelectedSites ? access.hosts : nil)
            }
        }
    }

    public func getUserScriptDisabledHosts() -> [String: [String]] { appData.userScriptDisabledHosts.mapValues(\.hosts) }
    public func getUserScriptDisabledHosts(forScriptID id: String) -> [String] { appData.userScriptDisabledHosts[id]?.hosts ?? [] }

    @MainActor @discardableResult
    public func setUserScriptDisabledHosts(_ hosts: [String], forScriptID id: String) async -> Bool {
        await updateUserScriptSites { $0.userScriptDisabledHosts[id] = Self.hostList(hosts.isEmpty ? nil : hosts) }
    }

    @MainActor public func setAllUserScriptDisabledHosts(_ map: [String: [String]]) async {
        let desired = map.filter { !$0.value.isEmpty }
        guard getUserScriptDisabledHosts() != desired else { return }
        _ = await updateUserScriptSites { $0.userScriptDisabledHosts = desired.compactMapValues(Self.hostList) }
    }

    @MainActor @discardableResult
    public func applyCloudUserScriptDisabledHosts(desired: [String: [String]], baseline: [String: [String]]) async -> Bool {
        guard !desired.isEmpty else { return true }
        return await updateUserScriptSites { data in
            let survivingIDs = Set(data.userScripts.map(\.id))
            for (id, desiredHosts) in desired where survivingIDs.contains(id) && (data.userScriptDisabledHosts[id]?.hosts ?? []) == (baseline[id] ?? []) {
                data.userScriptDisabledHosts[id] = Self.hostList(desiredHosts.isEmpty ? nil : desiredHosts)
            }
        }
    }

    // MARK: - Singleton
    public static let shared = ProtobufDataManager()
    
    // MARK: - Published Properties
    @Published var appData = Wblock_Data_AppData() {
        didSet {
            if appData != oldValue {
                appDataRevision &+= 1
                if appData.userScripts != oldValue.userScripts {
                    userScriptsRevision &+= 1
                }
            }
            seenUserScriptIDs.formUnion(appData.userScripts.map(\.id))
        }
    }
    @Published private(set) var autoUpdateState = Wblock_Data_AutoUpdateMetadata()
    private(set) var appDataRevision: UInt64 = 0
    private(set) var userScriptsRevision: UInt64 = 0
    /// All userscript IDs ever observed in `appData` in this process; one absent on disk was deleted elsewhere.
    private(set) var seenUserScriptIDs = Set<String>()

    private func setAppDataIfChanged(_ newValue: Wblock_Data_AppData) {
        guard newValue != appData else { return }
        appData = newValue
    }

    private func setAutoUpdateStateIfChanged(_ newValue: Wblock_Data_AutoUpdateMetadata) {
        guard newValue != autoUpdateState else { return }
        autoUpdateState = newValue
    }

    @Published public private(set) var isLoading = true
    @Published public private(set) var lastError: Error?
    /// True when initial load failed and fell back to freshly generated defaults
    /// (not a backup copy). Callers must not delete user files or burn one-time
    /// upgrade flags when the store had to fall back to defaults.
    public private(set) var didRecoverToDefaultData = false

    private let didSaveDataSubject = PassthroughSubject<Void, Never>()
    
    // MARK: - Private Properties
    private let logger = Logger(subsystem: "com.skula.wBlock", category: "ProtobufDataManager")
    private let fileManager = FileManager.default
    private let diskStore = ProtobufDiskStore()
    private let resolvedDataDirectoryURL: URL
    private let dataFileURL: URL
    private let backupFileURL: URL
    private let dataVersionFileURL: URL
    private let dataFilePath: String
    private let autoUpdateFilePath: String
    private let dataFileName = "wblock_data.pb"
    private let backupFileName = "wblock_data_backup.pb"
    private let dataVersionFileName = "wblock_data.version"
    private var lastLoadedFileStamp: FileStamp?
    private var lastLoadedAutoUpdateStamp: AutoUpdateStateStore.Stamp?
    private var initialLoadTask: Task<Void, Never>?
    /// Incremented before reset starts. Every asynchronous writer validates this token both
    /// before disk I/O and before publishing its result.
    private var storageGeneration: UInt64 = 0

    /// Returns the most recent app data snapshot from disk if available; otherwise, returns the in-memory value.
    /// This helps avoid clobbering concurrent writes from other processes that share the app group file.
    private func latestAppDataSnapshot(forceReadFromDisk: Bool = false) async -> Wblock_Data_AppData {
        await refreshAutoUpdateStateFromDiskIfNeeded(forceRead: forceReadFromDisk)
        let currentStamp = FileStamp.capture(atPath: dataFilePath)

        // If nothing changed on disk, avoid redundant decode work.
        if !forceReadFromDisk,
            let currentStamp,
            currentStamp == lastLoadedFileStamp
        {
            return appData
        }

        // Try to read the persisted file first to incorporate recent writes from extensions or helper processes.
        if currentStamp != nil,
           let loaded = try? await diskStore.readAppData(from: dataFileURL) {
            var snapshot = loaded.appData
            // Edits still waiting on the save debounce sit on top of the disk copy;
            // returning the disk copy alone reverted them (a just-expanded Regional
            // section closed itself after another process wrote).
            if let previousData = lastSavedData,
               let previous = try? decodeAppData(previousData),
               previous != appData {
                snapshot = appData
                mergePersistedChanges(in: &snapshot, comparedTo: previous, from: loaded.appData)
            }
            lastLoadedFileStamp = loaded.stamp ?? currentStamp
            lastSavedData = loaded.rawData
            return snapshot
        }

        // Fallback to current in-memory state if file is missing or unreadable.
        return appData
    }

    /// Reloads protobuf data from disk only if the underlying file has changed.
    /// Returns `true` when in-memory state was refreshed.
    @discardableResult
    public func refreshFromDiskIfModified(forceRead: Bool = false) async -> Bool {
        await refreshAutoUpdateStateFromDiskIfNeeded(forceRead: forceRead)
        guard let currentStamp = FileStamp.capture(atPath: dataFilePath) else {
            return false
        }
        if !forceRead,
            let lastLoaded = lastLoadedFileStamp,
            lastLoaded == currentStamp
        {
            return false
        }

        do {
            let loaded = try await diskStore.readAppData(from: dataFileURL)
            let didChange = lastSavedData != loaded.rawData
            if didChange {
                if let previousData = lastSavedData,
                   let previous = try? decodeAppData(previousData) {
                    // Keep unsaved app edits while importing extension writes.
                    var merged = appData
                    mergePersistedChanges(in: &merged, comparedTo: previous, from: loaded.appData)
                    setAppDataIfChanged(merged)
                } else {
                    setAppDataIfChanged(loaded.appData)
                }
            }
            lastSavedData = loaded.rawData
            lastLoadedFileStamp = loaded.stamp ?? currentStamp
            lastError = nil
            if didChange {
                // Saves made by Safari extensions must reach the app's cloud
                // observer just like in-process saves (#684).
                didSaveDataSubject.send()
            }
            return didChange
        } catch {
            lastError = error
            logger.error("❌ Failed to refresh protobuf data from disk: \(error.localizedDescription)")
            return false
        }
    }
    
    // MARK: - Initialization
    init(
        dataDirectoryOverride: URL? = nil,
        startInitialLoad: Bool = true
    ) {
        let directory = Self.resolveDataDirectoryURL(override: dataDirectoryOverride, fileManager: fileManager)
        self.resolvedDataDirectoryURL = directory
        let dataURL = directory.appendingPathComponent(dataFileName)
        self.dataFileURL = dataURL
        self.backupFileURL = directory.appendingPathComponent(backupFileName)
        self.dataVersionFileURL = directory.appendingPathComponent(dataVersionFileName)
        self.dataFilePath = dataURL.path
        self.autoUpdateFilePath = AutoUpdateStateStore.fileURL(in: directory).path
        logger.info("🔧 ProtobufDataManager initializing...")
        setupDataDirectory()
        guard startInitialLoad else { return }
        var task: Task<Void, Never>?
        task = Task { @MainActor [weak self] in
            defer {
                if let self, let task, self.initialLoadTask == task {
                    self.initialLoadTask = nil
                }
            }
            await self?.loadData()
        }
        initialLoadTask = task
    }

    #if DEBUG
    public static func makeIsolatedForTesting(dataDirectoryURL: URL) -> ProtobufDataManager {
        ProtobufDataManager(dataDirectoryOverride: dataDirectoryURL, startInitialLoad: false)
    }
    #endif

    public func waitUntilLoaded() async {
        if let task = initialLoadTask { await task.value; return }
        while isLoading { await Task.yield() }
    }

    @MainActor
    private func updateData(with block: (inout Wblock_Data_AppData) -> Void) async {
        var updatedData = await latestAppDataSnapshot()
        block(&updatedData)
        setAppDataIfChanged(updatedData)
        saveData()
    }

    @MainActor @discardableResult
    func updateDataImmediately(
        userScriptsAreAuthoritative: Bool = false,
        explicitlyDeletedFilterIDs: Set<String> = [],
        with block: @escaping @Sendable (inout Wblock_Data_AppData) -> Void
    ) async -> Bool {
        cancelPendingSave()
        let writeGeneration = storageGeneration
        let pendingSnapshot = appData
        let pendingBaseline = lastSavedData

        do {
            guard writeGeneration == storageGeneration else { return false }
            let mutation = try await diskStore.mutateAppDataAtomically(at: dataFileURL, backupURL: backupFileURL, versionURL: dataVersionFileURL, mutate: block)
            guard writeGeneration == storageGeneration else { return false }
            var finalAppData = mutation.appData, finalRawData = mutation.rawData, finalStamp = mutation.stamp, didWrite = mutation.didWrite

            if let pendingBaseline, let previousSnapshot = try? decodeAppData(pendingBaseline), previousSnapshot != pendingSnapshot {
                var rebased = pendingSnapshot
                mergePersistedChanges(in: &rebased, comparedTo: previousSnapshot, from: mutation.appData, explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs)
                if userScriptsAreAuthoritative {
                    rebased.userScripts = mutation.appData.userScripts
                    let survivingIDs = Set(rebased.userScripts.map(\.id))
                    rebased.userScriptDisabledHosts = rebased.userScriptDisabledHosts.filter { survivingIDs.contains($0.key) }
                    rebased.userScriptAllowedHosts = rebased.userScriptAllowedHosts.filter { survivingIDs.contains($0.key) }
                }
                if let result = try await diskStore.writeAppDataIfChanged(
                    appData: rebased, previousData: mutation.rawData, explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs,
                    to: dataFileURL, backupURL: backupFileURL, versionURL: dataVersionFileURL
                ) {
                    finalAppData = result.appData; finalRawData = result.rawData; finalStamp = result.stamp; didWrite = didWrite || result.didWrite
                }
            }

            guard writeGeneration == storageGeneration else { return false }
            // Debounced edits made while the write was in flight are still waiting to be
            // saved. Replacing `appData` outright dropped them (#1259).
            if appData != pendingSnapshot, let lastSavedData,
               let saved = try? decodeAppData(lastSavedData), saved != appData {
                var merged = appData
                mergePersistedChanges(in: &merged, comparedTo: saved, from: finalAppData, explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs)
                if userScriptsAreAuthoritative {
                    merged.userScripts = finalAppData.userScripts
                    merged.userScriptDisabledHosts = finalAppData.userScriptDisabledHosts
                    merged.userScriptAllowedHosts = finalAppData.userScriptAllowedHosts
                }
                finalAppData = merged
            }
            setAppDataIfChanged(finalAppData)
            lastSavedData = finalRawData
            lastLoadedFileStamp = finalStamp
            lastError = nil
            if didWrite { didSaveDataSubject.send() }
            return true
        } catch {
            logger.error("Failed to save data immediately: \(error.localizedDescription)")
            lastError = error
            return false
        }
    }

    private func setupDataDirectory() {
        guard !fileManager.fileExists(atPath: resolvedDataDirectoryURL.path) else { return }
        do {
            try fileManager.createDirectory(at: resolvedDataDirectoryURL, withIntermediateDirectories: true)
        } catch {
            logger.error("Failed to create data directory: \(error)")
        }
    }

    public func protobufDataDirectoryURL() -> URL? { resolvedDataDirectoryURL }

    private static func resolveDataDirectoryURL(override: URL?, fileManager: FileManager) -> URL {
        if let override { return override }
        if let containerURL = GroupIdentifier.shared.containerURL(for: GroupIdentifier.shared.value, fileManager: fileManager) {
            return containerURL.appendingPathComponent("ProtobufData")
        }
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fileManager.temporaryDirectory
        return appSupport.appendingPathComponent("wBlock").appendingPathComponent("ProtobufData")
    }

    // MARK: - Data Loading
    public func loadData() async {
        isLoading = true
        didRecoverToDefaultData = false
        do {
            if await diskStore.fileExists(at: dataFileURL) {
                let loaded = try await diskStore.readAppData(from: dataFileURL)
                var loadedAppData = loaded.appData
                var needsSave = loaded.identitiesRepaired
                if needsSave { logger.warning("Repaired invalid or noncanonical persisted record identifiers") }
                let oldBpcURL = "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=userscript%2Fbpc.en.user.js"
                let newBpcURL = "https://greasyfork.org/scripts/542351-bypass-paywalls-clean-en/code/Bypass%20Paywalls%20Clean%20(EN).user.js"
                if let bpcIndex = loadedAppData.userScripts.firstIndex(where: { $0.url == oldBpcURL }) {
                    loadedAppData.userScripts[bpcIndex].url = newBpcURL
                    needsSave = true
                }
                let oldBpcFilterURL = "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=bpc-paywall-filter.txt"
                let newBpcFilterURL = "https://pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev/bpc-paywall-filter.txt"
                if let bpcFilterIndex = loadedAppData.filterLists.firstIndex(where: { $0.url == oldBpcFilterURL && !$0.isCustom }) {
                    loadedAppData.filterLists[bpcFilterIndex].url = newBpcFilterURL
                    needsSave = true
                }
                setAppDataIfChanged(loadedAppData)
                lastSavedData = loaded.rawData
                lastLoadedFileStamp = loaded.stamp
                lastError = nil
                if needsSave { await saveDataImmediately() }
            } else {
                try await loadOrInitializeMissingMain()
            }
        } catch {
            logger.error("Failed to load data: \(error)")
            lastError = error
            await recoverAfterLoadFailure()
        }
        await refreshAutoUpdateStateFromDiskIfNeeded(forceRead: true)
        isLoading = false
    }

    private func recoverAfterLoadFailure() async {
        do {
            guard let recovered = try await diskStore.recoverCorruptMain(
                dataURL: dataFileURL, backupURL: backupFileURL, versionURL: dataVersionFileURL, fallbackAppData: makeDefaultData()
            ) else {
                try await loadOrInitializeMissingMain()
                return
            }
            setAppDataIfChanged(recovered.appData)
            lastSavedData = recovered.rawData
            lastLoadedFileStamp = recovered.stamp
            lastError = nil
            didRecoverToDefaultData = !recovered.recoveredFromBackup
            if recovered.recoveredFromBackup { logger.warning("Recovered corrupt protobuf data from last-known-good backup") }
        } catch {
            logger.error("Failed to recover protobuf data: \(error)")
            if await diskStore.fileExists(at: dataFileURL) { lastError = error } else { _ = await createDefaultData() }
        }
    }

    @MainActor @discardableResult
    public func resetToDefaultData(preservingOnboardingCompletion: Bool = false) async -> Bool {
        _ = await refreshFromDiskIfModified()
        let carriedRuleCountsRevision = appData.ruleCounts.revision &+ 1
        storageGeneration &+= 1
        let resetGeneration = storageGeneration
        pendingSaveTask?.cancel()
        do {
            try await diskStore.resetFiles(dataURL: dataFileURL, backupURL: backupFileURL, versionURL: dataVersionFileURL)
        } catch {
            lastError = error
            logger.error("Failed to reset protobuf storage: \(error.localizedDescription)")
            return false
        }
        guard storageGeneration == resetGeneration else { return false }
        lastSavedData = nil
        lastLoadedFileStamp = nil
        setAutoUpdateStateIfChanged(Wblock_Data_AutoUpdateMetadata())
        lastLoadedAutoUpdateStamp = nil
        let storageResetResult = await UserScriptStorageManager.shared.reset()
        guard storageGeneration == resetGeneration else { return false }
        let storageResetError = storageResetResult.ok ? nil : NSError(
            domain: "ProtobufDataManager", code: 1,
            userInfo: [NSLocalizedDescriptionKey: storageResetResult.error ?? "Failed to reset userscript storage"]
        )
        if let storageResetError { logger.error("Failed to reset userscript storage: \(storageResetError.localizedDescription)") }
        let createdDefaults = await createDefaultData(hasCompletedOnboarding: preservingOnboardingCompletion, ruleCountsRevision: carriedRuleCountsRevision)
        if let storageResetError { lastError = storageResetError }
        return storageGeneration == resetGeneration && createdDefaults && storageResetError == nil
    }

    private func loadOrInitializeMissingMain() async throws {
        let loaded = try await diskStore.initializeIfAbsent(
            appData: makeDefaultData(), dataURL: dataFileURL, backupURL: backupFileURL, versionURL: dataVersionFileURL
        )
        setAppDataIfChanged(loaded.appData)
        lastSavedData = loaded.rawData
        lastLoadedFileStamp = loaded.stamp
        lastError = nil
    }

    @discardableResult
    private func createDefaultData(hasCompletedOnboarding: Bool = false, ruleCountsRevision: Int64 = 0) async -> Bool {
        var defaultData = makeDefaultData(hasCompletedOnboarding: hasCompletedOnboarding)
        defaultData.ruleCounts.revision = ruleCountsRevision
        setAppDataIfChanged(defaultData)
        return await saveDataImmediately()
    }

    private func makeDefaultData(hasCompletedOnboarding: Bool = false) -> Wblock_Data_AppData {
        var defaultData = Wblock_Data_AppData()
        defaultData.settings.hasCompletedOnboarding_p = hasCompletedOnboarding
        defaultData.settings.selectedBlockingLevel = "recommended"
        defaultData.settings.lastUpdateCheck = Int64(Date().timeIntervalSince1970)
        defaultData.settings.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        defaultData.settings.isBadgeCounterEnabled = true
        defaultData.autoUpdate.enabled = true
        defaultData.autoUpdate.intervalHours = 6.0
        #if os(macOS)
        defaultData.performance.currentPlatform = .macos
        #else
        defaultData.performance.currentPlatform = .ios
        #endif
        defaultData.performance.lastConversionTime = "N/A"
        defaultData.performance.lastReloadTime = "N/A"
        defaultData.performance.lastFastUpdateTime = "N/A"
        return defaultData
    }

    // MARK: - Data Saving (debounced)
    private var pendingSaveTask: Task<Void, Never>?
    /// True while an edit waits on the save debounce. Quitting must flush it first.
    public var hasPendingSave: Bool { pendingSaveTask != nil }
    private let saveDebounceDelay: AsyncDelay = .milliseconds(500)
    private var lastSavedData: Data?

    public func saveData() {
        pendingSaveTask?.cancel()
        let delay = saveDebounceDelay
        var task: Task<Void, Never>?
        task = Task { @MainActor [weak self] in
            defer { if let self, let task, self.pendingSaveTask == task { self.pendingSaveTask = nil } }
            guard (try? await TaskSleep.sleep(for: delay)) != nil, let self else { return }
            await self.performSaveData()
        }
        pendingSaveTask = task
    }

    @MainActor @discardableResult
    public func saveDataImmediately() async -> Bool {
        cancelPendingSave()
        return await performSaveData()
    }

    private func cancelPendingSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
    }

    @discardableResult
    private func performSaveData() async -> Bool {
        let writeGeneration = storageGeneration
        let snapshot = appData
        let previous = lastSavedData
        guard writeGeneration == storageGeneration else { return false }
        do {
            if let result = try await diskStore.writeAppDataIfChanged(
                appData: snapshot, previousData: previous, to: dataFileURL, backupURL: backupFileURL, versionURL: dataVersionFileURL
            ) {
                guard writeGeneration == storageGeneration else { return false }
                if appData == snapshot {
                    setAppDataIfChanged(result.appData)
                } else {
                    var merged = appData
                    mergePersistedChanges(in: &merged, comparedTo: snapshot, from: result.appData)
                    setAppDataIfChanged(merged)
                }
                lastSavedData = result.rawData
                lastLoadedFileStamp = result.stamp
                lastError = nil
                if result.didWrite { didSaveDataSubject.send() }
            }
            return true
        } catch {
            logger.error("Failed to save data: \(error)")
            lastError = error
            return false
        }
    }
}
