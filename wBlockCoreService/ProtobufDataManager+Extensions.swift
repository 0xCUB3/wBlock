//
//  ProtobufDataManager+Extensions.swift
//  wBlockCoreService
//
//  Created by Alexander Skula on 5/23/25.
//

import Foundation
internal import SwiftProtobuf

// MARK: - Filter List Management
extension ProtobufDataManager {

    @discardableResult
    public func updateFilterLists(_ filterLists: [FilterList]) async -> Bool {
        let incomingIDs = Set(filterLists.map { $0.id.uuidString })
        // Deletions are relative to this process's local baseline so concurrently inserted filters are not dropped.
        let localBaseline = appData.filterLists
        let localBaselineByID = Dictionary(localBaseline.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let deletedIDs = Set(localBaselineByID.keys).subtracting(incomingIDs)
        let protoFilterLists = filterLists.map { filter -> Wblock_Data_FilterListData in
            var proto = Wblock_Data_FilterListData()
            proto.id = filter.id.uuidString
            proto.name = filter.name
            proto.url = filter.url.absoluteString
            proto.category = mapFilterListCategoryToProto(filter.category)
            proto.isSelected = filter.isSelected
            if !filter.updatesAutomatically { proto.updatesAutomatically = false }
            proto.autoUpdateOptIn = filter.updatesAutomatically && filter.autoUpdateOptIn
            proto.description_p = filter.description
            proto.version = filter.version
            if let sourceRuleCount = filter.sourceRuleCount { proto.sourceRuleCount = Int32(sourceRuleCount) }
            proto.lastUpdated = filter.lastUpdated.map(\.epochSeconds) ?? localBaselineByID[proto.id]?.lastUpdated ?? 0
            proto.isCustom = shouldPersistCustomFlag(for: filter)
            proto.userProvidedName = filter.hasUserProvidedName
            proto.userProvidedDescription = filter.hasUserProvidedDescription
            proto.excludedSites = filter.excludedSites
            if filter.isCustom {
                proto.languages = filter.languages
                if let topic = filter.annoyanceTopic { proto.annoyanceTopic = topic }
            }
            if !filter.selectedSites.isEmpty { proto.selectedSites.hosts = filter.selectedSites }
            proto.onlySelectedSites = filter.onlySelectedSites
            if let uniqueRuleCount = filter.uniqueRuleCount { proto.admittedSourceRuleCount = Int32(uniqueRuleCount) }
            return proto
        }
        return await updateDataImmediately(explicitlyDeletedFilterIDs: deletedIDs) { data in
            var merged = protoFilterLists
            mergeFilterListsForPersistence(&merged, baseline: localBaseline, persisted: data.filterLists, deletedIDs: deletedIDs)
            data.filterLists = merged
        }
    }

    @discardableResult
    public func updateFilterMetadata(_ filterLists: [FilterList], baseline: [FilterList]) async -> Bool {
        await updateDataImmediately { FilterMetadataPersistence.merge(filterLists, baseline: baseline, into: &$0.filterLists) }
    }

    public func getFilterLists() -> [FilterList] {
        appData.filterLists.map { protoData in
            let storedURL = PersistedFilterURL.resolve(protoData.url)
            let isCustom = normalizedCustomStatus(for: protoData) || isInlineUserListURL(storedURL.url.absoluteString)
            let updatesAuto = protoData.hasUpdatesAutomatically ? protoData.updatesAutomatically : true
            return FilterList(
                id: StableRecordIdentifier.uuid(rawValue: protoData.id, namespace: "filter", source: protoData.url.isEmpty ? protoData.name : protoData.url),
                name: protoData.name,
                url: storedURL.url,
                category: mapProtoToFilterListCategory(protoData.category),
                isCustom: isCustom,
                isSelected: protoData.isSelected && storedURL.isUsable,
                updatesAutomatically: updatesAuto,
                autoUpdateOptIn: updatesAuto && protoData.autoUpdateOptIn,
                description: hasLegacyCustomDescription(protoData.description_p) ? "" : protoData.description_p,
                version: protoData.version,
                sourceRuleCount: protoData.hasSourceRuleCount ? Int(protoData.sourceRuleCount) : nil,
                lastUpdated: protoData.lastUpdated > 0 ? Date(timeIntervalSince1970: TimeInterval(protoData.lastUpdated)) : nil,
                languages: protoData.languages,
                annoyanceTopic: protoData.hasAnnoyanceTopic ? protoData.annoyanceTopic : nil,
                hasUserProvidedName: protoData.hasUserProvidedName ? protoData.userProvidedName : (isCustom && Self.isRemoteFilterURL(protoData.url)),
                hasUserProvidedDescription: protoData.hasUserProvidedDescription ? protoData.userProvidedDescription : Self.inferLegacyUserProvidedDescription(protoData, isCustom: isCustom),
                excludedSites: Array(protoData.excludedSites),
                selectedSites: protoData.selectedSites.hosts,
                onlySelectedSites: protoData.hasOnlySelectedSites ? protoData.onlySelectedSites : protoData.hasSelectedSites,
                uniqueRuleCount: protoData.hasAdmittedSourceRuleCount ? Int(protoData.admittedSourceRuleCount) : nil
            )
        }
    }

    private static func inferLegacyUserProvidedDescription(_ protoData: Wblock_Data_FilterListData, isCustom: Bool) -> Bool {
        guard isCustom, isRemoteFilterURL(protoData.url) else { return false }
        let description = protoData.description_p.trimmingCharacters(in: .whitespacesAndNewlines)
        return !description.isEmpty && description != "User-added filter list."
    }

    private static func isRemoteFilterURL(_ rawValue: String) -> Bool {
        guard let scheme = URL(string: rawValue)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    public func removeFilterList(withId id: UUID) async {
        _ = await updateDataImmediately(explicitlyDeletedFilterIDs: [id.uuidString]) { $0.filterLists.removeAll { $0.id == id.uuidString } }
    }
    
    // MARK: - Userscripts
    public func getUserScripts(includePersistedContent: Bool = false) -> [UserScript] {
        return UserScriptPersistence.uniqueRecords(appData.userScripts).map { protoData in
            let rawURLString = protoData.url.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedURL = rawURLString.isEmpty ? nil : URL(string: rawURLString)

            // Treat userscripts with no URL (or file URLs) as local imports.
            // This also acts as a migration for older stored entries where `isLocal` may be unset
            // (protobuf defaults booleans to `false` when the field wasn't written).
            let inferredIsLocalFromURL = rawURLString.isEmpty || (parsedURL?.isFileURL == true)
            var script = UserScript(
                id: StableRecordIdentifier.uuid(rawValue: protoData.id, namespace: "script", source: protoData.url.isEmpty ? protoData.name : protoData.url),
                name: protoData.name,
                url: parsedURL,
                content: includePersistedContent ? protoData.content : ""
            )
            script.isEnabled = protoData.isEnabled
            script.lastUpdated = protoData.lastUpdated > 0
                ? Date(timeIntervalSince1970: TimeInterval(protoData.lastUpdated)) : nil
            // Earlier builds stored "Ready to enable" for scripts without a description.
            script.description = protoData.description_p == "Ready to enable" ? "" : protoData.description_p
            script.version = protoData.version
            script.matches = protoData.matches
            script.excludeMatches = protoData.excludeMatches
            script.includes = protoData.includes
            script.excludes = protoData.excludes
            script.runAt = protoData.runAt
            script.injectInto = protoData.injectInto
            script.grant = protoData.grant
            script.isLocal = protoData.isLocal || inferredIsLocalFromURL
            // Legacy local records sometimes retained metadata URLs. Never expose
            // those endpoints to the updater after the record is classified local.
            script.updateURL = script.isLocal || protoData.updateURL.isEmpty ? nil : protoData.updateURL
            script.downloadURL = script.isLocal || protoData.downloadURL.isEmpty ? nil : protoData.downloadURL
            script.updatesAutomatically = protoData.hasUpdatesAutomatically ? protoData.updatesAutomatically : true
            script.autoUpdateOptIn = script.updatesAutomatically && protoData.autoUpdateOptIn
            script.isUserStyle = protoData.isUserStyle
            script.category = protoData.category == .unspecified ? .scripts : mapProtoToFilterListCategory(protoData.category)
            script.localImportIdentity = protoData.hasLocalImportIdentity
                ? UserScriptImportIdentity.normalized(protoData.localImportIdentity)
                : nil
            script.metadataAuthorOverride = protoData.hasMetadataAuthorOverride ? protoData.metadataAuthorOverride : nil
            script.metadataHomepageOverride = protoData.hasMetadataHomepageOverride ? protoData.metadataHomepageOverride : nil
            script.author = script.metadataAuthorOverride
            script.homepage = script.metadataHomepageOverride
            BuiltInUserScripts.applyCredits(to: &script)
            return script
        }
    }
    
    public func updateUserScript(_ userScript: UserScript) async {
        await updateUserScripts([userScript])
    }
    
    public func removeUserScript(withId id: UUID) async {
        let changed = await updateDataImmediately(userScriptsAreAuthoritative: true) { data in
            guard let script = data.userScripts.first(where: { $0.id == id.uuidString }),
                  !BuiltInUserScripts.protectedURLs.contains(script.url)
            else { return }
            data.userScripts.removeAll { $0.id == id.uuidString }
            data.userScriptDisabledHosts.removeValue(forKey: id.uuidString)
            data.userScriptAllowedHosts.removeValue(forKey: id.uuidString)
        }
        if changed {
            UserScriptManager.invalidateDocumentStartExecutionCache()
            // A refused removal of a protected script leaves its record, so its values stay too.
            if !appData.userScripts.contains(where: { $0.id == id.uuidString }) {
                await UserScriptStorageManager.shared.removeValues(forScriptIDs: [id])
            }
        }
    }
    
    /// Deletes only the confirmed IDs, preserving inserts made by other processes.
    /// The caller must retain a survivor before using this for built-in duplicates.
    @discardableResult
    func removeDuplicateUserScripts(withIDs ids: Set<UUID>) async -> Bool {
        let rawIDs = Set(ids.map(\.uuidString))
        let saved = await updateDataImmediately(userScriptsAreAuthoritative: true) { data in
            data.userScripts.removeAll { rawIDs.contains($0.id) }
            for id in rawIDs {
                data.userScriptDisabledHosts.removeValue(forKey: id)
                data.userScriptAllowedHosts.removeValue(forKey: id)
            }
        }
        await removeScriptLastChecked(ids: rawIDs)
        if saved {
            UserScriptManager.invalidateDocumentStartExecutionCache()
            await UserScriptStorageManager.shared.removeValues(forScriptIDs: ids)
        }
        return saved
    }

    // MARK: - Whitelist Management
    public func getWhitelistedDomains() -> [String] { appData.whitelist.disabledSites }
    public var isNoAutoplayEnabled: Bool { appData.whitelist.noAutoplayEnabled }
    public var noAutoplayAllowedSites: [String] { appData.whitelist.noAutoplayAllowedSites }
    public var noAutoplayBlockedSites: [String] { appData.whitelist.noAutoplayBlockedSites }
    public var isGlobalPrivacyControlEnabled: Bool { appData.whitelist.globalPrivacyControlEnabled }
    public var userScriptsDisabledSites: [String] { appData.whitelist.userScriptsDisabledSites }

    @discardableResult
    private func updateWhitelist(_ mutate: @escaping @Sendable (inout Wblock_Data_WhitelistData) -> Void) async -> Bool {
        await updateDataImmediately { data in
            mutate(&data.whitelist)
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    public func setWhitelistedDomains(_ domains: [String]) async {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: domains)
        await updateWhitelist { $0.disabledSites = normalized }
        UserScriptManager.invalidateDocumentStartExecutionCache()
    }

    public func setFilterDisabledDomains(_ domains: [String]) async {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: domains)
        await updateWhitelist { $0.filterDisabledSites = normalized }
    }

    private static func safariIsAtLeast(major: Int, minor: Int = 0) -> Bool {
        #if os(macOS)
        let version = Bundle(path: "/Applications/Safari.app")?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return version.compare("\(major).\(minor)", options: .numeric) != .orderedAscending
        #else
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        #endif
    }

    public static let safariSupportsRegexRedirects: Bool = safariIsAtLeast(major: 17)
    public static let safariHasGlobalPrivacyControl: Bool = safariIsAtLeast(major: 27, minor: 3)

    @discardableResult
    public func setGlobalPrivacyControlEnabled(_ enabled: Bool) async -> Bool {
        await updateWhitelist { $0.globalPrivacyControlEnabled = enabled }
    }

    @discardableResult
    public func setNoAutoplayEnabled(_ enabled: Bool) async -> Bool {
        await updateWhitelist { $0.noAutoplayEnabled = enabled }
    }

    @discardableResult
    public func setNoAutoplayAllowedSites(_ sites: [String]) async -> Bool {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: sites)
        return await updateWhitelist { $0.noAutoplayAllowedSites = normalized }
    }

    @discardableResult
    public func setNoAutoplayBlockedSites(_ sites: [String]) async -> Bool {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: sites)
        return await updateWhitelist { $0.noAutoplayBlockedSites = normalized }
    }

