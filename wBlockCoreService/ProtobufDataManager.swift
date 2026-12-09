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
    // Older saves kept site entries as typed (e.g. "*.example.com" or "www.youtube.com"),
    // which created duplicate Site Overrides entries and missed literal host checks.
    func normalizeSiteArray(_ array: inout [String]) {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: array)
        if normalized != array {
            array = normalized
            changed = true
        }
    }
    normalizeSiteArray(&data.whitelist.disabledSites)
    normalizeSiteArray(&data.whitelist.filterDisabledSites)
    normalizeSiteArray(&data.whitelist.noAutoplayAllowedSites)
    normalizeSiteArray(&data.whitelist.noAutoplayBlockedSites)
    normalizeSiteArray(&data.whitelist.userScriptsDisabledSites)
    for (id, var hostList) in data.userScriptDisabledHosts {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: hostList.hosts)
        if normalized != hostList.hosts {
            hostList.hosts = normalized
            data.userScriptDisabledHosts[id] = hostList
            changed = true
        }
    }
    for (id, var hostList) in data.userScriptAllowedHosts {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: hostList.hosts)
        if normalized != hostList.hosts {
            hostList.hosts = normalized
            data.userScriptAllowedHosts[id] = hostList
            changed = true
        }
    }
    for index in data.filterLists.indices {
        let excluded = FilterListSiteExclusion.normalizedDomains(from: data.filterLists[index].excludedSites)
        if excluded != data.filterLists[index].excludedSites {
            data.filterLists[index].excludedSites = excluded
            changed = true
        }
        if data.filterLists[index].hasSelectedSites {
            let selected = FilterListSiteExclusion.normalizedDomains(from: data.filterLists[index].selectedSites.hosts)
            if selected != data.filterLists[index].selectedSites.hosts {
                data.filterLists[index].selectedSites.hosts = selected
                changed = true
            }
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
                for selector in incoming.selectors where seen.insert(selector).inserted {
                    existing.selectors.append(selector)
                }
                existing.pendingDeletions = Array(Set(existing.pendingDeletions + incoming.pendingDeletions)).sorted()
                existing.disabled = existing.disabled || incoming.disabled
                mergedZapper[canonical] = existing
            } else {
                mergedZapper[canonical] = incoming
            }
        }
        if zapperChanged {
            data.extensionData.zapperRulesByHost = mergedZapper
            changed = true
        }
    }
    return changed
}

/// Decoding the shared store costs on the order of 100 ms once a few large
/// userscripts are installed, and one save can decode the same bytes several
/// times (disk read, in-memory baseline, rebase read). The app and the Safari
/// extension handlers also re-read the file on every request. Keying a small
/// cache by byte count + SHA-256 digest turns those repeats into a hash lookup
/// and a copy-on-write struct copy without retaining full protobuf byte blobs.
private final class AppDataDecodeCache: @unchecked Sendable {
    static let shared = AppDataDecodeCache()

    private struct Key: Equatable {
        let byteCount: Int
        let digest: SHA256.Digest
    }

    private struct Entry {
        let key: Key
        let appData: Wblock_Data_AppData
        let repaired: Bool
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let capacity = 2

    func decode(_ bytes: Data) throws -> (appData: Wblock_Data_AppData, repaired: Bool) {
        guard !bytes.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let key = Key(byteCount: bytes.count, digest: SHA256.hash(data: bytes))
        if let cached = lookup(key) {
            return (cached.appData, cached.repaired)
        }
        var data = try Wblock_Data_AppData(serializedBytes: bytes)
        let repaired = normalizeAppDataIdentifiers(&data)
        store(Entry(key: key, appData: data, repaired: repaired))
        return (data, repaired)
    }

    /// Records bytes the store just produced from an already normalized value so
    /// the next read of the file we wrote does not decode it again.
    func remember(_ bytes: Data, appData: Wblock_Data_AppData) {
        guard !bytes.isEmpty else { return }
        let key = Key(byteCount: bytes.count, digest: SHA256.hash(data: bytes))
        if lookup(key) != nil { return }
        store(Entry(key: key, appData: appData, repaired: false))
    }

