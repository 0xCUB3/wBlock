import Foundation
import wBlockCoreService

// Keep export/restore preference side effects entirely in memory.
@MainActor final class UserDefaults {
    static let standard = UserDefaults()
    var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { nil }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}
enum ListDisplayOrder {
    static let filtersEnabledOnlyKey = "filtersShowEnabledOnly"
}
enum CosmeticFilteringPreference {
    typealias Sites = wBlockCoreService.CosmeticFilteringPreference.Sites
    static func isEnabled() -> Bool { true }
    static func sites() -> Sites { .all }
    static func setEnabled(_ value: Bool) {}
    static func setSites(_ value: Sites) {}
}
enum TubeCleanerDeArrowPreference {
    typealias Features = wBlockCoreService.TubeCleanerDeArrowPreference.Features
    typealias Settings = wBlockCoreService.TubeCleanerDeArrowPreference.Settings
    static func features() -> Features { .init() }
    static func settings() -> Settings { .init() }
}
enum PlayerCleanerPreference {
    typealias Features = wBlockCoreService.PlayerCleanerPreference.Features
    static func features() -> Features { .init() }
}

// Compile the production BackupManager with in-memory service doubles. Only
// the identity-derived inline files are real, and live inside a unique temp dir.
// The address and replacement tables are seams the test sets; the real tables
// are covered by test_filter_catalog_migrations.
struct FilterListLoader {
    nonisolated(unsafe) static var directory: URL!
    nonisolated(unsafe) static var unavailableIDs: Set<UUID> = []
    nonisolated(unsafe) static var migrations: [String: URL] = [:]
    nonisolated(unsafe) static var replacedNames: Set<String> = []
    nonisolated(unsafe) static var retiredURLs: Set<String> = []
    nonisolated(unsafe) static var withdrawnReplacements: [String: [String]] = [:]
    func localFileURL(for filter: FilterList) -> URL? {
        guard !Self.unavailableIDs.contains(filter.id) else { return nil }
        return Self.directory.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: filter))
    }
    static func migratedURL(for urlString: String) -> URL? { migrations[urlString] }
    static func canonicalFilterURLString(_ urlString: String) -> String {
        migratedURL(for: urlString)?.absoluteString ?? urlString
    }
    static func isReplacedList(_ list: FilterList) -> Bool { !list.isCustom && replacedNames.contains(list.name) }
    static func isRetiredBuiltInURL(_ url: URL) -> Bool { retiredURLs.contains(url.absoluteString) }
    static func withdrawnReplacementNames(forURL urlString: String) -> [String]? { withdrawnReplacements[urlString] }
}
actor ConcurrentLogManager {
    static let shared = ConcurrentLogManager()
    func operation(_ event: String, fields: [String: String]) {}
}
@MainActor final class CloudSyncManager {
    static let shared = CloudSyncManager()
    var clearedURLs: [String] = []
    func clearDeletedCustomListURL(_ url: String) { clearedURLs.append(url) }
}
@MainActor final class ProtobufDataManager {
    static let shared = ProtobufDataManager()
    var lastError: Error?
    var disabledSites: [String] = []
    var filterDisabledSites: [String] = []
    var isNoAutoplayEnabled = false
    var noAutoplayAllowedSites: [String] = []
    var noAutoplayBlockedSites: [String] = []
    var isGlobalPrivacyControlEnabled = false
    var userScriptsDisabledSites: [String] = []
    var autoUpdateEnabled = true
    var autoUpdateFiltersDisabled = false
    var autoUpdateUserScriptsDisabled = false
    var autoUpdateIntervalHours = 6.0
    var disabledHosts: [String: [String]] = [:]
    var siteAccess: [String: UserScriptSiteAccess] = [:]
    func userScriptSiteAccess(forScriptID id: String) -> UserScriptSiteAccess { siteAccess[id] ?? .init() }
    func setUserScriptSiteAccess(_ access: UserScriptSiteAccess, forScriptID id: String) async { siteAccess[id] = access }
    var zapperDisabled: [String: Bool] = [:]
    var zapper: [String: [String]] = [:]
    func getUserScriptDisabledHosts() -> [String: [String]] { disabledHosts }
    func getUserScriptDisabledHosts(forScriptID id: String) -> [String] { disabledHosts[id] ?? [] }
    func setAllUserScriptDisabledHosts(_ map: [String: [String]]) async {
        disabledHosts = map.filter { !$0.value.isEmpty }
    }
    func getZapperDomains() -> [String] { Array(zapper.keys) }
    func getZapperRules(forHost host: String) -> [String] { zapper[host] ?? [] }
    func getDisabledZapperDomains() -> [String] { zapperDisabled.filter(\.value).map(\.key) }
    func setWhitelistedDomains(_ value: [String]) async { disabledSites = value }
    func setFilterDisabledDomains(_ value: [String]) async { filterDisabledSites = value }
    func setNoAutoplayEnabled(_ value: Bool) async { isNoAutoplayEnabled = value }
    func setNoAutoplayAllowedSites(_ value: [String]) async { noAutoplayAllowedSites = value }
    func setNoAutoplayBlockedSites(_ value: [String]) async { noAutoplayBlockedSites = value }
    func setGlobalPrivacyControlEnabled(_ value: Bool) async { isGlobalPrivacyControlEnabled = value }
    func setUserScriptsDisabledSites(_ value: [String]) async { userScriptsDisabledSites = value }
    func setAutoUpdateEnabled(_ value: Bool) async { autoUpdateEnabled = value }
    func setAutoUpdateFiltersDisabled(_ value: Bool) async { autoUpdateFiltersDisabled = value }
    func setAutoUpdateUserScriptsDisabled(_ value: Bool) async { autoUpdateUserScriptsDisabled = value }
    func setAutoUpdateIntervalHours(_ value: Double) async { autoUpdateIntervalHours = value }
    var userScriptShowEnabledOnly = false
    func getUserScriptShowEnabledOnly() -> Bool { userScriptShowEnabledOnly }
    func setUserScriptShowEnabledOnly(_ value: Bool) { userScriptShowEnabledOnly = value }
    func applyZapperRulesBatch(rulesByHost: [String: [String]], disabledByHost: [String: Bool]?) async {
        for (host, rules) in rulesByHost { zapper[host] = rules }
        for (host, value) in disabledByHost ?? [:] { zapperDisabled[host] = value }
    }
}
@MainActor final class UserScriptManager {
    static let shared = UserScriptManager()
    var userScripts: [UserScript] = []
    func userScriptsForBackup() async -> [UserScript] { userScripts }
    func restoreUserScriptsFromBackup(_ scripts: [UserScript]) async { userScripts = scripts }
    func setTubeCleanerFeatures(_ value: TubeCleanerDeArrowPreference.Features) {}
    func setTubeCleanerDeArrow(_ value: TubeCleanerDeArrowPreference.Settings) {}
    func setPlayerCleanerFeatures(_ value: PlayerCleanerPreference.Features) {}
    func setDarkReaderFollowsSystemAppearance(_ value: Bool) {}
}
@MainActor final class AppFilterManager {
    var filterLists: [FilterList] = []
    var dataManager = ProtobufDataManager.shared
    var saveFilterListsResult = true
    var saveFilterListsHook: (() -> Void)?
    var adGuardHandoverPending: Set<UUID> = []
    @discardableResult
    func saveFilterLists() async -> Bool {
        saveFilterListsHook?()
        return saveFilterListsResult
    }
    func markNonSelectionChangesPending() {}
    func removeCustomFilterList(_ filter: FilterList) {}
}
@MainActor final class ZapperRuleManager {
    static let shared = ZapperRuleManager()
    func refresh() {}
}
enum PortraitOrientationLock {
    static let storageKey = "unused-backup-test-portrait"
    static let isEnabled = false
}
enum AppAppearance: String {
    case system
    static let storageKey = "unused-backup-test-appearance"
}

