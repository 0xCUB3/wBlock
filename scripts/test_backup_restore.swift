import Foundation
import wBlockCoreService

@MainActor final class UserDefaults {
    static let standard = UserDefaults(); var values: [String: Any] = [:]
    func string(forKey key: String) -> String? { values[key] as? String }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}
enum ListDisplayOrder { static let filtersEnabledOnlyKey = "filtersShowEnabledOnly" }
enum CosmeticFilteringPreference {
    typealias Sites = wBlockCoreService.CosmeticFilteringPreference.Sites
    static func isEnabled() -> Bool { true }; static func sites() -> Sites { .all }
    static func setEnabled(_ value: Bool) {}; static func setSites(_ value: Sites) {}
}
enum ZapperMenuPreference {
    nonisolated(unsafe) static var enabled = true
    static func isEnabled() -> Bool { enabled }; static func setEnabled(_ value: Bool) { enabled = value }
}
enum TubeCleanerDeArrowPreference {
    typealias Features = wBlockCoreService.TubeCleanerDeArrowPreference.Features
    typealias Settings = wBlockCoreService.TubeCleanerDeArrowPreference.Settings
    static func features() -> Features { .init() }; static func settings() -> Settings { .init() }
}
enum PlayerCleanerPreference {
    typealias Features = wBlockCoreService.PlayerCleanerPreference.Features
    static func features() -> Features { .init() }
}
struct FilterListLoader {
    nonisolated(unsafe) static var directory: URL!, unavailableIDs: Set<UUID> = [], migrations: [String: URL] = [:], replacedNames: Set<String> = [], retiredURLs: Set<String> = [], withdrawnReplacements: [String: [String]] = [:]
    func localFileURL(for filter: FilterList) -> URL? {
        Self.unavailableIDs.contains(filter.id) ? nil : Self.directory.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: filter))
    }
    static func migratedURL(for urlString: String) -> URL? { migrations[urlString] }
    static func canonicalFilterURLString(_ urlString: String) -> String { migratedURL(for: urlString)?.absoluteString ?? urlString }
    static func isReplacedList(_ list: FilterList) -> Bool { !list.isCustom && replacedNames.contains(list.name) }
    static func isRetiredBuiltInURL(_ url: URL) -> Bool { retiredURLs.contains(url.absoluteString) }
    static func withdrawnReplacementNames(forURL urlString: String) -> [String]? { withdrawnReplacements[urlString] }
}
enum LocalizedStrings { static func text(_ key: String, comment: String = "") -> String { key } }
enum LogCategory { case system }
actor ConcurrentLogManager {
    static let shared = ConcurrentLogManager()
    func info(_ category: LogCategory, _ message: String, metadata: [String: String]? = nil) {}
}
@MainActor final class CloudSyncManager {
    static let shared = CloudSyncManager(); var clearedURLs: [String] = []
    func clearDeletedCustomListURL(_ url: String) { clearedURLs.append(url) }
}
@MainActor final class ProtobufDataManager {
    static let shared = ProtobufDataManager()
    var lastError: Error?, disabledSites: [String] = [], filterDisabledSites: [String] = [], isNoAutoplayEnabled = false
    var noAutoplayAllowedSites: [String] = [], noAutoplayBlockedSites: [String] = [], isGlobalPrivacyControlEnabled = false, isBlockedRequestCountEnabled = false, userScriptsDisabledSites: [String] = []
    var autoUpdateEnabled = true, autoUpdateFiltersDisabled = false, autoUpdateUserScriptsDisabled = false, autoUpdateIntervalHours = 6.0
    var disabledHosts: [String: [String]] = [:], siteAccess: [String: UserScriptSiteAccess] = [:], zapperDisabled: [String: Bool] = [:], zapper: [String: [String]] = [:], userScriptShowEnabledOnly = false
    func userScriptSiteAccess(forScriptID id: String) -> UserScriptSiteAccess { siteAccess[id] ?? .init() }
    func setUserScriptSiteAccess(_ access: UserScriptSiteAccess, forScriptID id: String) async { siteAccess[id] = access }
    func getUserScriptDisabledHosts() -> [String: [String]] { disabledHosts }
    func getUserScriptDisabledHosts(forScriptID id: String) -> [String] { disabledHosts[id] ?? [] }
    func setAllUserScriptDisabledHosts(_ map: [String: [String]]) async { disabledHosts = map.filter { !$0.value.isEmpty } }
    func getZapperDomains() -> [String] { Array(zapper.keys) }
    func getZapperRules(forHost host: String) -> [String] { zapper[host] ?? [] }
    func getDisabledZapperDomains() -> [String] { zapperDisabled.filter(\.value).map(\.key) }
    func setWhitelistedDomains(_ value: [String]) async { disabledSites = value }
    func setFilterDisabledDomains(_ value: [String]) async { filterDisabledSites = value }
    func setNoAutoplayEnabled(_ value: Bool) async { isNoAutoplayEnabled = value }
    func setNoAutoplayAllowedSites(_ value: [String]) async { noAutoplayAllowedSites = value }
    func setNoAutoplayBlockedSites(_ value: [String]) async { noAutoplayBlockedSites = value }
    func setGlobalPrivacyControlEnabled(_ value: Bool) async { isGlobalPrivacyControlEnabled = value }
    func setBlockedRequestCountEnabled(_ value: Bool) async { isBlockedRequestCountEnabled = value }
    func setUserScriptsDisabledSites(_ value: [String]) async { userScriptsDisabledSites = value }
    func setAutoUpdateEnabled(_ value: Bool) async { autoUpdateEnabled = value }
    func setAutoUpdateFiltersDisabled(_ value: Bool) async { autoUpdateFiltersDisabled = value }
    func setAutoUpdateUserScriptsDisabled(_ value: Bool) async { autoUpdateUserScriptsDisabled = value }
    func setAutoUpdateIntervalHours(_ value: Double) async { autoUpdateIntervalHours = value }
    func getUserScriptShowEnabledOnly() -> Bool { userScriptShowEnabledOnly }
    func setUserScriptShowEnabledOnly(_ value: Bool) { userScriptShowEnabledOnly = value }
    func applyZapperRulesBatch(rulesByHost: [String: [String]], disabledByHost: [String: Bool]?) async {
        for (h, r) in rulesByHost { zapper[h] = r }; for (h, v) in disabledByHost ?? [:] { zapperDisabled[h] = v }
    }
}
@MainActor final class UserScriptManager {
    static let shared = UserScriptManager(); var userScripts: [UserScript] = []
    func userScriptsForBackup() async -> [UserScript] { userScripts }
    func restoreUserScriptsFromBackup(_ scripts: [UserScript]) async { userScripts = scripts }
    func setTubeCleanerFeatures(_ value: TubeCleanerDeArrowPreference.Features) {}
    func setTubeCleanerDeArrow(_ value: TubeCleanerDeArrowPreference.Settings) {}
    func setPlayerCleanerFeatures(_ value: PlayerCleanerPreference.Features) {}
    func setDarkReaderFollowsSystemAppearance(_ value: Bool) {}
}
@MainActor final class AppFilterManager {
    var filterLists: [FilterList] = [], dataManager = ProtobufDataManager.shared, saveFilterListsResult = true, saveFilterListsHook: (() -> Void)?, adGuardHandoverPending: Set<UUID> = []
    @discardableResult func saveFilterLists() async -> Bool { saveFilterListsHook?(); return saveFilterListsResult }
    func markNonSelectionChangesPending() {}
    func removeCustomFilterList(_ filter: FilterList) {
        // Mirror AppFilterManager+CustomFilters.swift:317 (matches by id OR matching custom URL).
        filterLists.removeAll { $0.id == filter.id || ($0.isCustom && $0.url == filter.url) }
    }
}
@MainActor final class ZapperRuleManager { static let shared = ZapperRuleManager(); func refresh() {} }
enum PortraitOrientationLock { static let storageKey = "unused-backup-test-portrait", isEnabled = false }
enum AppAppearance: String { case system; static let storageKey = "unused-backup-test-appearance" }
enum AppMode: String { case basic, advanced; static let storageKey = "wBlock.appMode" }

