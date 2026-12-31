import Foundation
import SwiftUI
import UniformTypeIdentifiers
import wBlockCoreService

// MARK: - Backup Data Model

struct WBlockBackup: Codable, Sendable {
    var version: Int
    var createdAt: Date
    var appVersion: String
    var filterSelections: [FilterSelection]
    var customFilterLists: [CustomFilterEntry]
    var whitelistedDomains: [String]
    var filterDisabledDomains: [String]
    var noAutoplayEnabled: Bool = false
    var noAutoplayAllowedSites: [String] = []
    var noAutoplayBlockedSites: [String] = []
    var userScriptsDisabledSites: [String] = []
    var zapperRules: [String: [String]]
    var disabledZapperDomains: [String]

    var userScripts: [UserScriptEntry]

    /// App preferences (#629). Optional so backups from older builds still decode.
    var autoUpdateEnabled: Bool? = nil
    var autoUpdateFiltersDisabled: Bool? = nil
    var autoUpdateUserScriptsDisabled: Bool? = nil
    var autoUpdateIntervalHours: Double? = nil
    var lockPortraitOrientation: Bool? = nil
    var appearance: String? = nil
    var appMode: String? = nil
    var blockedRequestCountEnabled: Bool? = nil
    var cosmeticFilteringEnabled: Bool? = nil
    var zapperMenuEnabled: Bool? = nil
    var cosmeticFilteringSites: CosmeticFilteringPreference.Sites? = nil
    var tubeCleanerFeatures: TubeCleanerDeArrowPreference.Features? = nil
    var tubeCleanerDeArrow: TubeCleanerDeArrowPreference.Settings? = nil
    var playerCleanerFeatures: PlayerCleanerPreference.Features? = nil
    var darkReaderFollowsSystemAppearance: Bool? = nil
    var globalPrivacyControlEnabled: Bool? = nil
    var filtersShowEnabledOnly: Bool? = nil
    var userScriptsShowEnabledOnly: Bool? = nil
    var regexRedirectRules: [RegexRedirectPreference.Rule]? = nil
    /// Tracks which 4.0-only Tube Cleaner keys were explicitly present in a decoded backup
    /// so restoring a 3.2.3 backup preserves local 4.0 toggle values.
    var tubeCleanerExplicitNewKeys: Set<String>? = nil
    struct SiteScope: Codable, Sendable {
        var excludedSites: [String]
        var selectedSites: [String]
        var onlySelectedSites: Bool

        static func of(_ list: FilterList) -> SiteScope {
            SiteScope(excludedSites: list.excludedSites, selectedSites: list.selectedSites,
                      onlySelectedSites: list.onlySelectedSites)
        }

        func apply(to list: inout FilterList) {
            list.excludedSites = FilterListSiteExclusion.normalizedDomains(from: excludedSites)
            list.selectedSites = FilterListSiteExclusion.normalizedDomains(from: selectedSites)
            list.onlySelectedSites = onlySelectedSites
        }
    }

    struct FilterSelection: Codable, Sendable {
        var url: String
        var isSelected: Bool
        var updatesAutomatically: Bool?
        var autoUpdateOptIn: Bool? = nil
        var siteScope: SiteScope? = nil
    }

    struct CustomFilterEntry: Codable, Sendable {
        var name: String
        var url: String
        var category: String
        var isSelected: Bool
        var description: String
        var updatesAutomatically: Bool?
        var autoUpdateOptIn: Bool? = nil
        var userProvidedName: Bool?
        var userProvidedDescription: Bool?
        var admittedSourceRuleCount: Int?
        var content: String?
        var siteScope: SiteScope? = nil

        var isUnavailable: Bool {
            URL(string: url)?.scheme == "wblock-invalid-filter"
                && (content == nil || !PersistedFilterURL.resolve(url).isUsable)
        }
    }

    var restoreConfirmation: String {
        let message = String.localizedStringWithFormat(
            NSLocalizedString(
                "Backup from %@ (app v%@, %@ filters). This will replace your current filter selections, whitelist, and element zapper rules.",
                comment: "Restore backup confirmation message"
            ),
            createdAt.formatted(date: .abbreviated, time: .shortened), appVersion, filterSelections.count.formatted()
        )
        let unavailable = customFilterLists.filter(\.isUnavailable).map(\.name)
        guard !unavailable.isEmpty else { return message }
        return message + "\n\n" + String.localizedStringWithFormat(
            NSLocalizedString("The backup has no usable contents for these lists. They will be skipped when restoring. %@", comment: "Warning before restoring an incomplete legacy backup"),
            unavailable.joined(separator: ", ")
        )
    }

