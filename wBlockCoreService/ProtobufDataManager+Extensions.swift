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
        // Deletions are relative to this process's local baseline, not the newest
        // cross-process disk snapshot. Otherwise a concurrently inserted filter that
        // this caller has never seen can be mistaken for a local deletion.
        let localBaseline = appData.filterLists
        let localBaselineByID = Dictionary(localBaseline.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let localBaselineIDs = Set(localBaselineByID.keys)
        let deletedIDs = localBaselineIDs.subtracting(incomingIDs)
        let protoFilterLists = filterLists.map { filter -> Wblock_Data_FilterListData in
            var protoFilterList = Wblock_Data_FilterListData()
            protoFilterList.id = filter.id.uuidString
            protoFilterList.name = filter.name
            protoFilterList.url = filter.url.absoluteString
            protoFilterList.category = mapFilterListCategoryToProto(filter.category)
            protoFilterList.isSelected = filter.isSelected
            // Keep the default absent so a stale metadata save is not mistaken for a preference edit.
            if !filter.updatesAutomatically { protoFilterList.updatesAutomatically = false }
            protoFilterList.autoUpdateOptIn = filter.updatesAutomatically && filter.autoUpdateOptIn
            protoFilterList.description_p = filter.description
            protoFilterList.version = filter.version
            if let sourceRuleCount = filter.sourceRuleCount {
                protoFilterList.sourceRuleCount = Int32(sourceRuleCount)
            }
            protoFilterList.lastUpdated = filter.lastUpdated.map(\.epochSeconds)
                ?? localBaselineByID[protoFilterList.id]?.lastUpdated ?? 0
            protoFilterList.isCustom = shouldPersistCustomFlag(for: filter)
            protoFilterList.userProvidedName = filter.hasUserProvidedName
            protoFilterList.userProvidedDescription = filter.hasUserProvidedDescription
            protoFilterList.excludedSites = filter.excludedSites
            if filter.isCustom {
                protoFilterList.languages = filter.languages
                if let topic = filter.annoyanceTopic { protoFilterList.annoyanceTopic = topic }
            }
            if !filter.selectedSites.isEmpty { protoFilterList.selectedSites.hosts = filter.selectedSites }
            protoFilterList.onlySelectedSites = filter.onlySelectedSites
            if let uniqueRuleCount = filter.uniqueRuleCount {
                protoFilterList.admittedSourceRuleCount = Int32(uniqueRuleCount)
            }
            return protoFilterList
        }
        return await updateDataImmediately(explicitlyDeletedFilterIDs: deletedIDs) { data in
            var merged = protoFilterLists
            mergeFilterListsForPersistence(
                &merged,
                baseline: localBaseline,
                persisted: data.filterLists,
                deletedIDs: deletedIDs
            )
            data.filterLists = merged
        }
    }

    /// Background work may outlive several user edits and disk refreshes. Merge
    /// only metadata changed from the operation snapshot, never the manager's refreshed baseline.
    @discardableResult
    public func updateFilterMetadata(_ filterLists: [FilterList], baseline: [FilterList]) async -> Bool {
        await updateDataImmediately { data in
            FilterMetadataPersistence.merge(filterLists, baseline: baseline, into: &data.filterLists)
        }
    }

    // MARK: - Filter Lists
    public func getFilterLists() -> [FilterList] {
        return appData.filterLists.map { protoData in
            let storedURL = PersistedFilterURL.resolve(protoData.url)
            let category = mapProtoToFilterListCategory(protoData.category)
            let isCustom = normalizedCustomStatus(for: protoData)
                || isInlineUserListURL(storedURL.url.absoluteString)

            return FilterList(
                id: StableRecordIdentifier.uuid(rawValue: protoData.id, namespace: "filter", source: protoData.url.isEmpty ? protoData.name : protoData.url),
                name: protoData.name,
                url: storedURL.url,
                category: category,
                isCustom: isCustom,
                isSelected: protoData.isSelected && storedURL.isUsable,
                updatesAutomatically: protoData.hasUpdatesAutomatically ? protoData.updatesAutomatically : true,
                autoUpdateOptIn: (protoData.hasUpdatesAutomatically ? protoData.updatesAutomatically : true) && protoData.autoUpdateOptIn,
                // Earlier builds stored a placeholder for lists added without one.
                description: hasLegacyCustomDescription(protoData.description_p) ? "" : protoData.description_p,
                version: protoData.version,
                sourceRuleCount: protoData.hasSourceRuleCount ? Int(protoData.sourceRuleCount) : nil,
                lastUpdated: protoData.lastUpdated > 0 ? Date(timeIntervalSince1970: TimeInterval(protoData.lastUpdated)) : nil,
                languages: protoData.languages,
                annoyanceTopic: protoData.hasAnnoyanceTopic ? protoData.annoyanceTopic : nil,
                hasUserProvidedName: protoData.hasUserProvidedName
                    ? protoData.userProvidedName
                    : Self.inferLegacyUserProvidedName(protoData, isCustom: isCustom),
                hasUserProvidedDescription: protoData.hasUserProvidedDescription
                    ? protoData.userProvidedDescription
                    : Self.inferLegacyUserProvidedDescription(protoData, isCustom: isCustom),
                excludedSites: Array(protoData.excludedSites),
                selectedSites: protoData.selectedSites.hosts,
                onlySelectedSites: protoData.hasOnlySelectedSites ? protoData.onlySelectedSites : protoData.hasSelectedSites,
                uniqueRuleCount: protoData.hasAdmittedSourceRuleCount ? Int(protoData.admittedSourceRuleCount) : nil
            )
        }
    }
    
    private static func inferLegacyUserProvidedName(_ protoData: Wblock_Data_FilterListData, isCustom: Bool) -> Bool {
        isCustom && isRemoteFilterURL(protoData.url)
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
        _ = await updateDataImmediately(explicitlyDeletedFilterIDs: [id.uuidString]) { data in
            data.filterLists.removeAll { $0.id == id.uuidString }
        }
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
        if saved { UserScriptManager.invalidateDocumentStartExecutionCache() }
        return saved
    }

    // MARK: - Whitelist Management
    public func getWhitelistedDomains() -> [String] {
        return appData.whitelist.disabledSites
    }
    
    private func persistWhitelistedDomains(_ update: @escaping @Sendable (inout [String]) -> Bool) async {
        await updateDataImmediately { data in
            guard update(&data.whitelist.disabledSites) else { return }
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
        UserScriptManager.invalidateDocumentStartExecutionCache()
    }
    
    public func setWhitelistedDomains(_ domains: [String]) async {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: domains)
        await persistWhitelistedDomains { disabledSites in
            disabledSites = normalized
            return true
        }
    }

    public func setFilterDisabledDomains(_ domains: [String]) async {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: domains)
        await updateDataImmediately { data in
            data.whitelist.filterDisabledSites = normalized
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    public var isNoAutoplayEnabled: Bool {
        appData.whitelist.noAutoplayEnabled
    }

    public var noAutoplayAllowedSites: [String] {
        appData.whitelist.noAutoplayAllowedSites
    }

    public var isGlobalPrivacyControlEnabled: Bool {
        appData.whitelist.globalPrivacyControlEnabled
    }

    private static func safariIsAtLeast(major: Int, minor: Int = 0) -> Bool {
        #if os(macOS)
        let version = Bundle(path: "/Applications/Safari.app")?
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return version.compare("\(major).\(minor)", options: .numeric) != .orderedAscending
        #else
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
        )
        #endif
    }

    /// Safari 17 added DNR `regexSubstitution` for user regex redirects.
    /// Mac Safari updates apart from macOS.
    public static let safariSupportsRegexRedirects: Bool = safariIsAtLeast(major: 17)

    /// Safari 27.3 has its own Global Privacy Control setting, so wBlock's
    /// toggle and header step aside there. Mac Safari updates apart from macOS.
    public static let safariHasGlobalPrivacyControl: Bool = safariIsAtLeast(major: 27, minor: 3)

    @discardableResult
    public func setGlobalPrivacyControlEnabled(_ enabled: Bool) async -> Bool {
        return await updateDataImmediately { data in
            data.whitelist.globalPrivacyControlEnabled = enabled
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    @discardableResult
    public func setNoAutoplayEnabled(_ enabled: Bool) async -> Bool {
        return await updateDataImmediately { data in
            data.whitelist.noAutoplayEnabled = enabled
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    @discardableResult
    public func setNoAutoplayAllowedSites(_ sites: [String]) async -> Bool {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: sites)
        return await updateDataImmediately { data in
            data.whitelist.noAutoplayAllowedSites = normalized
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    public var noAutoplayBlockedSites: [String] {
        appData.whitelist.noAutoplayBlockedSites
    }

    /// Whether media on `host` may autoplay. The per-site lists override the
    /// global switch in both directions, so a site can be set either way no
    /// matter how No Autoplay is configured (#835).
    public func isAutoplayAllowed(onHost host: String) -> Bool {
        HostMatcher.override(host: host, allowedSites: noAutoplayAllowedSites, blockedSites: noAutoplayBlockedSites)
            ?? !isNoAutoplayEnabled
    }

    /// Sets the site's autoplay choice relative to what it would otherwise
    /// inherit from a parent entry or the global switch: a matching value
    /// clears the site's own override.
    @discardableResult
    public func setAutoplayAllowed(_ allowed: Bool, onHost host: String) async -> Bool {
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            return false
        }
        return await updateDataImmediately { data in
            Self.setAutoplayAllowed(allowed, onHost: normalizedHost, in: &data)
        }
    }

    /// Removes an autoplay override (allowed or blocked) for `host`.
    /// By default only removes exact matches for `host` so inherited parent-domain
    /// overrides are preserved; pass `includingParents: true` to clear parent entries too.
    @discardableResult
    public func clearAutoplayOverride(onHost host: String, includingParents: Bool = false) async -> Bool {
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            return false
        }
        return await updateDataImmediately { data in
            let matchesTarget: (String) -> Bool = { entry in
                entry == normalizedHost || (includingParents && normalizedHost.hasSuffix("." + entry))
            }
            let allowed = DisabledSitesNormalizer.normalizedDomains(from: data.whitelist.noAutoplayAllowedSites)
                .filter { !matchesTarget($0) }
            let blocked = DisabledSitesNormalizer.normalizedDomains(from: data.whitelist.noAutoplayBlockedSites)
                .filter { !matchesTarget($0) }
            data.whitelist.noAutoplayAllowedSites = allowed
            data.whitelist.noAutoplayBlockedSites = blocked
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    /// Override classification for `host` against the global Block Autoplay default.
    public func autoplayOverrideState(onHost host: String) -> String {
        guard let allowed = HostMatcher.override(
            host: host,
            allowedSites: noAutoplayAllowedSites,
            blockedSites: noAutoplayBlockedSites
        ) else {
            return "none"
        }
        let blocked = !allowed
        if blocked == isNoAutoplayEnabled { return "dormant" }
        return blocked ? "included" : "excluded"
    }

    private nonisolated static func setAutoplayAllowed(_ allowed: Bool, onHost host: String, in data: inout Wblock_Data_AppData) {
        var allowedSites = Set(DisabledSitesNormalizer.normalizedDomains(from: data.whitelist.noAutoplayAllowedSites))
        var blockedSites = Set(DisabledSitesNormalizer.normalizedDomains(from: data.whitelist.noAutoplayBlockedSites))
        allowedSites.remove(host)
        blockedSites.remove(host)
        let inherited = HostMatcher.override(
            host: host, allowedSites: Array(allowedSites), blockedSites: Array(blockedSites)
        ) ?? !data.whitelist.noAutoplayEnabled
        if allowed != inherited {
            if allowed { allowedSites.insert(host) } else { blockedSites.insert(host) }
        }
        data.whitelist.noAutoplayAllowedSites = Array(allowedSites).sorted()
        data.whitelist.noAutoplayBlockedSites = Array(blockedSites).sorted()
        data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
    }

    /// The combined switch derives its state from the blocking components
    /// (filtering, userscripts, and element zapper). Per-site autoplay is
    /// independent so toggling autoplay never flips wBlock on/off (#1175).
    public func areAllSiteComponentsDisabled(onHost host: String) -> Bool {
        HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)
            || (HostMatcher.isHostDisabled(host: host, disabledSites: filterDisabledSites)
                && areUserScriptsDisabled(onHost: host)
                && isZapperDisabled(forHost: host))
    }

    /// One disk transaction keeps a failed save from changing only some components.
    @discardableResult
    public func setAllSiteComponentsDisabled(
        _ disabled: Bool,
        onHost host: String,
        removingExactWhitelistEntry: Bool = false
    ) async -> Bool {
        guard let host = DisabledSitesNormalizer.normalizedDomain(host) else { return false }
        let saved = await updateDataImmediately { data in
            var whitelist = data.whitelist.disabledSites
            if !disabled && removingExactWhitelistEntry {
                whitelist.removeAll { $0 == host }
            }
            guard !HostMatcher.isHostDisabled(host: host, disabledSites: whitelist) else { return }
            // Site Settings undo only restores overrides for this domain.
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

    @discardableResult
    public func setNoAutoplayBlockedSites(_ sites: [String]) async -> Bool {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: sites)
        return await updateDataImmediately { data in
            data.whitelist.noAutoplayBlockedSites = normalized
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    // MARK: - Userscripts per site

    public var userScriptsDisabledSites: [String] {
        appData.whitelist.userScriptsDisabledSites
    }

    public func areUserScriptsDisabled(onHost host: String) -> Bool {
        guard !host.isEmpty else { return false }
        return HostMatcher.isHostDisabled(host: host, disabledSites: userScriptsDisabledSites)
    }

    @discardableResult
    public func setUserScriptsDisabled(_ disabled: Bool, onHost host: String, includingParents: Bool = false) async -> Bool {
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            return false
        }
        return await updateDataImmediately { data in
            Self.setSiteDisabled(
                disabled,
                onHost: normalizedHost,
                in: &data.whitelist.userScriptsDisabledSites,
                includingParents: includingParents
            )
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    @discardableResult
    public func setUserScriptsDisabledSites(_ sites: [String]) async -> Bool {
        let normalized = DisabledSitesNormalizer.normalizedDomains(from: sites)
        return await updateDataImmediately { data in
            data.whitelist.userScriptsDisabledSites = normalized
            data.whitelist.lastUpdated = Int64(Date().timeIntervalSince1970)
        }
    }

    // MARK: - Rule Count Management

    /// Commits the Safari counts of a compile. A target missing from `countsByBundleIdentifier`
    /// counts as 0, and the total is the sum over `targets`. `approachingIdentifiers` is the
    /// caller's flag set, so a target the caller excluded (a truncated one) stays unflagged.
    /// A target in `keepingStored` takes the count and flag already in the store instead, read
    /// under the same lock, so a blocker whose state is unknown is never claimed as zero.
    ///
    /// The read, the revision bump and the write run under the store's file lock. The revision
    /// is therefore unique across managers and processes, and the write keeps every change another
    /// writer committed. `true` means the commit reached disk. `false` means the commit was not
    /// confirmed: a failure after the file write can still leave the new counts on disk.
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

    /// Tells the app when its in-memory Safari counts may be replaced by the store's. Only the
    /// store revision decides: a rebuild in the same second can change the split without moving
    /// `lastUpdated`. Pure, so the app and the core test run the same rule.
    public struct AppliedRuleCountsSync: Equatable, Sendable {
        /// Store revision the in-memory counts last matched.
        public private(set) var matchedRevision: Int64?
        /// Store revision seen when a commit was refused. Non-nil while the in-memory counts are unsaved.
        public private(set) var refusedAtRevision: Int64?

        public init() {}

        public var isUnsaved: Bool { refusedAtRevision != nil }

        /// Whether the store's current revision should replace the in-memory counts. A run in
        /// progress owns them. While unsaved, the refused revision is not foreign: an echo of an
        /// earlier notification, or a refused write that never reached disk, must not clear the flag.
        public func shouldAdopt(storeRevision: Int64, runInProgress: Bool) -> Bool {
            !runInProgress && storeRevision != (refusedAtRevision ?? matchedRevision)
        }

        /// The in-memory counts now equal the store at this revision: adopted or committed.
        public mutating func matched(storeRevision: Int64) {
            matchedRevision = storeRevision
            refusedAtRevision = nil
        }

        /// A commit was refused. The in-memory counts stay on screen and are unsaved from here.
        public mutating func refused(storeRevision: Int64) {
            refusedAtRevision = storeRevision
        }
    }

    // MARK: - Helper Methods
    private func normalizedCustomStatus(for protoData: Wblock_Data_FilterListData) -> Bool {
        // Current saves include metadata flags and explicit ownership. Only legacy
        // records infer ownership from a category that the user can now change.
        protoData.isCustom || (!protoData.hasUserProvidedName && protoData.category == .custom)
            || isInlineUserListURL(protoData.url) || hasLegacyCustomDescription(protoData.description_p)
    }

    private func shouldPersistCustomFlag(for filter: FilterList) -> Bool {
        filter.isCustom || isInlineUserListURL(filter.url.absoluteString) || hasLegacyCustomDescription(filter.description)
    }

    private func isInlineUserListURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return url.scheme?.lowercased() == "wblock"
            && url.host?.lowercased() == "userlist"
    }

    private func hasLegacyCustomDescription(_ description: String) -> Bool {
        let normalized = description.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "user-added filter list."
            || normalized == "user-added filter list"
            || normalized == "user list."
            || normalized == "user list"
    }

    private func mapProtoToFilterListCategory(_ protoCategory: Wblock_Data_FilterListCategory) -> FilterListCategory {
        switch protoCategory {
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
        case .allowlists: return .custom  // Retired category; its lists are now custom.
        case .scriptBlocking: return .scriptBlocking
        case .scriptFunctionality: return .scriptFunctionality
        case .scriptExperimental: return .scriptExperimental
        case .scriptAppearance: return .scriptAppearance
        case .scriptOther: return .scriptOther
        case .scriptProtection: return .scriptProtection
        case .scriptVideo: return .scriptVideo
        case .scriptReading: return .scriptReading
        case .UNRECOGNIZED(_), .unspecified: return .all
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
    
    @discardableResult
    public func updateUserScripts(
        _ userScripts: [UserScript],
        explicitEnabledStates: [UUID: Bool] = [:]
    ) async -> Bool {
        let incoming = userScripts.map { userScript -> Wblock_Data_UserScriptData in
            var protoUserScript = Wblock_Data_UserScriptData()
            protoUserScript.id = userScript.id.uuidString
            protoUserScript.name = userScript.name
            protoUserScript.url = userScript.url?.absoluteString ?? ""
            protoUserScript.isEnabled = userScript.isEnabled
            protoUserScript.description_p = userScript.description
            protoUserScript.version = userScript.version
            protoUserScript.matches = userScript.matches
            protoUserScript.excludeMatches = userScript.excludeMatches
            protoUserScript.includes = userScript.includes
            protoUserScript.excludes = userScript.excludes
            protoUserScript.runAt = userScript.runAt
            protoUserScript.injectInto = userScript.injectInto
            protoUserScript.grant = userScript.grant
            protoUserScript.isLocal =
                userScript.isLocal || (userScript.url == nil) || (userScript.url?.isFileURL == true)
            protoUserScript.updateURL = protoUserScript.isLocal ? "" : (userScript.updateURL ?? "")
            protoUserScript.downloadURL = protoUserScript.isLocal ? "" : (userScript.downloadURL ?? "")
            protoUserScript.updatesAutomatically = userScript.updatesAutomatically
            protoUserScript.autoUpdateOptIn = userScript.updatesAutomatically && userScript.autoUpdateOptIn
            protoUserScript.isUserStyle = userScript.isUserStyle
            protoUserScript.category = mapFilterListCategoryToProto(userScript.category)
            if let identity = UserScriptImportIdentity.normalized(userScript.localImportIdentity) {
                protoUserScript.localImportIdentity = identity
            } else {
                protoUserScript.clearLocalImportIdentity()
            }
            if let authorOverride = userScript.metadataAuthorOverride {
                protoUserScript.metadataAuthorOverride = authorOverride
            } else {
                protoUserScript.clearMetadataAuthorOverride()
            }
            if let homepageOverride = userScript.metadataHomepageOverride {
                protoUserScript.metadataHomepageOverride = homepageOverride
            } else {
                protoUserScript.clearMetadataHomepageOverride()
            }
            // The script's own update time. Stamping every save made a toggle that
            // ends where it started look like a change (userscript-payload-revision).
            protoUserScript.lastUpdated = userScript.lastUpdated.map(\.epochSeconds) ?? 0
            return protoUserScript
        }
        let explicit = Dictionary(uniqueKeysWithValues: explicitEnabledStates.map { ($0.key.uuidString, $0.value) })
        let knownIDs = Set(appData.userScripts.map(\.id))
        let allowedInsertIDs = Set(incoming.map(\.id).filter { !knownIDs.contains($0) })

        return await updateDataImmediately { data in
            data.userScripts = UserScriptPersistence.merge(
                persisted: data.userScripts,
                incoming: incoming,
                explicitEnabledStates: explicit,
                allowedInsertIDs: allowedInsertIDs
            )
        }
    }

    /// Replaces the userscript collection intentionally. Ordinary upserts must use
    /// `updateUserScripts` so records written by another process are not deleted.
    @discardableResult
    public func replaceUserScripts(_ userScripts: [UserScript]) async -> Bool {
        let incoming = userScripts.map { userScript -> Wblock_Data_UserScriptData in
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
        return await updateDataImmediately(userScriptsAreAuthoritative: true) { data in
            data.userScripts = UserScriptPersistence.replace(with: incoming)
        }
    }

    /// Drops legacy embedded userscript source bodies from protobuf once they have
    /// been migrated to file-backed storage.
    @discardableResult
    public func clearEmbeddedUserScriptContentIfPresent() async -> Bool {
        var updatedData = await latestAppDataSnapshot()
        var didChange = false

        for index in updatedData.userScripts.indices {
            if !updatedData.userScripts[index].content.isEmpty {
                updatedData.userScripts[index].content = ""
                didChange = true
            }
        }

        guard didChange else { return false }

        appData = updatedData
        saveData()
        return true
    }

    // MARK: - Excluded Default UserScript URLs

    public func getExcludedDefaultUserScriptURLs() -> [String] {
        return appData.settings.excludedDefaultUserscriptUrls
    }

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

    // MARK: - UserScript UI State

    public func getUserScriptShowEnabledOnly() -> Bool {
        return appData.settings.userscriptShowEnabledOnly
    }

    public func setUserScriptShowEnabledOnly(_ value: Bool) {
        var updatedData = appData
        updatedData.settings.userscriptShowEnabledOnly = value
        appData = updatedData
        Task { saveData() }
    }
}

// MARK: - UserScript Extension Helper
private extension UserScript {
    func applying(_ configure: (inout UserScript) -> Void) -> UserScript {
        var copy = self
        configure(&copy)
        return copy
    }
}