    public func isAutoplayAllowed(onHost host: String) -> Bool {
        HostMatcher.override(host: host, allowedSites: noAutoplayAllowedSites, blockedSites: noAutoplayBlockedSites) ?? !isNoAutoplayEnabled
    }

    @discardableResult
    public func setAutoplayAllowed(_ allowed: Bool, onHost host: String) async -> Bool {
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else { return false }
        return await updateDataImmediately { Self.setAutoplayAllowed(allowed, onHost: normalizedHost, in: &$0) }
    }

    @discardableResult
    public func clearAutoplayOverride(onHost host: String, includingParents: Bool = false) async -> Bool {
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else { return false }
        return await updateWhitelist { whitelist in
            let matchesTarget: (String) -> Bool = { $0 == normalizedHost || (includingParents && normalizedHost.hasSuffix("." + $0)) }
            whitelist.noAutoplayAllowedSites = DisabledSitesNormalizer.normalizedDomains(from: whitelist.noAutoplayAllowedSites).filter { !matchesTarget($0) }
            whitelist.noAutoplayBlockedSites = DisabledSitesNormalizer.normalizedDomains(from: whitelist.noAutoplayBlockedSites).filter { !matchesTarget($0) }
        }
    }

    public func autoplayOverrideState(onHost host: String) -> String {
        guard let allowed = HostMatcher.override(host: host, allowedSites: noAutoplayAllowedSites, blockedSites: noAutoplayBlockedSites) else { return "none" }
        let blocked = !allowed
        if blocked == isNoAutoplayEnabled { return "dormant" }
        return blocked ? "included" : "excluded"
    }