private func makeBackup(appVersion: String = "test", selections: [WBlockBackup.FilterSelection] = [], customs: [WBlockBackup.CustomFilterEntry] = [],
                        zapper: [String: [String]] = [:], disabledZapper: [String] = [], scripts: [WBlockBackup.UserScriptEntry] = []) -> WBlockBackup {
    WBlockBackup(version: 1, createdAt: Date(), appVersion: appVersion, filterSelections: selections, customFilterLists: customs,
                 whitelistedDomains: [], filterDisabledDomains: [], zapperRules: zapper, disabledZapperDomains: disabledZapper, userScripts: scripts)
}
private func roundTrip(_ backup: WBlockBackup) throws -> WBlockBackup { try BackupManager.importData(from: BackupManager.exportData(backup: backup)) }

@main struct BackupRestoreTests {
    @MainActor static func testAutomaticUpdatePreferences() async throws {
        for enabled in [false, true] {
            let manager = AppFilterManager(), id = UUID()
            let builtin = FilterList(name: "Built-in", url: URL(string: "https://example.com/builtin.txt")!, category: .ads, isSelected: false, updatesAutomatically: enabled)
            let remote = FilterList(name: "Remote", url: URL(string: "https://example.com/custom.txt")!, category: .privacy, isCustom: true, isSelected: true, updatesAutomatically: enabled, excludedSites: ["keep.example"], selectedSites: ["only.example"])
            let inline = FilterList(id: id, name: "Inline", url: URL(string: "wblock://userlist/\(id.uuidString)")!, category: .ads, isCustom: true, updatesAutomatically: enabled)
            let file = FilterListLoader().localFileURL(for: inline)!
            try "||backup.example^".write(to: file, atomically: true, encoding: .utf8); defer { try? FileManager.default.removeItem(at: file) }
            manager.filterLists = [builtin, remote, inline]
            UserDefaults.standard.set(!enabled, forKey: ListDisplayOrder.filtersEnabledOnlyKey); manager.dataManager.userScriptShowEnabledOnly = enabled
            let expectedMode: AppMode = enabled ? .advanced : .basic
            UserDefaults.standard.set(expectedMode.rawValue, forKey: AppMode.storageKey); manager.dataManager.isBlockedRequestCountEnabled = enabled
            ZapperMenuPreference.enabled = enabled
            let data = try await BackupManager.exportData(backup: BackupManager.createBackup(filterManager: manager))
            let backup = try BackupManager.importData(from: data)
            ZapperMenuPreference.enabled = !enabled
            for i in manager.filterLists.indices { manager.filterLists[i].updatesAutomatically = !enabled }
            precondition(backup.filtersShowEnabledOnly == !enabled && backup.userScriptsShowEnabledOnly == enabled
                         && backup.appMode == expectedMode.rawValue && backup.blockedRequestCountEnabled == enabled)
            UserDefaults.standard.set(enabled, forKey: ListDisplayOrder.filtersEnabledOnlyKey); manager.dataManager.userScriptShowEnabledOnly = !enabled
            UserDefaults.standard.set((enabled ? AppMode.basic : .advanced).rawValue, forKey: AppMode.storageKey); manager.dataManager.isBlockedRequestCountEnabled = !enabled
            try await BackupManager.restoreBackup(backup, filterManager: manager)
            precondition(UserDefaults.standard.bool(forKey: ListDisplayOrder.filtersEnabledOnlyKey) == !enabled && manager.dataManager.userScriptShowEnabledOnly == enabled
                         && UserDefaults.standard.string(forKey: AppMode.storageKey) == expectedMode.rawValue
                         && manager.dataManager.isBlockedRequestCountEnabled == enabled && ZapperMenuPreference.enabled == enabled
                         && manager.filterLists.allSatisfy { $0.updatesAutomatically == enabled } && manager.filterLists.map(\.id) == [builtin.id, remote.id, inline.id]
                         && manager.filterLists[1].excludedSites == ["keep.example"] && manager.filterLists[1].selectedSites == ["only.example"]
                         && manager.filterLists[1].category == .privacy && manager.filterLists[1].isSelected)

            var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            for key in ["filterSelections", "customFilterLists"] { json[key] = (json[key] as! [[String: Any]]).map { var e = $0; e.removeValue(forKey: "updatesAutomatically"); return e } }
            json.removeValue(forKey: "appMode"); json.removeValue(forKey: "blockedRequestCountEnabled")
            let missing = try BackupManager.importData(from: JSONSerialization.data(withJSONObject: json))
            for i in manager.filterLists.indices { manager.filterLists[i].updatesAutomatically = !enabled }
            UserDefaults.standard.set((enabled ? AppMode.basic : .advanced).rawValue, forKey: AppMode.storageKey); manager.dataManager.isBlockedRequestCountEnabled = !enabled
            try await BackupManager.restoreBackup(missing, filterManager: manager)
            precondition(manager.filterLists.allSatisfy { $0.updatesAutomatically == !enabled }
                         && UserDefaults.standard.string(forKey: AppMode.storageKey) == (enabled ? AppMode.basic : .advanced).rawValue
                         && manager.dataManager.isBlockedRequestCountEnabled == !enabled, "missing settings must preserve existing choices")
            var invalidMode = backup; invalidMode.appMode = "bogus"
            try await BackupManager.restoreBackup(invalidMode, filterManager: manager)
            precondition(UserDefaults.standard.string(forKey: AppMode.storageKey) == (enabled ? AppMode.basic : .advanced).rawValue, "invalid appMode must preserve existing choice")
            manager.filterLists = [builtin]
            try await BackupManager.restoreBackup(missing, filterManager: manager)
            precondition(manager.filterLists.filter(\.isCustom).allSatisfy(\.updatesAutomatically), "new custom records without settings use model default")
        }
        print("PASS backup automatic updates: false/true round trips, missing-field preservation, new defaults, identity/site/category state")
    }