    struct UserScriptEntry: Codable, Sendable {
        var id: UUID
        var name: String
        var url: String?
        var isEnabled: Bool
        var description: String
        var version: String
        var matches: [String]
        var excludeMatches: [String]
        var includes: [String]
        var excludes: [String]
        var runAt: String
        var injectInto: String
        var grant: [String]
        var require: [String]
        var resource: [UserScriptResource]
        var resourceContents: [String: String]
        var noframes: Bool
        var isLocal: Bool
        var updateURL: String?
        var downloadURL: String?
        var content: String
        var lastUpdated: Date?
        var updatesAutomatically: Bool
        var autoUpdateOptIn: Bool? = nil
        /// Optional for compatibility with backups created before categories were exported.
        var category: String?
        /// Optional for backups created before stable local-import identities.
        var localImportIdentity: String?

        var disabledHosts: [String]?
        var siteAccess: UserScriptSiteAccess?
        init(userScript: UserScript, disabledHosts: [String] = [], siteAccess: UserScriptSiteAccess = .init()) {
            id = userScript.id
            name = userScript.name
            url = userScript.url?.absoluteString
            isEnabled = userScript.isEnabled
            description = userScript.description
            version = userScript.version
            matches = userScript.matches
            excludeMatches = userScript.excludeMatches
            includes = userScript.includes
            excludes = userScript.excludes
            runAt = userScript.runAt
            injectInto = userScript.injectInto
            grant = userScript.grant
            require = userScript.require
            resource = userScript.resource
            resourceContents = userScript.resourceContents
            noframes = userScript.noframes
            isLocal = userScript.isLocal
            updateURL = userScript.isLocal ? nil : userScript.updateURL
            downloadURL = userScript.isLocal ? nil : userScript.downloadURL
            content = userScript.content
            lastUpdated = userScript.lastUpdated
            updatesAutomatically = userScript.updatesAutomatically
            autoUpdateOptIn = (userScript.updatesAutomatically && userScript.autoUpdateOptIn) ? true : nil
            category = userScript.category.rawValue
            localImportIdentity = userScript.localImportIdentity
            // An empty collection is authoritative; nil belongs only to legacy backups.
            self.disabledHosts = disabledHosts
            self.siteAccess = siteAccess
        }