@main struct BackupRestoreTests {
    @MainActor static func testAutomaticUpdatePreferences() async throws {
        for enabled in [false, true] {
            let manager = AppFilterManager()
            let id = UUID()
            let builtin = FilterList(name: "Built-in", url: URL(string: "https://example.com/builtin.txt")!,
                                     category: .ads, isSelected: false, updatesAutomatically: enabled)
            let remote = FilterList(name: "Remote", url: URL(string: "https://example.com/custom.txt")!,
                                    category: .privacy, isCustom: true, isSelected: true, updatesAutomatically: enabled,
                                    excludedSites: ["keep.example"], selectedSites: ["only.example"])
            let inline = FilterList(id: id, name: "Inline", url: URL(string: "wblock://userlist/\(id.uuidString)")!,
                                    category: .ads, isCustom: true, updatesAutomatically: enabled)
            let file = FilterListLoader().localFileURL(for: inline)!
            try "||backup.example^".write(to: file, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            manager.filterLists = [builtin, remote, inline]
            UserDefaults.standard.set(!enabled, forKey: ListDisplayOrder.filtersEnabledOnlyKey)
            manager.dataManager.userScriptShowEnabledOnly = enabled
            let data = try await BackupManager.exportData(backup: BackupManager.createBackup(filterManager: manager))
            let backup = try BackupManager.importData(from: data)
            for index in manager.filterLists.indices { manager.filterLists[index].updatesAutomatically = !enabled }
            precondition(backup.filtersShowEnabledOnly == !enabled && backup.userScriptsShowEnabledOnly == enabled)
            UserDefaults.standard.set(enabled, forKey: ListDisplayOrder.filtersEnabledOnlyKey)
            manager.dataManager.userScriptShowEnabledOnly = !enabled
            try await BackupManager.restoreBackup(backup, filterManager: manager)
            precondition(UserDefaults.standard.bool(forKey: ListDisplayOrder.filtersEnabledOnlyKey) == !enabled
                         && manager.dataManager.userScriptShowEnabledOnly == enabled,
                         "show-active toggles for filters and userscripts must round-trip")
            precondition(manager.filterLists.allSatisfy { $0.updatesAutomatically == enabled },
                         "built-in, remote custom and inline automatic-update choices must round-trip")
            precondition(manager.filterLists.map(\.id) == [builtin.id, remote.id, inline.id])
            precondition(manager.filterLists[1].excludedSites == ["keep.example"] && manager.filterLists[1].selectedSites == ["only.example"])
            precondition(manager.filterLists[1].category == .privacy && manager.filterLists[1].isSelected)

            // An omitted setting is no opinion, regardless of backup app version.
            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            for key in ["filterSelections", "customFilterLists"] {
                json[key] = (json[key] as! [[String: Any]]).map { entry in
                    var entry = entry
                    entry.removeValue(forKey: "updatesAutomatically")
                    return entry
                }
            }
            let missing = try BackupManager.importData(from: JSONSerialization.data(withJSONObject: json))
            for index in manager.filterLists.indices { manager.filterLists[index].updatesAutomatically = !enabled }
            try await BackupManager.restoreBackup(missing, filterManager: manager)
            precondition(manager.filterLists.allSatisfy { $0.updatesAutomatically == !enabled },
                         "missing settings must preserve existing choices")
            manager.filterLists = [builtin]
            try await BackupManager.restoreBackup(missing, filterManager: manager)
            precondition(manager.filterLists.filter(\.isCustom).allSatisfy(\.updatesAutomatically),
                         "new custom records without settings use the model default")
        }
        print("PASS backup automatic updates: false/true round trips, missing-field preservation, new defaults, identity/site/category state")
    }

    @MainActor static func testLocalSourceAvailability() async throws {
        let manager = AppFilterManager()
        let id = UUID()
        let filter = FilterList(id: id, name: "Local rules", url: URL(string: "wblock://userlist/\(id.uuidString)")!,
                                category: .custom, isCustom: true, isSelected: false)
        let file = FilterListLoader().localFileURL(for: filter)!
        defer {
            try? FileManager.default.removeItem(at: file)
            FilterListLoader.unavailableIDs = []
        }
        manager.filterLists = [filter]

        func expectCreationFailure() async throws {
            do {
                _ = try await BackupManager.createBackup(filterManager: manager)
                fatalError("unavailable local source must abort export, even for a disabled list")
            } catch BackupContentError.unavailableLocalFilter(let name) {
                precondition(name == filter.name)
            }
        }
        try await expectCreationFailure()
        try Data([0xFF, 0xFE, 0xFF]).write(to: file)
        try await expectCreationFailure()
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try await expectCreationFailure()
        try FileManager.default.removeItem(at: file)
        FilterListLoader.unavailableIDs = [id]
        try await expectCreationFailure()
        FilterListLoader.unavailableIDs = []

        for source in ["", "||example.com^\n! Unicode 🐺\n"] {
            try source.write(to: file, atomically: true, encoding: .utf8)
            let backup = try await BackupManager.createBackup(filterManager: manager)
            let decoded = try BackupManager.importData(from: BackupManager.exportData(backup: backup))
            precondition(decoded.customFilterLists[0].content == source)
            try await BackupManager.restoreBackup(decoded, filterManager: manager)
            let restored = try String(contentsOf: file, encoding: .utf8)
            precondition(restored == source, "empty content is authoritative, not missing")
        }

        var incomplete = try await BackupManager.createBackup(filterManager: manager)
        incomplete.customFilterLists[0].content = "||must-not-write.example^"
        var missing = incomplete.customFilterLists[0]
        missing.url = "wblock://userlist/\(UUID().uuidString)"
        missing.name = "Missing list"
        missing.content = nil
        incomplete.customFilterLists.append(missing)
        let decoded = try BackupManager.importData(from: BackupManager.exportData(backup: incomplete))
        let before = try Data(contentsOf: file)
        let beforeIDs = manager.filterLists.map(\.id)
        do {
            try await BackupManager.restoreBackup(decoded, filterManager: manager)
            fatalError("incomplete legacy exports must fail before changing any files or metadata")
        } catch BackupContentError.unavailableLocalFilter(let name) {
            precondition(name == "Missing list")
        }
        let after = try Data(contentsOf: file)
        precondition(after == before && manager.filterLists.map(\.id) == beforeIDs)

        manager.filterLists = [FilterList(name: "Remote", url: URL(string: "https://example.com/list.txt")!,
                                         category: .custom, isCustom: true)]
        let remote = try await BackupManager.createBackup(filterManager: manager)
        precondition(remote.customFilterLists[0].content == nil)
        try await BackupManager.restoreBackup(BackupManager.importData(from: BackupManager.exportData(backup: remote)),
                                              filterManager: manager)
        print("PASS backup sources: missing, invalid UTF-8, unreadable, unavailable path, empty, valid, remote, atomic rejection")
    }

    // A 3.2.3 backup names built-in lists by the addresses 3.2.3 used. Moved addresses must still
    // match, and a replaced AdGuard list the backup had on is queued to hand over.
    @MainActor static func testThreeTwoThreeBuiltInSelections() async throws {
        let oldPrivacy = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/118_optimized.txt"
        let oldBase = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/2_optimized.txt"
        let privacyURL = URL(string: "https://example.com/easyprivacy.txt")!
        let baseURL = URL(string: "https://example.com/adguard-base.txt")!
        FilterListLoader.migrations = [oldPrivacy: privacyURL, oldBase: baseURL]
        FilterListLoader.replacedNames = ["AdGuard Base Filter"]
        defer {
            FilterListLoader.migrations = [:]
            FilterListLoader.replacedNames = []
        }
        func restore(baseOn: Bool) async throws -> AppFilterManager {
            let manager = AppFilterManager()
            let privacy = FilterList(name: "EasyPrivacy", url: privacyURL, category: .privacy, isSelected: true)
            let base = FilterList(name: "AdGuard Base Filter", url: baseURL, category: .ads, isSelected: false)
            let other = FilterList(name: "Other", url: URL(string: "https://example.com/other.txt")!, category: .ads, isSelected: false)
            manager.filterLists = [privacy, base, other]
            let backup = WBlockBackup(version: 1, createdAt: Date(), appVersion: "3.2.3",
                filterSelections: [
                    .init(url: oldPrivacy, isSelected: false),
                    .init(url: oldBase, isSelected: baseOn),
                    .init(url: "https://example.com/other.txt", isSelected: true),
                ],
                customFilterLists: [], whitelistedDomains: [], zapperRules: [:], disabledZapperDomains: [], userScripts: [])
            try await BackupManager.restoreBackup(backup, filterManager: manager)
            return manager
        }

        let manager = try await restore(baseOn: true)
        precondition(manager.filterLists.first { $0.name == "EasyPrivacy" }?.isSelected == false,
                     "a list whose address moved must restore its backed-up selection")
        precondition(manager.filterLists.first { $0.name == "AdGuard Base Filter" }?.isSelected == true)
        precondition(manager.filterLists.first { $0.name == "Other" }?.isSelected == true)
        let baseID = manager.filterLists.first { $0.name == "AdGuard Base Filter" }!.id
        precondition(manager.adGuardHandoverPending == [baseID], "a restored replaced list must queue its handover")

        let off = try await restore(baseOn: false)
        precondition(off.adGuardHandoverPending.isEmpty, "a replaced list that the backup had off queues nothing")
        print("PASS backup 3.2.3 selections: moved addresses restore, replaced AdGuard lists queue their handover")
    }

    @MainActor static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        FilterListLoader.directory = directory
        try await testAutomaticUpdatePreferences()
        try await testLocalSourceAvailability()
        try await testThreeTwoThreeBuiltInSelections()
        for content: String? in [nil, "", "||example.com^"] {
            let manager = AppFilterManager()
            var backup = try await BackupManager.createBackup(filterManager: manager)
            let url = "wblock://userlist/12EDE904-DAB1-4F65-9F6C-BA5CF3ADA37C"
            backup.customFilterLists = [.init(name: "Legacy rules", url: "wblock-invalid-filter:unavailable?source=\(url)", category: "Custom", isSelected: false, description: "", content: content)]
            let decoded = try BackupManager.importData(from: BackupManager.exportData(backup: backup))
            precondition(decoded.customFilterLists[0].isUnavailable == (content == nil))
            precondition(decoded.restoreConfirmation.contains("Legacy rules") == (content == nil))
            try await BackupManager.restoreBackup(decoded, filterManager: manager)
            precondition(manager.filterLists.count == (content == nil ? 0 : 1))
            if let filter = manager.filterLists.first {
                precondition(filter.url.absoluteString == url && !filter.isSelected)
                precondition(CloudSyncManager.shared.clearedURLs.contains(url))
                precondition(try! String(contentsOf: FilterListLoader().localFileURL(for: filter)!, encoding: .utf8) == content)
            }
        }
        let id = UUID()
        let url = "wblock://userlist/\(id.uuidString)"
        let manager = AppFilterManager()
        let original = FilterList(id: id, name: "Edited", url: URL(string: url)!, category: .ads,
                                  isCustom: true, description: "Edited description", uniqueRuleCount: 99)
        manager.filterLists = [original]
        let file = FilterListLoader().localFileURL(for: original)!
        try "||edited.example^".write(to: file, atomically: true, encoding: .utf8)
        var script = UserScript(id: UUID(), name: "Local", url: nil, content: "// ==UserScript==\n// @name Local\n// ==/UserScript==\n")
        script.isLocal = true
        let selected = UserScriptSiteAccess(onlySelectedSites: true)
        let scriptEntry = WBlockBackup.UserScriptEntry(userScript: script, disabledHosts: [], siteAccess: selected)
        let backup = WBlockBackup(version: 1, createdAt: Date(), appVersion: "test",
            filterSelections: [],
            customFilterLists: [.init(name: "Backup title", url: url, category: FilterListCategory.privacy.rawValue,
                                     isSelected: true, description: "Backup description", content: "||backup.example^\n")],
            whitelistedDomains: [], zapperRules: ["example.com": [".ad"]], disabledZapperDomains: ["disabled-only.example"],
            userScripts: [scriptEntry])
        let decoded = try BackupManager.importData(from: BackupManager.exportData(backup: backup))
        precondition(decoded.userScripts[0].disabledHosts == [], "explicit empty state must round-trip")
        precondition(decoded.userScripts[0].siteAccess == selected, "empty selected-sites mode must round-trip")
        ProtobufDataManager.shared.disabledHosts = [script.id.uuidString: ["example.com"], "unrelated": ["keep.example"]]
        ProtobufDataManager.shared.zapperDisabled = ["example.com": true, "unrelated.example": true, "disabled-only.example": false]
        ProtobufDataManager.shared.zapper["disabled-only.example"] = [".local-ad"]
        try await BackupManager.restoreBackup(decoded, filterManager: manager)
        precondition(manager.filterLists.count == 1 && manager.filterLists[0].id == id)
        precondition(manager.filterLists[0].name == "Backup title")
        precondition(manager.filterLists[0].description == "Backup description")
        precondition(manager.filterLists[0].category == .privacy && manager.filterLists[0].isSelected)
        precondition(manager.filterLists[0].sourceRuleCount == 1 && manager.filterLists[0].uniqueRuleCount == nil)
        let restoredContent = try String(contentsOf: file, encoding: .utf8)
        precondition(restoredContent == "||backup.example^\n")
        precondition(ProtobufDataManager.shared.disabledHosts[script.id.uuidString] == nil)
        precondition(ProtobufDataManager.shared.disabledHosts["unrelated"] == ["keep.example"])
        precondition(ProtobufDataManager.shared.userScriptSiteAccess(forScriptID: script.id.uuidString) == selected)
        precondition(ProtobufDataManager.shared.zapperDisabled["example.com"] == false)
        precondition(ProtobufDataManager.shared.zapperDisabled["unrelated.example"] == true)
        precondition(ProtobufDataManager.shared.zapperDisabled["disabled-only.example"] == true)

        // Caller-level persistence failure must roll back transaction-owned inline
        // bytes, restore unchanged in-memory metadata, and leave Cloud tombstones alone.
        let persistenceFailureManager = AppFilterManager()
        persistenceFailureManager.filterLists = [original]
        try "||persist-original.example^".write(to: file, atomically: true, encoding: .utf8)
        persistenceFailureManager.saveFilterListsResult = false
        let persistenceError = NSError(domain: "BackupPersistenceTest", code: 77)
        persistenceFailureManager.dataManager.lastError = persistenceError
        CloudSyncManager.shared.clearedURLs.removeAll()
        do {
            try await BackupManager.restoreBackup(decoded, filterManager: persistenceFailureManager)
            fatalError("metadata persistence failure must abort backup restore")
        } catch let error as BackupCustomFilterRestorer.RestoreWriteError {
            let original = error.original as NSError
            precondition(original.domain == persistenceError.domain && original.code == persistenceError.code,
                         "restore must preserve the metadata persistence error")
        }
        let contentAfterPersistenceFailure = try String(contentsOf: file, encoding: .utf8)
        precondition(contentAfterPersistenceFailure == "||persist-original.example^")
        precondition(persistenceFailureManager.filterLists == [original])
        precondition(CloudSyncManager.shared.clearedURLs.isEmpty,
                     "failed metadata persistence must not clear deletion tombstones")

        // If another MainActor edit lands while persistence is awaited, failure must
        // not replace that newer in-memory state with the pre-restore snapshot.
        var newer = original
        newer.name = "Newer edit"
        persistenceFailureManager.filterLists = [original]
        persistenceFailureManager.saveFilterListsHook = {
            persistenceFailureManager.filterLists = [newer]
        }
        do {
            try await BackupManager.restoreBackup(decoded, filterManager: persistenceFailureManager)
            fatalError("metadata persistence failure must still abort after a newer in-memory edit")
        } catch is BackupCustomFilterRestorer.RestoreWriteError {}
        precondition(persistenceFailureManager.filterLists == [newer],
                     "rollback must not overwrite newer in-memory filter edits")
        let contentAfterNewerEditFailure = try String(contentsOf: file, encoding: .utf8)
        precondition(contentAfterNewerEditFailure == "||persist-original.example^")
        persistenceFailureManager.saveFilterListsHook = nil
        persistenceFailureManager.saveFilterListsResult = true

        // Successful persistence must still respect a newer in-memory deletion that
        // lands while the save is awaited; do not clear that filter's deletion marker.
        let successfulConcurrentDeleteManager = AppFilterManager()
        successfulConcurrentDeleteManager.filterLists = [original]
        successfulConcurrentDeleteManager.saveFilterListsHook = {
            successfulConcurrentDeleteManager.filterLists = []
        }
        CloudSyncManager.shared.clearedURLs.removeAll()
        try await BackupManager.restoreBackup(decoded, filterManager: successfulConcurrentDeleteManager)
        precondition(successfulConcurrentDeleteManager.filterLists.isEmpty)
        precondition(CloudSyncManager.shared.clearedURLs.isEmpty,
                     "post-save tombstone clearing must use current membership after concurrent deletion")

        let fresh = AppFilterManager()
        try await BackupManager.restoreBackup(decoded, filterManager: fresh)
        try await BackupManager.restoreBackup(decoded, filterManager: fresh)
        precondition(fresh.filterLists.count == 1 && fresh.filterLists[0].id == id, "restore must be idempotent")

        var legacy = decoded
        legacy.userScripts[0].disabledHosts = nil
        legacy.userScripts[0].siteAccess = nil
        ProtobufDataManager.shared.disabledHosts[script.id.uuidString] = ["preserve.example"]
        try await BackupManager.restoreBackup(legacy, filterManager: manager)
        precondition(ProtobufDataManager.shared.disabledHosts[script.id.uuidString] == ["preserve.example"])
        precondition(ProtobufDataManager.shared.userScriptSiteAccess(forScriptID: script.id.uuidString) == selected, "legacy backup cannot broaden selected-sites mode")

        var invalid = decoded
        invalid.customFilterLists[0].content = "||must-not-write.example^"
        var badEntry = invalid.customFilterLists[0]
        badEntry.url = "wblock://userlist/not-a-uuid"
        invalid.customFilterLists.append(badEntry)
        do {
            try await BackupManager.restoreBackup(invalid, filterManager: manager)
            fatalError("malformed inline identities must be rejected before any writes")
        } catch is CocoaError {}
        let afterInvalidRestore = try String(contentsOf: file, encoding: .utf8)
        precondition(afterInvalidRestore == "||backup.example^\n")

        let remoteID = UUID()
        let remote = FilterList(id: remoteID, name: "Old", url: URL(string: "https://example.com/list.txt")!,
                                category: .ads, isCustom: true, uniqueRuleCount: 500)
        let remoteEntry = WBlockBackup.CustomFilterEntry(name: "Restored", url: remote.url.absoluteString,
            category: FilterListCategory.privacy.rawValue, isSelected: true, description: "Restored description")
        let restored = try BackupCustomFilterRestorer.restoreWithReceipt([remoteEntry], into: [remote], localFileURL: { _ in nil }, currentAddress: { $0 }).lists
        precondition(restored.count == 1 && restored[0].id == remoteID && restored[0].name == "Restored")
        precondition(restored[0].category == .privacy && restored[0].uniqueRuleCount == nil)
        // Custom lists added after the backup was taken don't survive restoring it (#938).
        let added = FilterList(name: "Added later", url: URL(string: "https://example.com/added.txt")!, category: .custom, isCustom: true)
        let replaced = try BackupCustomFilterRestorer.restoreWithReceipt([remoteEntry], into: [remote, added], localFileURL: { _ in nil }, currentAddress: { $0 }).lists
        precondition(replaced.map(\.id) == [remoteID], "restore must drop custom lists the backup doesn't have")
        // A custom copy of a built-in list restores onto that list, not as a second one.
        let builtIn = FilterList(name: "uBlock filters – Ads", url: URL(string: "https://example.com/builtin.txt")!, category: .ads)
        let copy = WBlockBackup.CustomFilterEntry(name: "Copy", url: "https://example.com/old-builtin.txt",
            category: FilterListCategory.custom.rawValue, isSelected: true, description: "")
        let folded = try BackupCustomFilterRestorer.restoreWithReceipt([copy], into: [builtIn, remote], localFileURL: { _ in nil },
            currentAddress: { $0.absoluteString.hasSuffix("old-builtin.txt") ? builtIn.url : $0 }).lists
        precondition(folded.map(\.id) == [builtIn.id] && folded[0].isSelected && !folded[0].isCustom)

        // A failure after the first inline publish must roll back every file and
        // leave the caller's metadata untouched because restore never returned.
        let id2 = UUID()
        let url2 = "wblock://userlist/\(id2.uuidString)"
        let original2 = FilterList(id: id2, name: "Second", url: URL(string: url2)!, category: .ads,
                                   isCustom: true, description: "Second original")
        let file2 = FilterListLoader().localFileURL(for: original2)!
        try "||second-original.example^".write(to: file2, atomically: true, encoding: .utf8)
        let originals = [original, original2]
        let entries = [
            WBlockBackup.CustomFilterEntry(name: "First restored", url: url, category: FilterListCategory.privacy.rawValue,
                                           isSelected: true, description: "First restored", content: "||first-new.example^\n"),
            WBlockBackup.CustomFilterEntry(name: "Second restored", url: url2, category: FilterListCategory.privacy.rawValue,
                                           isSelected: true, description: "Second restored", content: "||second-new.example^\n"),
        ]
        var writes = 0
        do {
            _ = try BackupCustomFilterRestorer.restoreWithReceipt(
                entries,
                into: originals,
                localFileURL: FilterListLoader().localFileURL(for:),
                currentAddress: { $0 },
                writeData: { data, destination in
                    writes += 1
                    if writes == 2 { throw CocoaError(.fileWriteUnknown) }
                    try data.write(to: destination, options: .atomic)
                }
            )
            fatalError("second inline write failure must abort restore")
        } catch {}
        let firstAfterFailure = try String(contentsOf: file, encoding: .utf8)
        let secondAfterFailure = try String(contentsOf: file2, encoding: .utf8)
        precondition(firstAfterFailure == "||backup.example^\n")
        precondition(secondAfterFailure == "||second-original.example^")
        precondition(originals[0].name == "Edited" && originals[1].name == "Second",
                     "failed file transaction must not publish restored metadata")

        // Rollback must not clobber bytes published by a newer writer after our
        // first write. The second injected write fails after replacing the first
        // transaction-owned file with concurrent content.
        var concurrentWriteCount = 0
        var firstPublishedURL: URL?
        do {
            _ = try BackupCustomFilterRestorer.restoreWithReceipt(
                entries,
                into: originals,
                localFileURL: FilterListLoader().localFileURL(for:),
                currentAddress: { $0 },
                writeData: { data, destination in
                    concurrentWriteCount += 1
                    if concurrentWriteCount == 1 {
                        firstPublishedURL = destination
                        try data.write(to: destination, options: .atomic)
                        return
                    }
                    if let firstPublishedURL {
                        try Data("||concurrent-newer.example^".utf8).write(to: firstPublishedURL, options: .atomic)
                    }
                    throw CocoaError(.fileWriteUnknown)
                }
            )
            fatalError("injected concurrent failure must abort restore")
        } catch {}
        guard let firstPublishedURL else { fatalError("first transaction write must occur") }
        let concurrentContent = try String(contentsOf: firstPublishedURL, encoding: .utf8)
        precondition(concurrentContent == "||concurrent-newer.example^",
                     "rollback must not overwrite a concurrent newer file")

        // 3.2.3 backup: withdrawn Tracking Protection turns on replacements, retired custom copy survives, folded custom wins over built-in off, and 4.0 backup skips handover.
        let reg3 = "https://example.com/3_optimized.txt", reg207 = "https://example.com/207_optimized.txt"
        let uboPrivacyURL = URL(string: "https://example.com/ubo-privacy.txt")!
        let adGuardBaseURL = URL(string: "https://example.com/ag-base.txt")!
        FilterListLoader.retiredURLs = [reg207]
        FilterListLoader.withdrawnReplacements = [reg3: ["uBlock filters – Privacy"]]
        FilterListLoader.replacedNames = ["AdGuard Base Filter"]
        let mgr = AppFilterManager()
        mgr.filterLists = [
            FilterList(name: "uBlock filters – Privacy", url: uboPrivacyURL, category: .privacy, isSelected: false),
            FilterList(name: "AdGuard Base Filter", url: adGuardBaseURL, category: .ads, isSelected: false),
            FilterList(name: "Adblock Warning Removal List", url: URL(string: reg207)!, category: .annoyances, isCustom: true, isSelected: true),
        ]
        let backup323 = WBlockBackup(
            version: 1, createdAt: Date(), appVersion: "3.2.3",
            filterSelections: [
                .init(url: reg3, isSelected: true, updatesAutomatically: false),
                .init(url: reg207, isSelected: true),
                .init(url: adGuardBaseURL.absoluteString, isSelected: false),
            ],
            customFilterLists: [
                .init(name: "Base Copy", url: adGuardBaseURL.absoluteString, category: "Ads", isSelected: true, description: ""),
            ],
            whitelistedDomains: [], zapperRules: [:], disabledZapperDomains: [], userScripts: []
        )
        try await BackupManager.restoreBackup(backup323, filterManager: mgr)
        precondition(mgr.filterLists.first { $0.name == "uBlock filters – Privacy" }?.isSelected == true, "withdrawn 3.2.3 Tracking Protection must enable replacement")
        precondition(mgr.filterLists.first { $0.name == "uBlock filters – Privacy" }?.updatesAutomatically == false, "withdrawn replacement must inherit auto-update setting")
        precondition(mgr.filterLists.contains { $0.url.absoluteString == reg207 && $0.isCustom && $0.isSelected }, "retired custom copy referenced by 3.2.3 backup must survive")
        precondition(mgr.filterLists.first { $0.name == "AdGuard Base Filter" }?.isSelected == true, "folded custom selection must not be overwritten by built-in false")
        precondition(!mgr.adGuardHandoverPending.isEmpty, "3.2.3 backup must queue handover for selected replaced AdGuard list")
        mgr.adGuardHandoverPending = []
        let backup40 = WBlockBackup(
            version: 1, createdAt: Date(), appVersion: "4.0.0",
            filterSelections: [.init(url: adGuardBaseURL.absoluteString, isSelected: true)],
            customFilterLists: [], whitelistedDomains: [], zapperRules: [:], disabledZapperDomains: [], userScripts: []
        )
        try await BackupManager.restoreBackup(backup40, filterManager: mgr)
        precondition(mgr.adGuardHandoverPending.isEmpty, "4.0 backup must not re-run handover over deliberate AdGuard Base choice")
        print("PASS backup restore: metadata, source, identities, empty/legacy states, validation")
    }
}
