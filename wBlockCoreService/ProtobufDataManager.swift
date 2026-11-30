//
//  ProtobufDataManager.swift
//  wBlockCoreService
//
//  Created by Alexander Skula on 8/13/25.
//

import Foundation
internal import SwiftProtobuf
import Combine
import os.log

private final class ZapperReplacementOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var replaced = false

    func markReplaced() {
        lock.lock()
        defer { lock.unlock() }
        replaced = true
    }

    var wasReplaced: Bool {
        lock.lock()
        defer { lock.unlock() }
        return replaced
    }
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
    if uniqueFilters.count != data.filterLists.count {
        data.filterLists = uniqueFilters
        changed = true
    }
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
    if uniqueScripts.count != data.userScripts.count {
        data.userScripts = uniqueScripts
        changed = true
    }
    // Older saves kept whitelist entries as typed, like "*.example.com", which
    // blocking normalizes but host checks matched literally.
    let whitelist = DisabledSitesNormalizer.normalizedDomains(from: data.whitelist.disabledSites)
    if whitelist != data.whitelist.disabledSites {
        data.whitelist.disabledSites = whitelist
        changed = true
    }
    return changed
}

/// Decoding the shared store costs on the order of 100 ms once a few large
/// userscripts are installed, and one save can decode the same bytes several
/// times (disk read, in-memory baseline, rebase read). The app and the Safari
/// extension handlers also re-read the file on every request. Keying a small
/// cache by the exact serialized bytes turns those repeats into a memcmp and a
/// copy-on-write struct copy, without changing what any caller observes.
private final class AppDataDecodeCache: @unchecked Sendable {
    static let shared = AppDataDecodeCache()

    private struct Entry {
        let rawData: Data
        let appData: Wblock_Data_AppData
        let repaired: Bool
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let capacity = 4

    func decode(_ bytes: Data) throws -> (appData: Wblock_Data_AppData, repaired: Bool) {
        if let cached = lookup(bytes) {
            return (cached.appData, cached.repaired)
        }
        var data = try Wblock_Data_AppData(serializedBytes: bytes)
        let repaired = normalizeAppDataIdentifiers(&data)
        store(Entry(rawData: bytes, appData: data, repaired: repaired))
        return (data, repaired)
    }

    /// Records bytes the store just produced from an already normalized value so
    /// the next read of the file we wrote does not decode it again.
    func remember(_ bytes: Data, appData: Wblock_Data_AppData) {
        if lookup(bytes) != nil { return }
        store(Entry(rawData: bytes, appData: appData, repaired: false))
    }

    private func lookup(_ bytes: Data) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.rawData.count == bytes.count && $0.rawData == bytes }) else {
            return nil
        }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry
    }

    private func store(_ entry: Entry) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(entry)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }
}

private func decodeAppData(_ bytes: Data) throws -> Wblock_Data_AppData {
    try AppDataDecodeCache.shared.decode(bytes).appData
}

private func mergeField<T: Equatable>(_ local: inout T, baseline: T, persisted: T) {
    if local == baseline { local = persisted }
}

private func mergeMap<Key: Hashable, Value: Equatable>(
    _ local: inout [Key: Value],
    baseline: [Key: Value],
    persisted: [Key: Value]
) {
    let keys = Set(baseline.keys).union(local.keys).union(persisted.keys)
    for key in keys where local[key] == baseline[key] {
        local[key] = persisted[key]
    }
}

private func mergeStringSet(
    _ local: inout [String],
    baseline: [String],
    persisted: [String]
) {
    let baselineSet = Set(baseline)
    let localSet = Set(local)
    var merged = Set(persisted)
    merged.subtract(baselineSet.subtracting(localSet))
    merged.formUnion(localSet.subtracting(baselineSet))
    local = merged.sorted()
}

private func mergeSettings(
    _ local: inout Wblock_Data_AppSettings,
    baseline: Wblock_Data_AppSettings,
    persisted: Wblock_Data_AppSettings
) {
    mergeField(&local.hasCompletedOnboarding_p, baseline: baseline.hasCompletedOnboarding_p, persisted: persisted.hasCompletedOnboarding_p)
    mergeField(&local.selectedBlockingLevel, baseline: baseline.selectedBlockingLevel, persisted: persisted.selectedBlockingLevel)
    mergeField(&local.lastUpdateCheck, baseline: baseline.lastUpdateCheck, persisted: persisted.lastUpdateCheck)
    mergeField(&local.showAdvancedFeatures, baseline: baseline.showAdvancedFeatures, persisted: persisted.showAdvancedFeatures)
    mergeField(&local.appVersion, baseline: baseline.appVersion, persisted: persisted.appVersion)
    mergeField(&local.hasEnabledContentBlockers_p, baseline: baseline.hasEnabledContentBlockers_p, persisted: persisted.hasEnabledContentBlockers_p)
    mergeField(&local.hasEnabledPlatformExtension_p, baseline: baseline.hasEnabledPlatformExtension_p, persisted: persisted.hasEnabledPlatformExtension_p)
    mergeField(&local.hasSetAllWebsitesPermission_p, baseline: baseline.hasSetAllWebsitesPermission_p, persisted: persisted.hasSetAllWebsitesPermission_p)
    mergeField(&local.userscriptShowEnabledOnly, baseline: baseline.userscriptShowEnabledOnly, persisted: persisted.userscriptShowEnabledOnly)
    mergeStringSet(
        &local.excludedDefaultUserscriptUrls,
        baseline: baseline.excludedDefaultUserscriptUrls,
        persisted: persisted.excludedDefaultUserscriptUrls
    )
    mergeField(&local.isForeignFiltersExpanded, baseline: baseline.isForeignFiltersExpanded, persisted: persisted.isForeignFiltersExpanded)
    mergeField(&local.isBadgeCounterEnabled, baseline: baseline.isBadgeCounterEnabled, persisted: persisted.isBadgeCounterEnabled)
    mergeField(&local.blockedRequestCountEnabled, baseline: baseline.blockedRequestCountEnabled, persisted: persisted.blockedRequestCountEnabled)
    mergeField(&local.unknownFields, baseline: baseline.unknownFields, persisted: persisted.unknownFields)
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
        guard let theirs = persistedByID[id] else {
            // Another process deleted a record that this process did not edit. Preserve
            // that deletion instead of resurrecting the unchanged stale baseline.
            return mine == base ? nil : mine
        }
        var merged = mine
        mergeField(&merged.name, baseline: base.name, persisted: theirs.name)
        mergeField(&merged.url, baseline: base.url, persisted: theirs.url)
        mergeField(&merged.category, baseline: base.category, persisted: theirs.category)
        mergeField(&merged.isSelected, baseline: base.isSelected, persisted: theirs.isSelected)
        if merged.hasUpdatesAutomatically == base.hasUpdatesAutomatically
            && merged.updatesAutomatically == base.updatesAutomatically
        {
            if theirs.hasUpdatesAutomatically { merged.updatesAutomatically = theirs.updatesAutomatically }
            else { merged.clearUpdatesAutomatically() }
        }
        mergeField(&merged.description_p, baseline: base.description_p, persisted: theirs.description_p)
        mergeField(&merged.version, baseline: base.version, persisted: theirs.version)
        if merged.hasSourceRuleCount == base.hasSourceRuleCount
            && (!merged.hasSourceRuleCount || merged.sourceRuleCount == base.sourceRuleCount)
        {
            if theirs.hasSourceRuleCount { merged.sourceRuleCount = theirs.sourceRuleCount }
            else { merged.clearSourceRuleCount() }
        }
        mergeField(&merged.lastUpdated, baseline: base.lastUpdated, persisted: theirs.lastUpdated)
        mergeField(&merged.isCustom, baseline: base.isCustom, persisted: theirs.isCustom)
        mergeField(&merged.localFilePath, baseline: base.localFilePath, persisted: theirs.localFilePath)
        mergeField(&merged.excludedSites, baseline: base.excludedSites, persisted: theirs.excludedSites)
        mergeField(&merged.languages, baseline: base.languages, persisted: theirs.languages)
        if merged.hasSelectedSites == base.hasSelectedSites && merged.selectedSites == base.selectedSites {
            if theirs.hasSelectedSites { merged.selectedSites = theirs.selectedSites }
            else { merged.clearSelectedSites() }
        }
        if merged.hasOnlySelectedSites == base.hasOnlySelectedSites && merged.onlySelectedSites == base.onlySelectedSites {
            if theirs.hasOnlySelectedSites { merged.onlySelectedSites = theirs.onlySelectedSites }
            else { merged.clearOnlySelectedSites() }
        }
        if merged.hasAnnoyanceTopic == base.hasAnnoyanceTopic
            && (!merged.hasAnnoyanceTopic || merged.annoyanceTopic == base.annoyanceTopic)
        {
            if theirs.hasAnnoyanceTopic { merged.annoyanceTopic = theirs.annoyanceTopic }
            else { merged.clearAnnoyanceTopic() }
        }
        if merged.hasAdmittedSourceRuleCount == base.hasAdmittedSourceRuleCount
            && (!merged.hasAdmittedSourceRuleCount || merged.admittedSourceRuleCount == base.admittedSourceRuleCount)
        {
            if theirs.hasAdmittedSourceRuleCount { merged.admittedSourceRuleCount = theirs.admittedSourceRuleCount }
            else { merged.clearAdmittedSourceRuleCount() }
        }
        if merged.hasUserProvidedName == base.hasUserProvidedName
            && (!merged.hasUserProvidedName || merged.userProvidedName == base.userProvidedName)
        {
            if theirs.hasUserProvidedName { merged.userProvidedName = theirs.userProvidedName }
            else { merged.clearUserProvidedName() }
        }
        if merged.hasUserProvidedDescription == base.hasUserProvidedDescription
            && (!merged.hasUserProvidedDescription || merged.userProvidedDescription == base.userProvidedDescription)
        {
            if theirs.hasUserProvidedDescription {
                merged.userProvidedDescription = theirs.userProvidedDescription
            } else {
                merged.clearUserProvidedDescription()
            }
        }
        mergeField(&merged.unknownFields, baseline: base.unknownFields, persisted: theirs.unknownFields)
        return merged
    }
}