        var userScript: UserScript {
            var script = UserScript(id: id, name: name, url: url.flatMap(URL.init(string:)), content: content)
            script.isEnabled = isEnabled
            script.description = description
            script.version = version
            script.matches = matches
            script.excludeMatches = excludeMatches
            script.includes = includes
            script.excludes = excludes
            script.runAt = runAt
            script.injectInto = injectInto
            script.grant = grant
            script.require = require
            script.resource = resource
            script.resourceContents = resourceContents
            script.noframes = noframes
            script.isLocal = isLocal || script.url == nil || script.url?.isFileURL == true
            script.updateURL = script.isLocal ? nil : updateURL
            script.downloadURL = script.isLocal ? nil : downloadURL
            script.lastUpdated = lastUpdated
            script.updatesAutomatically = updatesAutomatically
            script.autoUpdateOptIn = updatesAutomatically && (autoUpdateOptIn ?? false)
            script.category = category.flatMap(FilterListCategory.init(rawValue:)) ?? .scripts
            script.localImportIdentity = localImportIdentity
            // Old backups predate the flag; the content always travels with the
            // entry, so re-derive instead of persisting a new schema field.
            script.isUserStyle = UserScript.detectsUserStyle(in: content)
            return script
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, createdAt, appVersion, filterSelections, customFilterLists
        case whitelistedDomains, filterDisabledDomains, noAutoplayEnabled, noAutoplayAllowedSites, noAutoplayBlockedSites
        case userScriptsDisabledSites, zapperRules, disabledZapperDomains, userScripts
        case autoUpdateEnabled, autoUpdateFiltersDisabled, autoUpdateUserScriptsDisabled, autoUpdateIntervalHours, lockPortraitOrientation, appearance, appMode, blockedRequestCountEnabled
        case cosmeticFilteringEnabled, zapperMenuEnabled, cosmeticFilteringSites, tubeCleanerFeatures, tubeCleanerDeArrow, playerCleanerFeatures
        case darkReaderFollowsSystemAppearance, globalPrivacyControlEnabled
        case filtersShowEnabledOnly, userScriptsShowEnabledOnly, regexRedirectRules
    }
}

extension WBlockBackup {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        appVersion = try c.decode(String.self, forKey: .appVersion)
        filterSelections = try c.decode([FilterSelection].self, forKey: .filterSelections)
        customFilterLists = try c.decode([CustomFilterEntry].self, forKey: .customFilterLists)
        whitelistedDomains = try c.decode([String].self, forKey: .whitelistedDomains)
        filterDisabledDomains = try c.decodeIfPresent([String].self, forKey: .filterDisabledDomains) ?? []
        noAutoplayEnabled = try c.decodeIfPresent(Bool.self, forKey: .noAutoplayEnabled) ?? false
        noAutoplayAllowedSites = try c.decodeIfPresent([String].self, forKey: .noAutoplayAllowedSites) ?? []
        noAutoplayBlockedSites = try c.decodeIfPresent([String].self, forKey: .noAutoplayBlockedSites) ?? []
        userScriptsDisabledSites = try c.decodeIfPresent([String].self, forKey: .userScriptsDisabledSites) ?? []
        zapperRules = try c.decode([String: [String]].self, forKey: .zapperRules)
        disabledZapperDomains = try c.decodeIfPresent([String].self, forKey: .disabledZapperDomains) ?? []
        userScripts = try c.decodeIfPresent([UserScriptEntry].self, forKey: .userScripts) ?? []
        autoUpdateEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateEnabled)
        autoUpdateFiltersDisabled = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateFiltersDisabled)
        autoUpdateUserScriptsDisabled = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateUserScriptsDisabled)
        autoUpdateIntervalHours = try c.decodeIfPresent(Double.self, forKey: .autoUpdateIntervalHours)
        lockPortraitOrientation = try c.decodeIfPresent(Bool.self, forKey: .lockPortraitOrientation)
        appearance = try c.decodeIfPresent(String.self, forKey: .appearance)
        appMode = try c.decodeIfPresent(String.self, forKey: .appMode)
        blockedRequestCountEnabled = try c.decodeIfPresent(Bool.self, forKey: .blockedRequestCountEnabled)
        cosmeticFilteringEnabled = try c.decodeIfPresent(Bool.self, forKey: .cosmeticFilteringEnabled)
        zapperMenuEnabled = try c.decodeIfPresent(Bool.self, forKey: .zapperMenuEnabled)
        cosmeticFilteringSites = try c.decodeIfPresent(CosmeticFilteringPreference.Sites.self, forKey: .cosmeticFilteringSites)
        tubeCleanerFeatures = try c.decodeIfPresent(TubeCleanerDeArrowPreference.Features.self, forKey: .tubeCleanerFeatures)
        if let rawFeatures = try? c.decodeIfPresent([String: Bool].self, forKey: .tubeCleanerFeatures) {
            tubeCleanerExplicitNewKeys = Set(rawFeatures.keys)
        }
        tubeCleanerDeArrow = try c.decodeIfPresent(TubeCleanerDeArrowPreference.Settings.self, forKey: .tubeCleanerDeArrow)
        playerCleanerFeatures = try c.decodeIfPresent(PlayerCleanerPreference.Features.self, forKey: .playerCleanerFeatures)
        darkReaderFollowsSystemAppearance = try c.decodeIfPresent(Bool.self, forKey: .darkReaderFollowsSystemAppearance)
        globalPrivacyControlEnabled = try c.decodeIfPresent(Bool.self, forKey: .globalPrivacyControlEnabled)
        filtersShowEnabledOnly = try c.decodeIfPresent(Bool.self, forKey: .filtersShowEnabledOnly)
        userScriptsShowEnabledOnly = try c.decodeIfPresent(Bool.self, forKey: .userScriptsShowEnabledOnly)
        regexRedirectRules = try c.decodeIfPresent([RegexRedirectPreference.Rule].self, forKey: .regexRedirectRules)
    }
}

enum BackupContentError: LocalizedError {
    case unavailableLocalFilter(String)

    var errorDescription: String? {
        switch self {
        case .unavailableLocalFilter(let name):
            return String.localizedStringWithFormat(
                NSLocalizedString(
                    "The contents of local filter list \"%@\" are unavailable. Recover the list on the original device and create a new backup.",
                    comment: "Backup cannot safely export or restore a local list without its source"
                ),
                name
            )
        }
    }
}

/// Plans identity-preserving upserts before writing any inline content. The URL
/// resolver is injected so restore behavior can be tested without app-group data.
@MainActor
enum BackupCustomFilterRestorer {
    struct RestoreWriteError: LocalizedError {
        let original: Error
        let rollbackFailures: [Error]

        var errorDescription: String? {
            guard !rollbackFailures.isEmpty else { return original.localizedDescription }
            return ([original] + rollbackFailures).map(\.localizedDescription).joined(separator: "\n")
        }
    }