    private nonisolated static func setAutoplayAllowed(_ allowed: Bool, onHost host: String, in data: inout Wblock_Data_AppData) {
        var allowedSites = Set(DisabledSitesNormalizer.normalizedDomains(from: data.whitelist.noAutoplayAllowedSites))
        var blockedSites = Set(DisabledSitesNormalizer.normalizedDomains(from: data.whitelist.noAutoplayBlockedSites))
        allowedSites.remove(host)
        blockedSites.remove(host)
        let inherited = HostMatcher.override(host: host, allowedSites: Array(allowedSites), blockedSites: Array(blockedSites)) ?? !data.whitelist.noAutoplayEnabled
        if allowed != inherited {
            if allowed { allowedSites.insert(host) } else { blockedSites.insert(host) }
        }
        data.whitelist.noAutoplayAllowedSites = allowedSites.sorted()
        data.whitelist.noAutoplayBlockedSites = blockedSites.sorted()
        data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
    }

    public func areAllSiteComponentsDisabled(onHost host: String) -> Bool {
        HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)
            || (HostMatcher.isHostDisabled(host: host, disabledSites: filterDisabledSites)
                && areUserScriptsDisabled(onHost: host)
                && isZapperDisabled(forHost: host))
    }

    @discardableResult
    public func setAllSiteComponentsDisabled(_ disabled: Bool, onHost host: String, removingExactWhitelistEntry: Bool = false) async -> Bool {
        guard let host = DisabledSitesNormalizer.normalizedDomain(host) else { return false }
        let saved = await updateDataImmediately { data in
            var whitelist = data.whitelist.disabledSites
            if !disabled && removingExactWhitelistEntry { whitelist.removeAll { $0 == host } }
            guard !HostMatcher.isHostDisabled(host: host, disabledSites: whitelist) else { return }
            let removedExactWhitelistEntry = whitelist != data.whitelist.disabledSites
            data.whitelist.disabledSites = whitelist
            Self.setSiteDisabled(disabled, onHost: host, in: &data.whitelist.filterDisabledSites, includingParents: !removedExactWhitelistEntry)
            Self.setSiteDisabled(disabled, onHost: host, in: &data.whitelist.userScriptsDisabledSites, includingParents: !removedExactWhitelistEntry)
            Self.setZapperRulesDisabled(disabled, forHost: host, in: &data)
        }
        if saved { UserScriptManager.invalidateDocumentStartExecutionCache() }
        return saved && !HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)
    }

    nonisolated static func setSiteDisabled(_ disabled: Bool, onHost host: String, in sites: inout [String], includingParents: Bool = false) {
        var normalized = Set(DisabledSitesNormalizer.normalizedDomains(from: sites))
        if disabled {
            normalized.insert(host)
        } else {
            normalized = normalized.filter { $0 != host && !(includingParents && host.hasSuffix("." + $0)) }
        }
        sites = normalized.sorted()
    }

    public func areUserScriptsDisabled(onHost host: String) -> Bool {
        !host.isEmpty && HostMatcher.isHostDisabled(host: host, disabledSites: userScriptsDisabledSites)
    }

    @discardableResult
    public func setUserScriptsDisabled(_ disabled: Bool, onHost host: String, includingParents: Bool = false) async -> Bool {
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else { return false }
        return await updateWhitelist {
            Self.setSiteDisabled(disabled, onHost: normalizedHost, in: &$0.userScriptsDisabledSites, includingParents: includingParents)
        }
    }

    @discardableResult
    public func setUserScriptsDisabledSites(_ sites: [String]) async -> Bool {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: sites)
        return await updateWhitelist { $0.userScriptsDisabledSites = normalized }
    }

    // MARK: - Rule Count Management

    @discardableResult
    public func updateAppliedRuleCounts(
        countsByBundleIdentifier: [String: Int],
        approachingIdentifiers: Set<String>,
        targets: [ContentBlockerTargetInfo],
        keepingStored: Set<String> = []
    ) async -> Bool {
        let identifiers = targets.map(\.bundleIdentifier)
        let stamp = Int64(Date().timeIntervalSince1970)
        return await updateDataImmediately { data in
            let stored = data.ruleCounts.ruleCountsByCategory
            let storedApproaching = Set(data.ruleCounts.categoriesApproachingLimit)
            var counts: [String: Int32] = [:]
            var approaching: Set<String> = []
            for id in identifiers {
                if keepingStored.contains(id) {
                    counts[id] = stored[id] ?? 0
                    if storedApproaching.contains(id) { approaching.insert(id) }
                } else {
                    counts[id] = Int32(countsByBundleIdentifier[id] ?? 0)
                    if approachingIdentifiers.contains(id) { approaching.insert(id) }
                }
            }
            data.ruleCounts.lastRuleCount = Int32(counts.values.reduce(0) { $0 + Int($1) })
            data.ruleCounts.ruleCountsByCategory = counts
            data.ruleCounts.categoriesApproachingLimit = approaching.sorted()
            data.ruleCounts.lastUpdated = stamp
            data.ruleCounts.revision += 1
        }
    }

    public struct AppliedRuleCountsSync: Equatable, Sendable {
        public private(set) var matchedRevision: Int64?
        public private(set) var refusedAtRevision: Int64?
        public init() {}
        public var isUnsaved: Bool { refusedAtRevision != nil }
        public func shouldAdopt(storeRevision: Int64, runInProgress: Bool) -> Bool { !runInProgress && storeRevision != (refusedAtRevision ?? matchedRevision) }
        public mutating func matched(storeRevision: Int64) { matchedRevision = storeRevision; refusedAtRevision = nil }
        public mutating func refused(storeRevision: Int64) { refusedAtRevision = storeRevision }
    }

    private func normalizedCustomStatus(for protoData: Wblock_Data_FilterListData) -> Bool {
        protoData.isCustom || (!protoData.hasUserProvidedName && protoData.category == .custom)
            || isInlineUserListURL(protoData.url) || hasLegacyCustomDescription(protoData.description_p)
    }

    private func shouldPersistCustomFlag(for filter: FilterList) -> Bool {
        filter.isCustom || isInlineUserListURL(filter.url.absoluteString) || hasLegacyCustomDescription(filter.description)
    }

    private func isInlineUserListURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return url.scheme?.lowercased() == "wblock" && url.host?.lowercased() == "userlist"
    }

    private func hasLegacyCustomDescription(_ description: String) -> Bool {
        let n = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return n == "user-added filter list." || n == "user-added filter list" || n == "user list." || n == "user list"
    }

    private func mapProtoToFilterListCategory(_ protoCategory: Wblock_Data_FilterListCategory) -> FilterListCategory {
        switch protoCategory {
        case .all, .UNRECOGNIZED(_), .unspecified: return .all
        case .ads: return .ads
        case .privacy: return .privacy
        case .security: return .security
        case .multipurpose: return .multipurpose
        case .annoyances: return .annoyances
        case .experimental: return .experimental
        case .custom, .allowlists: return .custom
        case .foreign: return .foreign
        case .scripts: return .scripts
        case .scriptBlocking: return .scriptBlocking
        case .scriptFunctionality: return .scriptFunctionality
        case .scriptExperimental: return .scriptExperimental
        case .scriptAppearance: return .scriptAppearance
        case .scriptOther: return .scriptOther
        case .scriptProtection: return .scriptProtection
        case .scriptVideo: return .scriptVideo
        case .scriptReading: return .scriptReading
        }
    }

    private func mapFilterListCategoryToProto(_ category: FilterListCategory) -> Wblock_Data_FilterListCategory {
        switch category {
        case .all: return .all
        case .ads: return .ads
        case .privacy: return .privacy
        case .security: return .security
        case .multipurpose: return .multipurpose
        case .annoyances: return .annoyances
        case .experimental: return .experimental
        case .custom: return .custom
        case .foreign: return .foreign
        case .scripts: return .scripts
        case .scriptBlocking: return .scriptBlocking
        case .scriptFunctionality: return .scriptFunctionality
        case .scriptExperimental: return .scriptExperimental
        case .scriptAppearance: return .scriptAppearance
        case .scriptOther: return .scriptOther
        case .scriptProtection: return .scriptProtection
        case .scriptVideo: return .scriptVideo
        case .scriptReading: return .scriptReading
        }
    }

    private func makeProtoUserScript(from userScript: UserScript) -> Wblock_Data_UserScriptData {
        var record = Wblock_Data_UserScriptData()
        record.id = userScript.id.uuidString
        record.name = userScript.name
        record.url = userScript.url?.absoluteString ?? ""
        record.isEnabled = userScript.isEnabled
        record.description_p = userScript.description
        record.version = userScript.version
        record.matches = userScript.matches
        record.excludeMatches = userScript.excludeMatches
        record.includes = userScript.includes
        record.excludes = userScript.excludes
        record.runAt = userScript.runAt
        record.injectInto = userScript.injectInto
        record.grant = userScript.grant
        record.isLocal = userScript.isLocal || userScript.url == nil || userScript.url?.isFileURL == true
        record.updateURL = record.isLocal ? "" : (userScript.updateURL ?? "")
        record.downloadURL = record.isLocal ? "" : (userScript.downloadURL ?? "")
        record.updatesAutomatically = userScript.updatesAutomatically
        record.autoUpdateOptIn = userScript.updatesAutomatically && userScript.autoUpdateOptIn
        record.isUserStyle = userScript.isUserStyle
        record.category = mapFilterListCategoryToProto(userScript.category)
        if let identity = UserScriptImportIdentity.normalized(userScript.localImportIdentity) {
            record.localImportIdentity = identity
        } else {
            record.clearLocalImportIdentity()
        }
        if let authorOverride = userScript.metadataAuthorOverride {
            record.metadataAuthorOverride = authorOverride
        } else {
            record.clearMetadataAuthorOverride()
        }
        if let homepageOverride = userScript.metadataHomepageOverride {
            record.metadataHomepageOverride = homepageOverride
        } else {
            record.clearMetadataHomepageOverride()
        }
        record.lastUpdated = userScript.lastUpdated.map(\.epochSeconds) ?? 0
        return record
    }

    @discardableResult
    public func updateUserScripts(_ userScripts: [UserScript], explicitEnabledStates: [UUID: Bool] = [:]) async -> Bool {
        let incoming = userScripts.map(makeProtoUserScript)
        let explicit = Dictionary(uniqueKeysWithValues: explicitEnabledStates.map { ($0.key.uuidString, $0.value) })
        // Only IDs never observed in `appData` may be inserted; previously seen IDs absent on disk were deleted concurrently.
        let allowedInsertIDs = Set(incoming.map(\.id)).subtracting(seenUserScriptIDs)
        // Upsert only records differing from `appData` or carrying an explicit enabled state.
        let localBaselineByID = Dictionary(appData.userScripts.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let edited = incoming.filter { explicit[$0.id] != nil || localBaselineByID[$0.id] != $0 }

        return await updateDataImmediately { data in
            data.userScripts = UserScriptPersistence.merge(
                persisted: data.userScripts,
                incoming: edited,
                explicitEnabledStates: explicit,
                allowedInsertIDs: allowedInsertIDs
            )
        }
    }

    @discardableResult
    public func replaceUserScripts(_ userScripts: [UserScript]) async -> Bool {
        let incoming = userScripts.map(makeProtoUserScript)
        return await updateDataImmediately(userScriptsAreAuthoritative: true) {
            $0.userScripts = UserScriptPersistence.replace(with: incoming)
        }
    }

    @discardableResult
    public func clearEmbeddedUserScriptContentIfPresent() async -> Bool {
        _ = await refreshFromDiskIfModified()
        var updatedData = appData
        var didChange = false
        for index in updatedData.userScripts.indices where !updatedData.userScripts[index].content.isEmpty {
            updatedData.userScripts[index].content = ""
            didChange = true
        }
        guard didChange else { return false }
        appData = updatedData
        saveData()
        return true
    }

    public func getExcludedDefaultUserScriptURLs() -> [String] { appData.settings.excludedDefaultUserscriptUrls }

    public func addExcludedDefaultUserScriptURL(_ url: String) {
        var updatedData = appData
        guard !updatedData.settings.excludedDefaultUserscriptUrls.contains(url) else { return }
        updatedData.settings.excludedDefaultUserscriptUrls.append(url)
        appData = updatedData
        Task { saveData() }
    }

    public func removeExcludedDefaultUserScriptURL(_ url: String) {
        var updatedData = appData
        updatedData.settings.excludedDefaultUserscriptUrls.removeAll { $0 == url }
        appData = updatedData
        Task { saveData() }
    }

    public func getUserScriptShowEnabledOnly() -> Bool { appData.settings.userscriptShowEnabledOnly }

    public func setUserScriptShowEnabledOnly(_ value: Bool) {
        var updatedData = appData
        updatedData.settings.userscriptShowEnabledOnly = value
        appData = updatedData
        Task { saveData() }
    }
}
