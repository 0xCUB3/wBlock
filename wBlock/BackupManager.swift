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
    var autoUpdateEnabled: Bool?
    var autoUpdateFiltersDisabled: Bool?
    var autoUpdateUserScriptsDisabled: Bool?
    var autoUpdateIntervalHours: Double?
    var lockPortraitOrientation: Bool?
    var appearance: String?
    var cosmeticFilteringEnabled: Bool?
    var cosmeticFilteringSites: CosmeticFilteringPreference.Sites?
    var tubeCleanerFeatures: TubeCleanerDeArrowPreference.Features?
    /// Tracks which 4.0-only Tube Cleaner keys were explicitly present in a decoded backup
    /// so restoring a 3.2.3 backup preserves local 4.0 toggle values.
    var tubeCleanerExplicitNewKeys: Set<String>? = nil
    var tubeCleanerDeArrow: TubeCleanerDeArrowPreference.Settings?
    var playerCleanerFeatures: PlayerCleanerPreference.Features?
    var darkReaderFollowsSystemAppearance: Bool?
    var globalPrivacyControlEnabled: Bool?
    var filtersShowEnabledOnly: Bool?
    var userScriptsShowEnabledOnly: Bool?
    var regexRedirectRules: [RegexRedirectPreference.Rule]?
    struct FilterSelection: Codable, Sendable {
        var url: String
        var isSelected: Bool
        var updatesAutomatically: Bool?
        var autoUpdateOptIn: Bool? = nil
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

        private enum CodingKeys: String, CodingKey {
            case id, name, url, isEnabled, description, version, matches, excludeMatches
            case includes, excludes, runAt, injectInto, grant, require, resource, resourceContents
            case noframes, isLocal, updateURL, downloadURL, content, lastUpdated, updatesAutomatically, autoUpdateOptIn
            case category, localImportIdentity, disabledHosts, siteAccess
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            name = try container.decode(String.self, forKey: .name)
            url = try container.decodeIfPresent(String.self, forKey: .url)
            isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
            description = try container.decode(String.self, forKey: .description)
            version = try container.decode(String.self, forKey: .version)
            matches = try container.decode([String].self, forKey: .matches)
            excludeMatches = try container.decode([String].self, forKey: .excludeMatches)
            includes = try container.decode([String].self, forKey: .includes)
            excludes = try container.decode([String].self, forKey: .excludes)
            runAt = try container.decode(String.self, forKey: .runAt)
            injectInto = try container.decode(String.self, forKey: .injectInto)
            grant = try container.decode([String].self, forKey: .grant)
            require = try container.decode([String].self, forKey: .require)
            resource = try container.decode([UserScriptResource].self, forKey: .resource)
            resourceContents = try container.decode([String: String].self, forKey: .resourceContents)
            noframes = try container.decode(Bool.self, forKey: .noframes)
            isLocal = try container.decode(Bool.self, forKey: .isLocal)
            updateURL = try container.decodeIfPresent(String.self, forKey: .updateURL)
            downloadURL = try container.decodeIfPresent(String.self, forKey: .downloadURL)
            content = try container.decode(String.self, forKey: .content)
            lastUpdated = try container.decodeIfPresent(Date.self, forKey: .lastUpdated)
            updatesAutomatically = try container.decode(Bool.self, forKey: .updatesAutomatically)
            autoUpdateOptIn = try container.decodeIfPresent(Bool.self, forKey: .autoUpdateOptIn)
            category = try container.decodeIfPresent(String.self, forKey: .category)
            localImportIdentity = try container.decodeIfPresent(String.self, forKey: .localImportIdentity)
            disabledHosts = try container.decodeIfPresent([String].self, forKey: .disabledHosts)
            siteAccess = try container.decodeIfPresent(UserScriptSiteAccess.self, forKey: .siteAccess)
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

    init(
        version: Int,
        createdAt: Date,
        appVersion: String,
        filterSelections: [FilterSelection],
        customFilterLists: [CustomFilterEntry],
        whitelistedDomains: [String],
        filterDisabledDomains: [String] = [],
        noAutoplayEnabled: Bool = false,
        noAutoplayAllowedSites: [String] = [],
        noAutoplayBlockedSites: [String] = [],
        userScriptsDisabledSites: [String] = [],
        zapperRules: [String: [String]],
        disabledZapperDomains: [String],
        userScripts: [UserScriptEntry],
        autoUpdateEnabled: Bool? = nil,
        autoUpdateFiltersDisabled: Bool? = nil,
        autoUpdateUserScriptsDisabled: Bool? = nil,
        autoUpdateIntervalHours: Double? = nil,
        lockPortraitOrientation: Bool? = nil,
        appearance: String? = nil,
        cosmeticFilteringEnabled: Bool? = nil,
        cosmeticFilteringSites: CosmeticFilteringPreference.Sites? = nil,
        tubeCleanerFeatures: TubeCleanerDeArrowPreference.Features? = nil,
        tubeCleanerDeArrow: TubeCleanerDeArrowPreference.Settings? = nil,
        playerCleanerFeatures: PlayerCleanerPreference.Features? = nil,
        darkReaderFollowsSystemAppearance: Bool? = nil,
        globalPrivacyControlEnabled: Bool? = nil,
        filtersShowEnabledOnly: Bool? = nil,
        userScriptsShowEnabledOnly: Bool? = nil,
        regexRedirectRules: [RegexRedirectPreference.Rule]? = nil
    ) {
        self.version = version
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.filterSelections = filterSelections
        self.customFilterLists = customFilterLists
        self.whitelistedDomains = whitelistedDomains
        self.filterDisabledDomains = filterDisabledDomains
        self.noAutoplayEnabled = noAutoplayEnabled
        self.noAutoplayAllowedSites = noAutoplayAllowedSites
        self.noAutoplayBlockedSites = noAutoplayBlockedSites
        self.userScriptsDisabledSites = userScriptsDisabledSites
        self.zapperRules = zapperRules
        self.disabledZapperDomains = disabledZapperDomains
        self.userScripts = userScripts
        self.autoUpdateEnabled = autoUpdateEnabled
        self.autoUpdateFiltersDisabled = autoUpdateFiltersDisabled
        self.autoUpdateUserScriptsDisabled = autoUpdateUserScriptsDisabled
        self.autoUpdateIntervalHours = autoUpdateIntervalHours
        self.lockPortraitOrientation = lockPortraitOrientation
        self.appearance = appearance
        self.cosmeticFilteringEnabled = cosmeticFilteringEnabled
        self.cosmeticFilteringSites = cosmeticFilteringSites
        self.tubeCleanerFeatures = tubeCleanerFeatures
        self.tubeCleanerDeArrow = tubeCleanerDeArrow
        self.playerCleanerFeatures = playerCleanerFeatures
        self.darkReaderFollowsSystemAppearance = darkReaderFollowsSystemAppearance
        self.globalPrivacyControlEnabled = globalPrivacyControlEnabled
        self.filtersShowEnabledOnly = filtersShowEnabledOnly
        self.userScriptsShowEnabledOnly = userScriptsShowEnabledOnly
        self.regexRedirectRules = regexRedirectRules
    }

    private enum CodingKeys: String, CodingKey {
        case version, createdAt, appVersion, filterSelections, customFilterLists
        case whitelistedDomains, filterDisabledDomains, noAutoplayEnabled, noAutoplayAllowedSites, noAutoplayBlockedSites
        case userScriptsDisabledSites, zapperRules, disabledZapperDomains, userScripts
        case autoUpdateEnabled, autoUpdateFiltersDisabled, autoUpdateUserScriptsDisabled, autoUpdateIntervalHours, lockPortraitOrientation, appearance
        case cosmeticFilteringEnabled, cosmeticFilteringSites, tubeCleanerFeatures, tubeCleanerDeArrow, playerCleanerFeatures
        case darkReaderFollowsSystemAppearance, globalPrivacyControlEnabled
        case filtersShowEnabledOnly, userScriptsShowEnabledOnly, regexRedirectRules
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        appVersion = try container.decode(String.self, forKey: .appVersion)
        filterSelections = try container.decode([FilterSelection].self, forKey: .filterSelections)
        customFilterLists = try container.decode([CustomFilterEntry].self, forKey: .customFilterLists)
        whitelistedDomains = try container.decode([String].self, forKey: .whitelistedDomains)
        filterDisabledDomains = try container.decodeIfPresent([String].self, forKey: .filterDisabledDomains) ?? []
        noAutoplayEnabled = try container.decodeIfPresent(Bool.self, forKey: .noAutoplayEnabled) ?? false
        noAutoplayAllowedSites = try container.decodeIfPresent([String].self, forKey: .noAutoplayAllowedSites) ?? []
        noAutoplayBlockedSites = try container.decodeIfPresent([String].self, forKey: .noAutoplayBlockedSites) ?? []
        userScriptsDisabledSites = try container.decodeIfPresent([String].self, forKey: .userScriptsDisabledSites) ?? []
        zapperRules = try container.decode([String: [String]].self, forKey: .zapperRules)
        disabledZapperDomains = try container.decodeIfPresent([String].self, forKey: .disabledZapperDomains) ?? []
        userScripts = try container.decodeIfPresent([UserScriptEntry].self, forKey: .userScripts) ?? []
        autoUpdateEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoUpdateEnabled)
        autoUpdateFiltersDisabled = try container.decodeIfPresent(Bool.self, forKey: .autoUpdateFiltersDisabled)
        autoUpdateUserScriptsDisabled = try container.decodeIfPresent(Bool.self, forKey: .autoUpdateUserScriptsDisabled)
        autoUpdateIntervalHours = try container.decodeIfPresent(Double.self, forKey: .autoUpdateIntervalHours)
        lockPortraitOrientation = try container.decodeIfPresent(Bool.self, forKey: .lockPortraitOrientation)
        appearance = try container.decodeIfPresent(String.self, forKey: .appearance)
        cosmeticFilteringEnabled = try container.decodeIfPresent(Bool.self, forKey: .cosmeticFilteringEnabled)
        cosmeticFilteringSites = try container.decodeIfPresent(CosmeticFilteringPreference.Sites.self, forKey: .cosmeticFilteringSites)
        tubeCleanerFeatures = try container.decodeIfPresent(TubeCleanerDeArrowPreference.Features.self, forKey: .tubeCleanerFeatures)
        if let rawFeatures = try? container.decodeIfPresent([String: Bool].self, forKey: .tubeCleanerFeatures) {
            tubeCleanerExplicitNewKeys = Set(rawFeatures.keys)
        }
        tubeCleanerDeArrow = try container.decodeIfPresent(TubeCleanerDeArrowPreference.Settings.self, forKey: .tubeCleanerDeArrow)
        playerCleanerFeatures = try container.decodeIfPresent(PlayerCleanerPreference.Features.self, forKey: .playerCleanerFeatures)
        darkReaderFollowsSystemAppearance = try container.decodeIfPresent(Bool.self, forKey: .darkReaderFollowsSystemAppearance)
        globalPrivacyControlEnabled = try container.decodeIfPresent(Bool.self, forKey: .globalPrivacyControlEnabled)
        filtersShowEnabledOnly = try container.decodeIfPresent(Bool.self, forKey: .filtersShowEnabledOnly)
        userScriptsShowEnabledOnly = try container.decodeIfPresent(Bool.self, forKey: .userScriptsShowEnabledOnly)
        regexRedirectRules = try container.decodeIfPresent([RegexRedirectPreference.Rule].self, forKey: .regexRedirectRules)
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

    struct RestoreResult {
        let lists: [FilterList]
        let foldedSelectedBuiltInIDs: Set<UUID>
        fileprivate let previous: [URL: Data?]
        fileprivate let published: [(url: URL, bytes: Data)]

        func rollback(
            readData: (URL) throws -> Data? = { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                return try Data(contentsOf: url)
            },
            writeData: (Data, URL) throws -> Void = { data, url in
                try data.write(to: url, options: .atomic)
            },
            removeFile: (URL) throws -> Void = { url in
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                try FileManager.default.removeItem(at: url)
            }
        ) -> [Error] {
            var failures: [Error] = []
            for item in published.reversed() {
                do {
                    guard try readData(item.url) == item.bytes else { continue }
                    if let old = previous[item.url] ?? nil {
                        try writeData(old, item.url)
                    } else {
                        try removeFile(item.url)
                    }
                } catch {
                    failures.append(error)
                }
            }
            return failures
        }
    }

    static func restoreWithReceipt(
        _ entries: [WBlockBackup.CustomFilterEntry],
        into existing: [FilterList],
        localFileURL: (FilterList) -> URL?,
        currentAddress: (URL) -> URL,
        preservedCustomIDs: Set<UUID> = [],
        readData: (URL) throws -> Data? = { url in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try Data(contentsOf: url)
        },
        writeData: (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        },
        removeFile: (URL) throws -> Void = { url in
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            try FileManager.default.removeItem(at: url)
        }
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
                    if entry.isSelected { foldedSelectedBuiltInIDs.insert(lists[index].id) }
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
            var restored = FilterList(
                id: id, name: entry.name, url: url,
                category: FilterListCategory(rawValue: entry.category) ?? .custom,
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
                                               autoUpdateOptIn: ($0.updatesAutomatically && $0.autoUpdateOptIn) ? true : nil) }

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
                    content: content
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

        await ConcurrentLogManager.shared.operation("backup-created", fields: ["filters": String(filterSelections.count + customEntries.count), "scripts": String(userScriptEntries.count), "zapperHosts": String(zapperRules.count)])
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
            cosmeticFilteringEnabled: CosmeticFilteringPreference.isEnabled(),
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
        var withdrawnReplacements: [(name: String, updatesAutomatically: Bool?, autoUpdateOptIn: Bool?)] = []
        for selection in backup.filterSelections {
            let url = FilterListLoader.canonicalFilterURLString(selection.url)
            if let index = lists.firstIndex(where: { !$0.isCustom && $0.url.absoluteString == url }) {
                let foldedOn = restored.foldedSelectedBuiltInIDs.contains(lists[index].id)
                lists[index].isSelected = selection.isSelected || foldedOn
                if let enabled = selection.updatesAutomatically {
                    lists[index].updatesAutomatically = enabled
                }
                lists[index].autoUpdateOptIn = lists[index].updatesAutomatically && (selection.autoUpdateOptIn ?? false)
                lists[index].uniqueRuleCount = nil
                if (isPre4Backup || selection.url != url), lists[index].isSelected, FilterListLoader.isReplacedList(lists[index]) {
                    handoverIDs.insert(lists[index].id)
                }
            } else if selection.isSelected,
                      let replacements = FilterListLoader.withdrawnReplacementNames(forURL: selection.url) {
                for name in replacements {
                    withdrawnReplacements.append((name, selection.updatesAutomatically, selection.autoUpdateOptIn))
                }
            } else if let customIdx = lists.firstIndex(where: {
                $0.isCustom && preservedRetiredCustomIDs.contains($0.id)
                    && FilterListLoader.canonicalFilterURLString($0.url.absoluteString) == url
            }) {
                lists[customIdx].isSelected = selection.isSelected
                if let enabled = selection.updatesAutomatically {
                    lists[customIdx].updatesAutomatically = enabled
                }
                lists[customIdx].autoUpdateOptIn = lists[customIdx].updatesAutomatically && (selection.autoUpdateOptIn ?? false)
            }
        }
        // Apply withdrawn AdGuard replacements (Tracking Protection, Russian, Ukrainian, macOS Mobile)
        // after restoring direct selections so an explicit off on EasyPrivacy in 3.2.3 does not undo it.
        for item in withdrawnReplacements {
            if let index = lists.firstIndex(where: { !$0.isCustom && $0.name == item.name }) {
                if !lists[index].isSelected, let auto = item.updatesAutomatically {
                    lists[index].updatesAutomatically = auto
                    lists[index].autoUpdateOptIn = auto && (item.autoUpdateOptIn ?? false)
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
        let keptIDs = Set(lists.map(\.id))
        for dropped in originalLists where dropped.isCustom && !keptIDs.contains(dropped.id) {
            filterManager.removeCustomFilterList(dropped)
        }
        for entry in backup.customFilterLists where !entry.isUnavailable {
            let url = PersistedFilterURL.resolve(entry.url).url
            if let filter = currentLists.first(where: { $0.isCustom && FilterListURLSupport.isSameList($0.url, url) }) {
                CloudSyncManager.shared.clearDeletedCustomListURL(filter.url.absoluteString)
            }
        }

        // 3. Restore whitelist
        await filterManager.dataManager.setWhitelistedDomains(backup.whitelistedDomains)
        await filterManager.dataManager.setFilterDisabledDomains(backup.filterDisabledDomains)
        await filterManager.dataManager.setNoAutoplayEnabled(backup.noAutoplayEnabled)
        await filterManager.dataManager.setNoAutoplayAllowedSites(backup.noAutoplayAllowedSites)
        await filterManager.dataManager.setNoAutoplayBlockedSites(backup.noAutoplayBlockedSites)
        if let gpc = backup.globalPrivacyControlEnabled {
            await filterManager.dataManager.setGlobalPrivacyControlEnabled(gpc)
        }
        await filterManager.dataManager.setUserScriptsDisabledSites(backup.userScriptsDisabledSites)

        // 4. Restore zapper rules (to protobuf)
        let disabledZapperHosts = Set(backup.disabledZapperDomains)
        await ProtobufDataManager.shared.applyZapperRulesBatch(
            rulesByHost: backup.zapperRules,
            disabledByHost: Dictionary(uniqueKeysWithValues:
                Set(backup.zapperRules.keys).union(disabledZapperHosts)
                    .map { ($0, disabledZapperHosts.contains($0)) }
            )
        )

        // 5. Restore userscripts, including custom script content and enabled/update state
        let userScripts = backup.userScripts.map(\.userScript)
        await UserScriptManager.shared.restoreUserScriptsFromBackup(userScripts)
        let restoredUserScripts = UserScriptManager.shared.userScripts
        var disabledHostsByScriptID = ProtobufDataManager.shared.getUserScriptDisabledHosts()
        for entry in backup.userScripts {
            let disabledHosts = entry.disabledHosts
            let restoredScript = entry.userScript
            guard let matchingIndex = UserScriptRestoreMatcher.matchingIndex(
                for: restoredScript,
                in: restoredUserScripts
            ) else {
                continue
            }
            let matchedScript = restoredUserScripts[matchingIndex]
            if let disabledHosts { disabledHostsByScriptID[matchedScript.id.uuidString] = disabledHosts }
            if let siteAccess = entry.siteAccess {
                await ProtobufDataManager.shared.setUserScriptSiteAccess(siteAccess, forScriptID: matchedScript.id.uuidString)
            }
        }
        await ProtobufDataManager.shared.setAllUserScriptDisabledHosts(disabledHostsByScriptID)

        // 6. Restore app preferences when the backup carries them
        if let filtersDisabled = backup.autoUpdateFiltersDisabled {
            await filterManager.dataManager.setAutoUpdateFiltersDisabled(filtersDisabled)
        }
        if let scriptsDisabled = backup.autoUpdateUserScriptsDisabled {
            await filterManager.dataManager.setAutoUpdateUserScriptsDisabled(scriptsDisabled)
        }
        if let autoUpdateEnabled = backup.autoUpdateEnabled {
            await filterManager.dataManager.setAutoUpdateEnabled(autoUpdateEnabled)
        }
        if let hours = backup.autoUpdateIntervalHours {
            await filterManager.dataManager.setAutoUpdateIntervalHours(hours)
        }
        if let lockPortrait = backup.lockPortraitOrientation {
            UserDefaults.standard.set(lockPortrait, forKey: PortraitOrientationLock.storageKey)
        }
        if let appearance = backup.appearance, AppAppearance(rawValue: appearance) != nil {
            UserDefaults.standard.set(appearance, forKey: AppAppearance.storageKey)
        }
        if let cosmetic = backup.cosmeticFilteringEnabled {
            CosmeticFilteringPreference.setEnabled(cosmetic)
        }
        if let sites = backup.cosmeticFilteringSites {
            CosmeticFilteringPreference.setSites(sites)
        }

        if var features = backup.tubeCleanerFeatures {
            if let explicitKeys = backup.tubeCleanerExplicitNewKeys {
                let current = TubeCleanerDeArrowPreference.features()
                if !explicitKeys.contains("disableAutoplay") { features.disableAutoplay = current.disableAutoplay }
                if !explicitKeys.contains("disableStableVolume") { features.disableStableVolume = current.disableStableVolume }
                if !explicitKeys.contains("disableAmbientMode") { features.disableAmbientMode = current.disableAmbientMode }
            }
            UserScriptManager.shared.setTubeCleanerFeatures(features)
        }
        if let settings = backup.tubeCleanerDeArrow { UserScriptManager.shared.setTubeCleanerDeArrow(settings) }
        if let features = backup.playerCleanerFeatures { UserScriptManager.shared.setPlayerCleanerFeatures(features) }
        if let follows = backup.darkReaderFollowsSystemAppearance {
            UserScriptManager.shared.setDarkReaderFollowsSystemAppearance(follows)
        }
        if let enabledOnly = backup.filtersShowEnabledOnly {
            UserDefaults.standard.set(enabledOnly, forKey: ListDisplayOrder.filtersEnabledOnlyKey)
        }
        if let enabledOnly = backup.userScriptsShowEnabledOnly {
            ProtobufDataManager.shared.setUserScriptShowEnabledOnly(enabledOnly)
        }
        if let redirects = backup.regexRedirectRules {
            RegexRedirectPreference.setRules(redirects)
        }

        // 7. Mark unapplied changes so user can apply
        filterManager.markNonSelectionChangesPending()

        // 8. Refresh ZapperRuleManager
        ZapperRuleManager.shared.refresh()
    }
}