    fileprivate static func defaultReadData(_ url: URL) throws -> Data? {
        FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }
    fileprivate static func defaultWriteData(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }
    fileprivate static func defaultRemoveFile(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    struct RestoreResult {
        let lists: [FilterList]
        let foldedSelectedBuiltInIDs: Set<UUID>
        fileprivate let previous: [URL: Data?]
        fileprivate let published: [(url: URL, bytes: Data)]

        func rollback(
            readData: (URL) throws -> Data? = BackupCustomFilterRestorer.defaultReadData,
            writeData: (Data, URL) throws -> Void = BackupCustomFilterRestorer.defaultWriteData,
            removeFile: (URL) throws -> Void = BackupCustomFilterRestorer.defaultRemoveFile
        ) -> [Error] {
            var failures: [Error] = []
            for item in published.reversed() {
                do {
                    guard try readData(item.url) == item.bytes else { continue }
                    if let old = previous[item.url] ?? nil { try writeData(old, item.url) }
                    else { try removeFile(item.url) }
                } catch { failures.append(error) }
            }
            return failures
        }
    }

    /// Returns custom lists dropped by a restore that are safe to pass to
    /// `removeCustomFilterList`. That helper removes by `id` OR matching custom
    /// URL, so invoking it for a replaced mismatched UUID or duplicate row would
    /// delete the surviving restored entry.
    static func droppedCustomLists(original: [FilterList], kept: [FilterList]) -> [FilterList] {
        let keptIDs = Set(kept.map(\.id))
        let keptCustomLists = kept.filter(\.isCustom)
        return original.filter { dropped in
            guard dropped.isCustom, !keptIDs.contains(dropped.id) else { return false }
            return !keptCustomLists.contains { FilterListURLSupport.isSameList($0.url, dropped.url) }
        }
    }

    static func restoreWithReceipt(
        _ entries: [WBlockBackup.CustomFilterEntry],
        into existing: [FilterList],
        localFileURL: (FilterList) -> URL?,
        currentAddress: (URL) -> URL,
        preservedCustomIDs: Set<UUID> = [],
        readData: (URL) throws -> Data? = BackupCustomFilterRestorer.defaultReadData,
        writeData: (Data, URL) throws -> Void = BackupCustomFilterRestorer.defaultWriteData,
        removeFile: (URL) throws -> Void = BackupCustomFilterRestorer.defaultRemoveFile
    ) throws -> RestoreResult {

        var lists = existing
        var writes: [URL: Data] = [:]
        var foldedSelectedBuiltInIDs: Set<UUID> = []
        // A restore replaces the custom set. Lists the backup can't restore stay.
        var keptCustomIDs = preservedCustomIDs.union(entries.filter(\.isUnavailable).flatMap { entry in
            existing.filter { $0.isCustom && FilterListURLSupport.isSameList($0.url, PersistedFilterURL.resolve(entry.url).url) }.map(\.id)
        })
        for entry in entries where !entry.isUnavailable {
            let resolvedURL = PersistedFilterURL.resolve(entry.url).url
            guard let components = URLComponents(url: resolvedURL, resolvingAgainstBaseURL: false),
                  !entry.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let inline = components.scheme?.lowercased() == "wblock"
            let url: URL
            let inlineID: UUID?
            if inline {
                let path = components.path.split(separator: "/")
                guard components.host?.lowercased() == "userlist", path.count == 1,
                      let id = UUID(uuidString: String(path[0])),
                      components.user == nil, components.password == nil, components.port == nil,
                      components.query == nil, components.fragment == nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guard entry.content != nil else {
                    throw BackupContentError.unavailableLocalFilter(entry.name)
                }
                inlineID = id
                url = URL(string: "wblock://userlist/\(id.uuidString)")!
            } else {
                guard let remoteURL = FilterListURLSupport.validatedRemoteURL(from: resolvedURL.absoluteString) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                inlineID = nil
                url = remoteURL
                // A list wBlock purges stays gone; loading would delete it again anyway.
                if PurgedFilterLists.contains(remoteURL, isCustom: true) { continue }
                // A custom copy of a built-in list is that list, as loading folds
                // it (FilterListSetup.hydrate); restoring it must not add it again.
                let address = currentAddress(remoteURL)
                if let index = lists.firstIndex(where: { !$0.isCustom && FilterListURLSupport.isSameList($0.url, address) }) {
                    lists[index].isSelected = lists[index].isSelected || entry.isSelected
                    if entry.isSelected {
                        foldedSelectedBuiltInIDs.insert(lists[index].id)
                        entry.siteScope?.apply(to: &lists[index])
                    }
                    continue
                }
            }
            func matches(_ filter: FilterList) -> Bool {
                guard filter.isCustom, filter.isInlineUserList == inline else { return false }
                if let inlineID {
                    return UUID(uuidString: filter.url.lastPathComponent) == inlineID
                }
                return FilterListURLSupport.isSameList(filter.url, url)
            }
            let old = lists.first(where: matches)
            let id = inlineID ?? old?.id ?? UUID()
            guard !lists.contains(where: { $0.id == id && !matches($0) }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let category = FilterListCategory(rawValue: entry.category).flatMap {
                $0 != .all && $0 != .scripts && !$0.isUserScriptOnly ? $0 : nil
            } ?? .custom
            var restored = FilterList(
                id: id, name: entry.name, url: url,
                category: category,
                isCustom: true, isSelected: entry.isSelected,
                updatesAutomatically: entry.updatesAutomatically ?? old?.updatesAutomatically ?? true,
                autoUpdateOptIn: entry.autoUpdateOptIn ?? old?.autoUpdateOptIn ?? false,
                description: entry.description,
                version: inline ? "" : (old?.version ?? ""),
                sourceRuleCount: inline ? entry.content.map(FilterList.countRules) : old?.sourceRuleCount,
                lastUpdated: inline ? Date() : old?.lastUpdated,
                hasUserProvidedName: entry.userProvidedName ?? true,
                hasUserProvidedDescription: entry.userProvidedDescription ?? !entry.description.isEmpty,
                excludedSites: old?.excludedSites ?? [], selectedSites: old?.selectedSites ?? [],
                onlySelectedSites: old?.onlySelectedSites ?? false
            )
            entry.siteScope?.apply(to: &restored)
            // Admission belongs to a confirmed compilation, not to imported metadata.
            restored.uniqueRuleCount = nil
            if let content = entry.content, inline {
                guard let destination = localFileURL(restored) else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                writes[destination] = Data(content.utf8)
            }
            keptCustomIDs.insert(id)
            if let index = lists.firstIndex(where: matches) {
                lists[index] = restored
                lists = lists.enumerated().filter { $0.offset == index || !matches($0.element) }.map(\.element)
            } else {
                lists.append(restored)
            }
        }
        lists.removeAll { $0.isCustom && !keptCustomIDs.contains($0.id) }
        // This synchronous MainActor section does not interleave with app-side
        // edits. Rollback is best effort and leaves externally changed bytes
        // alone; any rollback I/O failures are returned with the original error.
        let orderedWrites = writes.sorted { $0.key.path < $1.key.path }
        var previous: [URL: Data?] = [:]
        var published: [(url: URL, bytes: Data)] = []
        do {
            for (url, _) in orderedWrites {
                previous[url] = try readData(url)
            }
            for (url, content) in orderedWrites {
                published.append((url, content))
                try writeData(content, url)
            }
        } catch {
            let original = error
            let rollbackFailures = RestoreResult(
                lists: lists,
                foldedSelectedBuiltInIDs: foldedSelectedBuiltInIDs,
                previous: previous,
                published: published
            ).rollback(readData: readData, writeData: writeData, removeFile: removeFile)
            throw RestoreWriteError(original: original, rollbackFailures: rollbackFailures)
        }
        return RestoreResult(
            lists: lists,
            foldedSelectedBuiltInIDs: foldedSelectedBuiltInIDs,
            previous: previous,
            published: published
        )
    }
}

// MARK: - BackupDocument (FileDocument for iOS fileExporter)

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

// MARK: - BackupManager

@MainActor
enum BackupManager {

    // MARK: - Create

    static func createBackup(filterManager: AppFilterManager) async throws -> WBlockBackup {
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        let loader = FilterListLoader()

        // Built-in filter selections (non-custom)
        let filterSelections = filterManager.filterLists
            .filter { !$0.isCustom }
            .map { WBlockBackup.FilterSelection(url: $0.url.absoluteString, isSelected: $0.isSelected,
                                               updatesAutomatically: $0.updatesAutomatically,
                                               autoUpdateOptIn: ($0.updatesAutomatically && $0.autoUpdateOptIn) ? true : nil,
                                               siteScope: WBlockBackup.SiteScope.of($0)) }

        // Custom filter lists
        let customEntries = try filterManager.filterLists
            .filter { $0.isCustom }
            .map { filter -> WBlockBackup.CustomFilterEntry in
                var filter = filter
                let resolved = PersistedFilterURL.resolve(filter.url.absoluteString)
                guard resolved.isUsable else { throw CocoaError(.fileReadCorruptFile) }
                filter.url = resolved.url
                var content: String? = nil
                if filter.isInlineUserList {
                    guard let fileURL = loader.localFileURL(for: filter),
                          let source = try? String(contentsOf: fileURL, encoding: .utf8) else {
                        throw BackupContentError.unavailableLocalFilter(filter.name)
                    }
                    content = source
                }
                return WBlockBackup.CustomFilterEntry(
                    name: filter.name,
                    url: filter.url.absoluteString,
                    category: filter.category.rawValue,
                    isSelected: filter.isSelected,
                    description: filter.description,
                    updatesAutomatically: filter.updatesAutomatically,
                    autoUpdateOptIn: (filter.updatesAutomatically && filter.autoUpdateOptIn) ? true : nil,
                    userProvidedName: filter.hasUserProvidedName,
                    userProvidedDescription: filter.hasUserProvidedDescription,
                    admittedSourceRuleCount: filter.uniqueRuleCount,
                    content: content,
                    siteScope: WBlockBackup.SiteScope.of(filter)
                )
            }

        let backedUpUserScripts = await UserScriptManager.shared.userScriptsForBackup()
        let userScriptEntries = backedUpUserScripts.map { script in
            WBlockBackup.UserScriptEntry(
                userScript: script,
                disabledHosts: ProtobufDataManager.shared.getUserScriptDisabledHosts(forScriptID: script.id.uuidString),
                siteAccess: ProtobufDataManager.shared.userScriptSiteAccess(forScriptID: script.id.uuidString)
            )
        }

        // Whitelist (live source is the protobuf store, not the legacy UserDefaults migration key)
        let whitelistedDomains = filterManager.dataManager.disabledSites
        let filterDisabledDomains = filterManager.dataManager.filterDisabledSites
        let noAutoplayEnabled = filterManager.dataManager.isNoAutoplayEnabled
        let noAutoplayAllowedSites = filterManager.dataManager.noAutoplayAllowedSites
        let zapperRules = Dictionary(uniqueKeysWithValues: ProtobufDataManager.shared.getZapperDomains().map {
            ($0, ProtobufDataManager.shared.getZapperRules(forHost: $0))
        }).filter { !$0.value.isEmpty }
        let disabledZapperDomains = ProtobufDataManager.shared.getDisabledZapperDomains()

        await ConcurrentLogManager.shared.info(.system, LocalizedStrings.text("Created settings backup"), metadata: ["filters": String(filterSelections.count + customEntries.count), "scripts": String(userScriptEntries.count), "zapperHosts": String(zapperRules.count)])
        return WBlockBackup(
            version: 1,
            createdAt: Date(),
            appVersion: appVersion,
            filterSelections: filterSelections,
            customFilterLists: customEntries,
            whitelistedDomains: whitelistedDomains,
            filterDisabledDomains: filterDisabledDomains,
            noAutoplayEnabled: noAutoplayEnabled,
            noAutoplayAllowedSites: noAutoplayAllowedSites,
            noAutoplayBlockedSites: filterManager.dataManager.noAutoplayBlockedSites,
            userScriptsDisabledSites: filterManager.dataManager.userScriptsDisabledSites,
            zapperRules: zapperRules,
            disabledZapperDomains: disabledZapperDomains,
            userScripts: userScriptEntries,
            autoUpdateEnabled: filterManager.dataManager.autoUpdateEnabled,
            autoUpdateFiltersDisabled: filterManager.dataManager.autoUpdateFiltersDisabled,
            autoUpdateUserScriptsDisabled: filterManager.dataManager.autoUpdateUserScriptsDisabled,
            autoUpdateIntervalHours: filterManager.dataManager.autoUpdateIntervalHours,
            lockPortraitOrientation: PortraitOrientationLock.isEnabled,
            appearance: UserDefaults.standard.string(forKey: AppAppearance.storageKey),
            appMode: UserDefaults.standard.string(forKey: AppMode.storageKey) ?? AppMode.basic.rawValue,
            blockedRequestCountEnabled: filterManager.dataManager.isBlockedRequestCountEnabled,
            cosmeticFilteringEnabled: CosmeticFilteringPreference.isEnabled(),
            zapperMenuEnabled: ZapperMenuPreference.isEnabled(),
            cosmeticFilteringSites: CosmeticFilteringPreference.sites(),
            tubeCleanerFeatures: TubeCleanerDeArrowPreference.features(),
            tubeCleanerDeArrow: TubeCleanerDeArrowPreference.settings(),
            playerCleanerFeatures: PlayerCleanerPreference.features(),
            darkReaderFollowsSystemAppearance: DarkReaderAppearancePreference.followsSystemAppearance(),
            globalPrivacyControlEnabled: filterManager.dataManager.isGlobalPrivacyControlEnabled,
            filtersShowEnabledOnly: UserDefaults.standard.bool(forKey: ListDisplayOrder.filtersEnabledOnlyKey),
            userScriptsShowEnabledOnly: ProtobufDataManager.shared.getUserScriptShowEnabledOnly(),
            regexRedirectRules: RegexRedirectPreference.rules()
        )
    }

    // MARK: - Export

    nonisolated static func exportData(backup: WBlockBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    // MARK: - Import

    nonisolated static func importData(from data: Data) throws -> WBlockBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(WBlockBackup.self, from: data)
    }

    // MARK: - Restore

    static func restoreBackup(_ backup: WBlockBackup, filterManager: AppFilterManager) async throws {
        let loader = FilterListLoader()
        let originalLists = filterManager.filterLists
        let isPre4Backup = !backup.appVersion.hasPrefix("4.")
        // Preserve existing retired-but-kept custom copies (e.g. Adblock Warning Removal,
        // AdGuard Mail Tracking) that a 3.2.3 backup still names under filterSelections.
        let backupSelectionByCanonical = Dictionary(
            backup.filterSelections.map { (FilterListLoader.canonicalFilterURLString($0.url), $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let preservedRetiredCustomIDs = Set(originalLists.compactMap { list -> UUID? in
            guard list.isCustom, FilterListLoader.isRetiredBuiltInURL(list.url) else { return nil }
            let key = FilterListLoader.canonicalFilterURLString(list.url.absoluteString)
            return backupSelectionByCanonical[key]?.isSelected == true ? list.id : nil
        })
        let restored = try BackupCustomFilterRestorer.restoreWithReceipt(
            backup.customFilterLists,
            into: originalLists,
            localFileURL: loader.localFileURL(for:),
            currentAddress: { FilterListLoader.migratedURL(for: $0.absoluteString) ?? $0 },
            preservedCustomIDs: preservedRetiredCustomIDs
        )
        var lists = restored.lists
        // 1. Restore built-in filter selections by URL. A 3.2.3 backup names lists
        // by the address 3.2.3 used, so each address is canonicalized first.
        var handoverIDs: Set<UUID> = []
        var withdrawnReplacements: [(name: String, updatesAutomatically: Bool?, autoUpdateOptIn: Bool?, siteScope: WBlockBackup.SiteScope?)] = []
        func applySelection(_ selection: WBlockBackup.FilterSelection, to list: inout FilterList, foldedOn: Bool = false) {
            list.isSelected = selection.isSelected || foldedOn
            if let enabled = selection.updatesAutomatically { list.updatesAutomatically = enabled }
            list.autoUpdateOptIn = list.updatesAutomatically && (selection.autoUpdateOptIn ?? false)
            if selection.isSelected || !foldedOn { selection.siteScope?.apply(to: &list) }
        }
        for selection in backup.filterSelections {
            let url = FilterListLoader.canonicalFilterURLString(selection.url)
            if let index = lists.firstIndex(where: { !$0.isCustom && $0.url.absoluteString == url }) {
                applySelection(selection, to: &lists[index], foldedOn: restored.foldedSelectedBuiltInIDs.contains(lists[index].id))
                lists[index].uniqueRuleCount = nil
                if (isPre4Backup || selection.url != url), lists[index].isSelected, FilterListLoader.isReplacedList(lists[index]) {
                    handoverIDs.insert(lists[index].id)
                }
            } else if selection.isSelected,
                      let replacements = FilterListLoader.withdrawnReplacementNames(forURL: selection.url) {
                for name in replacements {
                    withdrawnReplacements.append((name, selection.updatesAutomatically, selection.autoUpdateOptIn, selection.siteScope))
                }
            } else if let customIdx = lists.firstIndex(where: {
                $0.isCustom && preservedRetiredCustomIDs.contains($0.id)
                    && FilterListLoader.canonicalFilterURLString($0.url.absoluteString) == url
            }) {
                applySelection(selection, to: &lists[customIdx])
            }
        }
        // Apply withdrawn AdGuard replacements (Tracking Protection, Russian, Ukrainian, macOS Mobile)
        // after restoring direct selections so an explicit off on EasyPrivacy in 3.2.3 does not undo it.
        for item in withdrawnReplacements {
            if let index = lists.firstIndex(where: { !$0.isCustom && $0.name == item.name }) {
                if !lists[index].isSelected {
                    if let auto = item.updatesAutomatically {
                        lists[index].updatesAutomatically = auto
                        lists[index].autoUpdateOptIn = auto && (item.autoUpdateOptIn ?? false)
                    }
                    item.siteScope?.apply(to: &lists[index])
                }
                lists[index].isSelected = true
                lists[index].uniqueRuleCount = nil
            }
        }
        filterManager.filterLists = lists
        let persisted = await filterManager.saveFilterLists()
        guard persisted else {
            let persistenceError = filterManager.dataManager.lastError ?? CocoaError(.fileWriteUnknown)
            let rollbackFailures = restored.rollback()
            if filterManager.filterLists == lists {
                filterManager.filterLists = originalLists
            }
            throw BackupCustomFilterRestorer.RestoreWriteError(
                original: persistenceError,
                rollbackFailures: rollbackFailures
            )
        }
        // A replaced AdGuard list restored as on hands over at the next apply, which
        // turns on its uBO replacements once they have content. It stays on until then.
        // Any write creates the key recordAdGuardHandoverIfNeeded checks, so an empty write would stop that recording.
        if !handoverIDs.isEmpty {
            filterManager.adGuardHandoverPending.formUnion(handoverIDs)
        }
        let currentLists = filterManager.filterLists
        for dropped in BackupCustomFilterRestorer.droppedCustomLists(original: originalLists, kept: lists) {
            filterManager.removeCustomFilterList(dropped)
        }
        for entry in backup.customFilterLists where !entry.isUnavailable {
            let url = PersistedFilterURL.resolve(entry.url).url
            if let filter = currentLists.first(where: { $0.isCustom && FilterListURLSupport.isSameList($0.url, url) }) {
                CloudSyncManager.shared.clearDeletedCustomListURL(filter.url.absoluteString)
            }
        }

        let data = filterManager.dataManager
        let sharedData = ProtobufDataManager.shared
        await data.setWhitelistedDomains(backup.whitelistedDomains)
        await data.setFilterDisabledDomains(backup.filterDisabledDomains)
        await data.setNoAutoplayEnabled(backup.noAutoplayEnabled)
        await data.setNoAutoplayAllowedSites(backup.noAutoplayAllowedSites)
        await data.setNoAutoplayBlockedSites(backup.noAutoplayBlockedSites)
        if let gpc = backup.globalPrivacyControlEnabled { await data.setGlobalPrivacyControlEnabled(gpc) }
        await data.setUserScriptsDisabledSites(backup.userScriptsDisabledSites)

        let disabledZapperHosts = Set(backup.disabledZapperDomains)
        await sharedData.applyZapperRulesBatch(
            rulesByHost: backup.zapperRules,
            disabledByHost: Dictionary(uniqueKeysWithValues:
                Set(backup.zapperRules.keys).union(disabledZapperHosts).map { ($0, disabledZapperHosts.contains($0)) }
            )
        )

        let scriptManager = UserScriptManager.shared
        await scriptManager.restoreUserScriptsFromBackup(backup.userScripts.map(\.userScript))
        let restoredUserScripts = scriptManager.userScripts
        var disabledHostsByScriptID = sharedData.getUserScriptDisabledHosts()
        for entry in backup.userScripts {
            guard let matchingIndex = UserScriptRestoreMatcher.matchingIndex(for: entry.userScript, in: restoredUserScripts) else { continue }
            let scriptID = restoredUserScripts[matchingIndex].id.uuidString
            if let disabledHosts = entry.disabledHosts { disabledHostsByScriptID[scriptID] = disabledHosts }
            if let siteAccess = entry.siteAccess { await sharedData.setUserScriptSiteAccess(siteAccess, forScriptID: scriptID) }
        }
        await sharedData.setAllUserScriptDisabledHosts(disabledHostsByScriptID)

        if let filtersDisabled = backup.autoUpdateFiltersDisabled { await data.setAutoUpdateFiltersDisabled(filtersDisabled) }
        if let scriptsDisabled = backup.autoUpdateUserScriptsDisabled { await data.setAutoUpdateUserScriptsDisabled(scriptsDisabled) }
        if let autoUpdateEnabled = backup.autoUpdateEnabled { await data.setAutoUpdateEnabled(autoUpdateEnabled) }
        if let hours = backup.autoUpdateIntervalHours { await data.setAutoUpdateIntervalHours(BackgroundUpdateSchedule.intervalHours(hours)) }
        if let lockPortrait = backup.lockPortraitOrientation { UserDefaults.standard.set(lockPortrait, forKey: PortraitOrientationLock.storageKey) }
        if let appearance = backup.appearance, AppAppearance(rawValue: appearance) != nil { UserDefaults.standard.set(appearance, forKey: AppAppearance.storageKey) }
        if let appMode = backup.appMode, AppMode(rawValue: appMode) != nil { UserDefaults.standard.set(appMode, forKey: AppMode.storageKey) }
        if let blockedRequestCount = backup.blockedRequestCountEnabled { await data.setBlockedRequestCountEnabled(blockedRequestCount) }
        if let cosmetic = backup.cosmeticFilteringEnabled { CosmeticFilteringPreference.setEnabled(cosmetic) }
        if let zapperMenu = backup.zapperMenuEnabled { ZapperMenuPreference.setEnabled(zapperMenu) }
        if let sites = backup.cosmeticFilteringSites { CosmeticFilteringPreference.setSites(sites) }

        if var features = backup.tubeCleanerFeatures {
            if let explicitKeys = backup.tubeCleanerExplicitNewKeys {
                let current = TubeCleanerDeArrowPreference.features()
                if !explicitKeys.contains("disableAutoplay") { features.disableAutoplay = current.disableAutoplay }
                if !explicitKeys.contains("disableStableVolume") { features.disableStableVolume = current.disableStableVolume }
                if !explicitKeys.contains("disableAmbientMode") { features.disableAmbientMode = current.disableAmbientMode }
            }
            scriptManager.setTubeCleanerFeatures(features)
        }
        if let settings = backup.tubeCleanerDeArrow { scriptManager.setTubeCleanerDeArrow(settings) }
        if let features = backup.playerCleanerFeatures { scriptManager.setPlayerCleanerFeatures(features) }
        if let follows = backup.darkReaderFollowsSystemAppearance { scriptManager.setDarkReaderFollowsSystemAppearance(follows) }
        if let enabledOnly = backup.filtersShowEnabledOnly { UserDefaults.standard.set(enabledOnly, forKey: ListDisplayOrder.filtersEnabledOnlyKey) }
        if let enabledOnly = backup.userScriptsShowEnabledOnly { sharedData.setUserScriptShowEnabledOnly(enabledOnly) }
        if let redirects = backup.regexRedirectRules { RegexRedirectPreference.setRules(redirects) }

        filterManager.markNonSelectionChangesPending()
        ZapperRuleManager.shared.refresh()
    }
}