private func mergePersistedChanges(
    in snapshot: inout Wblock_Data_AppData,
    comparedTo previous: Wblock_Data_AppData,
    from persisted: Wblock_Data_AppData,
    explicitlyDeletedFilterIDs: Set<String> = []
) {
    var settings = snapshot.settings
    mergeSettings(&settings, baseline: previous.settings, persisted: persisted.settings)
    snapshot.settings = settings
    mergeFilterListsForPersistence(
        &snapshot.filterLists,
        baseline: previous.filterLists,
        persisted: persisted.filterLists,
        deletedIDs: explicitlyDeletedFilterIDs
    )

    snapshot.userScripts = UserScriptPersistence.rebase(
        persisted: persisted.userScripts,
        incoming: snapshot.userScripts,
        baseline: previous.userScripts
    )

    var whitelist = snapshot.whitelist
    mergeStringSet(
        &whitelist.disabledSites,
        baseline: previous.whitelist.disabledSites,
        persisted: persisted.whitelist.disabledSites
    )
    mergeStringSet(
        &whitelist.filterDisabledSites,
        baseline: previous.whitelist.filterDisabledSites,
        persisted: persisted.whitelist.filterDisabledSites
    )
    mergeField(
        &whitelist.noAutoplayEnabled,
        baseline: previous.whitelist.noAutoplayEnabled,
        persisted: persisted.whitelist.noAutoplayEnabled
    )
    mergeStringSet(
        &whitelist.noAutoplayAllowedSites,
        baseline: previous.whitelist.noAutoplayAllowedSites,
        persisted: persisted.whitelist.noAutoplayAllowedSites
    )
    mergeStringSet(
        &whitelist.userScriptsDisabledSites,
        baseline: previous.whitelist.userScriptsDisabledSites,
        persisted: persisted.whitelist.userScriptsDisabledSites
    )
    mergeStringSet(
        &whitelist.noAutoplayBlockedSites,
        baseline: previous.whitelist.noAutoplayBlockedSites,
        persisted: persisted.whitelist.noAutoplayBlockedSites
    )
    mergeField(
        &whitelist.globalPrivacyControlEnabled,
        baseline: previous.whitelist.globalPrivacyControlEnabled,
        persisted: persisted.whitelist.globalPrivacyControlEnabled
    )
    whitelist.lastUpdated = max(whitelist.lastUpdated, persisted.whitelist.lastUpdated)
    mergeField(
        &whitelist.unknownFields,
        baseline: previous.whitelist.unknownFields,
        persisted: persisted.whitelist.unknownFields
    )
    snapshot.whitelist = whitelist

    var counts = snapshot.ruleCounts
    mergeField(&counts.lastRuleCount, baseline: previous.ruleCounts.lastRuleCount, persisted: persisted.ruleCounts.lastRuleCount)
    mergeMap(
        &counts.ruleCountsByCategory,
        baseline: previous.ruleCounts.ruleCountsByCategory,
        persisted: persisted.ruleCounts.ruleCountsByCategory
    )
    mergeField(&counts.categoriesApproachingLimit, baseline: previous.ruleCounts.categoriesApproachingLimit, persisted: persisted.ruleCounts.categoriesApproachingLimit)
    mergeField(&counts.lastUpdated, baseline: previous.ruleCounts.lastUpdated, persisted: persisted.ruleCounts.lastUpdated)
    mergeField(&counts.revision, baseline: previous.ruleCounts.revision, persisted: persisted.ruleCounts.revision)
    mergeField(&counts.unknownFields, baseline: previous.ruleCounts.unknownFields, persisted: persisted.ruleCounts.unknownFields)
    snapshot.ruleCounts = counts

    var performance = snapshot.performance
    mergeField(&performance.lastConversionTime, baseline: previous.performance.lastConversionTime, persisted: persisted.performance.lastConversionTime)
    mergeField(&performance.lastReloadTime, baseline: previous.performance.lastReloadTime, persisted: persisted.performance.lastReloadTime)
    mergeField(&performance.lastFastUpdateTime, baseline: previous.performance.lastFastUpdateTime, persisted: persisted.performance.lastFastUpdateTime)
    mergeField(&performance.fastUpdateCount, baseline: previous.performance.fastUpdateCount, persisted: persisted.performance.fastUpdateCount)
    mergeField(&performance.sourceRulesCount, baseline: previous.performance.sourceRulesCount, persisted: persisted.performance.sourceRulesCount)
    mergeField(&performance.conversionStageDescription, baseline: previous.performance.conversionStageDescription, persisted: persisted.performance.conversionStageDescription)
    mergeField(&performance.currentFilterName, baseline: previous.performance.currentFilterName, persisted: persisted.performance.currentFilterName)
    mergeField(&performance.processedFiltersCount, baseline: previous.performance.processedFiltersCount, persisted: persisted.performance.processedFiltersCount)
    mergeField(&performance.totalFiltersCount, baseline: previous.performance.totalFiltersCount, persisted: persisted.performance.totalFiltersCount)
    mergeField(&performance.currentPlatform, baseline: previous.performance.currentPlatform, persisted: persisted.performance.currentPlatform)
    mergeField(&performance.unknownFields, baseline: previous.performance.unknownFields, persisted: persisted.performance.unknownFields)
    snapshot.performance = performance

    var extensionData = snapshot.extensionData
    mergeMap(
        &extensionData.tabBlockedRequests,
        baseline: previous.extensionData.tabBlockedRequests,
        persisted: persisted.extensionData.tabBlockedRequests
    )
    mergeField(&extensionData.zapperRules, baseline: previous.extensionData.zapperRules, persisted: persisted.extensionData.zapperRules)
    mergeMap(
        &extensionData.zapperRulesByHost,
        baseline: previous.extensionData.zapperRulesByHost,
        persisted: persisted.extensionData.zapperRulesByHost
    )
    extensionData.lastUpdated = max(extensionData.lastUpdated, persisted.extensionData.lastUpdated)
    mergeField(&extensionData.unknownFields, baseline: previous.extensionData.unknownFields, persisted: persisted.extensionData.unknownFields)
    snapshot.extensionData = extensionData

    var exceptions = snapshot.userScriptDisabledHosts
    mergeMap(
        &exceptions,
        baseline: previous.userScriptDisabledHosts,
        persisted: persisted.userScriptDisabledHosts
    )
    snapshot.userScriptDisabledHosts = exceptions
    var allowedHosts = snapshot.userScriptAllowedHosts
    mergeMap(
        &allowedHosts,
        baseline: previous.userScriptAllowedHosts,
        persisted: persisted.userScriptAllowedHosts
    )
    snapshot.userScriptAllowedHosts = allowedHosts

    var autoUpdate = snapshot.autoUpdate
    let base = previous.autoUpdate, theirs = persisted.autoUpdate
    mergeField(&autoUpdate.enabled, baseline: base.enabled, persisted: theirs.enabled)
    mergeField(&autoUpdate.intervalHours, baseline: base.intervalHours, persisted: theirs.intervalHours)
    mergeField(&autoUpdate.backgroundAgentDisabled, baseline: base.backgroundAgentDisabled, persisted: theirs.backgroundAgentDisabled)
    mergeField(&autoUpdate.unknownFields, baseline: base.unknownFields, persisted: theirs.unknownFields)
    snapshot.autoUpdate = autoUpdate
    mergeField(&snapshot.unknownFields, baseline: previous.unknownFields, persisted: persisted.unknownFields)
}

// MARK: - Disk I/O (off MainActor)