    @MainActor static func testLocalSourceAvailability() async throws {
        let manager = AppFilterManager(), id = UUID()
        let filter = FilterList(id: id, name: "Local rules", url: URL(string: "wblock://userlist/\(id.uuidString)")!, category: .custom, isCustom: true, isSelected: false)
        let file = FilterListLoader().localFileURL(for: filter)!
        defer { try? FileManager.default.removeItem(at: file); FilterListLoader.unavailableIDs = [] }
        manager.filterLists = [filter]
        func expectCreationFailure() async throws {
            do { _ = try await BackupManager.createBackup(filterManager: manager); fatalError("unavailable local source must abort export") }
            catch BackupContentError.unavailableLocalFilter(let name) { precondition(name == filter.name) }
        }
        try await expectCreationFailure()
        try Data([0xFF, 0xFE, 0xFF]).write(to: file); try await expectCreationFailure()
        try FileManager.default.removeItem(at: file); try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true); try await expectCreationFailure()
        try FileManager.default.removeItem(at: file); FilterListLoader.unavailableIDs = [id]; try await expectCreationFailure(); FilterListLoader.unavailableIDs = []

        for source in ["", "||example.com^\n! Unicode 🐺\n"] {
            try source.write(to: file, atomically: true, encoding: .utf8)
            let decoded = try await roundTrip(BackupManager.createBackup(filterManager: manager))
            precondition(decoded.customFilterLists[0].content == source)
            try await BackupManager.restoreBackup(decoded, filterManager: manager)
            let restoredSrc = try String(contentsOf: file, encoding: .utf8)
            precondition(restoredSrc == source, "empty content is authoritative")
        }
        var incomplete = try await BackupManager.createBackup(filterManager: manager)
        incomplete.customFilterLists[0].content = "||must-not-write.example^"
        var missing = incomplete.customFilterLists[0]; missing.url = "wblock://userlist/\(UUID().uuidString)"; missing.name = "Missing list"; missing.content = nil
        incomplete.customFilterLists.append(missing)
        let decoded = try roundTrip(incomplete), before = try Data(contentsOf: file), beforeIDs = manager.filterLists.map(\.id)
        do { try await BackupManager.restoreBackup(decoded, filterManager: manager); fatalError("incomplete exports must fail atomically") }
        catch BackupContentError.unavailableLocalFilter(let name) { precondition(name == "Missing list") }
        let afterFail = try Data(contentsOf: file)
        precondition(afterFail == before && manager.filterLists.map(\.id) == beforeIDs)