    private func lookup(_ key: Key) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.key == key }) else {
            return nil
        }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry
    }

    private func store(_ entry: Entry) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.key == entry.key }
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
        mergeField(&merged.autoUpdateOptIn, baseline: base.autoUpdateOptIn, persisted: theirs.autoUpdateOptIn)
        if merged.hasUpdatesAutomatically && !merged.updatesAutomatically {
            merged.autoUpdateOptIn = false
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
    mergeField(&autoUpdate.filtersDisabled, baseline: base.filtersDisabled, persisted: theirs.filtersDisabled)
    mergeField(&autoUpdate.userScriptsDisabled, baseline: base.userScriptsDisabled, persisted: theirs.userScriptsDisabled)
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

    func readAppData(from url: URL) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, identitiesRepaired: Bool) {
        let stamp = FileStamp.capture(atPath: url.path)
        let rawData = try Data(contentsOf: url)
        let decoded = try AppDataDecodeCache.shared.decode(rawData)
        return (appData: decoded.appData, rawData: rawData, stamp: stamp, identitiesRepaired: decoded.repaired)
    }

    func writeData(_ data: Data, to url: URL) throws {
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
        stamp: FileStamp?,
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

        if !current.recoveredFromBackup, current.rawData == updatedRawData {
            return (
                appData: workingData,
                rawData: updatedRawData,
                stamp: FileStamp.capture(atPath: dataURL.path),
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
        let nextVersion = dataVersion(for: versionURL) + 1
        try writeDataVersion(nextVersion, to: versionURL)

        return (
            appData: workingData,
            rawData: updatedRawData,
            stamp: FileStamp.capture(atPath: dataURL.path),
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
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, didWrite: Bool)? {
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
                stamp: FileStamp.capture(atPath: dataURL.path),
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

        return (appData: mergedSnapshot, rawData: rawData, stamp: FileStamp.capture(atPath: dataURL.path), didWrite: true)
    }


    func mutateAppDataAtomically<Result: Sendable>(
        at dataURL: URL,
        backupURL: URL,
        versionURL: URL,
        mutate: @Sendable (inout Wblock_Data_AppData) -> Result
    ) throws -> (
        appData: Wblock_Data_AppData,
        rawData: Data,
        stamp: FileStamp?,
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
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, didWrite: Bool)? {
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
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, recoveredFromBackup: Bool)? {
        try withExclusiveFileLock(for: dataURL) {
            guard fileExists(at: dataURL) else { return nil }

            // Only quarantine a file we could read but could not decode. Transient
            // filesystem read errors must surface without moving a potentially valid main.
            let currentStamp = FileStamp.capture(atPath: dataURL.path)
            let currentRawData = try Data(contentsOf: dataURL)
            do {
                let decoded = try AppDataDecodeCache.shared.decode(currentRawData)
                return (
                    decoded.appData,
                    currentRawData,
                    currentStamp,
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
                    FileStamp.capture(atPath: dataURL.path),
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
    ) throws -> (appData: Wblock_Data_AppData, rawData: Data, stamp: FileStamp?, created: Bool) {
        try withExclusiveFileLock(for: dataURL) {
            if fileExists(at: dataURL) {
                let existing = try readAppData(from: dataURL)
                return (
                    existing.appData,
                    existing.rawData,
                    existing.stamp,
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
                    return (decoded.appData, backupRawData, FileStamp.capture(atPath: dataURL.path), false)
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
                FileStamp.capture(atPath: dataURL.path),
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
    public var autoUpdateIntervalHours: Double { appData.autoUpdate.intervalHours }

    /// Whether any selected remote filter list explicitly opted into automatic updates.
    public var hasOptedInAutoUpdateFilters: Bool {
        appData.filterLists.contains { Self.isOptedInAutoUpdateFilter($0) }
    }

    /// Whether any enabled remote userscript explicitly opted into automatic updates.
    public var hasOptedInAutoUpdateUserScripts: Bool {
        appData.userScripts.contains { Self.isOptedInAutoUpdateUserScript($0) }
    }

    public var hasEffectiveFilterAutoUpdate: Bool {
        autoUpdateFiltersEnabled || hasOptedInAutoUpdateFilters
    }

    public var hasEffectiveUserScriptAutoUpdate: Bool {
        autoUpdateUserScriptsEnabled || hasOptedInAutoUpdateUserScripts
    }

    /// True whenever background/scheduled auto-updates have any enabled category
    /// or at least one per-item opt-in to service (#1212).
    public var isAutoUpdateScheduleActive: Bool {
        hasEffectiveFilterAutoUpdate || hasEffectiveUserScriptAutoUpdate
    }

    /// Number of active (selected/enabled) items explicitly opted into automatic updates
    /// while their category automatic-update switch is turned off.
    public var activePerItemAutoUpdateOptInCount: Int {
        let filterCount = autoUpdateFiltersEnabled ? 0 : appData.filterLists.filter(Self.isOptedInAutoUpdateFilter).count
        let scriptCount = autoUpdateUserScriptsEnabled ? 0 : appData.userScripts.filter(Self.isOptedInAutoUpdateUserScript).count
        return filterCount + scriptCount
    }

    private static func isOptedInAutoUpdateFilter(_ filter: Wblock_Data_FilterListData) -> Bool {
        guard filter.isSelected, filter.autoUpdateOptIn else { return false }
        if filter.hasUpdatesAutomatically && !filter.updatesAutomatically { return false }
        guard let scheme = URL(string: filter.url)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func isOptedInAutoUpdateUserScript(_ script: Wblock_Data_UserScriptData) -> Bool {
        guard script.isEnabled, !script.isLocal, script.autoUpdateOptIn else { return false }
        if script.hasUpdatesAutomatically && !script.updatesAutomatically { return false }
        if script.updateURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" { return false }
        let candidates = [script.downloadURL, script.url]
        return candidates.contains { raw in
            guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https"
        }
    }
    /// Stored inverted so proto3 default (false) keeps the macOS background agent enabled.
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
    @MainActor public func setAutoUpdateFiltersDisabled(_ value: Bool) async {
        await updateData { $0.autoUpdate.filtersDisabled = value }
    }
    @MainActor public func setAutoUpdateUserScriptsDisabled(_ value: Bool) async {
        await updateData { $0.autoUpdate.userScriptsDisabled = value }
    }
    @MainActor public func setAutoUpdateCategories(filtersEnabled: Bool, userScriptsEnabled: Bool) async {
        await updateData { data in
            data.autoUpdate.filtersDisabled = !filtersEnabled
            data.autoUpdate.userScriptsDisabled = !userScriptsEnabled
            data.autoUpdate.enabled = filtersEnabled || userScriptsEnabled
        }
    }
    @MainActor public func setAutoUpdateIntervalHours(_ value: Double) async { await updateData { $0.autoUpdate.intervalHours = value } }
    @MainActor public func setBackgroundAgentDisabled(_ value: Bool) async { await updateData { $0.autoUpdate.backgroundAgentDisabled = value } }
    @MainActor public func setAutoUpdateLastCheckTime(_ value: Int64) async { await updateAutoUpdateState { $0.lastCheckTime = value } }
    @MainActor public func setAutoUpdateLastSuccessfulTime(_ value: Int64) async { await updateAutoUpdateState { $0.lastSuccessfulTime = value } }
    @MainActor public func setAutoUpdateNextEligibleTime(_ value: Int64) async { await updateAutoUpdateState { $0.nextEligibleTime = value } }
    @MainActor public func setAutoUpdateForceNext(_ value: Bool) async { await updateAutoUpdateState { $0.forceNext = value } }

    @MainActor
    public func setAutoUpdateIsRunning(_ value: Bool) async {
        let nowTimestamp = Self.currentUnixTimestamp()
        await updateAutoUpdateState { state in
            state.isRunning = value
            state.runningSinceTimestamp = value ? nowTimestamp : 0
        }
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
    @MainActor public func recordAutoUpdateTaskExpiration(_ kind: AutoUpdateDiagnosticTaskKind) async {
        let timestamp = Self.currentUnixTimestamp()
        await updateBackgroundTaskDiagnostics(kind) { $0.lastExpirationTime = timestamp }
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
        DisabledSitesNormalizer.normalizedDomain(host)
            ?? host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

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
        let host = Self.normalizedZapperHost(host)
        guard let ruleList = appData.extensionData.zapperRulesByHost[host] else { return [] }
        return ruleList.selectors.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Applicable parent/www rules are read-only here; never merge them into stored selectors.
    public func getInheritedZapperRules(forHost host: String) -> [String] {
        let host = Self.normalizedZapperHost(host)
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
        await applyZapperRulesBatch(rulesByHost: [host: rules])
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
        let normalizedHostsToDelete = Array(Set(hostsToDelete.map(Self.normalizedZapperHost)))
        var filteredRules: [String: [String]] = [:]
        for rawHost in rulesByHost.keys.sorted() {
            let host = Self.normalizedZapperHost(rawHost)
            let cleaned = (rulesByHost[rawHost] ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if var existing = filteredRules[host] {
                var seen = Set(existing)
                for rule in cleaned where seen.insert(rule).inserted {
                    existing.append(rule)
                }
                filteredRules[host] = existing
            } else {
                filteredRules[host] = cleaned
            }
        }
        let normalizedDisabledByHost: [String: Bool]? = disabledByHost.map { map in
            var result: [String: Bool] = [:]
            for rawHost in map.keys.sorted() {
                let host = Self.normalizedZapperHost(rawHost)
                let disabled = map[rawHost] ?? false
                result[host] = (result[host] ?? false) || disabled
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
            if let normalizedDisabledByHost {
                for (host, disabled) in normalizedDisabledByHost {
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
        let host = Self.normalizedZapperHost(host)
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
        let host = Self.normalizedZapperHost(host)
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

    /// Removes all selectors for a host and records them as pending deletions
    /// so the extension sync handler can filter them out.
    @MainActor
    public func deleteAllZapperRules(forHost host: String) async {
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

    /// Re-inserts a selector at the given index (clamped to bounds).
    @MainActor
    public func restoreZapperRule(_ selector: String, forHost host: String, at index: Int) async {
        let host = Self.normalizedZapperHost(host)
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
        appData.extensionData.zapperRulesByHost[Self.normalizedZapperHost(host)]?.disabled ?? false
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
        let host = Self.normalizedZapperHost(host)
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
    @Published var appData = Wblock_Data_AppData() {
        didSet {
            if appData != oldValue {
                appDataRevision &+= 1
            }
        }
    }
    @Published private(set) var autoUpdateState = Wblock_Data_AutoUpdateMetadata()
    private(set) var appDataRevision: UInt64 = 0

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
    func latestAppDataSnapshot(forceReadFromDisk: Bool = false) async -> Wblock_Data_AppData {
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
        setAppDataIfChanged(updatedData)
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
            var finalStamp = mutation.stamp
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
                    finalStamp = result.stamp
                    didWrite = didWrite || result.didWrite
                }
            }

            guard writeGeneration == storageGeneration else { return false }
            setAppDataIfChanged(finalAppData)
            lastSavedData = finalRawData
            lastLoadedFileStamp = finalStamp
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
        if !fileManager.fileExists(atPath: resolvedDataDirectoryURL.path) {
            do {
                try fileManager.createDirectory(at: resolvedDataDirectoryURL, withIntermediateDirectories: true)
                logger.info("✅ Created data directory: \(self.resolvedDataDirectoryURL.path)")
            } catch {
                logger.error("❌ Failed to create data directory: \(error)")
            }
        }
    }

    /// Returns the protobuf data directory in the shared app group container.
    /// Exposed for filesystem observation in clients that need cross-process change detection.
    public func protobufDataDirectoryURL() -> URL? {
        resolvedDataDirectoryURL
    }

    private static func resolveDataDirectoryURL(override: URL?, fileManager: FileManager) -> URL {
        if let override {
            return override
        }
        if let containerURL = GroupIdentifier.shared.containerURL(for: GroupIdentifier.shared.value, fileManager: fileManager) {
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
        didRecoverToDefaultData = false

        do {
            // Load protobuf data
            if await diskStore.fileExists(at: dataFileURL) {
                let loaded = try await diskStore.readAppData(from: dataFileURL)
                var loadedAppData = loaded.appData

                logger.info("✅ Loaded protobuf data (\(loaded.rawData.count) bytes)")

                // Persist identity repairs once; future reads no longer need a fallback.
                var needsSave = loaded.identitiesRepaired
                if needsSave { logger.warning("Repaired invalid or noncanonical persisted record identifiers") }
                // Migrate BPC userscript from gitflic to Greasy Fork
                let oldBpcURL = "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=userscript%2Fbpc.en.user.js"
                let newBpcURL = "https://greasyfork.org/scripts/542351-bypass-paywalls-clean-en/code/Bypass%20Paywalls%20Clean%20(EN).user.js"
                if let bpcIndex = loadedAppData.userScripts.firstIndex(where: { $0.url == oldBpcURL }) {
                    loadedAppData.userScripts[bpcIndex].url = newBpcURL
                    logger.info("🔄 Migrated BPC userscript URL from gitflic to Greasy Fork")
                    needsSave = true
                }

                // Migrate the built-in BPC filter list from gitflic; a user-added list keeps its URL (#871).
                let oldBpcFilterURL = "https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=bpc-paywall-filter.txt"
                let newBpcFilterURL = "https://pub-d303b9085c0b41b5aa749fc74609d4d9.r2.dev/bpc-paywall-filter.txt"
                if let bpcFilterIndex = loadedAppData.filterLists.firstIndex(where: { $0.url == oldBpcFilterURL && !$0.isCustom }) {
                    loadedAppData.filterLists[bpcFilterIndex].url = newBpcFilterURL
                    logger.info("🔄 Migrated BPC filter list URL from gitflic to Cloudflare proxy")
                    needsSave = true
                }

                setAppDataIfChanged(loadedAppData)
                lastSavedData = loaded.rawData
                lastLoadedFileStamp = loaded.stamp
                lastError = nil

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

            setAppDataIfChanged(recovered.appData)
            lastSavedData = recovered.rawData
            lastLoadedFileStamp = recovered.stamp
            lastError = nil
            didRecoverToDefaultData = !recovered.recoveredFromBackup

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
        lastLoadedFileStamp = nil
        setAutoUpdateStateIfChanged(Wblock_Data_AutoUpdateMetadata())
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
                    setAppDataIfChanged(result.appData)
                } else {
                    var merged = appData
                    mergePersistedChanges(
                        in: &merged,
                        comparedTo: snapshot,
                        from: result.appData
                    )
                    setAppDataIfChanged(merged)
                }
                lastSavedData = result.rawData
                lastLoadedFileStamp = result.stamp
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