/// Performs protobuf file reads/writes off the MainActor to avoid UI stalls.
/// An actor is used so reads/writes are serialized.
private actor ProtobufDiskStore {
    private let fileManager = FileManager.default
    private let logger = Logger(subsystem: "com.skula.wBlock", category: "ProtobufDiskStore")

    func fileExists(at url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }

    func modificationDate(for url: URL) -> Date? {
        guard fileExists(at: url) else { return nil }
        return (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    }

    func readAppData(from url: URL) throws -> (appData: Wblock_Data_AppData, rawData: Data, modificationDate: Date?, identitiesRepaired: Bool) {
        let rawData = try Data(contentsOf: url)
        let decoded = try AppDataDecodeCache.shared.decode(rawData)
        return (appData: decoded.appData, rawData: rawData, modificationDate: modificationDate(for: url), identitiesRepaired: decoded.repaired)
    }

    func writeData(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    func dataVersion(for url: URL) -> Int64 {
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
                domain: "ProtobufDiskStore",
                code: CocoaError.fileWriteUnknown.rawValue,
                userInfo: [NSLocalizedDescriptionKey: "File coordination failed before protobuf write"]
            ),
            operation
        )
    }

    /// The current main state. A main that reads but does not decode is replaced
    /// by the backup for this write, and its bytes are quarantined. A mid-session
    /// corruption therefore heals on the next save instead of failing every save
    /// until relaunch. Transient read errors still throw.
    private func readCurrentAppData(
        from dataURL: URL,
        backupURL: URL
    ) throws -> (rawData: Data?, appData: Wblock_Data_AppData, recoveredFromBackup: Bool) {
        guard fileExists(at: dataURL) else {
            return (rawData: nil, appData: Wblock_Data_AppData(), recoveredFromBackup: false)
        }

        let rawData = try Data(contentsOf: dataURL)
        do {
            return (rawData: rawData, appData: try decodeAppData(rawData), recoveredFromBackup: false)
        } catch {
            guard fileExists(at: backupURL),
                  let backupRawData = try? Data(contentsOf: backupURL),
                  let backup = try? decodeAppData(backupRawData) else {
                throw error
            }
            try writeData(rawData, to: dataURL.appendingPathExtension("corrupt"))
            return (rawData: backupRawData, appData: backup, recoveredFromBackup: true)
        }
    }

    /// Keeps the backup at the last valid main. The main is cloned rather than
    /// rewritten, which is O(1) on APFS. The bytes are written only on the first
    /// save or when cloning fails.
    private func preserveLastKnownGood(
        currentRawData: Data?,
        recoveredFromBackup: Bool,
        dataURL: URL,
        newRawData: Data,
        backupURL: URL
    ) throws {
        guard let currentRawData else {
            try writeData(newRawData, to: backupURL)
            return
        }
        // A main recovered from the backup means the backup already holds these bytes.
        guard !recoveredFromBackup else { return }
        if cloneFile(from: dataURL, to: backupURL) { return }
        try writeData(currentRawData, to: backupURL)
    }

    /// Replaces `destinationURL` with a copy-on-write clone of `sourceURL`. The clone
    /// is built beside the destination and renamed over it, so a failure leaves the
    /// old backup in place.
    private func cloneFile(from sourceURL: URL, to destinationURL: URL) -> Bool {
        let temporaryPath = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp").path
        defer { unlink(temporaryPath) }
        guard clonefile(sourceURL.path, temporaryPath, 0) == 0 else { return false }
        return rename(temporaryPath, destinationURL.path) == 0
    }

    private func mutateAppDataOnce<Result: Sendable>(
        at dataURL: URL,
        backupURL: URL,
        versionURL: URL,
        mutate: @Sendable (inout Wblock_Data_AppData) -> Result
    ) throws -> (
        appData: Wblock_Data_AppData,
        rawData: Data,
        modificationDate: Date?,
        version: Int64,
        didWrite: Bool,
        result: Result
    ) {
        let current = try readCurrentAppData(from: dataURL, backupURL: backupURL)
        var workingData = current.appData

        let mutationResult = mutate(&workingData)
        if AutoUpdateStateStore.exists(in: dataURL.deletingLastPathComponent()) {
            AutoUpdateStateStore.stripVolatileFields(from: &workingData)
        }
        let updatedRawData = try workingData.serializedData()
        AppDataDecodeCache.shared.remember(updatedRawData, appData: workingData)
        let currentVersion = dataVersion(for: versionURL)

        if !current.recoveredFromBackup, current.rawData == updatedRawData {
            return (
                appData: workingData,
                rawData: updatedRawData,
                modificationDate: modificationDate(for: dataURL),
                version: currentVersion,
                didWrite: false,
                result: mutationResult
            )
        }

        try preserveLastKnownGood(
            currentRawData: current.rawData,
            recoveredFromBackup: current.recoveredFromBackup,
            dataURL: dataURL,
            newRawData: updatedRawData,
            backupURL: backupURL
        )
        try writeData(updatedRawData, to: dataURL)
        let nextVersion = currentVersion + 1
        try writeDataVersion(nextVersion, to: versionURL)

        return (
            appData: workingData,
            rawData: updatedRawData,
            modificationDate: modificationDate(for: dataURL),
            version: nextVersion,
            didWrite: true,
            result: mutationResult
        )
    }


    private func writeAppDataIfChangedOnce(
        appData: Wblock_Data_AppData,
        previousData: Data?,
        explicitlyDeletedFilterIDs: Set<String> = [],
        to dataURL: URL,
        backupURL: URL,
        versionURL: URL
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, modificationDate: Date?, version: Int64, didWrite: Bool)? {
        let current = try readCurrentAppData(from: dataURL, backupURL: backupURL)
        var mergedSnapshot = appData

        if let persistedRawData = current.rawData,
           let previousData,
           previousData != persistedRawData {
            let previousSnapshot = try decodeAppData(previousData)
            mergePersistedChanges(
                in: &mergedSnapshot,
                comparedTo: previousSnapshot,
                from: current.appData,
                explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs
            )
        }

        if AutoUpdateStateStore.exists(in: dataURL.deletingLastPathComponent()) {
            AutoUpdateStateStore.stripVolatileFields(from: &mergedSnapshot)
        }
        let rawData = try mergedSnapshot.serializedData()
        AppDataDecodeCache.shared.remember(rawData, appData: mergedSnapshot)
        if !current.recoveredFromBackup, current.rawData == rawData {
            return (
                appData: mergedSnapshot,
                rawData: rawData,
                modificationDate: modificationDate(for: dataURL),
                version: dataVersion(for: versionURL),
                didWrite: false
            )
        }

        try preserveLastKnownGood(
            currentRawData: current.rawData,
            recoveredFromBackup: current.recoveredFromBackup,
            dataURL: dataURL,
            newRawData: rawData,
            backupURL: backupURL
        )
        try writeData(rawData, to: dataURL)

        let nextVersion = dataVersion(for: versionURL) + 1
        try writeDataVersion(nextVersion, to: versionURL)

        return (appData: mergedSnapshot, rawData: rawData, modificationDate: modificationDate(for: dataURL), version: nextVersion, didWrite: true)
    }


    func mutateAppDataAtomically<Result: Sendable>(
        at dataURL: URL,
        backupURL: URL,
        versionURL: URL,
        mutate: @Sendable (inout Wblock_Data_AppData) -> Result
    ) throws -> (
        appData: Wblock_Data_AppData,
        rawData: Data,
        modificationDate: Date?,
        version: Int64,
        didWrite: Bool,
        result: Result
    ) {
        return try withExclusiveFileLock(for: dataURL) {
            try mutateAppDataOnce(
                at: dataURL,
                backupURL: backupURL,
                versionURL: versionURL,
                mutate: mutate
            )
        }
    }

    func writeAppDataIfChanged(
        appData: Wblock_Data_AppData,
        previousData: Data?,
        explicitlyDeletedFilterIDs: Set<String> = [],
        to dataURL: URL,
        backupURL: URL,
        versionURL: URL
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, modificationDate: Date?, version: Int64, didWrite: Bool)? {
        return try withExclusiveFileLock(for: dataURL) {
            try writeAppDataIfChangedOnce(
                appData: appData,
                previousData: previousData,
                explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs,
                to: dataURL,
                backupURL: backupURL,
                versionURL: versionURL
            )
        }
    }

    func recoverCorruptMain(
        dataURL: URL,
        backupURL: URL,
        versionURL: URL,
        fallbackAppData: Wblock_Data_AppData
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, modificationDate: Date?, version: Int64, recoveredFromBackup: Bool)? {
        try withExclusiveFileLock(for: dataURL) {
            guard fileExists(at: dataURL) else { return nil }

            // Only quarantine a file we could read but could not decode. Transient
            // filesystem read errors must surface without moving a potentially valid main.
            let currentRawData = try Data(contentsOf: dataURL)
            do {
                let decoded = try AppDataDecodeCache.shared.decode(currentRawData)
                return (
                    decoded.appData,
                    currentRawData,
                    modificationDate(for: dataURL),
                    dataVersion(for: versionURL),
                    false
                )
            } catch {
                // Validate the recovery source before changing the corrupt main. A
                // transient read error on a valid backup must leave every original
                // byte in place and surface to the caller for a later retry.
                let replacementData: Wblock_Data_AppData
                let replacementRawData: Data
                let recoveredFromBackup: Bool
                if fileExists(at: backupURL) {
                    let backupRawData = try Data(contentsOf: backupURL)
                    do {
                        let decodedBackup = try AppDataDecodeCache.shared.decode(backupRawData)
                        replacementData = decodedBackup.appData
                        replacementRawData = backupRawData
                        recoveredFromBackup = true
                    } catch {
                        // The backup bytes themselves decoded as corrupt. Defaults are
                        // now the only valid canonical replacement.
                        replacementData = fallbackAppData
                        replacementRawData = try fallbackAppData.serializedData()
                        recoveredFromBackup = false
                    }
                } else {
                    replacementData = fallbackAppData
                    replacementRawData = try fallbackAppData.serializedData()
                    recoveredFromBackup = false
                }

                let quarantineURL = dataURL.appendingPathExtension("corrupt")
                // Copy the corrupt bytes, never remove the canonical file before its
                // atomic replacement. Process death at any boundary remains retryable.
                try writeData(currentRawData, to: quarantineURL)
                if !recoveredFromBackup {
                    try writeData(replacementRawData, to: backupURL)
                }
                try writeData(replacementRawData, to: dataURL)
                let nextVersion = dataVersion(for: versionURL) + 1
                try writeDataVersion(nextVersion, to: versionURL)
                return (
                    replacementData,
                    replacementRawData,
                    modificationDate(for: dataURL),
                    nextVersion,
                    recoveredFromBackup
                )
            }
        }
    }

    func initializeIfAbsent(
        appData proposed: Wblock_Data_AppData,
        dataURL: URL,
        backupURL: URL,
        versionURL: URL
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, modificationDate: Date?, version: Int64, created: Bool) {
        try withExclusiveFileLock(for: dataURL) {
            if fileExists(at: dataURL) {
                let existing = try readAppData(from: dataURL)
                return (
                    existing.appData,
                    existing.rawData,
                    existing.modificationDate,
                    dataVersion(for: versionURL),
                    false
                )
            }

            // A missing canonical file can be an interrupted older recovery or
            // first publication. Prefer the durable backup over fresh defaults.
            if fileExists(at: backupURL) {
                let backupRawData = try Data(contentsOf: backupURL)
                if let decoded = try? AppDataDecodeCache.shared.decode(backupRawData) {
                    try writeData(backupRawData, to: dataURL)
                    let nextVersion = dataVersion(for: versionURL) + 1
                    try writeDataVersion(nextVersion, to: versionURL)
                    return (decoded.appData, backupRawData, modificationDate(for: dataURL), nextVersion, false)
                }
            }
            let rawData = try proposed.serializedData()
            AppDataDecodeCache.shared.remember(rawData, appData: proposed)
            try writeData(rawData, to: backupURL)
            try writeData(rawData, to: dataURL)
            let nextVersion = dataVersion(for: versionURL) + 1
            try writeDataVersion(nextVersion, to: versionURL)
            return (
                proposed,
                rawData,
                modificationDate(for: dataURL),
                nextVersion,
                true
            )
        }
    }

    /// Deletes all protobuf artifacts while holding the same coordination used by writes.
    /// Reset is therefore one serialized storage transaction, not three independent deletes.
    func resetFiles(dataURL: URL, backupURL: URL, versionURL: URL) throws {
        try withExclusiveFileLock(for: dataURL) {
            let corruptURL = dataURL.appendingPathExtension("corrupt")
            for url in [dataURL, backupURL, versionURL, corruptURL] where fileExists(at: url) {
                try fileManager.removeItem(at: url)
            }
            try AutoUpdateStateStore.reset(in: dataURL.deletingLastPathComponent())
        }
    }

    func autoUpdateStamp(in directory: URL) -> AutoUpdateStateStore.Stamp? {
        AutoUpdateStateStore.stamp(in: directory)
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
    /// Publishes after a successful on-disk save of the protobuf file.
    /// Useful for cross-process features (e.g. sync) that should react only when data is persisted.
    public var didSaveData: AnyPublisher<Void, Never> {
        didSaveDataSubject.eraseToAnyPublisher()
    }

    public var lastRuleCount: Int {
        Int(appData.ruleCounts.lastRuleCount)
    }

    public var ruleCountsByCategory: [String: Int32] {
        appData.ruleCounts.ruleCountsByCategory
    }

    public var categoriesApproachingLimit: [String] {
        appData.ruleCounts.categoriesApproachingLimit
    }

    /// Changes on every count write. Unlike `lastUpdated`, which is whole seconds, two
    /// rebuilds in one second still differ here.
    public var ruleCountsRevision: Int64 {
        appData.ruleCounts.revision
    }

    public var disabledSites: [String] {
        appData.whitelist.disabledSites
    }

    public var filterDisabledSites: [String] {
        appData.whitelist.filterDisabledSites
    }


    public var selectedBlockingLevel: String {
        appData.settings.selectedBlockingLevel
    }

    @MainActor
    @discardableResult
    public func setHasCompletedOnboarding(_ value: Bool) async -> Bool {
        guard await saveDataImmediately() else { return false }
        return await updateDataImmediately { $0.settings.hasCompletedOnboarding_p = value }
    }

    @MainActor
    public func setSelectedBlockingLevel(_ value: String) async {
        await updateData { $0.settings.selectedBlockingLevel = value }
    }
    public var hasCompletedOnboarding: Bool {
        appData.settings.hasCompletedOnboarding_p
    }

    // MARK: - Critical Setup State

    /// Indicates if all content blocker extensions have been enabled
    public var hasEnabledContentBlockers: Bool {
        appData.settings.hasEnabledContentBlockers_p
    }

    /// Indicates if wBlock Scripts has been enabled
    public var hasEnabledPlatformExtension: Bool {
        appData.settings.hasEnabledPlatformExtension_p
    }

    /// Indicates if all extensions have been set to "Allow on All Websites"
    public var hasSetAllWebsitesPermission: Bool {
        appData.settings.hasSetAllWebsitesPermission_p
    }

    @MainActor
    public func setHasEnabledContentBlockers(_ value: Bool) async {
        await updateData { $0.settings.hasEnabledContentBlockers_p = value }
    }

    @MainActor
    public func setHasEnabledPlatformExtension(_ value: Bool) async {
        await updateData { $0.settings.hasEnabledPlatformExtension_p = value }
    }

    @MainActor
    public func setHasSetAllWebsitesPermission(_ value: Bool) async {
        await updateData { $0.settings.hasSetAllWebsitesPermission_p = value }
    }

    // MARK: - Filter UI State

    /// Indicates if the foreign filters section is expanded
    public var isForeignFiltersExpanded: Bool {
        appData.settings.isForeignFiltersExpanded
    }

    /// The current value and each change, for a view that should not redraw
    /// on every save of everything else. Stored, so a view gets the same
    /// publisher on every redraw.
    public private(set) lazy var isForeignFiltersExpandedChanges =
        appDataChanges(\.settings.isForeignFiltersExpanded)

    /// Every stored Last-Modified header and each change to them.
    public private(set) lazy var filterLastModifiedChanges: AnyPublisher<[String: String], Never> =
        $autoUpdateState.map(\.filterLastModified).removeDuplicates().eraseToAnyPublisher()

    private func appDataChanges<Value: Equatable>(
        _ keyPath: KeyPath<Wblock_Data_AppData, Value>
    ) -> AnyPublisher<Value, Never> {
        $appData.map(keyPath).removeDuplicates().eraseToAnyPublisher()
    }

    @MainActor
    public func setIsForeignFiltersExpanded(_ value: Bool) async {
        await updateData { $0.settings.isForeignFiltersExpanded = value }
    }

    // MARK: - Badge Counter Setting

    /// Indicates if badge counter is enabled
    public var isBadgeCounterEnabled: Bool {
        appData.settings.isBadgeCounterEnabled
    }

    @MainActor
    public func setIsBadgeCounterEnabled(_ value: Bool) async {
        await updateData { $0.settings.isBadgeCounterEnabled = value }
    }

    /// Shows Safari's per-page count of requests blocked by wBlock's counting
    /// DNR rules on the toolbar icon.
    public var isBlockedRequestCountEnabled: Bool {
        appData.settings.blockedRequestCountEnabled
    }

    @MainActor
    @discardableResult
    public func setBlockedRequestCountEnabled(_ enabled: Bool) async -> Bool {
        await updateDataImmediately { $0.settings.blockedRequestCountEnabled = enabled }
    }

    // MARK: - Auto-Update Settings

    /// Indicates if auto-update is enabled
    public var autoUpdateEnabled: Bool {
        appData.autoUpdate.enabled
    }

    @MainActor
    public func setAutoUpdateEnabled(_ value: Bool) async {
        await updateData { $0.autoUpdate.enabled = value }
    }

    /// Auto-update interval in hours
    public var autoUpdateIntervalHours: Double {
        appData.autoUpdate.intervalHours
    }

    @MainActor
    public func setAutoUpdateIntervalHours(_ value: Double) async {
        await updateData { $0.autoUpdate.intervalHours = value }
    }

    /// User preference to opt out of the persistent macOS background agent
    /// (login item) while keeping auto-updates enabled. Stored inverted so the
    /// proto3 default (false) preserves the historical behavior of running the
    /// agent whenever auto-update is enabled.
    public var backgroundAgentDisabled: Bool {
        appData.autoUpdate.backgroundAgentDisabled
    }

    @MainActor
    public func setBackgroundAgentDisabled(_ value: Bool) async {
        await updateData { $0.autoUpdate.backgroundAgentDisabled = value }
    }

    /// Last auto-update check time (Unix timestamp)
    public var autoUpdateLastCheckTime: Int64 {
        autoUpdateState.lastCheckTime
    }

    @MainActor
    public func setAutoUpdateLastCheckTime(_ value: Int64) async {
        await updateAutoUpdateState { $0.lastCheckTime = value }
    }

    /// Last successful auto-update time (Unix timestamp)
    public var autoUpdateLastSuccessfulTime: Int64 {
        autoUpdateState.lastSuccessfulTime
    }

    @MainActor
    public func setAutoUpdateLastSuccessfulTime(_ value: Int64) async {
        await updateAutoUpdateState { $0.lastSuccessfulTime = value }
    }

    /// Next eligible auto-update time (Unix timestamp)
    public var autoUpdateNextEligibleTime: Int64 {
        autoUpdateState.nextEligibleTime
    }

    @MainActor
    public func setAutoUpdateNextEligibleTime(_ value: Int64) async {
        await updateAutoUpdateState { $0.nextEligibleTime = value }
    }

    /// Force next auto-update
    public var autoUpdateForceNext: Bool {
        autoUpdateState.forceNext
    }

    @MainActor
    public func setAutoUpdateForceNext(_ value: Bool) async {
        await updateAutoUpdateState { $0.forceNext = value }
    }

    /// Indicates if auto-update is currently running
    public var autoUpdateIsRunning: Bool {
        autoUpdateState.isRunning
    }

    /// When the running flag was last set or refreshed (Unix timestamp), 0 when clear.
    public var autoUpdateRunningSinceTimestamp: Int64 {
        autoUpdateState.runningSinceTimestamp
    }

    @MainActor
    public func setAutoUpdateIsRunning(_ value: Bool) async {
        let nowTimestamp = Int64(Date().timeIntervalSince1970)
        await updateAutoUpdateState { state in
            // When the flag isn't actually changing, only refresh the heartbeat timestamp.
            guard state.isRunning != value else {
                if value {
                    state.runningSinceTimestamp = nowTimestamp
                } else {
                    state.runningSinceTimestamp = 0
                }
                return
            }
            state.isRunning = value
            state.runningSinceTimestamp = value ? nowTimestamp : 0
        }
    }

    /// Get ETag for a specific filter UUID
    public func getFilterEtag(_ uuid: String) -> String? {
        autoUpdateState.filterEtags[uuid]
    }

    /// Get Last-Modified header for a specific filter UUID
    public func getFilterLastModified(_ uuid: String) -> String? {
        autoUpdateState.filterLastModified[uuid]
    }

    /// Every stored Last-Modified header, keyed by filter UUID string.
    public var filterLastModified: [String: String] { autoUpdateState.filterLastModified }

    /// Sets both ETag and Last-Modified validators for a filter in a single write.
    @MainActor
    public func setFilterValidators(_ uuid: String, etag: String?, lastModified: String?) async {
        await setFilterValidators([uuid: (etag, lastModified)])
    }

    /// Unix time of the last successful conditional check for a filter UUID.
    public func getFilterLastChecked(_ uuid: String) -> Int64? {
        guard let value = autoUpdateState.filterLastChecked[uuid], value > 0 else { return nil }
        return value
    }

    /// Records successful per-filter checks with one write so a retried apply
    /// can resume from the lists that actually failed.
    @MainActor
    public func setFilterLastChecked(_ times: [String: Int64]) async {
        guard !times.isEmpty else { return }
        await updateAutoUpdateState { state in
            for (uuid, time) in times {
                state.filterLastChecked[uuid] = time
            }
        }
    }

    /// Unix time of the last successful update check for a userscript UUID.
    public func getScriptLastChecked(_ uuid: String) -> Int64? {
        guard let value = autoUpdateState.scriptLastChecked[uuid], value > 0 else { return nil }
        return value
    }

    /// Records successful per-script checks with one write so Apply can skip
    /// scripts already verified inside the auto-update interval (#646).
    @MainActor
    public func setScriptLastChecked(_ times: [String: Int64]) async {
        guard !times.isEmpty else { return }
        await updateAutoUpdateState { state in
            for (uuid, time) in times {
                state.scriptLastChecked[uuid] = time
            }
        }
    }

    @MainActor
    func removeScriptLastChecked(ids: Set<String>) async {
        guard !ids.isEmpty else { return }
        await updateAutoUpdateState { state in
            for id in ids {
                state.scriptLastChecked.removeValue(forKey: id)
            }
        }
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
                if let etag = update.etag {
                    state.filterEtags[uuid] = etag
                } else {
                    state.filterEtags.removeValue(forKey: uuid)
                }

                if let lastModified = update.lastModified {
                    state.filterLastModified[uuid] = lastModified
                } else {
                    state.filterLastModified.removeValue(forKey: uuid)
                }
            }
            for (uuid, time) in checkedTimes {
                state.filterLastChecked[uuid] = time
            }
        }
    }

    /// Batch-updates validators for multiple filters with one persisted write.
    @MainActor
    public func setFilterValidators(_ updates: [String: (etag: String?, lastModified: String?)]) async {
        guard !updates.isEmpty else { return }
        await updateAutoUpdateState { state in
            for (uuid, update) in updates {
                if let etag = update.etag {
                    state.filterEtags[uuid] = etag
                } else {
                    state.filterEtags.removeValue(forKey: uuid)
                }

                if let lastModified = update.lastModified {
                    state.filterLastModified[uuid] = lastModified
                } else {
                    state.filterLastModified.removeValue(forKey: uuid)
                }
            }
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

    @MainActor
    public func recordAutoUpdateTaskScheduleAttempt(
        _ kind: AutoUpdateDiagnosticTaskKind,
        result: AutoUpdateDiagnosticResult,
        error: String? = nil
    ) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) { diagnostics in
            diagnostics.lastScheduleAttemptTime = timestamp
            diagnostics.lastScheduleResult = result.rawValue
            diagnostics.lastScheduleError = error ?? ""
        }
    }

    @MainActor
    public func recordAutoUpdateTaskStart(_ kind: AutoUpdateDiagnosticTaskKind) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) { diagnostics in
            diagnostics.lastStartTime = timestamp
        }
    }

    @MainActor
    public func recordAutoUpdateTaskCompletion(
        _ kind: AutoUpdateDiagnosticTaskKind,
        result: AutoUpdateDiagnosticResult
    ) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) { diagnostics in
            diagnostics.lastCompletionTime = timestamp
            diagnostics.lastCompletionResult = result.rawValue
        }
    }

    @MainActor
    public func recordAutoUpdateTaskExpiration(_ kind: AutoUpdateDiagnosticTaskKind) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) { diagnostics in
            diagnostics.lastExpirationTime = timestamp
        }
    }

    @MainActor
    public func recordAutoUpdateForegroundCatchUp(reason: AutoUpdateDiagnosticResult) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateAutoUpdateState { state in
            state.lastForegroundCatchUpTime = timestamp
            state.lastForegroundCatchUpReason = reason.rawValue
        }
    }

    private static func currentUnixTimestamp() -> Int64 {
        Int64(Date().timeIntervalSince1970)
    }

    private func backgroundTaskDiagnosticsSnapshot(
        from diagnostics: Wblock_Data_BackgroundTaskDiagnostics
    ) -> BackgroundTaskDiagnosticsSnapshot {
        BackgroundTaskDiagnosticsSnapshot(
            lastScheduleAttemptTime: diagnostics.lastScheduleAttemptTime,
            lastScheduleResult: diagnostics.lastScheduleResult,
            lastScheduleError: diagnostics.lastScheduleError,
            lastStartTime: diagnostics.lastStartTime,
            lastCompletionTime: diagnostics.lastCompletionTime,
            lastCompletionResult: diagnostics.lastCompletionResult,
            lastExpirationTime: diagnostics.lastExpirationTime
        )
    }

    @MainActor
    private func updateBackgroundTaskDiagnostics(
        _ kind: AutoUpdateDiagnosticTaskKind,
        mutate: @escaping @Sendable (inout Wblock_Data_BackgroundTaskDiagnostics) -> Void
    ) async {
        await updateAutoUpdateState { state in
            switch kind {
            case .appRefresh:
                mutate(&state.bgAppRefresh)
            case .processing:
                mutate(&state.bgProcessing)
            }
        }
    }

    @MainActor
    private func updateAutoUpdateState(
        _ body: @escaping @Sendable (inout Wblock_Data_AutoUpdateMetadata) -> Void
    ) async {
        let generation = storageGeneration
        let directory = getDataDirectoryURL()
        let seedSnapshot = appData.autoUpdate
        do {
            let outcome = try await diskStore.mutateAutoUpdateState(
                in: directory,
                seed: { seedSnapshot },
                body
            )
            guard storageGeneration == generation else { return }
            autoUpdateState = outcome.state
            lastLoadedAutoUpdateStamp = outcome.stamp
        } catch {
            guard storageGeneration == generation else { return }
            // Keep in-memory state responsive even if the sidecar lock fails transiently.
            var fallback = autoUpdateState
            body(&fallback)
            autoUpdateState = AutoUpdateStateStore.volatileCopy(from: fallback)
            logger.error("⚠️ Failed to persist auto-update sidecar: \(error.localizedDescription)")
        }
    }

    @MainActor
    private func refreshAutoUpdateStateFromDiskIfNeeded(forceRead: Bool = false) async {
        let directory = getDataDirectoryURL()
        let currentStamp = await diskStore.autoUpdateStamp(in: directory)
        if !forceRead, currentStamp == lastLoadedAutoUpdateStamp {
            return
        }
        if let loaded = await diskStore.readAutoUpdateState(in: directory) {
            autoUpdateState = loaded.state
            lastLoadedAutoUpdateStamp = loaded.stamp
        } else {
            autoUpdateState = AutoUpdateStateStore.volatileCopy(from: appData.autoUpdate)
            lastLoadedAutoUpdateStamp = nil
        }
    }

    // MARK: - Zapper Rules

    /// Returns sorted hostnames that have a zapper rule or a kill switch. A disabled
    /// host with no rules still counts, so its switch syncs and backs up.
    public func getZapperDomains() -> [String] {
        appData.extensionData.zapperRulesByHost
            .filter { !$0.value.selectors.isEmpty || $0.value.disabled }
            .map { $0.key }
            .sorted()
    }

    /// Returns the selectors array for a given hostname, filtered for non-empty entries.
    public func getZapperRules(forHost host: String) -> [String] {
        guard let ruleList = appData.extensionData.zapperRulesByHost[host] else { return [] }
        return ruleList.selectors.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Applicable parent/www rules are read-only here; never merge them into stored selectors.
    public func getInheritedZapperRules(forHost host: String) -> [String] {
        let selectors = appData.extensionData.zapperRulesByHost
            .filter { key, value in
                key != host && !value.disabled
                    && ZapperContentBlockerRuleGenerator.applies(storedHost: key, toHost: host)
            }
            .values.flatMap { $0.selectors }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Array(Set(selectors)).sorted()
    }

    /// Sets/replaces rules for a host. If rules are empty, removes the key.
    /// Preserves the host's `disabled` flag so content-script syncs cannot reset it.
    @MainActor
    public func setZapperRules(forHost host: String, rules: [String]) async {
        let filtered = rules.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        await updateDataImmediately { data in
            let existing = data.extensionData.zapperRulesByHost[host]
            if filtered.isEmpty {
                guard existing != nil else { return }
                var empty = Wblock_Data_ZapperRuleList()
                empty.disabled = existing?.disabled ?? false
                data.extensionData.zapperRulesByHost[host] = empty.disabled ? empty : nil
            } else {
                if let existing,
                   existing.selectors == filtered,
                   existing.pendingDeletions.isEmpty {
                    return
                }
                var ruleList = Wblock_Data_ZapperRuleList()
                ruleList.selectors = filtered
                ruleList.disabled = existing?.disabled ?? false
                data.extensionData.zapperRulesByHost[host] = ruleList
            }
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    /// Batched form of setZapperRules / deleteAllZapperRules / setZapperRulesDisabled
    /// for restore and sync paths. Performs one atomic disk write instead of one per host.
    /// - hostsToDelete: hosts whose selectors are moved to pendingDeletions (same as deleteAllZapperRules)
    /// - rulesByHost: hosts whose selectors are replaced (same as setZapperRules)
    /// - disabledByHost: per-host kill-switch values applied after the replacements (nil leaves untouched)
    @MainActor
    public func applyZapperRulesBatch(
        hostsToDelete: [String] = [],
        rulesByHost: [String: [String]],
        disabledByHost: [String: Bool]? = nil
    ) async {
        let filteredRules = rulesByHost.mapValues { rules in
            rules.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        await updateDataImmediately { data in
            var changed = false
            for host in hostsToDelete {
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
                    if let existing,
                       existing.selectors == filtered,
                       existing.pendingDeletions.isEmpty {
                        continue
                    }
                    var ruleList = Wblock_Data_ZapperRuleList()
                    ruleList.selectors = filtered
                    ruleList.disabled = existing?.disabled ?? false
                    data.extensionData.zapperRulesByHost[host] = ruleList
                }
                changed = true
            }
            if let disabledByHost {
                for (host, disabled) in disabledByHost {
                    var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
                    guard ruleList.disabled != disabled else { continue }
                    ruleList.disabled = disabled
                    Self.storeZapperRuleList(ruleList, forHost: host, in: &data)
                    changed = true
                }
            }
            if changed {
                data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
            }
        }
    }

    /// Replaces a saved selector in place, preserving site state and retiring the old selector.
    /// The disk transaction checks the original again so a stale editor cannot recreate a deleted rule.
    @MainActor
    public func replaceZapperRule(_ original: String, with replacement: String, forHost host: String) async -> Bool {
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
            if !rules.pendingDeletions.contains(original) {
                rules.pendingDeletions.append(original)
            }
            data.extensionData.zapperRulesByHost[host] = rules
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
        let rules = getZapperRules(forHost: host)
        return saved && outcome.wasReplaced && rules.contains(replacement) && !rules.contains(original)
    }

    /// Applies an extension snapshot and acknowledges app-side deletions in one disk transaction.
    /// Pending native changes win over a stale browser snapshot, including newly edited selectors.
    @MainActor
    public func synchronizeZapperRules(forHost host: String, rules incoming: [String]) async -> [String]? {
        let incoming = incoming.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let saved = await updateDataImmediately { data in
            var rules = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            let deleted = Set(rules.pendingDeletions)
            var seen = Set<String>()
            let candidates = deleted.isEmpty ? incoming : rules.selectors + incoming
            rules.selectors = candidates.filter { !deleted.contains($0) && seen.insert($0).inserted }
            rules.pendingDeletions.removeAll()
            if rules.selectors.isEmpty && !rules.disabled {
                data.extensionData.zapperRulesByHost.removeValue(forKey: host)
            } else {
                data.extensionData.zapperRulesByHost[host] = rules
            }
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
        return saved ? getZapperRules(forHost: host) : nil
    }

    /// Applies a browser-side edit as a delta in one disk transaction. Removed selectors
    /// become pending deletions, and added selectors cancel their pending deletion.
    /// Returns the host's rules after the write, or nil when the write failed.
    @MainActor
    public func applyZapperRuleDelta(forHost host: String, added: [String], removed: [String]) async -> [String]? {
        let added = added.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let removed = removed.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let saved = await updateDataImmediately { data in
            var rules = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            let original = rules
            for selector in removed {
                rules.selectors.removeAll { $0 == selector }
                if !rules.pendingDeletions.contains(selector) { rules.pendingDeletions.append(selector) }
            }
            for selector in added {
                rules.pendingDeletions.removeAll { $0 == selector }
                if !rules.selectors.contains(selector) { rules.selectors.append(selector) }
            }
            guard rules != original else { return }
            Self.storeZapperRuleList(rules, forHost: host, in: &data)
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
        return saved ? getZapperRules(forHost: host) : nil
    }

    /// Removes a single selector. If the selectors array becomes empty, removes the host key
    /// (but keeps it if there are pending deletions the extension hasn't consumed yet).
    @MainActor
    public func deleteZapperRule(_ selector: String, forHost host: String) async {
        await updateDataImmediately { data in
            var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            guard ruleList.selectors.contains(selector) else { return }
            ruleList.selectors.removeAll { $0 == selector }
            if !ruleList.pendingDeletions.contains(selector) { ruleList.pendingDeletions.append(selector) }
            if ruleList.selectors.isEmpty && ruleList.pendingDeletions.isEmpty && !ruleList.disabled {
                data.extensionData.zapperRulesByHost.removeValue(forKey: host)
            } else {
                data.extensionData.zapperRulesByHost[host] = ruleList
            }
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    /// Removes all selectors for a host and records them as pending deletions
    /// so the extension sync handler can filter them out.
    @MainActor
    public func deleteAllZapperRules(forHost host: String) async {
        await updateDataImmediately { data in
            var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            guard !ruleList.selectors.isEmpty else { return }
            ruleList.pendingDeletions = Array(Set(ruleList.pendingDeletions + ruleList.selectors)).sorted()
            ruleList.selectors.removeAll()
            if ruleList.pendingDeletions.isEmpty && !ruleList.disabled {
                data.extensionData.zapperRulesByHost.removeValue(forKey: host)
            } else {
                data.extensionData.zapperRulesByHost[host] = ruleList
            }
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    /// Re-inserts a selector at the given index (clamped to bounds).
    @MainActor
    public func restoreZapperRule(_ selector: String, forHost host: String, at index: Int) async {
        await updateDataImmediately { data in
            var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
            guard !ruleList.selectors.contains(selector) else { return }
            let insertIndex = min(max(index, 0), ruleList.selectors.count)
            ruleList.pendingDeletions.removeAll { $0 == selector }
            ruleList.selectors.insert(selector, at: insertIndex)
            data.extensionData.zapperRulesByHost[host] = ruleList
            data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    /// True when the host's zapper rules are kept but not applied.
    public func isZapperDisabled(forHost host: String) -> Bool {
        appData.extensionData.zapperRulesByHost[host]?.disabled ?? false
    }

    /// Sorted hostnames whose zapper rules are currently disabled, with or without rules.
    public func getDisabledZapperDomains() -> [String] {
        appData.extensionData.zapperRulesByHost
            .filter { $0.value.disabled }
            .map { $0.key }
            .sorted()
    }

    /// Flips the per-host kill switch, including hosts with no saved rules yet.
    @MainActor
    public func setZapperRulesDisabled(_ disabled: Bool, forHost host: String) async {
        await updateDataImmediately { data in
            Self.setZapperRulesDisabled(disabled, forHost: host, in: &data)
        }
    }

    nonisolated static func setZapperRulesDisabled(_ disabled: Bool, forHost host: String, in data: inout Wblock_Data_AppData) {
        var ruleList = data.extensionData.zapperRulesByHost[host] ?? Wblock_Data_ZapperRuleList()
        guard ruleList.disabled != disabled else { return }
        ruleList.disabled = disabled
        storeZapperRuleList(ruleList, forHost: host, in: &data)
        data.extensionData.lastUpdated = Int64(Date().timeIntervalSince1970)
    }

    /// Stores a host's rule list. A host with no selectors, no pending deletions,
    /// and no kill switch has nothing to keep, so its entry is removed.
    nonisolated static func storeZapperRuleList(
        _ ruleList: Wblock_Data_ZapperRuleList,
        forHost host: String,
        in data: inout Wblock_Data_AppData
    ) {
        if ruleList.selectors.isEmpty && ruleList.pendingDeletions.isEmpty && !ruleList.disabled {
            data.extensionData.zapperRulesByHost.removeValue(forKey: host)
        } else {
            data.extensionData.zapperRulesByHost[host] = ruleList
        }
    }

    /// Rules per host with disabled hosts and empty selectors filtered out.
    /// This is the only input rule generation should use.
    public func getActiveZapperRulesByHost() -> [String: [String]] {
        appData.extensionData.zapperRulesByHost.compactMapValues { ruleList in
            guard !ruleList.disabled else { return nil }
            let selectors = ruleList.selectors.filter {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return selectors.isEmpty ? nil : selectors
        }
    }

    public func getUserScriptAllowedHosts() -> [String: [String]] {
        appData.userScriptAllowedHosts.mapValues { $0.hosts }
    }

    public func userScriptSiteAccess(forScriptID id: String) -> UserScriptSiteAccess {
        let list = appData.userScriptAllowedHosts[id]
        return UserScriptSiteAccess(onlySelectedSites: list != nil, hosts: list?.hosts ?? [])
    }

    nonisolated private static func hostList(_ hosts: [String]?) -> Wblock_Data_HostList? {
        hosts.map { hosts in
            var list = Wblock_Data_HostList()
            list.hosts = DisabledSitesNormalizer.normalizedDomains(from: hosts).sorted()
            return list
        }
    }

    @MainActor
    private func updateUserScriptSites(_ mutation: @escaping @Sendable (inout Wblock_Data_AppData) -> Void) async -> Bool {
        let saved = await updateDataImmediately(with: mutation)
        if saved { UserScriptManager.invalidateDocumentStartExecutionCache() }
        return saved
    }

    @MainActor
    @discardableResult
    public func setUserScriptSiteAccess(_ access: UserScriptSiteAccess, forScriptID id: String) async -> Bool {
        await updateUserScriptSites { data in
            guard data.userScripts.contains(where: { $0.id == id }) else { return }
            data.userScriptAllowedHosts[id] = Self.hostList(access.onlySelectedSites ? access.hosts : nil)
        }
    }

    /// Missing cloud fields are legacy payloads, not permission to broaden local access.
    @MainActor
    @discardableResult
    public func applyCloudUserScriptSiteAccess(
        desired: [String: UserScriptSiteAccess], baseline: [String: [String]]
    ) async -> Bool {
        guard !desired.isEmpty else { return true }
        return await updateUserScriptSites { data in
            let survivingIDs = Set(data.userScripts.map(\.id))
            for (id, access) in desired {
                guard survivingIDs.contains(id), data.userScriptAllowedHosts[id]?.hosts == baseline[id] else { continue }
                data.userScriptAllowedHosts[id] = Self.hostList(access.onlySelectedSites ? access.hosts : nil)
            }
        }
    }

    // MARK: - Per-Site Userscript Exceptions

    /// Map of script UUID string -> hosts where that script is disabled.
    public func getUserScriptDisabledHosts() -> [String: [String]] {
        appData.userScriptDisabledHosts.mapValues { $0.hosts }
    }

    /// Hosts where the given script is disabled.
    public func getUserScriptDisabledHosts(forScriptID id: String) -> [String] {
        appData.userScriptDisabledHosts[id]?.hosts ?? []
    }

    /// Replaces the disabled-host list for one script; empty list removes the entry.
    @MainActor
    @discardableResult
    public func setUserScriptDisabledHosts(_ hosts: [String], forScriptID id: String) async -> Bool {
        await updateUserScriptSites { data in
            data.userScriptDisabledHosts[id] = Self.hostList(hosts.isEmpty ? nil : hosts)
        }
    }

    /// Replaces the whole exceptions map (backup restore / cloud sync / migration).
    @MainActor
    public func setAllUserScriptDisabledHosts(_ map: [String: [String]]) async {
        let desired = map.filter { !$0.value.isEmpty }
        guard getUserScriptDisabledHosts() != desired else { return }
        _ = await updateUserScriptSites { data in
            data.userScriptDisabledHosts = desired.compactMapValues(Self.hostList)
        }
    }

    /// Applies Cloud Sync disabled-host changes per script without overwriting a newer
    /// concurrent write. Each targeted key is changed only if the current persisted
    /// value still matches the baseline captured before the remote apply began.
    @MainActor
    @discardableResult
    public func applyCloudUserScriptDisabledHosts(
        desired: [String: [String]],
        baseline: [String: [String]]
    ) async -> Bool {
        guard !desired.isEmpty else { return true }
        return await updateUserScriptSites { data in
            let survivingIDs = Set(data.userScripts.map(\.id))
            for (id, desiredHosts) in desired {
                guard survivingIDs.contains(id) else { continue }
                let currentHosts = data.userScriptDisabledHosts[id]?.hosts ?? []
                let baselineHosts = baseline[id] ?? []
                guard currentHosts == baselineHosts else { continue }

                data.userScriptDisabledHosts[id] = Self.hostList(desiredHosts.isEmpty ? nil : desiredHosts)
            }
        }
    }

    // MARK: - Singleton
    public static let shared = ProtobufDataManager()
    
    // MARK: - Published Properties
    @Published var appData = Wblock_Data_AppData()
    @Published private(set) var autoUpdateState = Wblock_Data_AutoUpdateMetadata()

    @Published public private(set) var isLoading = true
    @Published public private(set) var lastError: Error?

    private let didSaveDataSubject = PassthroughSubject<Void, Never>()
    
    // MARK: - Private Properties
    private let logger = Logger(subsystem: "com.skula.wBlock", category: "ProtobufDataManager")
    private let fileManager = FileManager.default
    private let diskStore = ProtobufDiskStore()
    private let dataDirectoryOverride: URL?
    private let dataFileName = "wblock_data.pb"
    private let backupFileName = "wblock_data_backup.pb"
    private let dataVersionFileName = "wblock_data.version"
    private var lastLoadedDataFileModificationDate: Date?
    private var lastLoadedDataVersion: Int64 = 0
    private var lastLoadedAutoUpdateStamp: AutoUpdateStateStore.Stamp?
    private var initialLoadTask: Task<Void, Never>?
    /// Incremented before reset starts. Every asynchronous writer validates this token both
    /// before disk I/O and before publishing its result.
    private var storageGeneration: UInt64 = 0

    /// Returns the most recent app data snapshot from disk if available; otherwise, returns the in-memory value.
    /// This helps avoid clobbering concurrent writes from other processes that share the app group file.
    func latestAppDataSnapshot(forceReadFromDisk: Bool = false) async -> Wblock_Data_AppData {
        await refreshAutoUpdateStateFromDiskIfNeeded(forceRead: forceReadFromDisk)
        let currentModDate = await diskStore.modificationDate(for: dataFileURL)
        let currentVersion = await diskStore.dataVersion(for: dataVersionFileURL)

        // If nothing changed on disk, avoid redundant decode work.
        if !forceReadFromDisk,
            let currentModDate,
            currentModDate == lastLoadedDataFileModificationDate,
            currentVersion == lastLoadedDataVersion
        {
            return appData
        }

        // Try to read the persisted file first to incorporate recent writes from extensions or helper processes.
        if await diskStore.fileExists(at: dataFileURL),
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
            lastLoadedDataFileModificationDate = loaded.modificationDate ?? currentModDate
            lastSavedData = loaded.rawData
            lastLoadedDataVersion = currentVersion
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
        guard let currentModDate = await diskStore.modificationDate(for: dataFileURL) else {
            return false
        }
        let currentVersion = await diskStore.dataVersion(for: dataVersionFileURL)
        if !forceRead,
            let lastLoaded = lastLoadedDataFileModificationDate,
            lastLoaded == currentModDate,
            currentVersion == lastLoadedDataVersion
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
                    mergePersistedChanges(in: &appData, comparedTo: previous, from: loaded.appData)
                } else {
                    appData = loaded.appData
                }
            }
            lastSavedData = loaded.rawData
            lastLoadedDataFileModificationDate = loaded.modificationDate ?? currentModDate
            lastLoadedDataVersion = currentVersion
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
    
    // File URLs
    private lazy var dataFileURL: URL = {
        getDataDirectoryURL().appendingPathComponent(dataFileName)
    }()
    
    private lazy var backupFileURL: URL = {
        getDataDirectoryURL().appendingPathComponent(backupFileName)
    }()

    private lazy var dataVersionFileURL: URL = {
        getDataDirectoryURL().appendingPathComponent(dataVersionFileName)
    }()
    
    // MARK: - Initialization
    init(
        dataDirectoryOverride: URL? = nil,
        startInitialLoad: Bool = true
    ) {
        self.dataDirectoryOverride = dataDirectoryOverride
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
    public static func makeIsolatedForTesting(
        dataDirectoryURL: URL
    ) -> ProtobufDataManager {
        ProtobufDataManager(
            dataDirectoryOverride: dataDirectoryURL,
            startInitialLoad: false
        )
    }
    #endif

    /// Waits for the initial protobuf load to complete.
    public func waitUntilLoaded() async {
        if let task = initialLoadTask {
            await task.value
            return
        }

        // Fallback (shouldn't happen): suspend until initial load flips `isLoading`.
        while isLoading {
            await Task.yield()
        }
    }

    // MARK: - Helper Methods

    /// Generic helper method to reduce boilerplate in setter methods
    /// Updates appData using a closure and saves the changes
    @MainActor
    private func updateData(with block: (inout Wblock_Data_AppData) -> Void) async {
        var updatedData = await latestAppDataSnapshot()
        block(&updatedData)
        appData = updatedData
        saveData()
    }

    /// Writes immediately for cross-process paths that need deterministic visibility.
    @MainActor
    @discardableResult
    func updateDataImmediately(
        userScriptsAreAuthoritative: Bool = false,
        explicitlyDeletedFilterIDs: Set<String> = [],
        with block: @escaping @Sendable (inout Wblock_Data_AppData) -> Void
    ) async -> Bool {
        pendingSaveTask?.cancel()
        let writeGeneration = storageGeneration
        let pendingSnapshot = appData
        let pendingBaseline = lastSavedData

        do {
            guard writeGeneration == storageGeneration else { return false }
            let mutation = try await diskStore.mutateAppDataAtomically(
                at: dataFileURL,
                backupURL: backupFileURL,
                versionURL: dataVersionFileURL,
                mutate: block
            )
            guard writeGeneration == storageGeneration else { return false }
            var finalAppData = mutation.appData
            var finalRawData = mutation.rawData
            var finalModificationDate = mutation.modificationDate
            var finalVersion = mutation.version
            var didWrite = mutation.didWrite

            // The immediate mutation read the disk snapshot, but the actor may also
            // have unsaved in-memory changes in another field. Rebase those changes
            // over the mutation and persist the combined result instead of dropping
            // them when appData is replaced below.
            // Decoding the baseline is a cache hit; comparing structs avoids a
            // main-actor serialization pass on every save.
            if let pendingBaseline,
               let previousSnapshot = try? decodeAppData(pendingBaseline),
               previousSnapshot != pendingSnapshot {
                var rebased = pendingSnapshot
                mergePersistedChanges(
                    in: &rebased,
                    comparedTo: previousSnapshot,
                    from: mutation.appData,
                    explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs
                )
                if userScriptsAreAuthoritative {
                    // Replacement/removal already carries the manager’s complete collection.
                    // Preserve pending host changes only for scripts that still exist.
                    rebased.userScripts = mutation.appData.userScripts
                    let survivingIDs = Set(rebased.userScripts.map(\.id))
                    rebased.userScriptDisabledHosts = rebased.userScriptDisabledHosts.filter {
                        survivingIDs.contains($0.key)
                    }
                    rebased.userScriptAllowedHosts = rebased.userScriptAllowedHosts.filter {
                        survivingIDs.contains($0.key)
                    }
                }
                if let result = try await diskStore.writeAppDataIfChanged(
                    appData: rebased,
                    previousData: mutation.rawData,
                    explicitlyDeletedFilterIDs: explicitlyDeletedFilterIDs,
                    to: dataFileURL,
                    backupURL: backupFileURL,
                    versionURL: dataVersionFileURL
                ) {
                    finalAppData = result.appData
                    finalRawData = result.rawData
                    finalModificationDate = result.modificationDate
                    finalVersion = result.version
                    didWrite = didWrite || result.didWrite
                }
            }

            guard writeGeneration == storageGeneration else { return false }
            appData = finalAppData
            lastSavedData = finalRawData
            lastLoadedDataFileModificationDate = finalModificationDate
            lastLoadedDataVersion = finalVersion
            lastError = nil

            if didWrite {
                logger.info("✅ Saved protobuf data (\(finalRawData.count) bytes)")
                didSaveDataSubject.send()
            }
            return true
        } catch {
            logger.error("❌ Failed to save data immediately: \(error.localizedDescription)")
            lastError = error
            return false
        }
    }
    
    // MARK: - Data Directory Setup
    private func setupDataDirectory() {
        let dataDir = getDataDirectoryURL()
        if !fileManager.fileExists(atPath: dataDir.path) {
            do {
                try fileManager.createDirectory(at: dataDir, withIntermediateDirectories: true)
                logger.info("✅ Created data directory: \(dataDir.path)")
            } catch {
                logger.error("❌ Failed to create data directory: \(error)")
            }
        }
    }

    /// Returns the protobuf data directory in the shared app group container.
    /// Exposed for filesystem observation in clients that need cross-process change detection.
    public func protobufDataDirectoryURL() -> URL? {
        getDataDirectoryURL()
    }
    
    private func getDataDirectoryURL() -> URL {
        if let dataDirectoryOverride {
            return dataDirectoryOverride
        }
        if let containerURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) {
            return containerURL.appendingPathComponent("ProtobufData")
        } else {
            // Fallback to app support directory
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            return appSupport.appendingPathComponent("wBlock").appendingPathComponent("ProtobufData")
        }
    }

    // MARK: - Data Loading
    public func loadData() async {
        isLoading = true

        do {
            // Load protobuf data
            if await diskStore.fileExists(at: dataFileURL) {
                let loaded = try await diskStore.readAppData(from: dataFileURL)
                let dataVersion = await diskStore.dataVersion(for: dataVersionFileURL)

                appData = loaded.appData
                lastSavedData = loaded.rawData
                lastLoadedDataFileModificationDate = loaded.modificationDate
                lastLoadedDataVersion = dataVersion
                lastError = nil

                logger.info("✅ Loaded protobuf data (\(loaded.rawData.count) bytes)")

                // Persist identity repairs once; future reads no longer need a fallback.
                var needsSave = loaded.identitiesRepaired
                if needsSave { logger.warning("Repaired invalid or noncanonical persisted record identifiers") }
                // Migrate BPC userscript from gitflic to Greasy Fork
                let oldBpcURL = "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=userscript%2Fbpc.en.user.js"
                let newBpcURL = "https://greasyfork.org/scripts/542351-bypass-paywalls-clean-en/code/Bypass%20Paywalls%20Clean%20(EN).user.js"
                if let bpcIndex = appData.userScripts.firstIndex(where: { $0.url == oldBpcURL }) {
                    appData.userScripts[bpcIndex].url = newBpcURL
                    logger.info("🔄 Migrated BPC userscript URL from gitflic to Greasy Fork")
                    needsSave = true
                }

                // Migrate the built-in BPC filter list from gitflic; a user-added list keeps its URL (#871).
                let oldBpcFilterURL = "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=bpc-paywall-filter.txt"
                let newBpcFilterURL = "https://pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev/bpc-paywall-filter.txt"
                if let bpcFilterIndex = appData.filterLists.firstIndex(where: { $0.url == oldBpcFilterURL && !$0.isCustom }) {
                    appData.filterLists[bpcFilterIndex].url = newBpcFilterURL
                    logger.info("🔄 Migrated BPC filter list URL from gitflic to Cloudflare proxy")
                    needsSave = true
                }

                if needsSave {
                    await saveDataImmediately()
                }
            } else {
                try await loadOrInitializeMissingMain()
            }
            
        } catch {
            logger.error("❌ Failed to load data: \(error)")
            lastError = error

            await recoverAfterLoadFailure()
        }

        await refreshAutoUpdateStateFromDiskIfNeeded(forceRead: true)
        isLoading = false
    }
    
    private func recoverAfterLoadFailure() async {
        do {
            guard let recovered = try await diskStore.recoverCorruptMain(
                dataURL: dataFileURL,
                backupURL: backupFileURL,
                versionURL: dataVersionFileURL,
                fallbackAppData: makeDefaultData()
            ) else {
                try await loadOrInitializeMissingMain()
                return
            }

            appData = recovered.appData
            lastSavedData = recovered.rawData
            lastLoadedDataFileModificationDate = recovered.modificationDate
            lastLoadedDataVersion = recovered.version
            lastError = nil

            if recovered.recoveredFromBackup {
                logger.warning("Recovered corrupt protobuf data from last-known-good backup")
            }
        } catch {
            logger.error("❌ Failed to recover protobuf data: \(error)")
            if await diskStore.fileExists(at: dataFileURL) {
                // The main file still exists, so recovery failed before confirming
                // corruption (for example a transient read error). Do not overwrite it.
                lastError = error
            } else {
                _ = await createDefaultData()
            }
        }
    }
    
    @MainActor
    @discardableResult
    public func resetToDefaultData(preservingOnboardingCompletion: Bool = false) async -> Bool {
        logger.info("🔄 Resetting protobuf data to default state")
        // The reset deletes the store, which holds the rule-count revision readers compare against.
        // Carry it over, one past the value this process last saw, so the new store never reuses it.
        _ = await refreshFromDiskIfModified()
        let carriedRuleCountsRevision = appData.ruleCounts.revision &+ 1
        storageGeneration &+= 1
        let resetGeneration = storageGeneration
        pendingSaveTask?.cancel()

        do {
            try await diskStore.resetFiles(dataURL: dataFileURL, backupURL: backupFileURL, versionURL: dataVersionFileURL)
        } catch {
            lastError = error
            logger.error("⚠️ Failed to reset protobuf storage: \(error.localizedDescription)")
            return false
        }
        guard storageGeneration == resetGeneration else { return false }
        lastSavedData = nil
        lastLoadedDataFileModificationDate = nil
        lastLoadedDataVersion = 0
        autoUpdateState = Wblock_Data_AutoUpdateMetadata()
        lastLoadedAutoUpdateStamp = nil
        let storageResetResult = await UserScriptStorageManager.shared.reset()
        guard storageGeneration == resetGeneration else { return false }
        let storageResetError = storageResetResult.ok
            ? nil
            : NSError(
                domain: "ProtobufDataManager",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        storageResetResult.error ?? "Failed to reset userscript storage"
                ]
            )
        if let storageResetError {
            logger.error(
                "⚠️ Failed to reset userscript storage during reset: \(storageResetError.localizedDescription)")
        }

        let createdDefaults = await createDefaultData(
            hasCompletedOnboarding: preservingOnboardingCompletion,
            ruleCountsRevision: carriedRuleCountsRevision
        )
        if let storageResetError { lastError = storageResetError }
        return storageGeneration == resetGeneration && createdDefaults && storageResetError == nil
    }

    private func loadOrInitializeMissingMain() async throws {
        let loaded = try await diskStore.initializeIfAbsent(
            appData: makeDefaultData(), dataURL: dataFileURL,
            backupURL: backupFileURL, versionURL: dataVersionFileURL
        )
        appData = loaded.appData
        lastSavedData = loaded.rawData
        lastLoadedDataFileModificationDate = loaded.modificationDate
        lastLoadedDataVersion = loaded.version
        lastError = nil
    }

    @discardableResult
    private func createDefaultData(hasCompletedOnboarding: Bool = false, ruleCountsRevision: Int64 = 0) async -> Bool {
        var defaultData = makeDefaultData(hasCompletedOnboarding: hasCompletedOnboarding)
        defaultData.ruleCounts.revision = ruleCountsRevision
        appData = defaultData
        let saved = await saveDataImmediately()
        if saved {
            logger.info("✅ Created default data")
        } else {
            logger.error("❌ Failed to persist default data")
        }
        return saved
    }

    private func makeDefaultData(hasCompletedOnboarding: Bool = false) -> Wblock_Data_AppData {
        var defaultData = Wblock_Data_AppData()

        // Initialize default settings
        defaultData.settings.hasCompletedOnboarding_p = hasCompletedOnboarding
        defaultData.settings.selectedBlockingLevel = "recommended"
        defaultData.settings.lastUpdateCheck = Int64(Date().timeIntervalSince1970)
        defaultData.settings.showAdvancedFeatures = false
        defaultData.settings.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        defaultData.settings.isBadgeCounterEnabled = true

        // Initialize default auto-update settings
        defaultData.autoUpdate.enabled = true
        defaultData.autoUpdate.intervalHours = 6.0
        defaultData.autoUpdate.lastCheckTime = 0
        defaultData.autoUpdate.lastSuccessfulTime = 0
        defaultData.autoUpdate.nextEligibleTime = 0
        defaultData.autoUpdate.forceNext = false
        defaultData.autoUpdate.isRunning = false
        defaultData.autoUpdate.runningSinceTimestamp = 0

        // Initialize default performance data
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
    private let saveDebounceDelay: AsyncDelay = .milliseconds(500)
    private var lastSavedData: Data?

    public func saveData() {
        pendingSaveTask?.cancel()
        let delay = saveDebounceDelay
        var task: Task<Void, Never>?
        task = Task { @MainActor [weak self] in
            defer {
                if let self, let task, self.pendingSaveTask == task {
                    self.pendingSaveTask = nil
                }
            }
            do {
                try await TaskSleep.sleep(for: delay)
            } catch {
                return
            }
            guard let self else { return }
            await self.performSaveData()
        }
        pendingSaveTask = task
    }

    /// Saves data immediately without debounce delay
    /// Use when changes must be persisted before other cross-process actions
    @MainActor
    @discardableResult
    public func saveDataImmediately() async -> Bool {
        pendingSaveTask?.cancel()
        return await performSaveData()
    }

    @discardableResult
    private func performSaveData() async -> Bool {
        let writeGeneration = storageGeneration
        let snapshot = appData
        let previous = lastSavedData

        guard writeGeneration == storageGeneration else { return false }
        do {
            if let result = try await diskStore.writeAppDataIfChanged(
                appData: snapshot,
                previousData: previous,
                to: dataFileURL,
                backupURL: backupFileURL,
                versionURL: dataVersionFileURL
            ) {
                guard writeGeneration == storageGeneration else { return false }
                if appData == snapshot {
                    appData = result.appData
                } else {
                    mergePersistedChanges(
                        in: &appData,
                        comparedTo: snapshot,
                        from: result.appData
                    )
                }
                lastSavedData = result.rawData
                lastLoadedDataFileModificationDate = result.modificationDate
                lastLoadedDataVersion = result.version
                lastError = nil
                if result.didWrite {
                    logger.info("✅ Saved protobuf data (\(result.rawData.count) bytes)")
                    didSaveDataSubject.send()
                }
            }
            return true
        } catch {
            logger.error("❌ Failed to save data: \(error)")
            lastError = error
            return false
        }
    }
}