        manager.filterLists = [FilterList(name: "Remote", url: URL(string: "https://example.com/list.txt")!, category: .custom, isCustom: true)]
        let remote = try await BackupManager.createBackup(filterManager: manager)
        precondition(remote.customFilterLists[0].content == nil)
        try await BackupManager.restoreBackup(try roundTrip(remote), filterManager: manager)
        print("PASS backup sources: missing, invalid UTF-8, unreadable, unavailable path, empty, valid, remote, atomic rejection")
    }

    @MainActor static func testThreeTwoThreeBuiltInSelections() async throws {
        let oldPrivacy = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/118_optimized.txt"
        let oldBase = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/2_optimized.txt"
        let privacyURL = URL(string: "https://example.com/easyprivacy.txt")!, baseURL = URL(string: "https://example.com/adguard-base.txt")!
        FilterListLoader.migrations = [oldPrivacy: privacyURL, oldBase: baseURL]; FilterListLoader.replacedNames = ["AdGuard Base Filter"]
        defer { FilterListLoader.migrations = [:]; FilterListLoader.replacedNames = [] }
        func restore(baseOn: Bool) async throws -> AppFilterManager {
            let manager = AppFilterManager()
            manager.filterLists = [FilterList(name: "EasyPrivacy", url: privacyURL, category: .privacy, isSelected: true),
                                   FilterList(name: "AdGuard Base Filter", url: baseURL, category: .ads, isSelected: false),
                                   FilterList(name: "Other", url: URL(string: "https://example.com/other.txt")!, category: .ads, isSelected: false)]
            try await BackupManager.restoreBackup(makeBackup(appVersion: "3.2.3", selections: [
                .init(url: oldPrivacy, isSelected: false), .init(url: oldBase, isSelected: baseOn), .init(url: "https://example.com/other.txt", isSelected: true)
            ]), filterManager: manager)
            return manager
        }
        let manager = try await restore(baseOn: true)
        precondition(manager.filterLists.first { $0.name == "EasyPrivacy" }?.isSelected == false
                     && manager.filterLists.first { $0.name == "AdGuard Base Filter" }?.isSelected == true
                     && manager.filterLists.first { $0.name == "Other" }?.isSelected == true
                     && manager.adGuardHandoverPending == [manager.filterLists.first { $0.name == "AdGuard Base Filter" }!.id])
        let baseOffManager = try await restore(baseOn: false)
        precondition(baseOffManager.adGuardHandoverPending.isEmpty)
        print("PASS backup 3.2.3 selections: moved addresses restore, replaced AdGuard lists queue their handover")
    }

    @MainActor static func testSiteScopesAndClampedInterval() async throws {
        let builtinURL = URL(string: "https://example.com/scoped-builtin.txt")!
        let manager = AppFilterManager()
        manager.filterLists = [FilterList(name: "Built-in", url: builtinURL, category: .ads, isSelected: true, excludedSites: ["off.example"]),
                               FilterList(name: "Remote", url: URL(string: "https://example.com/scoped-custom.txt")!, category: .custom, isCustom: true, isSelected: true, selectedSites: ["only.example"], onlySelectedSites: true)]
        let data = try await BackupManager.exportData(backup: BackupManager.createBackup(filterManager: manager))
        manager.filterLists = [FilterList(name: "Built-in", url: builtinURL, category: .ads)]
        var imported = try BackupManager.importData(from: data); imported.autoUpdateIntervalHours = 1e300
        try await BackupManager.restoreBackup(imported, filterManager: manager)
        precondition(manager.dataManager.autoUpdateIntervalHours == 168 && manager.filterLists.count == 2 && manager.filterLists[0].excludedSites == ["off.example"]
                     && manager.filterLists[1].isSelected && manager.filterLists[1].onlySelectedSites && manager.filterLists[1].selectedSites == ["only.example"])

        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in ["filterSelections", "customFilterLists"] { json[key] = (json[key] as! [[String: Any]]).map { var e = $0; e.removeValue(forKey: "siteScope"); return e } }
        manager.filterLists[0].excludedSites = ["local.example"]
        try await BackupManager.restoreBackup(BackupManager.importData(from: JSONSerialization.data(withJSONObject: json)), filterManager: manager)
        precondition(manager.filterLists[0].excludedSites == ["local.example"] && manager.filterLists[1].onlySelectedSites)

        let copyURL = "https://example.com/scoped-copy.txt"; FilterListLoader.migrations = [copyURL: builtinURL]; defer { FilterListLoader.migrations = [:] }
        var folding = try BackupManager.importData(from: data); folding.filterSelections[0].isSelected = false; folding.customFilterLists[0].url = copyURL
        manager.filterLists = [FilterList(name: "Built-in", url: builtinURL, category: .ads)]
        try await BackupManager.restoreBackup(folding, filterManager: manager)
        precondition(manager.filterLists.count == 1 && manager.filterLists[0].isSelected && manager.filterLists[0].onlySelectedSites && manager.filterLists[0].selectedSites == ["only.example"])
        print("PASS backup site scopes and clamped interval")
    }

    @MainActor static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        FilterListLoader.directory = directory
        try await testAutomaticUpdatePreferences(); try await testLocalSourceAvailability(); try await testThreeTwoThreeBuiltInSelections(); try await testSiteScopesAndClampedInterval()

        for content: String? in [nil, "", "||example.com^"] {
            let manager = AppFilterManager(), url = "wblock://userlist/12EDE904-DAB1-4F65-9F6C-BA5CF3ADA37C"
            var backup = try await BackupManager.createBackup(filterManager: manager)
            backup.customFilterLists = [.init(name: "Legacy rules", url: "wblock-invalid-filter:unavailable?source=\(url)", category: "Custom", isSelected: false, description: "", content: content)]
            let decoded = try roundTrip(backup)
            precondition(decoded.customFilterLists[0].isUnavailable == (content == nil) && decoded.restoreConfirmation.contains("Legacy rules") == (content == nil))
            try await BackupManager.restoreBackup(decoded, filterManager: manager)
            precondition(manager.filterLists.count == (content == nil ? 0 : 1))
            if let filter = manager.filterLists.first {
                precondition(filter.url.absoluteString == url && !filter.isSelected && CloudSyncManager.shared.clearedURLs.contains(url)
                             && (try! String(contentsOf: FilterListLoader().localFileURL(for: filter)!, encoding: .utf8)) == content)
            }
        }

        let id = UUID(), url = "wblock://userlist/\(id.uuidString)", manager = AppFilterManager()
        let original = FilterList(id: id, name: "Edited", url: URL(string: url)!, category: .ads, isCustom: true, description: "Edited description", uniqueRuleCount: 99)
        manager.filterLists = [original]
        let file = FilterListLoader().localFileURL(for: original)!
        try "||edited.example^".write(to: file, atomically: true, encoding: .utf8)
        var script = UserScript(id: UUID(), name: "Local", url: nil, content: "// ==UserScript==\n// @name Local\n// ==/UserScript==\n"); script.isLocal = true
        let selected = UserScriptSiteAccess(onlySelectedSites: true)
        let decoded = try roundTrip(makeBackup(
            customs: [.init(name: "Backup title", url: url, category: FilterListCategory.privacy.rawValue, isSelected: true, description: "Backup description", content: "||backup.example^\n")],
            zapper: ["example.com": [".ad"]], disabledZapper: ["disabled-only.example"],
            scripts: [.init(userScript: script, disabledHosts: [], siteAccess: selected)]))
        precondition(decoded.userScripts[0].disabledHosts == [] && decoded.userScripts[0].siteAccess == selected)
        ProtobufDataManager.shared.disabledHosts = [script.id.uuidString: ["example.com"], "unrelated": ["keep.example"]]
        ProtobufDataManager.shared.zapperDisabled = ["example.com": true, "unrelated.example": true, "disabled-only.example": false]
        ProtobufDataManager.shared.zapper["disabled-only.example"] = [".local-ad"]
        try await BackupManager.restoreBackup(decoded, filterManager: manager)
        let fileText1 = try String(contentsOf: file, encoding: .utf8)
        precondition(manager.filterLists.count == 1 && manager.filterLists[0].id == id && manager.filterLists[0].name == "Backup title"
                     && manager.filterLists[0].description == "Backup description" && manager.filterLists[0].category == .privacy && manager.filterLists[0].isSelected
                     && manager.filterLists[0].sourceRuleCount == 1 && manager.filterLists[0].uniqueRuleCount == nil
                     && fileText1 == "||backup.example^\n"
                     && ProtobufDataManager.shared.disabledHosts[script.id.uuidString] == nil && ProtobufDataManager.shared.disabledHosts["unrelated"] == ["keep.example"]
                     && ProtobufDataManager.shared.userScriptSiteAccess(forScriptID: script.id.uuidString) == selected
                     && ProtobufDataManager.shared.zapperDisabled["example.com"] == false && ProtobufDataManager.shared.zapperDisabled["unrelated.example"] == true
                     && ProtobufDataManager.shared.zapperDisabled["disabled-only.example"] == true)

        // Persistence failure rollback, concurrent MainActor edit preservation, and concurrent delete tombstone safety.
        let pfMgr = AppFilterManager(); pfMgr.filterLists = [original]
        try "||persist-original.example^".write(to: file, atomically: true, encoding: .utf8)
        pfMgr.saveFilterListsResult = false; let persistenceError = NSError(domain: "BackupPersistenceTest", code: 77); pfMgr.dataManager.lastError = persistenceError
        CloudSyncManager.shared.clearedURLs.removeAll()
        do { try await BackupManager.restoreBackup(decoded, filterManager: pfMgr); fatalError("persistence failure must abort") }
        catch let error as BackupCustomFilterRestorer.RestoreWriteError {
            let orig = error.original as NSError; precondition(orig.domain == persistenceError.domain && orig.code == persistenceError.code)
        }
        let fileText2 = try String(contentsOf: file, encoding: .utf8)
        precondition(fileText2 == "||persist-original.example^" && pfMgr.filterLists == [original] && CloudSyncManager.shared.clearedURLs.isEmpty)

        var newer = original; newer.name = "Newer edit"; pfMgr.filterLists = [original]; pfMgr.saveFilterListsHook = { pfMgr.filterLists = [newer] }
        do { try await BackupManager.restoreBackup(decoded, filterManager: pfMgr); fatalError("persistence failure must abort after newer edit") } catch is BackupCustomFilterRestorer.RestoreWriteError {}
        let fileText3 = try String(contentsOf: file, encoding: .utf8)
        precondition(pfMgr.filterLists == [newer] && fileText3 == "||persist-original.example^")
        pfMgr.saveFilterListsHook = nil; pfMgr.saveFilterListsResult = true

        let delMgr = AppFilterManager(); delMgr.filterLists = [original]; delMgr.saveFilterListsHook = { delMgr.filterLists = [] }; CloudSyncManager.shared.clearedURLs.removeAll()
        try await BackupManager.restoreBackup(decoded, filterManager: delMgr)
        precondition(delMgr.filterLists.isEmpty && CloudSyncManager.shared.clearedURLs.isEmpty)

        let fresh = AppFilterManager()
        try await BackupManager.restoreBackup(decoded, filterManager: fresh); try await BackupManager.restoreBackup(decoded, filterManager: fresh)
        precondition(fresh.filterLists.count == 1 && fresh.filterLists[0].id == id, "restore must be idempotent")

        var legacy = decoded; legacy.userScripts[0].disabledHosts = nil; legacy.userScripts[0].siteAccess = nil
        ProtobufDataManager.shared.disabledHosts[script.id.uuidString] = ["preserve.example"]
        try await BackupManager.restoreBackup(legacy, filterManager: manager)
        precondition(ProtobufDataManager.shared.disabledHosts[script.id.uuidString] == ["preserve.example"] && ProtobufDataManager.shared.userScriptSiteAccess(forScriptID: script.id.uuidString) == selected)

        var invalid = decoded; invalid.customFilterLists[0].content = "||must-not-write.example^"
        var badEntry = invalid.customFilterLists[0]; badEntry.url = "wblock://userlist/not-a-uuid"; invalid.customFilterLists.append(badEntry)
        do { try await BackupManager.restoreBackup(invalid, filterManager: manager); fatalError("malformed inline identities must fail") } catch is CocoaError {}
        let fileText4 = try String(contentsOf: file, encoding: .utf8)
        precondition(fileText4 == "||backup.example^\n")

        let remoteID = UUID(), remote = FilterList(id: remoteID, name: "Old", url: URL(string: "https://example.com/list.txt")!, category: .ads, isCustom: true, uniqueRuleCount: 500)
        let remoteEntry = WBlockBackup.CustomFilterEntry(name: "Restored", url: remote.url.absoluteString, category: FilterListCategory.privacy.rawValue, isSelected: true, description: "Restored description")
        let restored = try BackupCustomFilterRestorer.restoreWithReceipt([remoteEntry], into: [remote], localFileURL: { _ in nil }, currentAddress: { $0 }).lists
        precondition(restored.count == 1 && restored[0].id == remoteID && restored[0].name == "Restored" && restored[0].category == .privacy && restored[0].uniqueRuleCount == nil)
        for hidden in [FilterListCategory.all, .scripts, .scriptOther, .scriptProtection] {
            var entry = remoteEntry; entry.category = hidden.rawValue
            let hiddenRestored = try BackupCustomFilterRestorer.restoreWithReceipt([entry], into: [remote], localFileURL: { _ in nil }, currentAddress: { $0 }).lists
            precondition(hiddenRestored.map(\.category) == [.custom])
        }
        let added = FilterList(name: "Added later", url: URL(string: "https://example.com/added.txt")!, category: .custom, isCustom: true)
        let addedRestored = try BackupCustomFilterRestorer.restoreWithReceipt([remoteEntry], into: [remote, added], localFileURL: { _ in nil }, currentAddress: { $0 }).lists
        precondition(addedRestored.map(\.id) == [remoteID])
        let builtIn = FilterList(name: "uBlock filters – Ads", url: URL(string: "https://example.com/builtin.txt")!, category: .ads)
        let copy = WBlockBackup.CustomFilterEntry(name: "Copy", url: "https://example.com/old-builtin.txt", category: FilterListCategory.custom.rawValue, isSelected: true, description: "")
        let folded = try BackupCustomFilterRestorer.restoreWithReceipt([copy], into: [builtIn, remote], localFileURL: { _ in nil }, currentAddress: { $0.absoluteString.hasSuffix("old-builtin.txt") ? builtIn.url : $0 }).lists
        precondition(folded.map(\.id) == [builtIn.id] && folded[0].isSelected && !folded[0].isCustom)

        // Multi-file inline transaction rollback & concurrent newer writer protection.
        let id2 = UUID(), url2 = "wblock://userlist/\(id2.uuidString)"
        let original2 = FilterList(id: id2, name: "Second", url: URL(string: url2)!, category: .ads, isCustom: true, description: "Second original")
        let file2 = FilterListLoader().localFileURL(for: original2)!; try "||second-original.example^".write(to: file2, atomically: true, encoding: .utf8)
        let originals = [original, original2]
        let entries = [WBlockBackup.CustomFilterEntry(name: "First restored", url: url, category: FilterListCategory.privacy.rawValue, isSelected: true, description: "First restored", content: "||first-new.example^\n"),
                       WBlockBackup.CustomFilterEntry(name: "Second restored", url: url2, category: FilterListCategory.privacy.rawValue, isSelected: true, description: "Second restored", content: "||second-new.example^\n")]
        var writes = 0
        do {
            _ = try BackupCustomFilterRestorer.restoreWithReceipt(entries, into: originals, localFileURL: FilterListLoader().localFileURL(for:), currentAddress: { $0 }, writeData: { data, dst in
                writes += 1; if writes == 2 { throw CocoaError(.fileWriteUnknown) }; try data.write(to: dst, options: .atomic)
            })
            fatalError("second inline write failure must abort restore")
        } catch {}
        let afterRollback1 = try String(contentsOf: file, encoding: .utf8), afterRollback2 = try String(contentsOf: file2, encoding: .utf8)
        precondition(afterRollback1 == "||backup.example^\n" && afterRollback2 == "||second-original.example^"
                     && originals[0].name == "Edited" && originals[1].name == "Second")

        var concWrites = 0, firstPublishedURL: URL?
        do {
            _ = try BackupCustomFilterRestorer.restoreWithReceipt(entries, into: originals, localFileURL: FilterListLoader().localFileURL(for:), currentAddress: { $0 }, writeData: { data, dst in
                concWrites += 1
                if concWrites == 1 { firstPublishedURL = dst; try data.write(to: dst, options: .atomic); return }
                if let firstPublishedURL { try Data("||concurrent-newer.example^".utf8).write(to: firstPublishedURL, options: .atomic) }
                throw CocoaError(.fileWriteUnknown)
            })
            fatalError("injected concurrent failure must abort restore")
        } catch {}
        guard let firstPublishedURL else { fatalError("first transaction write must occur") }
        let concurrentText = try String(contentsOf: firstPublishedURL, encoding: .utf8)
        precondition(concurrentText == "||concurrent-newer.example^")

        let reg3 = "https://example.com/3_optimized.txt", reg207 = "https://example.com/207_optimized.txt"
        let uboPrivacyURL = URL(string: "https://example.com/ubo-privacy.txt")!, adGuardBaseURL = URL(string: "https://example.com/ag-base.txt")!
        FilterListLoader.retiredURLs = [reg207]; FilterListLoader.withdrawnReplacements = [reg3: ["uBlock filters – Privacy"]]; FilterListLoader.replacedNames = ["AdGuard Base Filter"]
        let mgr = AppFilterManager()
        mgr.filterLists = [FilterList(name: "uBlock filters – Privacy", url: uboPrivacyURL, category: .privacy, isSelected: false),
                           FilterList(name: "AdGuard Base Filter", url: adGuardBaseURL, category: .ads, isSelected: false),
                           FilterList(name: "Adblock Warning Removal List", url: URL(string: reg207)!, category: .annoyances, isCustom: true, isSelected: true)]
        try await BackupManager.restoreBackup(makeBackup(appVersion: "3.2.3",
            selections: [.init(url: reg3, isSelected: true, updatesAutomatically: false), .init(url: reg207, isSelected: true), .init(url: adGuardBaseURL.absoluteString, isSelected: false)],
            customs: [.init(name: "Base Copy", url: adGuardBaseURL.absoluteString, category: "Ads", isSelected: true, description: "")]), filterManager: mgr)
        precondition(mgr.filterLists.first { $0.name == "uBlock filters – Privacy" }?.isSelected == true
                     && mgr.filterLists.first { $0.name == "uBlock filters – Privacy" }?.updatesAutomatically == false
                     && mgr.filterLists.contains { $0.url.absoluteString == reg207 && $0.isCustom && $0.isSelected }
                     && mgr.filterLists.first { $0.name == "AdGuard Base Filter" }?.isSelected == true && !mgr.adGuardHandoverPending.isEmpty)
        mgr.adGuardHandoverPending = []
        try await BackupManager.restoreBackup(makeBackup(appVersion: "4.0.0", selections: [.init(url: adGuardBaseURL.absoluteString, isSelected: true)]), filterManager: mgr)
        precondition(mgr.adGuardHandoverPending.isEmpty)
        // Mismatched inline ID and duplicate custom URL must not delete the surviving restored row.
        let canonicalInlineID = UUID(), legacyRowID = UUID()
        let canonicalInlineURL = URL(string: "wblock://userlist/\(canonicalInlineID.uuidString)")!
        let canonicalInlineFile = FilterListLoader().localFileURL(for: FilterList(id: canonicalInlineID, name: "Inline", url: canonicalInlineURL, category: .custom, isCustom: true))!
        defer { try? FileManager.default.removeItem(at: canonicalInlineFile) }
        let mismatchMgr = AppFilterManager()
        mismatchMgr.filterLists = [FilterList(id: legacyRowID, name: "Old", url: canonicalInlineURL, category: .custom, isCustom: true, isSelected: true)]
        try await BackupManager.restoreBackup(makeBackup(customs: [
            .init(name: "Restored Inline", url: canonicalInlineURL.absoluteString, category: FilterListCategory.custom.rawValue, isSelected: true, description: "", content: "||kept.example^\n")
        ]), filterManager: mismatchMgr)
        precondition(mismatchMgr.filterLists.count == 1 && mismatchMgr.filterLists[0].id == canonicalInlineID
                     && mismatchMgr.filterLists[0].name == "Restored Inline",
                     "restored inline list must survive cleanup when prior row had a different UUID")

        let dupURL = URL(string: "https://example.com/dup-custom.txt")!
        let dupMgr = AppFilterManager()
        dupMgr.filterLists = [
            FilterList(id: UUID(), name: "First", url: dupURL, category: .custom, isCustom: true, isSelected: true),
            FilterList(id: UUID(), name: "Duplicate", url: dupURL, category: .custom, isCustom: true, isSelected: true),
        ]
        try await BackupManager.restoreBackup(makeBackup(customs: [
            .init(name: "Restored Remote", url: dupURL.absoluteString, category: FilterListCategory.custom.rawValue, isSelected: true, description: "")
        ]), filterManager: dupMgr)
        precondition(dupMgr.filterLists.count == 1 && dupMgr.filterLists[0].name == "Restored Remote",
                     "restored remote custom list must survive cleanup when a duplicate row was dropped")

        print("PASS backup restore: metadata, source, identities, empty/legacy states, validation")
    }
}
