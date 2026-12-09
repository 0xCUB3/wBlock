//
//  UserScriptManager.swift
//  wBlockCoreService
//
//  Created by Alexander Skula on 6/7/25.
//

import Combine
import CryptoKit
import Foundation
import os.log
#if os(macOS)
import SafariServices
#endif

public enum UserScriptImportError: LocalizedError {
    case unsupportedType
    case unreadableFile
    case emptyContent
    case fileTooLarge
    case missingMetadata
    case unsupportedStylePreprocessor(String)
    case stylePreprocessorMismatch(expected: String, declared: String)
    case styleCompilationFailed(String)
    case requireDownloadFailed(url: String, reason: String)
    case resourceDownloadFailed(name: String, url: String, reason: String)

    static let fallbackCompilerError = String(localized: "Unknown compiler error.", comment: "Fallback userstyle compiler error")

    public var errorDescription: String? {
        switch self {
        case .unsupportedType:
            return String(localized: "Choose a .user.js, .js, .user.css, .less, or .styl file.", comment: "UserScript import file type error")
        case .unreadableFile:
            return String(localized: "Couldn't read the selected file.", comment: "UserScript import read error")
        case .emptyContent:
            return String(localized: "The file is empty.", comment: "UserScript import empty file error")
        case .fileTooLarge:
            return String(localized: "The selected file is too large. Maximum size is 10 MB.", comment: "Local userscript import size error")
        case .missingMetadata:
            return String(localized: "Not a userscript or userstyle: missing metadata block.", comment: "UserScript import metadata error")
        case .unsupportedStylePreprocessor(let preprocessor):
            return String(localized: "This userstyle needs the \"%@\" preprocessor, which isn't supported yet.", comment: "Unsupported userstyle preprocessor error").replacingOccurrences(of: "%@", with: preprocessor)
        case .stylePreprocessorMismatch(let expected, let declared):
            return String(
                format: String(
                    localized: "This style file requires the \"%@\" preprocessor, but declares \"%@\".",
                    comment: "Userstyle extension and preprocessor mismatch error"
                ),
                expected,
                declared
            )
        case .styleCompilationFailed(let message):
            return String(localized: "Couldn't compile this userstyle: %@", comment: "Userstyle compilation wrapper").replacingOccurrences(of: "%@", with: message)
        case .requireDownloadFailed(let url, let reason):
            return String(
                format: String(
                    localized: "Failed to download required script (%@): %@",
                    comment: "Userscript @require download failure error"
                ),
                url,
                reason
            )
        case .resourceDownloadFailed(let name, let url, let reason):
            return String(
                format: String(
                    localized: "Failed to download resource \"%@\" (%@): %@",
                    comment: "Userscript @resource download failure error"
                ),
                name,
                url,
                reason
            )
        }
    }
}

public extension Notification.Name {
    static let userScriptManagerDidImportLocalUserScript = Notification.Name(
        "UserScriptManagerDidImportLocalUserScript")
    static let userScriptManagerDidRemoveLocalUserScript = Notification.Name(
        "UserScriptManagerDidRemoveLocalUserScript")
    static let userScriptManagerDidUpsertUserScript = Notification.Name(
        "UserScriptManagerDidUpsertUserScript")
    static let userScriptManagerDidRemoveUserScript = Notification.Name(
        "UserScriptManagerDidRemoveUserScript")
}

public enum UserScriptManagerNotificationKey {
    public static let name = "name"
    public static let url = "url"
    public static let isLocal = "isLocal"
    public static let localImportIdentity = "localImportIdentity"
    public static let isRemoteSync = "isRemoteSync"
    public static let isNewAddition = "isNewAddition"

    public static func userInfo(
        for script: UserScript,
        origin: UserScriptMutationOrigin = .local,
        isNewAddition: Bool = false
    ) -> [String: Any] {
        var info: [String: Any] = [
            name: script.name,
            isLocal: script.isLocal,
            isRemoteSync: origin == .remoteSync,
            Self.isNewAddition: isNewAddition,
        ]
        if let identity = UserScriptImportIdentity.normalized(script.localImportIdentity) {
            info[localImportIdentity] = identity
        }
        if let scriptURL = script.url?.absoluteString {
            info[url] = scriptURL
        }
        return info
    }

    /// Replacing an existing record is not a new add intent, even when its source changes.
    public static func identifiesLocalAddition(_ info: [AnyHashable: Any]?) -> Bool {
        info?[isNewAddition] as? Bool == true && info?[isRemoteSync] as? Bool == false
    }
}

public enum UserScriptMutationOrigin: Sendable, Equatable {
    case local
    case remoteSync
}

public struct UserScriptToggleState: Sendable {
    public let isEnabled: Bool
    public let desired: Bool
    public let isInFlight: Bool

    public init(isEnabled: Bool, desired: Bool, isInFlight: Bool) {
        self.isEnabled = isEnabled
        self.desired = desired
        self.isInFlight = isInFlight
    }
}

@MainActor
public class UserScriptManager: ObservableObject {
    public static func invalidateDocumentStartExecutionCache() {
        // Safari exposes the unsolicited app -> extension message channel only on
        // macOS. Keep this single mutation hook in the manager so every supported
        // native path shares the same invalidation contract when connected.
        #if os(macOS)
        guard SafariProcessAvailability.isSafariOrTechnologyPreviewRunning else {
            os_log(.info, "Skipped Safari userscript cache invalidation: Safari is not running")
            return
        }
        SFSafariApplication.dispatchMessage(
            withName: "wblock:userscriptsChanged",
            toExtensionWithIdentifier: "skula.wBlock.wBlock-Scripts",
            userInfo: ["action": "wblock:userscriptsChanged"]
        ) { error in
            if let error {
                os_log("Failed to invalidate Safari userscript cache: %{public}@", type: .error, error.localizedDescription)
            }
        }
        #endif
    }

    @Published public var userScripts: [UserScript] = [] {
        didSet {
            rebuildUserScriptIndex()
            // Invalidate any queued or in-flight syncFromDataManager snapshot taken before this mutation.
            if dataManagerSyncTask != nil {
                needsSyncAfterPersist = true
            }
            dataManagerSyncTask?.cancel()
            dataManagerSyncTask = nil
            dataManagerSyncGeneration &+= 1
            userScriptsChangeGeneration &+= 1
            lastExecutionRefreshState = nil
            cachedPayloadRevision = nil
            cachedPayloadManifestToken = nil
        }
    }
    @Published public var isLoading: Bool = false
    @Published public var statusDescription: String = "Ready."
    @Published public var hasError: Bool = false
    @Published public var errorMessage: String = ""
    @Published public var showingUpdateSuccessAlert = false
    @Published public var showingUpdateErrorAlert = false
    @Published public var updateAlertMessage = ""
    @Published public var showingDuplicatesAlert = false
    @Published public var duplicatesMessage = ""
    @Published public var pendingDuplicatesToRemove: [UserScript] = []
    @Published public private(set) var isReady = false
    @Published public private(set) var userScriptToggleStates: [UUID: UserScriptToggleState] = [:]
    @Published public private(set) var isPrefetchingDefaultMetadata = false
    @Published public private(set) var darkReaderPureBlack = DarkReaderAppearancePreference.pureBlack()
    @Published public private(set) var darkReaderFollowsSystemAppearance =
        DarkReaderAppearancePreference.followsSystemAppearance()
    @Published public private(set) var tubeCleanerDeArrow = TubeCleanerDeArrowPreference.settings()
    @Published public private(set) var tubeCleanerFeatures = TubeCleanerDeArrowPreference.features()
    @Published public private(set) var playerCleanerFeatures = PlayerCleanerPreference.features()

    private let sharedContainerIdentifier = GroupIdentifier.shared.value
    private let dataManager: ProtobufDataManager
    private let logger = Logger(subsystem: "com.skula.wBlock", category: "UserScriptManager")
    private var cancellables = Set<AnyCancellable>()
    private var initialLoadTask: Task<Void, Never>?
    private var userScriptIndexByID: [UUID: Int] = [:]
    private var dataManagerSyncGeneration: UInt64 = 0
    private var dataManagerSyncTask: Task<Void, Never>?
    private var userScriptsChangeGeneration: UInt64 = 0
    private var lastExecutionRefreshState: ExecutionRefreshState?
    private var activePersistCount: Int = 0
    private var isPersistInFlight = false
    private var persistWaiters: [CheckedContinuation<Void, Never>] = []
    private var needsSyncAfterPersist = false
    private var nextUserScriptIntentRevision: UInt64 = 0
    private var userScriptIntentRevisions: [UUID: UInt64] = [:]
    private var latestUserScriptIntentValues: [UUID: Bool] = [:]
    private var pendingUserScriptIntents: [UUID: Bool] = [:]
    /// Monotonic revision of local-only userscript mutations. CloudSync can persist this
    /// value to coalesce work; remote-origin changes deliberately do not advance it.
    public private(set) var localMutationRevision: UInt64 = 0
    /// Fingerprint of every script's authoritative state, the same fields
    /// `hasSameAuthoritativeState` compares. A page's cached copy carries it and
    /// is rejected once any script changes. It is derived from the state alone,
    /// so a restarted native host accepts a copy that is still current.
    public var payloadMutationRevision: UInt64 {
        let manifestToken = currentAdGuardExtraManifestRevisionToken()
        if let cachedPayloadRevision, cachedPayloadManifestToken == manifestToken {
            return cachedPayloadRevision
        }
        let revision = UserScript.payloadRevision(for: userScripts, manifestToken: manifestToken)
        cachedPayloadRevision = revision
        cachedPayloadManifestToken = manifestToken
        return revision
    }
    private var cachedPayloadRevision: UInt64?
    private var cachedPayloadManifestToken: String?
    private var contentMutationRevisions: [UUID: UInt64] = [:]
    private var userScriptsPendingPersistence = Set<UUID>()

    public func currentLocalSyncMutationRevision() -> UInt64 { localMutationRevision }

    private func recordLocalMutation() {
        localMutationRevision &+= 1
    }

    private func recordScriptMutation(_ id: UUID) {
        contentMutationRevisions[id, default: 0] &+= 1
        recordLocalMutation()
    }

    private func scriptMutationRevision(_ id: UUID) -> UInt64 {
        contentMutationRevisions[id, default: 0]
    }
    private var metadataPrefetchTask: Task<Void, Never>?
    nonisolated private static let maximumResourceBytes = 10 * 1024 * 1024
    nonisolated private static let maximumEncodedResourceBytes = ((maximumResourceBytes + 2) / 3) * 4 + 256
    nonisolated private static let maximumResourcesPerScript = 64
    nonisolated private static let maximumStoredResourceBytesPerScript = 25 * 1024 * 1024
    private static let maximumRequireBytes = 5 * 1024 * 1024
    private static let maximumRequireBytesPerScript = 20 * 1024 * 1024
    private static let maximumRequiresPerScript = 32
    private static let maximumUserScriptBytes = UserScriptImportLimits.maximumSourceFileBytes

    nonisolated private static func resourceCacheFitsLimits(_ resources: [String: String]) -> Bool {
        guard resources.count <= maximumResourcesPerScript else { return false }
        var totalBytes = 0
        for payload in resources.values {
            let payloadBytes = payload.utf8.count
            guard payloadBytes <= maximumEncodedResourceBytes else { return false }
            totalBytes += payloadBytes
            guard totalBytes <= maximumStoredResourceBytesPerScript else { return false }
        }
        return true
    }

    // Configured URLSession for better resource management
    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.urlCache = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 0, diskPath: nil)  // 2MB memory, no disk cache
        return URLSession(configuration: config)
    }()

    private func rebuildUserScriptIndex() {
        var newIndex: [UUID: Int] = [:]
        newIndex.reserveCapacity(userScripts.count)
        for (index, script) in userScripts.enumerated() {
            newIndex[script.id] = index
        }
        userScriptIndexByID = newIndex
    }

    private func indexOfUserScript(withId id: UUID) -> Int? {
        if let cachedIndex = userScriptIndexByID[id],
            userScripts.indices.contains(cachedIndex),
            userScripts[cachedIndex].id == id
        {
            return cachedIndex
        }

        guard let scannedIndex = userScripts.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        userScriptIndexByID[id] = scannedIndex
        return scannedIndex
    }

    public func userScript(withId id: UUID) -> UserScript? {
        guard let index = indexOfUserScript(withId: id) else { return nil }
        return userScripts[index]
    }

    /// Returns the latest actual state plus any immediate desired state for a pending toggle.
    public func userScriptToggleState(for id: UUID) -> UserScriptToggleState? {
        guard let script = userScript(withId: id) else { return nil }
        let desired = pendingUserScriptIntents[id] ?? script.isEnabled
        return UserScriptToggleState(
            isEnabled: script.isEnabled,
            desired: desired,
            isInFlight: pendingUserScriptIntents[id] != nil
        )
    }

    private func beginUserScriptIntent(
        for id: UUID,
        desired: Bool,
        origin: UserScriptMutationOrigin
    ) -> UInt64 {
        nextUserScriptIntentRevision &+= 1
        let revision = nextUserScriptIntentRevision
        userScriptIntentRevisions[id] = revision
        latestUserScriptIntentValues[id] = desired
        pendingUserScriptIntents[id] = desired
        if origin == .local {
            recordScriptMutation(id)
        }
        if let script = userScript(withId: id) {
            userScriptToggleStates[id] = UserScriptToggleState(
                isEnabled: script.isEnabled,
                desired: desired,
                isInFlight: true
            )
        }
        return revision
    }

    private func isCurrentUserScriptIntent(_ id: UUID, revision: UInt64) -> Bool {
        userScriptIntentRevisions[id] == revision
    }

    private func finishUserScriptIntent(_ id: UUID, revision: UInt64) {
        guard isCurrentUserScriptIntent(id, revision: revision) else { return }
        pendingUserScriptIntents.removeValue(forKey: id)
        userScriptToggleStates.removeValue(forKey: id)
    }

    private func applyLatestUserScriptIntents(to scripts: inout [UserScript]) {
        for index in scripts.indices {
            if let desired = latestUserScriptIntentValues[scripts[index].id] {
                scripts[index].isEnabled = desired
            }
        }
    }

    public func userScriptEditorSnapshot(withId id: UUID) async -> UserScript? {
        guard let script = userScript(withId: id) else { return nil }
        guard script.content.isEmpty else { return script }

        return await Task.detached { [script] in
            Self.hydrateUserScriptFromDisk(script)
        }.value
    }

    /// Returns local scripts with source hydrated for cloud serialization and reconciliation.
    /// The hydrated copies are deliberately not assigned to `userScripts`, preserving the
    /// disk-backed idle representation for disabled scripts.
    public func cloudSyncLocalUserScripts() async -> [UserScript] {
        await hydrateUserScriptsFromDisk(
            userScripts.filter(\.isLocal),
            includeResources: false,
            hydrateDisabled: true
        )
    }

    private struct HTTPStatusError: LocalizedError {
        let statusCode: Int
        var errorDescription: String? { "HTTP \(statusCode)" }
    }

    private func resolveMetadataURL(_ rawValue: String, relativeTo userScript: UserScript) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let resolved: URL?
        if let baseURL = userScript.url,
           let relativeURL = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
            resolved = relativeURL
        } else {
            resolved = URL(string: trimmed)
        }

        guard let url = resolved, let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "https" || scheme == "http" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return url
        }
        return scheme == "data" ? url : nil
    }

    private func extractResourceURL(forResourceName name: String, from userScriptContent: String) -> String? {
        var inMetadata = false
        for line in userScriptContent.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed == "// ==UserScript==" {
                inMetadata = true
                continue
            }
            if trimmed == "// ==/UserScript==" { break }
            if !inMetadata { continue }

            let parts = trimmed.split(
                maxSplits: 3,
                omittingEmptySubsequences: true,
                whereSeparator: \.isWhitespace
            )
            if parts.count == 4, parts[0] == "//", parts[1].lowercased() == "@resource" {
                let resourceName = String(parts[2])
                if resourceName == name {
                    return String(parts[3]).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        return nil
    }

    private func resourceMIMEType(from response: URLResponse?, sourceURL: URL) -> String {
        if let mimeType = response?.mimeType, !mimeType.isEmpty {
            return mimeType
        }

        switch sourceURL.pathExtension.lowercased() {
        case "css":
            return "text/css"
        case "js", "mjs":
            return "text/javascript"
        case "json":
            return "application/json"
        case "xml":
            return "application/xml"
        case "svg":
            return "image/svg+xml"
        case "png":
            return "image/png"
        case "jpg", "jpeg":
            return "image/jpeg"
        case "gif":
            return "image/gif"
        case "webp":
            return "image/webp"
        case "mp3":
            return "audio/mpeg"
        case "ogg":
            return "audio/ogg"
        case "wav":
            return "audio/wav"
        case "woff2":
            return "font/woff2"
        case "woff":
            return "font/woff"
        case "ttf":
            return "font/ttf"
        default:
            return "application/octet-stream"
        }
    }

    private func isTextResource(response: URLResponse?, sourceURL: URL) -> Bool {
        let mimeType = resourceMIMEType(from: response, sourceURL: sourceURL).lowercased()
        if mimeType.hasPrefix("text/") {
            return true
        }

        switch mimeType {
        case "application/json", "application/javascript", "application/x-javascript",
            "application/xml", "image/svg+xml":
            return true
        default:
            break
        }

        switch sourceURL.pathExtension.lowercased() {
        case "css", "js", "mjs", "json", "txt", "html", "xml", "svg":
            return true
        default:
            return false
        }
    }

    private func decodedTextResource(from data: Data, response: URLResponse?, sourceURL: URL) -> String? {
        guard isTextResource(response: response, sourceURL: sourceURL) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func encodedResourcePayload(from data: Data, response: URLResponse?, sourceURL: URL) -> String {
        let mimeType = resourceMIMEType(from: response, sourceURL: sourceURL)
        return "data:\(mimeType);base64,\(data.base64EncodedString())"
    }

    private func downloadData(from url: URL, maximumBytes: Int) async throws -> (Data, URLResponse) {
        let (downloadURL, response) = try await urlSession.download(from: url)
        defer { try? FileManager.default.removeItem(at: downloadURL) }

        if let httpResponse = response as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode) {
            throw HTTPStatusError(statusCode: httpResponse.statusCode)
        }

        let expectedBytes = response.expectedContentLength
        guard expectedBytes <= 0 || expectedBytes <= maximumBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }

        let fileSize = try downloadURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard fileSize <= maximumBytes else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        return (try Data(contentsOf: downloadURL), response)
    }

    public func ensureResourceContent(forScriptId scriptId: UUID, resourceName: String) async -> String? {
        guard let index = indexOfUserScript(withId: scriptId) else {
            return nil
        }

        // 1) In-memory cache
        if let cached = self.userScripts[index].resourceContents[resourceName], !cached.isEmpty {
            return cached
        }

        // 2) Disk cache
        if let diskResources = readUserScriptResources(self.userScripts[index]) {
            guard Self.resourceCacheFitsLimits(diskResources) else {
                logger.error("Ignoring oversized @resource cache for script \(self.userScripts[index].name)")
                removeUserScriptResourcesFile(self.userScripts[index])
                return nil
            }
            if let diskValue = diskResources[resourceName], !diskValue.isEmpty {
                self.userScripts[index].resourceContents = diskResources
                return diskValue
            }
        }

        // 3) Download on-demand by parsing metadata
        let content = self.userScripts[index].content
        let script = self.userScripts[index]
        guard let resourceURLString = self.extractResourceURL(forResourceName: resourceName, from: content),
            let url = self.resolveMetadataURL(resourceURLString, relativeTo: script)
        else {
            self.logger.error(
                "❌ Missing @resource URL for '\(resourceName)' in script \(self.userScripts[index].name)"
            )
            return nil
        }

        let existingResources = self.userScripts[index].resourceContents
        guard existingResources.count < Self.maximumResourcesPerScript else {
            logger.error("Refusing @resource '\(resourceName)': per-script resource count limit reached")
            return nil
        }

        do {
            self.logger.info(
                "📥 Downloading on-demand @resource '\(resourceName)' from \(resourceURLString)"
            )

            let (responseData, response) = try await self.downloadData(
                from: url,
                maximumBytes: Self.maximumResourceBytes
            )

            if let resourceText = self.decodedTextResource(
                from: responseData,
                response: response,
                sourceURL: url
            ), self.isDDoSProtectionPage(resourceText) {
                self.logger.error(
                    "❌ Received DDoS protection page for on-demand @resource: \(resourceURLString)"
                )
                return nil
            }

            let resourceContent = self.encodedResourcePayload(
                from: responseData,
                response: response,
                sourceURL: url
            )

            guard let currentIndex = self.indexOfUserScript(withId: scriptId) else {
                return nil
            }
            var updatedResources = self.userScripts[currentIndex].resourceContents
            updatedResources[resourceName] = resourceContent
            guard Self.resourceCacheFitsLimits(updatedResources) else {
                self.logger.error(
                    "Refusing @resource '\(resourceName)': per-script storage limit reached"
                )
                return nil
            }

            self.userScripts[currentIndex].resourceContents = updatedResources
            _ = self.writeUserScriptResources(self.userScripts[currentIndex])
            return resourceContent
        } catch {
            self.logger.error(
                "❌ Failed to download on-demand @resource '\(resourceName)' from \(resourceURLString): \(error)"
            )
            return nil
        }
    }

    private func userScriptResourcesFileName(for userScript: UserScript) -> String {
        "\(userScript.id.uuidString).resources.json"
    }

    private func readUserScriptResources(_ userScript: UserScript) -> [String: String]? {
        Self.readUserScriptResourcesOffMain(userScript)
    }

    private func removeUserScriptResourcesFile(_ userScript: UserScript) {
        let fileName = userScriptResourcesFileName(for: userScript)
        [groupScriptsDirectoryURL, fallbackScriptsDirectoryURL].compactMap { $0 }.forEach { dirURL in
            let fileURL = dirURL.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    @discardableResult
    private func writeUserScriptResources(_ userScript: UserScript) -> Bool {
        if userScript.resourceContents.isEmpty {
            removeUserScriptResourcesFile(userScript)
            return true
        }

        do {
            let data = try JSONEncoder().encode(userScript.resourceContents)
            var success = false
            let fileName = userScriptResourcesFileName(for: userScript)
            [groupScriptsDirectoryURL, fallbackScriptsDirectoryURL].compactMap { $0 }.forEach { dirURL in
                let fileURL = dirURL.appendingPathComponent(fileName)
                do {
                    try data.write(to: fileURL, options: .atomic)
                    success = true
                    logger.info("💾 Wrote userscript resources to: \(fileURL.path)")
                } catch {
                    logger.error("❌ Failed to write userscript resources to \(fileURL.path): \(error)")
                }
            }
            return success
        } catch {
            logger.error("❌ Failed to encode userscript resources for \(userScript.name): \(error)")
            return false
        }
    }

    private func isDDoSProtectionPage(_ content: String) -> Bool {
        UserScriptContentValidation.isProtectionPage(content)
    }

    private func downloadUserScriptContent(
        from url: URL,
        recordingModifiedFor modifiedURLs: [URL]? = nil
    ) async throws -> String {
        let downloaded = try await UserScriptDownload.fetch(from: url) { endpoint in
            try await self.downloadData(from: endpoint, maximumBytes: Self.maximumUserScriptBytes)
        }
        let content = try await inlineRemoteStyleImports(in: downloaded.text)
        let targetURLs = modifiedURLs ?? [url]
        if !targetURLs.isEmpty {
            // A mirror's timestamp is not an upstream Last-Modified value; clear
            // stale dates when falling back to a mirror or omitting Last-Modified.
            let headerValue = downloaded.sourceURL == url
                ? (downloaded.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Last-Modified")
                : nil
            UserScriptModifiedStore.record(headerValue, for: targetURLs)
        }
        return content
    }

    /// Resolves remote Less `@import`s when userstyle source enters the app
    /// (URL add, download, update, editor save) so every later compile —
    /// hydration, sidecar validation, and cloud-synced devices — works offline
    /// from self-contained source. Non-Less content passes through unchanged.
    private func inlineRemoteStyleImports(in content: String) async throws -> String {
        guard UserStyleRemoteImportInliner.containsRemoteLessImports(in: content) else { return content }
        return try await UserStyleRemoteImportInliner.inliningRemoteImports(in: content) { url in
            let (data, _) = try await self.downloadData(from: url, maximumBytes: Self.maximumUserScriptBytes)
            guard let imported = String(data: data, encoding: .utf8), !imported.isEmpty else {
                throw URLError(.cannotParseResponse)
            }
            return imported
        }
    }

    // MARK: - Singleton
    public static let shared = UserScriptManager()

    #if DEBUG
    /// Points every manager at one scripts folder so a test can run an app and an
    /// extension manager against the same temporary container.
    nonisolated(unsafe) public static var scriptsDirectoryOverrideForTesting: URL?

    public static func makeIsolatedForTesting(dataManager: ProtobufDataManager) -> UserScriptManager {
        UserScriptManager(dataManager: dataManager)
    }

    /// Skips the default-script downloads that start after launch. They reach the
    /// live network and change the scripts at an arbitrary point in a test.
    nonisolated(unsafe) public static var skipsStartupDownloadsForTesting = false

    /// Overrides the remote URL used to fetch the AdGuard Extra host manifest in tests.
    nonisolated(unsafe) public static var adGuardExtraHostManifestURLOverrideForTesting: URL?
    #endif

    private static var startsDownloadsAtLaunch: Bool {
        #if DEBUG
        return !skipsStartupDownloadsForTesting
        #else
        return true
        #endif
    }

    private let defaultUserScripts = BuiltInUserScripts.definitions

    public func isDefaultUserScript(_ userScript: UserScript) -> Bool {
        guard let urlString = userScript.url?.absoluteString else { return false }
        return BuiltInUserScripts.protectedURLs.contains(urlString)
    }

    public func isEnabledByDefault(_ userScript: UserScript) -> Bool {
        guard let urlString = userScript.url?.absoluteString else { return false }
        return BuiltInUserScripts.isEnabledByDefaultByURL[urlString] ?? false
    }

    public func builtInLanguages(for userScript: UserScript) -> [String] {
        guard let urlString = userScript.url?.absoluteString else { return [] }
        return BuiltInUserScripts.languagesByURL[urlString] ?? []
    }

    public func isBeta(for userScript: UserScript) -> Bool {
        guard let urlString = userScript.url?.absoluteString else { return false }
        return BuiltInUserScripts.isBetaByURL[urlString] ?? false
    }

    public func builtInTier(for userScript: UserScript) -> BuiltInUserScriptTier? {
        guard let urlString = userScript.url?.absoluteString else { return nil }
        return BuiltInUserScripts.tierByURL[urlString]
    }

    public func builtInBasicGroup(for userScript: UserScript) -> BuiltInUserScriptBasicGroup? {
        guard let urlString = userScript.url?.absoluteString else { return nil }
        return BuiltInUserScripts.basicGroupByURL[urlString]
    }

    public func isBypassPaywallsClean(_ userScript: UserScript) -> Bool {
        userScript.url?.absoluteString == BuiltInUserScripts.bypassPaywallsCleanURL
    }

    public func isDarkReader(_ userScript: UserScript) -> Bool {
        DarkReaderAppearancePreference.matches(scriptURL: userScript.url)
    }

    public func isTubeCleaner(_ userScript: UserScript) -> Bool {
        TubeCleanerDeArrowPreference.matches(scriptURL: userScript.url)
    }

    public func isDeArrow(_ userScript: UserScript) -> Bool {
        DeArrowPreference.matches(scriptURL: userScript.url)
    }

    public func isPlayerCleaner(_ userScript: UserScript) -> Bool {
        PlayerCleanerPreference.matches(scriptURL: userScript.url)
    }

    public func setPlayerCleanerFeatures(_ features: PlayerCleanerPreference.Features) {
        guard playerCleanerFeatures != features else { return }
        PlayerCleanerPreference.setFeatures(features)
        playerCleanerFeatures = features
        Self.invalidateDocumentStartExecutionCache()
    }

    public func setTubeCleanerDeArrow(_ settings: TubeCleanerDeArrowPreference.Settings) {
        guard tubeCleanerDeArrow != settings else { return }
        TubeCleanerDeArrowPreference.setSettings(settings)
        tubeCleanerDeArrow = settings
        Self.invalidateDocumentStartExecutionCache()
    }

    public func setTubeCleanerFeatures(_ features: TubeCleanerDeArrowPreference.Features) {
        guard tubeCleanerFeatures != features else { return }
        TubeCleanerDeArrowPreference.setFeatures(features)
        tubeCleanerFeatures = features
        Self.invalidateDocumentStartExecutionCache()
        Task { await refreshOutdatedTubeCleanerContentIfNeeded() }
    }

    public func setDarkReaderPureBlack(_ pureBlack: Bool) {
        guard darkReaderPureBlack != pureBlack else { return }
        DarkReaderAppearancePreference.setPureBlack(pureBlack)
        darkReaderPureBlack = pureBlack
        Self.invalidateDocumentStartExecutionCache()
        Task { await refreshOutdatedDarkReaderContentIfNeeded() }
    }

    public func setDarkReaderFollowsSystemAppearance(_ followsSystemAppearance: Bool) {
        guard darkReaderFollowsSystemAppearance != followsSystemAppearance else { return }
        DarkReaderAppearancePreference.setFollowsSystemAppearance(followsSystemAppearance)
        darkReaderFollowsSystemAppearance = followsSystemAppearance
        Self.invalidateDocumentStartExecutionCache()
        Task { await refreshOutdatedDarkReaderContentIfNeeded() }
    }

    /// Older installs persist a Dark Reader adapter that misbehaves in ways a
    /// user cannot fix through settings. Legacy migration intentionally keeps
    /// persisted content, and auto-update is throttled (and effectively manual
    /// on iOS), so refresh such content directly whenever we notice it:
    /// - Content without the prepended preference constant predates the
    ///   appearance preference and cannot honor it (the first build themed
    ///   pages unconditionally; later pre-preference builds always followed
    ///   the system).
    /// - Content without the built-in dark theme detector re-processes pages
    ///   that already render dark, washing out their native dark themes.
    /// - Content without the pure-black flag cannot honor the OLED preference.
    private func refreshOutdatedBuiltInScriptIfNeeded(
        matching: (UserScript) -> Bool,
        requireEnabled: Bool = false,
        isOutdated: (String) -> Bool,
        logMessage: String,
        onRefreshed: (() -> Void)? = nil
    ) async {
        guard let script = userScripts.first(where: matching),
              (!requireEnabled || script.isEnabled),
              !script.content.isEmpty,
              isOutdated(script.content)
        else { return }
        logger.info("\(logMessage)")
        do {
            if try await updateSingleScript(script, checkRemoteVersion: false) {
                await persistUserScriptsNow()
                onRefreshed?()
            }
        } catch {
            logger.warning("⚠️ Failed to refresh outdated script \(script.name): \(error.localizedDescription)")
        }
    }

    private func refreshOutdatedTubeCleanerContentIfNeeded() async {
        await refreshOutdatedBuiltInScriptIfNeeded(
            matching: { TubeCleanerDeArrowPreference.matches(scriptURL: $0.url) },
            requireEnabled: true,
            isOutdated: { !$0.contains("disableAmbientMode") },
            logMessage: "🔄 Tube Cleaner content predates 4.0 playback/ambient toggles; refreshing"
        )
    }

    private func refreshOutdatedDarkReaderContentIfNeeded() async {
        await refreshOutdatedBuiltInScriptIfNeeded(
            matching: { DarkReaderAppearancePreference.matches(scriptURL: $0.url) },
            isOutdated: {
                !$0.contains(DarkReaderAppearancePreference.appearanceFlagName)
                    || !$0.contains(DarkReaderAppearancePreference.darkThemeDetectionMarkerName)
                    || !$0.contains(DarkReaderAppearancePreference.pureBlackFlagName)
            },
            logMessage: "🔄 Dark Reader content predates appearance settings or dark theme detection; refreshing",
            onRefreshed: { Self.invalidateDocumentStartExecutionCache() }
        )
    }

    private init(dataManager: ProtobufDataManager = .shared) {
        self.dataManager = dataManager
        logger.info("🔧 UserScriptManager initializing...")

        // Using ProtobufDataManager for data persistence
        logger.info("✅ Using ProtobufDataManager for userscript persistence")

        // Initialize userscripts after data manager finishes loading saved data
        var task: Task<Void, Never>?
        task = Task { @MainActor [weak self] in
            defer {
                if let self, let task, self.initialLoadTask == task {
                    self.initialLoadTask = nil
                }
            }
            guard let self else { return }
            await dataManager.waitUntilLoaded()
            // Load existing scripts
            self.userScripts = dataManager.getUserScripts(includePersistedContent: true)
            logger.info("🔧 Loaded \(self.userScripts.count) userscripts from ProtobufDataManager")

            // Initial setup (folders, defaults, downloads)
            await self.setup()

            // Observe dataManager for userscript changes only (not all appData changes)
            dataManager.$appData
                .map { $0.userScripts }
                .removeDuplicates()
                .sink { [weak self] _ in
                    self?.scheduleSyncFromDataManager()
                }
            .store(in: &cancellables)
            logger.info("✅ UserScriptManager data sync observer setup complete")
            self.isReady = true
            self.startDeferredStartupMaintenance()
        }
        initialLoadTask = task
    }

    /// Returns true when the given built-in userscript URL is supported on this
    /// OS version (or is not an OS-gated built-in).
    public func isSupportedOnCurrentOS(url: URL?) -> Bool {
        BuiltInUserScripts.isSupportedOnCurrentOS(url: url)
    }

    /// Waits until the manager has finished loading and initial setup has run.
    public func waitUntilReady() async {
        if let initialLoadTask {
            await initialLoadTask.value
            return
        }

        while !isReady {
            await Task.yield()
        }
    }

    private struct ExecutionRefreshState {
        let dataRevision: UInt64
        let directoryPaths: [String]
        let stampedPaths: [String]
        let stamps: [FileStamp?]

        func matches(dataRevision: UInt64, directoryPaths: [String]) -> Bool {
            guard self.dataRevision == dataRevision,
                  self.directoryPaths == directoryPaths
            else { return false }
            for index in stampedPaths.indices {
                if stamps[index] != FileStamp.capture(atPath: stampedPaths[index]) {
                    return false
                }
            }
            return true
        }
    }

    private static func captureExecutionRefreshState(
        dataRevision: UInt64,
        directoryPaths: [String],
        scripts: [UserScript]
    ) -> ExecutionRefreshState {
        var stampedPaths = directoryPaths
        var stamps = directoryPaths.map(FileStamp.capture(atPath:))
        stampedPaths.reserveCapacity(directoryPaths.count + scripts.count * 2)
        stamps.reserveCapacity(directoryPaths.count + scripts.count * 2)

        func trackFirstPresentFile(fileName: String) {
            for directory in directoryPaths {
                let path = "\(directory)/\(fileName)"
                let stamp = FileStamp.capture(atPath: path)
                stampedPaths.append(path)
                stamps.append(stamp)
                // Primary directory wins over fallbacks during hydration, so once the file
                // is present in an earlier directory we don't need to stat later fallbacks.
                if stamp != nil { break }
            }
        }

        for script in scripts where script.isEnabled {
            let id = script.id.uuidString
            trackFirstPresentFile(fileName: "\(id).user.js")
            if !script.resource.isEmpty {
                trackFirstPresentFile(fileName: "\(id).resources.json")
            }
            if script.isUserStyle || UserScript.detectsUserStyle(in: script.content) {
                trackFirstPresentFile(fileName: "\(id)\(compiledStyleSidecarSuffix)")
            }
        }
        return ExecutionRefreshState(
            dataRevision: dataRevision,
            directoryPaths: directoryPaths,
            stampedPaths: stampedPaths,
            stamps: stamps
        )
    }

    /// Reloads the authoritative userscript records after another process may have
    /// changed the shared container. Execution authorization must use this boundary,
    /// rather than relying on this process's cached array or revision counter.
    public func refreshFromDiskForExecution(
        alreadyRefreshedDataManager: ProtobufDataManager? = nil
    ) async {
        await waitUntilReady()
        let didRefreshData: Bool
        if let fresh = alreadyRefreshedDataManager, fresh === dataManager {
            didRefreshData = false
        } else {
            didRefreshData = await dataManager.refreshFromDiskIfModified()
        }
        let dataRevision = dataManager.appDataRevision
        let directoryPaths = Self.scriptsDirectoryPaths()
        if !didRefreshData,
           let lastExecutionRefreshState,
           lastExecutionRefreshState.matches(dataRevision: dataRevision, directoryPaths: directoryPaths) {
            return
        }
        lastExecutionRefreshState = nil
        let generationBeforeHydrate = userScriptsChangeGeneration
        let diskScripts = dataManager.getUserScripts(includePersistedContent: true)
        let refreshState = Self.captureExecutionRefreshState(
            dataRevision: dataRevision,
            directoryPaths: directoryPaths,
            scripts: diskScripts
        )
        let hydratedScripts = await hydrateUserScriptsFromDisk(
            diskScripts,
            includeResources: true,
            hydrateDisabled: false
        )
        let generationAfterAwait = userScriptsChangeGeneration
        if areUserScriptsEqual(userScripts, hydratedScripts) == false {
            userScripts = hydratedScripts
        }
        if generationAfterAwait == generationBeforeHydrate,
           dataManager.appDataRevision == refreshState.dataRevision {
            lastExecutionRefreshState = refreshState
        }
    }

    private func scheduleSyncFromDataManager() {
        guard activePersistCount == 0 else {
            needsSyncAfterPersist = true
            return
        }
        needsSyncAfterPersist = false
        dataManagerSyncTask?.cancel()
        dataManagerSyncGeneration &+= 1
        let generation = dataManagerSyncGeneration
        dataManagerSyncTask = Task { @MainActor [weak self] in
            await self?.syncFromDataManager(expectedGeneration: generation)
        }
    }

    private func withActivePersist<T>(_ operation: () async -> T) async -> T {
        if dataManagerSyncTask != nil {
            needsSyncAfterPersist = true
        }
        dataManagerSyncTask?.cancel()
        dataManagerSyncTask = nil
        dataManagerSyncGeneration &+= 1
        activePersistCount += 1
        if isPersistInFlight {
            await withCheckedContinuation { continuation in
                persistWaiters.append(continuation)
            }
        }
        isPersistInFlight = true
        defer {
            if persistWaiters.isEmpty {
                isPersistInFlight = false
            } else {
                let next = persistWaiters.removeFirst()
                next.resume()
            }
            activePersistCount -= 1
            if activePersistCount == 0 && needsSyncAfterPersist {
                scheduleSyncFromDataManager()
            }
        }
        return await operation()
    }

    private func syncFromDataManager(expectedGeneration generation: UInt64) async {
        guard !Task.isCancelled,
              generation == dataManagerSyncGeneration,
              activePersistCount == 0
        else {
            logger.info("🔄 Ignoring stale userscript sync generation \(generation)")
            return
        }
        let newUserScripts = dataManager.getUserScripts()
        logger.info("🔄 Syncing userscripts from data manager: \(newUserScripts.count) scripts")

        // If data manager has no scripts but we have defaults, don't sync from empty data manager
        if newUserScripts.isEmpty && !userScripts.isEmpty {
            logger.info(
                "🔄 Data manager is empty but we have userscripts - skipping sync to preserve defaults"
            )
            return
        }

        // Update content from stored files (do file I/O off main thread)
        var updatedScripts = await hydrateUserScriptsFromDisk(
            newUserScripts,
            includeResources: true,
            hydrateDisabled: false
        )
        guard !Task.isCancelled,
              generation == dataManagerSyncGeneration,
              activePersistCount == 0
        else {
            logger.info("🔄 Ignoring stale userscript sync generation \(generation)")
            return
        }
        applyLatestUserScriptIntents(to: &updatedScripts)

        // Only update if the scripts have actually changed to avoid unnecessary UI updates
        if !areUserScriptsEqual(userScripts, updatedScripts) {
            userScripts = updatedScripts
            logger.info("✅ Updated userscripts from data manager")
        }
    }

    private func hydrateUserScriptsFromDisk(
        _ userScripts: [UserScript],
        includeResources: Bool,
        hydrateDisabled: Bool = true
    ) async -> [UserScript] {
        await Task.detached {
            Self.hydrateUserScriptsFromDiskOffMain(
                userScripts,
                includeResources: includeResources,
                hydrateDisabled: hydrateDisabled
            )
        }.value
    }

    nonisolated private static func hydrateUserScriptsFromDiskOffMain(
        _ userScripts: [UserScript],
        includeResources: Bool,
        hydrateDisabled: Bool
    ) -> [UserScript] {
        var scripts = userScripts
        var activeIDs: Set<UUID> = []
        activeIDs.reserveCapacity(scripts.count)
        for i in scripts.indices {
            if !hydrateDisabled && !scripts[i].isEnabled {
                scripts[i].content = ""
                scripts[i].resourceContents = [:]
                continue
            }

            activeIDs.insert(scripts[i].id)
            scripts[i] = hydrateUserScriptFromDisk(scripts[i])

            guard includeResources else { continue }
            if let resources = readUserScriptResourcesOffMain(scripts[i]) {
                scripts[i].resourceContents = resources
            }
        }
        pruneHydrationCache(retaining: activeIDs)
        return scripts
    }

    /// Hydration output is a pure function of the persisted record and the source
    /// text. Parsing tinyShield's 31k-line header costs over 100 ms, and the
    /// extension process rehydrates every enabled script on each page request,
    /// so the last result per script is memoized against a fingerprint of both
    /// inputs. Any edit to the file or the record changes the fingerprint.
    private struct HydrationFingerprint: Hashable {
        let record: UserScript
        let contentByteCount: Int
        let contentDigest: Data
    }

    nonisolated private static let hydrationCacheLock = NSLock()
    nonisolated(unsafe) private static var hydrationCache: [UUID: (fingerprint: HydrationFingerprint, hydrated: UserScript)] = [:]

    nonisolated private static func pruneHydrationCache(retaining activeIDs: Set<UUID>) {
        hydrationCacheLock.lock()
        defer { hydrationCacheLock.unlock() }
        guard !hydrationCache.isEmpty else { return }
        hydrationCache = hydrationCache.filter { activeIDs.contains($0.key) }
    }

    nonisolated private static func hydrationFingerprint(for script: UserScript, content: String) -> HydrationFingerprint {
        var record = script
        record.content = ""
        record.resourceContents = [:]
        let utf8 = Data(content.utf8)
        let digest = Data(SHA256.hash(data: utf8))
        return HydrationFingerprint(record: record, contentByteCount: utf8.count, contentDigest: digest)
    }

    /// Hydrates source content without discarding custom display metadata.
    nonisolated private static func hydrateUserScriptFromDisk(_ script: UserScript) -> UserScript {
        guard let content = readUserScriptContentOffMain(script) else { return script }

        let fingerprint = hydrationFingerprint(for: script, content: content)
        hydrationCacheLock.lock()
        let cached = hydrationCache[script.id]
        hydrationCacheLock.unlock()
        if let cached, cached.fingerprint == fingerprint {
            return cached.hydrated
        }

        let hydrated = hydrateUserScript(script, content: content)
        hydrationCacheLock.lock()
        hydrationCache[script.id] = (fingerprint, hydrated)
        hydrationCacheLock.unlock()
        return hydrated
    }

    nonisolated private static func hydrateUserScript(_ script: UserScript, content: String) -> UserScript {
        var hydratedScript = script

        // Source is authoritative. The derived artifact is loaded or rebuilt off-main;
        // neither protobuf hydration nor runtime injection ever compiles on @MainActor.
        if UserScript.detectsUserStyle(in: content),
           let metadata = UserStyleSupport.parsed(from: content, compiledBody: nil, compileSource: false) {
            let artifact = validatedCompiledStyleArtifact(for: content, metadata: metadata, scriptID: script.id)
            hydratedScript.replaceContentAndParseMetadata(content, compiledBody: artifact?.body)
            if artifact == nil, UserStylePreprocessorService.requiresCompilation(metadata.preprocessor) {
                let request = UserStyleSupport.compilationRequest(
                    for: content, preprocessor: metadata.preprocessor,
                    variables: metadata.variables)
                if let rebuilt = try? UserStylePreprocessorService.compile(request) {
                    hydratedScript.replaceContentAndParseMetadata(content, compiledBody: rebuilt.body)
                    writeCompiledStyleArtifact(rebuilt, scriptID: script.id)
                } else {
                    removeCompiledStyleArtifact(scriptID: script.id)
                }
            }
        } else {
            hydratedScript.replaceContentAndParseMetadata(content)
            if script.isUserStyle {
                removeCompiledStyleArtifact(scriptID: script.id)
            }
        }

        // Parsing large scripts can allocate tens of thousands of metadata strings
        // that are identical to the persisted protobuf values. Reuse the persisted
        // array storage after validating it against the source-derived metadata.
        let persistedArrayFields: [WritableKeyPath<UserScript, [String]>] = [
            \.matches, \.excludeMatches, \.includes, \.excludes, \.grant,
        ]
        for keyPath in persistedArrayFields
        where hydratedScript[keyPath: keyPath] == script[keyPath: keyPath] {
            hydratedScript[keyPath: keyPath] = script[keyPath: keyPath]
        }

        hydratedScript.restoreDisplayMetadata(from: script)
        return hydratedScript
    }

    nonisolated private static let compiledStyleSidecarSuffix = ".user.css.compiled.v1.json"

    nonisolated private static let defaultScriptsDirectoryURLs: [URL] = {
        var urls: [URL] = []
        if let group = GroupIdentifier.shared.sharedContainerURL?.appendingPathComponent("userscripts") {
            urls.append(group)
        }
        if let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("wBlock").appendingPathComponent("userscripts") {
            urls.append(fallback)
        }
        return urls
    }()

    nonisolated private static let defaultScriptsDirectoryPaths: [String] = defaultScriptsDirectoryURLs.map(\.path)

    nonisolated private static func scriptsDirectoryURLs() -> [URL] {
        #if DEBUG
        if let scriptsDirectoryOverrideForTesting { return [scriptsDirectoryOverrideForTesting] }
        #endif
        return defaultScriptsDirectoryURLs
    }

    nonisolated private static func scriptsDirectoryPaths() -> [String] {
        #if DEBUG
        if let scriptsDirectoryOverrideForTesting { return [scriptsDirectoryOverrideForTesting.path] }
        #endif
        return defaultScriptsDirectoryPaths
    }

    nonisolated private static func compiledStyleURL(scriptID: UUID, directory: URL) -> URL {
        directory.appendingPathComponent("\(scriptID.uuidString)\(compiledStyleSidecarSuffix)")
    }

    nonisolated private static func validatedCompiledStyleArtifact(
        for source: String, metadata: UserStyleSupport.ParsedStyle, scriptID: UUID
    ) -> UserStyleCompiledArtifact? {
        guard UserStylePreprocessorService.requiresCompilation(metadata.preprocessor) else { return nil }
        let request = UserStyleSupport.compilationRequest(
            for: source, preprocessor: metadata.preprocessor, variables: metadata.variables)
        for directory in scriptsDirectoryURLs() {
            let url = compiledStyleURL(scriptID: scriptID, directory: directory)
            guard let data = try? Data(contentsOf: url), let artifact = try? JSONDecoder().decode(UserStyleCompiledArtifact.self, from: data) else { continue }
            if UserStylePreprocessorService.validate(artifact, for: request) {
                return artifact
            }
        }
        return nil
    }

    @discardableResult
    nonisolated private static func writeCompiledStyleArtifact(_ artifact: UserStyleCompiledArtifact, scriptID: UUID) -> Bool {
        guard let data = try? JSONEncoder().encode(artifact) else { return false }
        let directories = scriptsDirectoryURLs()
        guard !directories.isEmpty else { return false }
        var success = true
        for directory in directories {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var url = compiledStyleURL(scriptID: scriptID, directory: directory)
                try data.write(to: url, options: .atomic)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try url.setResourceValues(values)
            } catch {
                success = false
            }
        }
        return success
    }

    nonisolated private static func removeCompiledStyleArtifact(scriptID: UUID) {
        let fileManager = FileManager.default
        for directory in scriptsDirectoryURLs() {
            let url = compiledStyleURL(scriptID: scriptID, directory: directory)
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    /// Shared source is authoritative; private files are legacy fallbacks only.
    nonisolated private static func readUserScriptContentOffMain(_ userScript: UserScript) -> String? {
        UserScriptFileStorage.read(
            fileName: "\(userScript.id.uuidString).user.js",
            directories: scriptsDirectoryURLs()
        ) { String(data: $0, encoding: .utf8) }
    }

    /// Resources must follow the same shared-first ordering as their script.
    nonisolated private static func readUserScriptResourcesOffMain(
        _ userScript: UserScript
    ) -> [String: String]? {
        guard !userScript.resource.isEmpty else { return nil }
        return UserScriptFileStorage.read(
            fileName: "\(userScript.id.uuidString).resources.json",
            directories: scriptsDirectoryURLs()
        ) { try? JSONDecoder().decode([String: String].self, from: $0) }
    }

    private func areUserScriptsEqual(_ scripts1: [UserScript], _ scripts2: [UserScript]) -> Bool {
        guard scripts1.count == scripts2.count else { return false }
        return zip(scripts1, scripts2).allSatisfy { $0.hasSameAuthoritativeState(as: $1) }
    }

    private func detectDuplicateUserScripts() -> [(older: UserScript, newer: UserScript)] {
        UserScriptDuplicateResolver.removalPairs(
            in: userScripts,
            protectedIDs: Set(userScripts.filter { isDefaultUserScript($0) }.map(\.id))
        )
    }

    private func removeDuplicateUserScripts(_ requested: [UserScript]) async -> Int? {
        // The alert may have been open while an import, update, or sync changed
        // the collection. Only remove still-redundant IDs the user approved.
        let requestedIDs = Set(requested.map(\.id))
        let duplicates = detectDuplicateUserScripts().map(\.older).filter {
            requestedIDs.contains($0.id)
        }
        let ids = Set(duplicates.map(\.id))
        guard !ids.isEmpty else { return 0 }

        userScripts.removeAll { ids.contains($0.id) }
        for script in duplicates { recordScriptMutation(script.id) }
        guard await withActivePersist({ await self.dataManager.removeDuplicateUserScripts(withIDs: ids) }) else {
            userScripts = dataManager.getUserScripts(includePersistedContent: true)
            hasError = true
            errorMessage = dataManager.lastError?.localizedDescription
                ?? CocoaError(.fileWriteUnknown).localizedDescription
            return nil
        }

        for script in duplicates {
            if script.isLocal {
                NotificationCenter.default.post(
                    name: .userScriptManagerDidRemoveLocalUserScript,
                    object: self,
                    userInfo: UserScriptManagerNotificationKey.userInfo(for: script, origin: .local)
                )
            }
            NotificationCenter.default.post(
                name: .userScriptManagerDidRemoveUserScript,
                object: self,
                userInfo: UserScriptManagerNotificationKey.userInfo(for: script, origin: .local)
            )
            removeUserScriptFile(script)
        }
        return duplicates.count
    }

    /// Checks for duplicates and presents confirmation dialog to user
    private func checkForDuplicatesAndAskForConfirmation() {
        let duplicatePairs = detectDuplicateUserScripts()

        if !duplicatePairs.isEmpty {
            let duplicatesToRemove = duplicatePairs.map { $0.older }
            let pendingDuplicateIDs = Set(pendingDuplicatesToRemove.map(\.id))
            let duplicateIDs = Set(duplicatesToRemove.map(\.id))

            if showingDuplicatesAlert && pendingDuplicateIDs == duplicateIDs {
                logger.info("📋 Duplicate removal dialog already showing for current duplicates")
                return
            }

            pendingDuplicatesToRemove = duplicatesToRemove

            let duplicateNames = duplicatePairs.map { pair in
                "• '\(pair.older.name)' (keeping '\(pair.newer.name)')"
            }.joined(separator: "\n")

            duplicatesMessage =
                "Found \(duplicatePairs.count) duplicate userscript(s):\n\n\(duplicateNames)\n\nWould you like to remove the older versions?"

            // Use a small delay to ensure UI is ready to show the alert
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, !self.pendingDuplicatesToRemove.isEmpty else { return }
                self.showingDuplicatesAlert = true
                self.logger.info("📋 Showing duplicate removal confirmation dialog")
            }

            logger.info(
                "📋 Asking user to confirm removal of \(duplicatesToRemove.count) duplicate userscripts"
            )
        } else {
            logger.info("✅ No duplicate userscripts found")
        }
    }

    /// Remove source and sidecars from every app storage location before clearing metadata.
    @discardableResult
    private func removeUserScriptFile(_ userScript: UserScript) -> Bool {
        invalidateUserScriptFileExistsCache(for: userScript.id)
        let directories = [groupScriptsDirectoryURL, fallbackScriptsDirectoryURL].compactMap { $0 }
        do {
            try UserScriptFileStorage.remove(
                fileNames: [
                    "\(userScript.id.uuidString).user.js",
                    userScriptResourcesFileName(for: userScript),
                    "\(userScript.id.uuidString)\(Self.compiledStyleSidecarSuffix)"
                ],
                directories: directories
            )
            return true
        } catch {
            logger.error("❌ Failed to remove downloads for \(userScript.name): \(error)")
            return false
        }
    }

    private func setup() async {
        logger.info("🔧 Setting up UserScriptManager...")
        checkAndCreateUserScriptsFolder()
        await loadUserScripts()
        if Self.startsDownloadsAtLaunch { prefetchDefaultUserScriptMetadataIfNeeded() }
        logger.info("✅ UserScriptManager initialized with \(self.userScripts.count) userscript(s)")
        statusDescription = "Initialized with \(userScripts.count) userscript(s)."
    }

    // MARK: - Scripts Directory Locations
    /// URL for group container scripts directory, if available
    private var groupScriptsDirectoryURL: URL? {
        #if DEBUG
        if let override = Self.scriptsDirectoryOverrideForTesting { return override }
        #endif
        return GroupIdentifier.shared.containerURL(for: sharedContainerIdentifier)?
            .appendingPathComponent("userscripts")
    }
    /// URL for fallback scripts directory in Application Support
    private var fallbackScriptsDirectoryURL: URL? {
        #if DEBUG
        if Self.scriptsDirectoryOverrideForTesting != nil { return nil }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("wBlock").appendingPathComponent("userscripts")
    }
    private func checkAndCreateUserScriptsFolder() {
        // Ensure both group and fallback directories exist
        [groupScriptsDirectoryURL, fallbackScriptsDirectoryURL].compactMap { $0 }.forEach {
            dirURL in
            logger.info("📁 Ensuring userscripts folder at: \(dirURL.path)")
            if !FileManager.default.fileExists(atPath: dirURL.path) {
                do {
                    try FileManager.default.createDirectory(
                        at: dirURL, withIntermediateDirectories: true, attributes: nil)
                    logger.info("✅ Created userscripts directory at: \(dirURL.path)")
                } catch {
                    logger.error(
                        "❌ Error creating userscripts directory at \(dirURL.path): \(error)")
                }
            } else {
                logger.info("✅ Userscripts directory already exists at: \(dirURL.path)")
            }
        }
    }

    private func builtInDuplicateMetadataScore(_ script: UserScript) -> Int {
        var score = 0
        let scalarMetadata = [
            script.name, script.description, script.version, script.runAt, script.injectInto,
            script.updateURL ?? "", script.downloadURL ?? "",
        ]
        score += scalarMetadata.reduce(0) { $0 + ($1.isEmpty ? 0 : 1) }
        score += script.matches.count + script.excludeMatches.count
        score += script.includes.count + script.excludes.count + script.grant.count
        score += script.require.count + script.resource.count + script.resourceContents.count
        return score
    }

    private func preferredBuiltInDuplicate(
        _ candidate: UserScript,
        over current: UserScript
    ) -> Bool {
        if candidate.isDownloaded != current.isDownloaded {
            return candidate.isDownloaded
        }
        if candidate.lastUpdated != current.lastUpdated {
            return (candidate.lastUpdated ?? .distantPast) > (current.lastUpdated ?? .distantPast)
        }
        return builtInDuplicateMetadataScore(candidate) > builtInDuplicateMetadataScore(current)
    }

    private func replacingBuiltInDuplicateMetadata(
        in retained: UserScript,
        with donor: UserScript,
        enabled: Bool
    ) -> UserScript {
        var repaired = retained
        repaired.name = donor.name
        repaired.url = donor.url
        repaired.isEnabled = enabled
        repaired.description = donor.description
        repaired.version = donor.version
        repaired.matches = donor.matches
        repaired.excludeMatches = donor.excludeMatches
        repaired.includes = donor.includes
        repaired.excludes = donor.excludes
        repaired.runAt = donor.runAt
        repaired.injectInto = donor.injectInto
        repaired.grant = donor.grant
        repaired.require = donor.require
        repaired.resource = donor.resource
        repaired.resourceContents = donor.resourceContents
        repaired.noframes = donor.noframes
        repaired.isUserStyle = donor.isUserStyle
        repaired.isLocal = false
        repaired.updateURL = donor.updateURL
        repaired.downloadURL = donor.downloadURL
        repaired.content = donor.content
        repaired.compiledStyleBody = donor.compiledStyleBody
        repaired.lastUpdated = donor.lastUpdated
        repaired.updatesAutomatically = donor.updatesAutomatically
        repaired.autoUpdateOptIn = donor.updatesAutomatically && donor.autoUpdateOptIn
        repaired.category = donor.category
        repaired.localImportIdentity = nil
        return repaired
    }

    /// Repairs the narrowly scoped first-install race before onboarding can observe it.
    /// Generic duplicate records continue through the existing confirmation flow.
    private func repairDuplicateBuiltInUserScriptsIfNeeded() async {
        let protectedIdentities = Set(BuiltInUserScripts.protectedURLs.compactMap {
            UserScriptPersistence.canonicalRemoteURLIdentity($0, isLocal: false)
        })
        var scriptsByIdentity: [String: [UserScript]] = [:]
        for script in userScripts where !script.isLocal {
            guard let url = script.url?.absoluteString,
                  let identity = UserScriptPersistence.canonicalRemoteURLIdentity(
                    url, isLocal: false
                  ),
                  protectedIdentities.contains(identity)
            else { continue }
            scriptsByIdentity[identity, default: []].append(script)
        }

        let duplicateGroups = scriptsByIdentity.values.filter { $0.count > 1 }
        guard !duplicateGroups.isEmpty else { return }

        var replacementsByID: [UUID: UserScript] = [:]
        var losersByID: [UUID: UserScript] = [:]
        var repairedDisabledHosts = dataManager.getUserScriptDisabledHosts()

        for group in duplicateGroups {
            guard let retained = group.first else { continue }
            let hydrated = await hydrateUserScriptsFromDisk(
                group,
                includeResources: true,
                hydrateDisabled: true
            )
            let donor = hydrated.dropFirst().reduce(hydrated[0]) { current, candidate in
                preferredBuiltInDuplicate(candidate, over: current) ? candidate : current
            }
            let repaired = replacingBuiltInDuplicateMetadata(
                in: retained,
                with: donor,
                enabled: group.contains(where: \.isEnabled)
            )

            if donor.id != retained.id && (!repaired.content.isEmpty || !repaired.resourceContents.isEmpty),
               !writeUserScriptFiles(repaired)
            {
                logger.error("Failed to preserve downloaded built-in userscript data during duplicate repair")
                continue
            }

            let loserScripts = group.dropFirst()
            let siteAccess = group.reduce(UserScriptSiteAccess()) { access, script in
                access.intersecting(dataManager.userScriptSiteAccess(forScriptID: script.id.uuidString))
            }
            guard await dataManager.setUserScriptSiteAccess(siteAccess, forScriptID: retained.id.uuidString) else { continue }
            var disabledHosts = Set(repairedDisabledHosts[retained.id.uuidString] ?? [])
            for loser in loserScripts {
                disabledHosts.formUnion(repairedDisabledHosts[loser.id.uuidString] ?? [])
                repairedDisabledHosts.removeValue(forKey: loser.id.uuidString)
                losersByID[loser.id] = loser
            }
            if disabledHosts.isEmpty {
                repairedDisabledHosts.removeValue(forKey: retained.id.uuidString)
            } else {
                repairedDisabledHosts[retained.id.uuidString] = disabledHosts.sorted()
            }
            replacementsByID[retained.id] = repaired
        }

        guard !losersByID.isEmpty else { return }
        await dataManager.setAllUserScriptDisabledHosts(repairedDisabledHosts)
        for loser in losersByID.values {
            removeUserScriptFile(loser)
        }
        userScripts = userScripts.compactMap { script in
            if losersByID[script.id] != nil { return nil }
            return replacementsByID[script.id] ?? script
        }
        await persistUserScriptsNow(authoritative: true)
        logger.info("Repaired \(losersByID.count) duplicate built-in userscript record(s)")
    }

    private func loadUserScripts() async {
        logger.info("📖 Loading userscripts from ProtobufDataManager...")
        _ = await dataManager.refreshFromDiskIfModified(forceRead: false)
        userScripts = dataManager.getUserScripts(includePersistedContent: true)
        logger.info("📖 Loaded \(self.userScripts.count) userscripts from ProtobufDataManager")
        // Only a store that was read cleanly (never after a default fallback) is a complete list of scripts to keep.
        if dataManager.lastError == nil && !dataManager.didRecoverToDefaultData && !userScripts.isEmpty {
            let ids = Set(userScripts.map(\.id)), directories = Self.scriptsDirectoryURLs()
            Task.detached(priority: .utility) { UserScriptFileStorage.removeOrphans(keeping: ids, directories: directories) }
        }

        let embeddedMigration = migrateEmbeddedProtobufContentToFilesIfNeeded()
        if embeddedMigration.embeddedCount > 0 {
            if embeddedMigration.failedCount == 0 {
                let cleared = await dataManager.clearEmbeddedUserScriptContentIfPresent()
                if cleared {
                    logger.info(
                        "🧹 Cleared embedded userscript content from protobuf after file migration (\(embeddedMigration.embeddedCount) scripts)")
                }
            } else {
                logger.error(
                    "⚠️ Kept embedded userscript content in protobuf for safety. Failed to migrate \(embeddedMigration.failedCount) scripts to file storage.")
            }
        }

        // Each migration step persists on its own when it changes something. During
        // startup they are coalesced into a single write after the whole chain so a
        // launch that trips several one-shot migrations does not serialize the
        // protobuf store once per step.
        startupPersistDeferral = StartupPersistDeferral()
        await repairDuplicateBuiltInUserScriptsIfNeeded()
        await removeRetiredYouTubeAdBlockIfNeeded()

        // Always check for missing default scripts first
        await checkAndAddMissingDefaultScripts()
        await refreshDefaultUserScriptDescriptionsIfNeeded()
        await flushStartupPersistDeferral()

        // Always check for duplicates - simplified approach
        checkForDuplicatesAndAskForConfirmation()

        if userScripts.isEmpty {
            logger.info("📖 No userscripts found after default check, loading defaults")
            await loadDefaultUserScripts()
        } else {
            let hydratedScripts = await hydrateUserScriptsFromDisk(
                userScripts,
                includeResources: true,
                hydrateDisabled: false
            )

            for script in hydratedScripts {
                logger.info("📖 Loading content for script: \(script.name) (ID: \(script.id))")
                logger.info("📖 Script enabled: \(script.isEnabled), matches: \(script.matches.count)")

                if script.content.isEmpty {
                    if script.isEnabled {
                        logger.warning("⚠️ Failed to load content for \(script.name)")
                    } else {
                        logger.info("📖 Skipped content for disabled script \(script.name)")
                    }
                } else {
                    logger.info(
                        "✅ Loaded content for \(script.name) (\(script.content.count) characters)")
                }

                if !script.resourceContents.isEmpty {
                    logger.info(
                        "✅ Loaded \(script.resourceContents.count) cached resources for \(script.name)")
                }
            }

            userScripts = hydratedScripts
        }

        await shrinkOversizedPersistedPatternsIfNeeded()
    }

    /// Startup maintenance that needs the network. It must not gate
    /// `waitUntilReady()`: extension processes call `getUserScripts` while a page
    /// is loading, and a slow or unreachable download server here used to stall
    /// every userscript injection behind the injector's retry ladder until the
    /// native request timed out (the "Dark Reader applies after ~15 seconds"
    /// reports). Run it after readiness so cold starts answer from disk.
    private func startDeferredStartupMaintenance() {
        guard Self.startsDownloadsAtLaunch else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Only download scripts that are enabled but missing content (e.g., from migration).
            await self.downloadMissingDefaultScripts()
            // Heal Dark Reader installs whose persisted adapter cannot honor the
            // appearance preference (pre-preference builds themed pages unconditionally).
            await self.refreshOutdatedDarkReaderContentIfNeeded()
            // Heal Tube Cleaner installs whose persisted script predates 4.0 toggles.
            await self.refreshOutdatedTubeCleanerContentIfNeeded()
            // Fetch the version-pinned host list for AdGuard Extra when enabled (#1139).
            await self.refreshAdGuardExtraHostManifestIfNeeded()
        }
    }

    private func migrateEmbeddedProtobufContentToFilesIfNeeded() -> (
        embeddedCount: Int, failedCount: Int
    ) {
        var embeddedCount = 0
        var failedCount = 0

        for script in userScripts {
            guard !script.content.isEmpty else { continue }
            embeddedCount += 1

            if userScriptFileExists(script) {
                continue
            }

            if !writeUserScriptContent(script) {
                failedCount += 1
                logger.error(
                    "❌ Failed migrating embedded userscript content to file for \(script.name)")
            }
        }

        if embeddedCount > 0 {
            logger.info(
                "📦 Detected \(embeddedCount) userscripts with embedded protobuf content; migrated \(embeddedCount - failedCount) to file-backed storage.")
        }

        return (embeddedCount: embeddedCount, failedCount: failedCount)
    }

    private func checkAndAddMissingDefaultScripts() async {
        logger.info("🔍 Checking for missing default userscripts...")
        logger.info("🔍 Current userscripts count: \(self.userScripts.count)")

        var hasAddedNew = false

        for defaultScript in defaultUserScripts {
            logger.info("🔍 Checking default script: '\(defaultScript.name)'")

            // Simple check - does this URL already exist?
            let existsByURL = userScripts.contains { script in
                script.url?.absoluteString == defaultScript.url
            }

            if !existsByURL {
                logger.info("➕ Adding missing default script: \(defaultScript.name)")
                guard let url = URL(string: defaultScript.url) else {
                    logger.error("❌ Invalid URL for default script: \(defaultScript.url)")
                    continue
                }

                var newUserScript = UserScript(name: defaultScript.name, url: url, content: "")
                let migrateDeArrow = defaultScript.url == DeArrowPreference.scriptURL
                    && tubeCleanerDeArrow.enabled
                    && userScripts.contains { isTubeCleaner($0) && $0.isEnabled }
                newUserScript.isEnabled = defaultScript.isEnabledByDefault || migrateDeArrow
                newUserScript.isLocal = false
                newUserScript.description = defaultScript.description
                newUserScript.version = ""

                userScripts.append(newUserScript)
                hasAddedNew = true
                logger.info("✅ Added default script: \(defaultScript.name)")
            } else {
                logger.info("✅ Default script already exists: \(defaultScript.name)")
            }
        }

        if hasAddedNew {
            logger.info("💾 Saving \(self.userScripts.count) userscripts after adding defaults")
            await persistUserScriptsNow()
        } else {
            logger.info("ℹ️ No missing default scripts to add")
        }
    }

    private func refreshDefaultUserScriptDescriptionsIfNeeded() async {
        var didUpdate = false

        var scripts = userScripts
        for index in scripts.indices {
            if BuiltInUserScripts.applyDisplayMetadata(to: &scripts[index]) {
                didUpdate = true
            }
        }

        if didUpdate {
            userScripts = scripts
            await persistUserScriptsNow()
        }
    }

    private func shouldReplaceDefaultUserScriptDescription(_ description: String) -> Bool {
        let normalizedDescription = description
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        return normalizedDescription.isEmpty
            || normalizedDescription == "default userscript"
            || normalizedDescription == "default userscript - downloading..."
            || normalizedDescription == "ready to enable"
            || normalizedDescription == "tinyshield helps block ads reinserted by ad-shield on matching sites."
    }

    private func downloadMissingDefaultScripts() async {
        logger.info("📥 Checking and downloading enabled userscripts that are missing content...")

        // Keep stable IDs across awaits. The array can be replaced while a download is
        // suspended (for example by a sync or restore), so an index captured before an
        // await must never be reused afterward.
        let candidateIDs = userScripts.map(\.id)
        for scriptID in candidateIDs {
            guard let index = indexOfUserScript(withId: scriptID) else { continue }
            let script = userScripts[index]

            // Check if this is a default script that needs downloading
            let isDefaultScript = script.url.map { BuiltInUserScripts.protectedURLs.contains($0.absoluteString) } ?? false

            guard isDefaultScript else { continue }
            guard script.isEnabled else { continue }
            guard !script.isLocal else { continue }

            // Prefer local disk content if available (avoid unnecessary network requests on launch).
            if script.content.isEmpty, let diskContent = readUserScriptContent(script), !diskContent.isEmpty {
                userScripts[index].replaceContentAndParseMetadata(diskContent)
                if let resources = readUserScriptResources(script) {
                    userScripts[index].resourceContents = resources
                }
                continue
            }

            if script.content.isEmpty, let url = script.url {
                await downloadUserScriptInBackground(for: scriptID, from: url)
            }
        }

        await MainActor.run {
            logger.info("✅ Finished checking enabled userscripts")
        }
    }

    private func loadDefaultUserScripts() async {
        logger.info("🎯 Loading default userscripts for first-time setup...")

        for defaultScript in defaultUserScripts {
            guard let url = URL(string: defaultScript.url) else {
                logger.error("❌ Invalid URL for default userscript: \(defaultScript.url)")
                continue
            }

            var newUserScript = UserScript(name: defaultScript.name, url: url, content: "")
            newUserScript.isEnabled = defaultScript.isEnabledByDefault
            newUserScript.isLocal = false  // Mark as remote

            // Add placeholder metadata so they show up in the list
            newUserScript.description = defaultScript.description
            newUserScript.version = ""

            userScripts.append(newUserScript)
            logger.info("✅ Added default userscript placeholder: \(defaultScript.name)")
        }

        if !userScripts.isEmpty {
            logger.info("💾 About to save \(self.userScripts.count) default userscript placeholders")
            await persistUserScriptsNow()
            logger.info("💾 Saved \(self.userScripts.count) default userscript placeholders")
        }
    }

    private func isRetiredYouTubeClassicScript(_ script: UserScript) -> Bool {
        script.url.map(RetiredUserScriptSources.isYouTubeClassic) ?? false
    }

    private func removeRetiredYouTubeAdBlockIfNeeded() async {
        let retiredScripts = userScripts.filter { script in
            script.url?.absoluteString == BuiltInUserScripts.retiredYouTubeAdBlockURL
                || isRetiredYouTubeClassicScript(script)
        }
        guard !retiredScripts.isEmpty else { return }

        for script in retiredScripts {
            removeUserScriptFile(script)
        }
        userScripts.removeAll { script in
            script.url?.absoluteString == BuiltInUserScripts.retiredYouTubeAdBlockURL
                || isRetiredYouTubeClassicScript(script)
        }
        await persistUserScriptsNow(authoritative: true)
    }

    private func shouldPrefetchMetadata(for userScript: UserScript) -> Bool {
        guard !userScript.isLocal else { return false }
        guard isDefaultUserScript(userScript) else { return false }
        let normalizedVersion = userScript.version.trimmingCharacters(in: .whitespacesAndNewlines)

        return normalizedVersion.isEmpty || shouldReplaceDefaultUserScriptDescription(userScript.description)
    }

    public func prefetchDefaultUserScriptMetadataIfNeeded() {
        guard metadataPrefetchTask == nil else { return }

        let candidateIDs = userScripts
            .filter { shouldPrefetchMetadata(for: $0) }
            .map(\.id)

        guard !candidateIDs.isEmpty else { return }

        metadataPrefetchTask = Task { @MainActor [weak self] in
            guard let self else { return }

            self.isPrefetchingDefaultMetadata = true
            defer {
                self.isPrefetchingDefaultMetadata = false
                self.metadataPrefetchTask = nil
            }

            var hasMetadataUpdates = false

            for scriptID in candidateIDs {
                guard let index = self.indexOfUserScript(withId: scriptID) else { continue }
                guard self.userScripts.indices.contains(index) else { continue }

                let currentScript = self.userScripts[index]
                guard self.shouldPrefetchMetadata(for: currentScript) else { continue }
                guard let scriptURL = currentScript.url else { continue }

                do {
                    let content = try await self.downloadUserScriptContent(from: scriptURL)

                    var parsed = UserScript(name: currentScript.name, url: scriptURL, content: content)
                    parsed.parseMetadata()

                    let parsedDescription = parsed.description.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    let parsedVersion = parsed.version.trimmingCharacters(in: .whitespacesAndNewlines)

                    guard let updateIndex = self.indexOfUserScript(withId: scriptID),
                          self.userScripts.indices.contains(updateIndex)
                    else { continue }

                    if !parsedDescription.isEmpty
                        && self.userScripts[updateIndex].description != parsedDescription
                    {
                        self.userScripts[updateIndex].description = parsedDescription
                        hasMetadataUpdates = true
                    }

                    if !parsedVersion.isEmpty && self.userScripts[updateIndex].version != parsedVersion {
                        self.userScripts[updateIndex].version = parsedVersion
                        hasMetadataUpdates = true
                    }
                } catch {
                    self.logger.error(
                        "❌ Failed prefetching metadata for default userscript \(currentScript.name): \(error)"
                    )
                }
            }

            if hasMetadataUpdates {
                await self.persistUserScriptsNow()
            }
        }
    }


    private static func dependencyFailureReason(for error: Error, maximumBytes: Int) -> String {
        if let urlError = error as? URLError, urlError.code == .dataLengthExceedsMaximum {
            let limitMB = maximumBytes / (1024 * 1024)
            return String(
                format: String(localized: "File exceeds the %d MB limit.", comment: "Userscript dependency size limit error"),
                limitMB
            )
        }
        return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private static func alreadyBundledRequireURLs(in content: String) -> Set<String> {
        var bundled: Set<String> = []
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("// ==UserScript==") { break }
            if trimmed.hasPrefix("// @require ") {
                let url = String(trimmed.dropFirst("// @require ".count))
                    .trimmingCharacters(in: .whitespaces)
                if !url.isEmpty { bundled.insert(url) }
            }
        }
        return bundled
    }

    /// UserCSS source is compiled as authored. Userscript-only dependency directives
    /// must never change the source identity associated with a compiled artifact.
    private func processedDependencies(
        for userScript: UserScript,
        skipAlreadyBundledRequires: Bool = false
    ) async throws -> (content: String, resources: [String: String]) {
        guard !userScript.isUserStyle else { return (userScript.content, [:]) }
        let content = try await processRequireDirectives(
            userScript,
            skipAlreadyBundled: skipAlreadyBundledRequires
        )
        let resources = try await processResourceDirectives(userScript)
        return (content, resources)
    }

    /// Downloads and processes @require dependencies for a userscript.
    /// Any missing, invalid, or blocked @require fails the install/update instead of
    /// silently saving a broken script.
    private func processRequireDirectives(
        _ userScript: UserScript,
        skipAlreadyBundled: Bool = false
    ) async throws -> String {
        guard !userScript.require.isEmpty else {
            return userScript.content
        }

        let alreadyBundled = skipAlreadyBundled ? Self.alreadyBundledRequireURLs(in: userScript.content) : []

        guard userScript.require.count <= Self.maximumRequiresPerScript else {
            let overflowURL = userScript.require[Self.maximumRequiresPerScript]
            logger.error("❌ Too many @require directives (\(userScript.require.count)) for \(userScript.name)")
            throw UserScriptImportError.requireDownloadFailed(
                url: overflowURL,
                reason: String(
                    format: String(
                        localized: "Exceeds the maximum of %d @require dependencies per script.",
                        comment: "Userscript @require count limit error"
                    ),
                    Self.maximumRequiresPerScript
                )
            )
        }

        logger.info(
            "📦 Processing \(userScript.require.count) @require directive(s) for \(userScript.name)")

        var requiredSections: [String] = []
        requiredSections.reserveCapacity(userScript.require.count + 1)
        var requiredBytes = 0

        // Download and prepend each required script
        for requireURL in userScript.require {
            try Task.checkCancellation()
            guard let url = resolveMetadataURL(requireURL, relativeTo: userScript) else {
                logger.error("❌ Invalid @require URL: \(requireURL)")
                throw UserScriptImportError.requireDownloadFailed(
                    url: requireURL,
                    reason: String(localized: "Invalid URL.", comment: "Invalid dependency URL reason")
                )
            }

            if alreadyBundled.contains(url.absoluteString) || alreadyBundled.contains(requireURL) {
                continue
            }

            logger.info("📥 Downloading required script: \(url.absoluteString)")
            let responseData: Data
            let response: URLResponse
            do {
                (responseData, response) = try await downloadData(
                    from: url,
                    maximumBytes: Self.maximumRequireBytes
                )
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                logger.error("❌ Failed to download @require from \(url.absoluteString): \(error)")
                throw UserScriptImportError.requireDownloadFailed(
                    url: url.absoluteString,
                    reason: Self.dependencyFailureReason(for: error, maximumBytes: Self.maximumRequireBytes)
                )
            }

            guard let requiredContent = String(data: responseData, encoding: .utf8) else {
                logger.error("❌ Failed to decode required script from: \(url.absoluteString)")
                throw UserScriptImportError.requireDownloadFailed(
                    url: url.absoluteString,
                    reason: String(localized: "Response is not valid UTF-8.", comment: "Non-UTF8 dependency response reason")
                )
            }

            if isDDoSProtectionPage(requiredContent) {
                logger.error("❌ Received DDoS protection page for @require: \(url.absoluteString)")
                throw UserScriptImportError.requireDownloadFailed(
                    url: url.absoluteString,
                    reason: String(
                        localized: "The host returned a bot or DDoS protection page instead of JavaScript.",
                        comment: "DDoS protection page dependency reason"
                    )
                )
            }

            if UserScriptContentValidation.isHTMLDocument(requiredContent)
                || response.mimeType?.lowercased() == "text/html"
            {
                logger.error("❌ Received HTML response for @require: \(url.absoluteString)")
                throw UserScriptImportError.requireDownloadFailed(
                    url: url.absoluteString,
                    reason: String(
                        localized: "The host returned an HTML page instead of JavaScript.",
                        comment: "HTML page returned for @require reason"
                    )
                )
            }

            guard !requiredContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                logger.error("❌ Received empty response for @require: \(url.absoluteString)")
                throw UserScriptImportError.requireDownloadFailed(
                    url: url.absoluteString,
                    reason: String(localized: "The response was empty.", comment: "Empty dependency response reason")
                )
            }

            let section = "// @require \(url.absoluteString)\n\(requiredContent)\n\n"
            let sectionBytes = section.utf8.count
            guard requiredBytes + sectionBytes <= Self.maximumRequireBytesPerScript else {
                logger.error("❌ Per-script @require dependency limit reached for \(userScript.name)")
                throw UserScriptImportError.requireDownloadFailed(
                    url: url.absoluteString,
                    reason: String(
                        format: String(
                            localized: "Combined @require dependencies exceed the %d MB limit.",
                            comment: "Per-script @require total size limit error"
                        ),
                        Self.maximumRequireBytesPerScript / (1024 * 1024)
                    )
                )
            }
            requiredSections.append(section)
            requiredBytes += sectionBytes
            logger.info("✅ Downloaded required script from: \(url.absoluteString)")
        }

        requiredSections.append(userScript.content)
        let combinedContent = requiredSections.joined()
        logger.info(
            "✅ Combined script size: \(combinedContent.count) characters (original: \(userScript.content.count))"
        )
        return combinedContent
    }

    /// Downloads and caches @resource dependencies for a userscript.
    /// Any missing, invalid, or blocked @resource fails the install/update instead of
    /// silently saving an incomplete script.
    private func processResourceDirectives(_ userScript: UserScript) async throws -> [String: String] {
        guard !userScript.resource.isEmpty else {
            return [:]
        }

        logger.info(
            "📦 Processing \(userScript.resource.count) @resource directive(s) for \(userScript.name)"
        )

        var resources: [String: String] = [:]

        // Download and cache each resource
        for resource in userScript.resource {
            try Task.checkCancellation()
            let resourceName = resource.name
            let resourceURL = resource.url
            guard let url = resolveMetadataURL(resourceURL, relativeTo: userScript) else {
                logger.error("❌ Invalid @resource URL: \(resourceURL)")
                throw UserScriptImportError.resourceDownloadFailed(
                    name: resourceName,
                    url: resourceURL,
                    reason: String(localized: "Invalid URL.", comment: "Invalid dependency URL reason")
                )
            }

            logger.info("📥 Downloading resource: \(resourceName) from \(url.absoluteString)")

            let responseData: Data
            let response: URLResponse
            do {
                (responseData, response) = try await downloadData(
                    from: url,
                    maximumBytes: Self.maximumResourceBytes
                )
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw error
                }
                logger.error(
                    "❌ Failed to download @resource '\(resourceName)' from \(url.absoluteString): \(error)"
                )
                throw UserScriptImportError.resourceDownloadFailed(
                    name: resourceName,
                    url: url.absoluteString,
                    reason: Self.dependencyFailureReason(for: error, maximumBytes: Self.maximumResourceBytes)
                )
            }

            if let resourceText = decodedTextResource(
                from: responseData,
                response: response,
                sourceURL: url
            ), isDDoSProtectionPage(resourceText) {
                logger.error(
                    "❌ Received DDoS protection page for @resource: \(url.absoluteString)")
                throw UserScriptImportError.resourceDownloadFailed(
                    name: resourceName,
                    url: url.absoluteString,
                    reason: String(
                        localized: "The host returned a bot or DDoS protection page.",
                        comment: "DDoS protection page @resource reason"
                    )
                )
            }

            let resourceContent = encodedResourcePayload(
                from: responseData,
                response: response,
                sourceURL: url
            )
            var updatedResources = resources
            updatedResources[resourceName] = resourceContent
            guard Self.resourceCacheFitsLimits(updatedResources) else {
                logger.error(
                    "❌ Per-script @resource limit reached for '\(resourceName)' in \(userScript.name)"
                )
                throw UserScriptImportError.resourceDownloadFailed(
                    name: resourceName,
                    url: url.absoluteString,
                    reason: String(
                        localized: "Per-script @resource cache limit reached.",
                        comment: "Per-script @resource cache limit error"
                    )
                )
            }
            resources = updatedResources
            logger.info(
                "✅ Downloaded resource '\(resourceName)' (\(responseData.count) bytes)")
        }

        logger.info(
            "✅ Downloaded \(resources.count)/\(userScript.resource.count) resources for \(userScript.name)"
        )
        return resources
    }

    private func downloadUserScriptInBackground(
        for scriptID: UUID,
        from url: URL,
        origin: UserScriptMutationOrigin = .local
    ) async {
        guard let index = indexOfUserScript(withId: scriptID),
              userScripts.indices.contains(index)
        else { return }
        let scriptName = userScripts[index].name
        let expectedURL = userScripts[index].url
        let mutationRevision = scriptMutationRevision(scriptID)

        logger.info("📥 Downloading userscript from: \(url)")

        do {
            _ = try await UserScriptUpdateOperation.run(
                downloadURL: url,
                fetch: { url in try await self.downloadUserScriptContent(from: url) },
                isCurrent: {
                    guard let current = self.userScript(withId: scriptID) else { return false }
                    return mutationRevision == self.scriptMutationRevision(scriptID)
                        && current.url == expectedURL
                },
                prepare: { content in
                    guard let current = self.userScript(withId: scriptID) else {
                        throw CancellationError()
                    }
                    return try await self.preparedDownloadedUserScript(content, replacing: current)
                },
                commit: { prepared in
                    guard let index = self.indexOfUserScript(withId: scriptID),
                          mutationRevision == self.scriptMutationRevision(scriptID)
                    else { return false }

                    var updated = self.updatedUserScript(
                        self.userScripts[index],
                        from: prepared.parsed,
                        content: prepared.content,
                        resources: prepared.resources,
                        preserveDisplayMetadata: false
                    )
                    if updated.description == "Default userscript - downloading..." {
                        updated.description = ""
                    }
                    if updated.version == "Downloading..." {
                        updated.version = updated.version.isEmpty ? "Downloaded" : updated.version
                    }
                    guard self.writeUserScriptFiles(updated) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    self.userScripts[index] = updated
                    if origin == .local { self.recordScriptMutation(scriptID) }
                    // A deferred or failed metadata save does not undo the completed download.
                    // The persistence helper keeps it pending for retry.
                    let saved = (try? await self.persistDownloadedUserScript(scriptID)) ?? false
                    if saved { self.logger.info("✅ Downloaded and saved: \(updated.name)") }
                    if self.isOfficialAdGuardExtra(updated) {
                        await self.refreshAdGuardExtraHostManifestIfNeeded(for: updated)
                    }
                    return saved
                }
            )
        } catch is CancellationError {
            return
        } catch {
            if mutationRevision == scriptMutationRevision(scriptID),
               let failedIndex = indexOfUserScript(withId: scriptID),
               userScripts.indices.contains(failedIndex) {
                userScripts[failedIndex].description = "Download failed - tap to retry"
                userScripts[failedIndex].version = "Error"
                await persistUserScriptsNow()
            }
            logger.error("❌ Failed to download \(scriptName): \(error)")
        }
    }

    /// Persists the current in-memory userscripts and waits for completion. Use this in async flows
    /// where the caller needs stronger ordering guarantees.
    @MainActor
    private struct StartupPersistDeferral {
        var pending = false
        var authoritative = false
        var invalidateExecutionCache = false
        var explicitEnabledStates: [UUID: Bool] = [:]
    }

    private var startupPersistDeferral: StartupPersistDeferral?

    private func flushStartupPersistDeferral() async {
        guard let deferral = startupPersistDeferral else { return }
        startupPersistDeferral = nil
        guard deferral.pending else { return }
        await persistUserScriptsNow(
            invalidateExecutionCache: deferral.invalidateExecutionCache,
            explicitEnabledStates: deferral.explicitEnabledStates,
            authoritative: deferral.authoritative
        )
    }

    @discardableResult
    private func persistUserScriptsNow(
        invalidateExecutionCache: Bool = true,
        explicitEnabledStates: [UUID: Bool] = [:],
        authoritative: Bool = false
    ) async -> Bool {
        if var deferral = startupPersistDeferral {
            deferral.pending = true
            deferral.authoritative = deferral.authoritative || authoritative
            deferral.invalidateExecutionCache = deferral.invalidateExecutionCache || invalidateExecutionCache
            deferral.explicitEnabledStates.merge(explicitEnabledStates) { _, new in new }
            startupPersistDeferral = deferral
            return false
        }
        logger.info("💾 Saving \(self.userScripts.count) userscripts to ProtobufDataManager")
        let persisted: Bool = await withActivePersist {
            // Snapshot inside the serialized persist lock so a queued save always
            // writes the latest in-memory state instead of clobbering newer updates.
            let records = self.userScripts.map(self.persistableUserScript)
            if authoritative {
                return await self.dataManager.replaceUserScripts(records)
            } else {
                return await self.dataManager.updateUserScripts(
                    records,
                    explicitEnabledStates: explicitEnabledStates
                )
            }
        }
        guard persisted else {
            logger.error("💾 Failed to persist userscripts to ProtobufDataManager")
            return false
        }
        // Drop any syncFromDataManager that read disk before this persist completed.
        dataManagerSyncGeneration &+= 1
        if invalidateExecutionCache {
            Self.invalidateDocumentStartExecutionCache()
        }
        logger.info(
            "💾 Successfully saved \(self.userScripts.count) userscripts to ProtobufDataManager")
        return true
    }

    /// Oversized pattern arrays stay in the source file only. The trim is gated on
    /// the file actually existing so a record whose source never reached disk keeps
    /// its patterns and remains matchable.
    private func persistableUserScript(_ script: UserScript) -> UserScript {
        guard script.exceedsPersistedPatternBudget,
              userScriptFileExists(script)
        else { return script }
        return script.withoutPersistedPatterns()
    }

    /// One-time shrink for stores written before the pattern budget existed.
    private func shrinkOversizedPersistedPatternsIfNeeded() async {
        let oversized = dataManager.getUserScripts().filter {
            $0.exceedsPersistedPatternBudget && userScriptFileExists($0)
        }
        guard !oversized.isEmpty else { return }
        logger.info(
            "💾 Dropping oversized persisted patterns for \(oversized.count) userscript(s); source files remain authoritative")
        await persistUserScriptsNow(invalidateExecutionCache: false)
    }

    private func readUserScriptContent(_ userScript: UserScript) -> String? {
        Self.readUserScriptContentOffMain(userScript)
    }

    private func writeUserScriptContent(_ userScript: UserScript) -> Bool {
        invalidateUserScriptFileExistsCache(for: userScript.id)
        var success = false
        let fileName = "\(userScript.id.uuidString).user.js"
        [groupScriptsDirectoryURL, fallbackScriptsDirectoryURL].compactMap { $0 }.forEach {
            dirURL in
            let fileURL = dirURL.appendingPathComponent(fileName)
            do {
                try userScript.content.write(to: fileURL, atomically: true, encoding: .utf8)
                success = true
                logger.info("💾 Wrote userscript to: \(fileURL.path)")
            } catch {
                logger.error("❌ Failed to write script to \(fileURL.path): \(error)")
            }
        }
        return success
    }

    private func writeUserScriptFiles(_ userScript: UserScript) -> Bool {
        let metadata = userScript.isUserStyle
            ? UserStyleSupport.parsed(
                from: userScript.content, compiledBody: nil, compileSource: false
            )
            : nil
        let needsArtifact = metadata.map {
            UserStylePreprocessorService.requiresCompilation($0.preprocessor)
        } ?? false

        // Write derived output first. If the later source write fails, its digest no
        // longer matches and hydration safely rejects the sidecar. The reverse order
        // could expose new source without the artifact runtime requires.
        if needsArtifact {
            guard let metadata, let body = userScript.compiledStyleBody,
                  let revision = UserStylePreprocessorService.compilerRevision(
                      for: metadata.preprocessor
                  )
            else { return false }
            let request = UserStyleSupport.compilationRequest(
                for: userScript.content, preprocessor: metadata.preprocessor,
                variables: metadata.variables
            )
            let artifact = UserStyleCompiledArtifact(
                request: request, compilerRevision: revision, body: body
            )
            guard UserStylePreprocessorService.validate(artifact, for: request),
                  Self.writeCompiledStyleArtifact(artifact, scriptID: userScript.id)
            else { return false }
        }

        let contentSaved = writeUserScriptContent(userScript)
        let resourcesSaved = writeUserScriptResources(userScript)
        guard contentSaved && resourcesSaved else { return false }
        if !needsArtifact {
            Self.removeCompiledStyleArtifact(scriptID: userScript.id)
        }
        return true
    }

    private func validatedDownloadedUserScriptContent(
        _ content: String,
        replacing existing: UserScript
    ) async throws -> UserScript {
        var downloaded = existing
        downloaded.replaceContentAndParseMetadata(content)

        if existing.isUserStyle {
            guard UserStyleSupport.isUserStyleContent(content), downloaded.isUserStyle else {
                throw UserScriptImportError.missingMetadata
            }
        }

        if let sourceURL = existing.url,
           UserStyleSupport.expectedPreprocessor(for: sourceURL) != nil,
           !UserStyleSupport.isUserStyleContent(content) {
            throw UserScriptImportError.missingMetadata
        }

        if downloaded.isUserStyle {
            let style = await Task.detached(priority: .userInitiated) {
                UserStyleSupport.parsed(from: content)
            }.value
            guard let style else {
                throw UserScriptImportError.missingMetadata
            }
            if let expected = existing.url.flatMap(UserStyleSupport.expectedPreprocessor(for:)),
               UserStylePreprocessorService.normalize(style.preprocessor) != expected {
                throw UserScriptImportError.stylePreprocessorMismatch(expected: expected, declared: style.preprocessor)
            }
            if !style.isPreprocessorSupported {
                throw UserScriptImportError.unsupportedStylePreprocessor(style.preprocessor)
            }
            guard style.isCompiled else {
                throw UserScriptImportError.styleCompilationFailed(
                    style.compilationError ?? UserScriptImportError.fallbackCompilerError)
            }
            downloaded.compiledStyleBody = style.compiledArtifact?.body
        }

        return downloaded
    }

    private func persistDownloadedUserScript(_ id: UUID) async throws -> Bool {
        let revision = scriptMutationRevision(id)
        guard await persistUserScriptsNow() else {
            userScriptsPendingPersistence.insert(id)
            throw CocoaError(.fileWriteUnknown)
        }
        guard !Task.isCancelled, revision == scriptMutationRevision(id),
              indexOfUserScript(withId: id) != nil else { return false }
        userScriptsPendingPersistence.remove(id)
        return true
    }

    private func preparedDownloadedUserScript(
        _ content: String,
        replacing existing: UserScript
    ) async throws -> (parsed: UserScript, content: String, resources: [String: String]) {
        let parsed = try await validatedDownloadedUserScriptContent(content, replacing: existing)
        let dependencies = try await processedDependencies(for: parsed)
        return (parsed, dependencies.content, dependencies.resources)
    }

    private func updatedUserScript(
        _ existing: UserScript,
        from parsed: UserScript,
        content: String,
        resources: [String: String],
        preserveDisplayMetadata: Bool = true
    ) -> UserScript {
        var updated = parsed
        if preserveDisplayMetadata {
            updated.restoreDisplayMetadata(from: existing)
            updated.metadataAuthorOverride = existing.metadataAuthorOverride
            updated.metadataHomepageOverride = existing.metadataHomepageOverride
            updated.author = existing.author
            updated.homepage = existing.homepage
        }
        updated.url = existing.url
        updated.isEnabled = existing.isEnabled
        updated.isLocal = existing.isLocal
        updated.updatesAutomatically = existing.updatesAutomatically
        updated.autoUpdateOptIn = existing.updatesAutomatically && existing.autoUpdateOptIn
        updated.category = existing.category
        updated.content = content
        updated.resourceContents = resources
        updated.lastUpdated = Date()
        return updated
    }

    public func hasDownloadedContent(for userScript: UserScript) -> Bool {
        userScript.isDownloaded || userScriptFileExists(userScript)
    }

    /// The scripts list re-evaluates every row on each refresh, on the main actor.
    /// File existence only changes through this manager's own write/remove paths,
    /// so it is memoized here and invalidated at those points.
    private var userScriptFileExistsCache: [UUID: Bool] = [:]

    private func invalidateUserScriptFileExistsCache(for id: UUID? = nil) {
        if let id {
            userScriptFileExistsCache.removeValue(forKey: id)
        } else {
            userScriptFileExistsCache.removeAll()
        }
    }

    private func userScriptFileExists(_ userScript: UserScript) -> Bool {
        if let cached = userScriptFileExistsCache[userScript.id] { return cached }
        let fileName = "\(userScript.id.uuidString).user.js"
        let exists = [groupScriptsDirectoryURL, fallbackScriptsDirectoryURL].compactMap { $0 }.contains {
            dirURL in
            let filePath = dirURL.appendingPathComponent(fileName).path
            return FileManager.default.fileExists(atPath: filePath)
        }
        userScriptFileExistsCache[userScript.id] = exists
        return exists
    }

    nonisolated private static func hasMetadataBlock(in content: String) -> Bool {
        if UserScript.detectsUserStyle(in: content) { return true }

        let lines = content.split(whereSeparator: \.isNewline)
        var sawStart = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !sawStart {
                if trimmed == "// ==UserScript==" { sawStart = true }
            } else {
                if trimmed == "// ==/UserScript==" { return true }
            }
        }

        return false
    }

    nonisolated private static func baseName(for fileURL: URL) -> String {
        UserScriptURLSupport.displayName(forFilename: fileURL.lastPathComponent)
    }

    private func backupCopy(of script: UserScript, id: UUID) -> UserScript {
        var copy = UserScript(id: id, name: script.name, url: script.url, content: script.content)
        copy.isEnabled = script.isEnabled
        copy.description = script.description
        copy.version = script.version
        copy.matches = script.matches
        copy.excludeMatches = script.excludeMatches
        copy.includes = script.includes
        copy.excludes = script.excludes
        copy.runAt = script.runAt
        copy.injectInto = script.injectInto
        copy.grant = script.grant
        copy.require = script.require
        copy.resource = script.resource
        copy.resourceContents = script.resourceContents
        copy.noframes = script.noframes
        copy.isLocal = script.isLocal || script.url == nil || script.url?.isFileURL == true
        copy.updateURL = copy.isLocal ? nil : script.updateURL
        copy.downloadURL = copy.isLocal ? nil : script.downloadURL
        copy.lastUpdated = script.lastUpdated
        copy.isUserStyle = script.isUserStyle
        copy.updatesAutomatically = script.updatesAutomatically
        copy.autoUpdateOptIn = script.updatesAutomatically && script.autoUpdateOptIn
        copy.category = script.category
        copy.localImportIdentity = UserScriptImportIdentity.normalized(script.localImportIdentity)
        return copy
    }

    public func userScriptsForBackup() async -> [UserScript] {
        await waitUntilReady()
        return await hydrateUserScriptsFromDisk(userScripts, includeResources: true)
    }

    public func restoreUserScriptsFromBackup(_ restoredScripts: [UserScript]) async {
        await waitUntilReady()
        guard !restoredScripts.isEmpty else { return }

        var mergedScripts = userScripts

        for restoredScript in restoredScripts {
            guard restoredScript.url?.absoluteString != BuiltInUserScripts.retiredYouTubeAdBlockURL,
                  !isRetiredYouTubeClassicScript(restoredScript),
                  BuiltInUserScripts.isSupportedOnCurrentOS(url: restoredScript.url) else {
                continue
            }

            let existingIndex = UserScriptRestoreMatcher.matchingIndex(
                for: restoredScript,
                in: mergedScripts
            )
            let targetID = existingIndex.map { mergedScripts[$0].id } ?? restoredScript.id
            let scriptToRestore = backupCopy(of: restoredScript, id: targetID)
            // The backup is now the latest choice; an earlier toggle in this
            // session must not be replayed over it by the next disk sync.
            latestUserScriptIntentValues[targetID] = scriptToRestore.isEnabled

            if let existingIndex {
                mergedScripts[existingIndex] = scriptToRestore
            } else {
                mergedScripts.append(scriptToRestore)
            }

            _ = writeUserScriptFiles(scriptToRestore)
            NotificationCenter.default.post(
                name: .userScriptManagerDidUpsertUserScript,
                object: self,
                userInfo: UserScriptManagerNotificationKey.userInfo(
                    for: scriptToRestore, isNewAddition: existingIndex == nil
                )
            )
        }

        userScripts = mergedScripts
        recordLocalMutation()
        await removeRetiredYouTubeAdBlockIfNeeded()
        await persistUserScriptsNow(authoritative: true)
        // Flush the restored scripts to disk right away instead of relying on the
        // debounced save. The steps that run next (setUserScriptDisabledHosts) and
        // cross-process reloads use atomic read-modify-writes that read from disk; if
        // the restored scripts are still only in memory when those run, they observe
        // the stale pre-restore state and clobber the restore, leaving the userscript
        // section empty. (#485)
        _ = await dataManager.saveDataImmediately()
    }

    // MARK: - Public Methods

    @discardableResult
    public func addUserScript(
        from url: URL,
        nameOverride: String? = nil,
        descriptionOverride: String? = nil,
        category: FilterListCategory? = nil,
        origin: UserScriptMutationOrigin = .local
    ) async -> Error? {
        let startingLocalMutationRevision = origin == .remoteSync ? localMutationRevision : nil
        isLoading = true
        statusDescription = UserStyleSupport.isUserStyleURL(url)
            ? "Downloading userstyle..." : "Downloading userscript..."
        hasError = false

        do {
            let content = try await downloadUserScriptContent(from: url)

            var newUserScript = UserScript(
                name: UserScriptURLSupport.displayName(forRemoteURL: url),
                url: url, content: content)
            newUserScript.parseMetadata()

            // A .css URL must actually carry a UserStyle metadata block; otherwise the
            // content would be misclassified as a userscript and injected as JS.
            if UserStyleSupport.isUserStyleURL(url), !newUserScript.isUserStyle {
                hasError = true
                errorMessage = UserScriptImportError.missingMetadata.errorDescription ?? ""
                statusDescription = "Download failed"
                isLoading = false
                return UserScriptImportError.missingMetadata
            }
            let downloadedStyle = await Task.detached(priority: .userInitiated) {
                UserStyleSupport.parsed(from: newUserScript.content)
            }.value
            if newUserScript.isUserStyle,
               let style = downloadedStyle {
                if let expected = UserStyleSupport.expectedPreprocessor(for: url),
                   UserStylePreprocessorService.normalize(style.preprocessor) != expected {
                    let mismatch = UserScriptImportError.stylePreprocessorMismatch(expected: expected, declared: style.preprocessor)
                    hasError = true
                    errorMessage = mismatch.errorDescription ?? ""
                    statusDescription = "Download failed"
                    isLoading = false
                    return mismatch
                }
                newUserScript.compiledStyleBody = style.compiledArtifact?.body
                if !style.isPreprocessorSupported {
                    hasError = true
                    errorMessage = UserScriptImportError.unsupportedStylePreprocessor(style.preprocessor).errorDescription ?? ""
                    statusDescription = "Download failed"
                    isLoading = false
                    return UserScriptImportError.unsupportedStylePreprocessor(style.preprocessor)
                }
                if !style.isCompiled {
                    hasError = true
                    errorMessage = UserScriptImportError.styleCompilationFailed(style.compilationError ?? UserScriptImportError.fallbackCompilerError).errorDescription ?? ""
                    statusDescription = "Download failed"
                    isLoading = false
                    return UserScriptImportError.styleCompilationFailed(style.compilationError ?? UserScriptImportError.fallbackCompilerError)
                }
            }
            if let name = nameOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { newUserScript.name = name }
            if let descriptionOverride { newUserScript.description = descriptionOverride.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let category { newUserScript.category = category }
            newUserScript.isEnabled = true
            newUserScript.isLocal = false
            newUserScript.lastUpdated = Date()

            // Process @require directives and @resource directives
            let dependencies = try await processedDependencies(for: newUserScript)
            let processedContent = dependencies.content
            let resourceContents = dependencies.resources
            newUserScript.content = processedContent
            newUserScript.resourceContents = resourceContents

            if let startingLocalMutationRevision,
               localMutationRevision != startingLocalMutationRevision {
                isLoading = false
                return CancellationError()
            }

            // Check if script already exists
            let existingIndex = userScripts.firstIndex(where: { $0.url == url })
            if let existingIndex {
                newUserScript.updatesAutomatically = userScripts[existingIndex].updatesAutomatically
                newUserScript.autoUpdateOptIn = userScripts[existingIndex].updatesAutomatically && userScripts[existingIndex].autoUpdateOptIn
                userScripts[existingIndex] = newUserScript
                if origin == .local { recordScriptMutation(newUserScript.id) }
                statusDescription = "Updated \(newUserScript.isUserStyle ? "userstyle" : "userscript"): \(newUserScript.name)"
            } else {
                userScripts.append(newUserScript)
                if origin == .local { recordLocalMutation() }
                statusDescription = "Added \(newUserScript.isUserStyle ? "userstyle" : "userscript"): \(newUserScript.name)"
            }

            _ = writeUserScriptFiles(newUserScript)

            NotificationCenter.default.post(
                name: .userScriptManagerDidUpsertUserScript,
                object: self,
                userInfo: UserScriptManagerNotificationKey.userInfo(
                    for: newUserScript, origin: origin, isNewAddition: existingIndex == nil
                )
            )

            // Check for duplicates after adding a script
            checkForDuplicatesAndAskForConfirmation()

            await persistUserScriptsNow()
            isLoading = false
            return nil
        } catch {
            hasError = true
            if let importError = error as? UserScriptImportError,
               let description = importError.errorDescription {
                errorMessage = description
            } else {
                errorMessage = "Failed to download userscript: \(error.localizedDescription)"
            }
            statusDescription = "Download failed"
            isLoading = false
            return error
        }
    }

    nonisolated public static func stageUserScriptImport(fromLocalFile fileURL: URL) throws -> UserScript {
        let filename = fileURL.lastPathComponent
        let lowercased = filename.lowercased()
        let isSupportedType = lowercased.hasSuffix(".js") || UserStyleSupport.isUserStylePath(lowercased)
        guard isSupportedType else { throw UserScriptImportError.unsupportedType }

        let fileSize = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard fileSize <= UserScriptImportLimits.maximumSourceFileBytes else {
            throw UserScriptImportError.fileTooLarge
        }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw UserScriptImportError.unreadableFile
        }
        guard let content = String(data: data, encoding: .utf8) else {
            throw UserScriptImportError.unreadableFile
        }

        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContent.isEmpty else { throw UserScriptImportError.emptyContent }
        guard Self.hasMetadataBlock(in: content) else { throw UserScriptImportError.missingMetadata }

        var staged = UserScript(name: Self.baseName(for: fileURL), content: content)
        staged.parseMetadata()
        let expectedPreprocessor = UserStyleSupport.expectedPreprocessor(forPath: filename)
        guard !UserStyleSupport.isUserStylePath(filename)
                || UserStyleSupport.isUserStyleContent(content)
        else {
            throw UserScriptImportError.missingMetadata
        }
        if let expectedPreprocessor {
            guard let classifiedStyle = UserStyleSupport.parsed(from: content, compiledBody: nil, compileSource: false) else {
                throw UserScriptImportError.missingMetadata
            }
            if UserStylePreprocessorService.normalize(classifiedStyle.preprocessor) != expectedPreprocessor {
                throw UserScriptImportError.stylePreprocessorMismatch(expected: expectedPreprocessor, declared: classifiedStyle.preprocessor)
            }
        }
        if staged.isUserStyle,
           let style = UserStyleSupport.parsed(from: content) {
            guard style.isPreprocessorSupported else {
                throw UserScriptImportError.unsupportedStylePreprocessor(style.preprocessor)
            }
            guard style.isCompiled else {
                throw UserScriptImportError.styleCompilationFailed(style.compilationError ?? UserScriptImportError.fallbackCompilerError)
            }
            staged.compiledStyleBody = style.compiledArtifact?.body
        }
        if staged.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            staged.name = Self.baseName(for: fileURL)
        }
        // Metadata is retained in the source for display, but local imports can
        // never use its remote update endpoints.
        staged.updateURL = nil
        staged.downloadURL = nil
        staged.isEnabled = true
        staged.isLocal = true
        staged.localImportIdentity = UserScriptImportIdentity.forFileURL(fileURL)
        return staged
    }

    public func stageUserScriptImport(fromLocalFile fileURL: URL) async throws -> UserScript {
        try await Task.detached(priority: .userInitiated) {
            try Self.stageUserScriptImport(fromLocalFile: fileURL)
        }.value
    }

    private func performLocalImport(
        status: String,
        securityScopedURL: URL? = nil,
        operation: () async throws -> UserScript
    ) async -> Error? {
        isLoading = true
        statusDescription = status
        hasError = false

        let accessed = securityScopedURL?.startAccessingSecurityScopedResource() ?? false
        defer {
            if accessed { securityScopedURL?.stopAccessingSecurityScopedResource() }
        }

        do {
            _ = try await operation()
            isLoading = false
            return nil
        } catch {
            hasError = true
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            statusDescription = "Import failed"
            isLoading = false
            return error
        }
    }

    public func addUserScript(
        fromStagedImport staged: UserScript,
        nameOverride: String,
        descriptionOverride: String,
        category: FilterListCategory,
        origin: UserScriptMutationOrigin = .local
    ) async -> Error? {
        await performLocalImport(
            status: staged.isUserStyle ? "Importing userstyle..." : "Importing userscript..."
        ) {
            try await self.importLocalUserScript(
                content: staged.content,
                fallbackName: staged.name,
                importedStatusVerb: "Imported",
                replacedStatusVerb: "Replaced",
                nameOverride: nameOverride,
                descriptionOverride: descriptionOverride,
                categoryOverride: category,
                localImportIdentity: staged.localImportIdentity,
                origin: origin
            )
        }
    }

    public func addUserScript(
        fromLocalFile fileURL: URL,
        nameOverride: String? = nil,
        descriptionOverride: String? = nil,
        category: FilterListCategory? = nil,
        origin: UserScriptMutationOrigin = .local
    ) async -> Error? {
        await performLocalImport(
            status: UserStyleSupport.isUserStylePath(fileURL.lastPathComponent)
                ? "Importing userstyle..." : "Importing userscript...",
            securityScopedURL: fileURL
        ) {
            let staged = try await self.stageUserScriptImport(fromLocalFile: fileURL)
            return try await self.importLocalUserScript(
                content: staged.content,
                fallbackName: staged.name,
                importedStatusVerb: "Imported",
                replacedStatusVerb: "Replaced",
                nameOverride: nameOverride,
                descriptionOverride: descriptionOverride,
                categoryOverride: category,
                localImportIdentity: staged.localImportIdentity,
                origin: origin
            )
        }
    }

    public func addUserScript(
        fromSourceContent content: String,
        nameOverride: String? = nil,
        descriptionOverride: String? = nil,
        category: FilterListCategory? = nil,
        localImportIdentity: String? = nil,
        legacyLocalImportMatching: Bool = false,
        origin: UserScriptMutationOrigin = .local
    ) async -> Error? {
        let startingLocalMutationRevision = origin == .remoteSync ? localMutationRevision : nil
        return await performLocalImport(status: "Adding userscript...") {
            try await self.importLocalUserScript(
                content: content,
                fallbackName: "Pasted Userscript",
                importedStatusVerb: "Added",
                replacedStatusVerb: "Updated",
                nameOverride: nameOverride,
                descriptionOverride: descriptionOverride,
                categoryOverride: category,
                localImportIdentity: localImportIdentity ?? UserScriptImportIdentity.forContent(content),
                legacyLocalImportMatching: legacyLocalImportMatching,
                origin: origin,
                startingLocalMutationRevision: startingLocalMutationRevision
            )
        }
    }

    @discardableResult
    private func importLocalUserScript(
        content rawContent: String,
        fallbackName: String,
        importedStatusVerb: String,
        replacedStatusVerb: String,
        nameOverride: String? = nil,
        descriptionOverride: String? = nil,
        categoryOverride: FilterListCategory? = nil,
        localImportIdentity: String? = nil,
        legacyLocalImportMatching: Bool = false,
        origin: UserScriptMutationOrigin = .local,
        startingLocalMutationRevision: UInt64? = nil
    ) async throws -> UserScript {
        let trimmedContent = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedContent.isEmpty else {
            throw UserScriptImportError.emptyContent
        }

        guard Self.hasMetadataBlock(in: rawContent) else {
            throw UserScriptImportError.missingMetadata
        }

        let rawContent = try await inlineRemoteStyleImports(in: rawContent)

        var tempScript = UserScript(name: "", content: rawContent)
        tempScript.parseMetadata()

        let importedStyle = await Task.detached(priority: .userInitiated) {
            UserStyleSupport.parsed(from: rawContent)
        }.value
        if tempScript.isUserStyle, let style = importedStyle {
            guard style.isPreprocessorSupported else {
                throw UserScriptImportError.unsupportedStylePreprocessor(style.preprocessor)
            }
            guard style.isCompiled else {
                throw UserScriptImportError.styleCompilationFailed(style.compilationError ?? UserScriptImportError.fallbackCompilerError)
            }
            tempScript.compiledStyleBody = style.compiledArtifact?.body
        }

        let metadataName = tempScript.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
        let overrideName = nameOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canonicalName = !overrideName.isEmpty
            ? overrideName
            : (!metadataName.isEmpty ? metadataName : (fallbackName.isEmpty ? "Pasted Userscript" : fallbackName))

        let stableIdentity = UserScriptImportIdentity.normalized(localImportIdentity)
            ?? UserScriptImportIdentity.forContent(rawContent)
        let existingIndex = userScripts.firstIndex {
            UserScript.matchesLocalImport(
                existing: $0,
                // A legacy CloudSync entry deliberately has no identity, so it
                // retains the old name-based replacement behavior. Normal local
                // imports pass an explicit file/content identity.
                stableIdentity: legacyLocalImportMatching ? nil : stableIdentity,
                canonicalName: canonicalName
            )
        }

        let scriptID = existingIndex.flatMap { userScripts[$0].id } ?? UUID()
        var newUserScript = UserScript(id: scriptID, name: canonicalName, url: nil, content: rawContent)
        newUserScript.isEnabled = existingIndex.map { userScripts[$0].isEnabled } ?? true
        newUserScript.updatesAutomatically = existingIndex.map { userScripts[$0].updatesAutomatically } ?? true
        newUserScript.autoUpdateOptIn = existingIndex.map { userScripts[$0].updatesAutomatically && userScripts[$0].autoUpdateOptIn } ?? false
        newUserScript.isLocal = true
        // A legacy CloudSync update matched by display name must not replace the
        // stable file identity. Otherwise its next delete/backup can target the
        // wrong duplicate and lose the existing per-site state keyed by script ID.
        newUserScript.localImportIdentity = UserScript.localImportIdentityForUpdate(
            existing: existingIndex.map { userScripts[$0] },
            requestedIdentity: stableIdentity,
            preserveExistingIdentity: legacyLocalImportMatching
        ) ?? UserScriptImportIdentity.normalized(stableIdentity)
        newUserScript.lastUpdated = Date()

        newUserScript.description = descriptionOverride ?? tempScript.description
        newUserScript.version = tempScript.version
        newUserScript.matches = tempScript.matches
        newUserScript.excludeMatches = tempScript.excludeMatches
        newUserScript.includes = tempScript.includes
        newUserScript.excludes = tempScript.excludes
        newUserScript.runAt = tempScript.runAt
        newUserScript.injectInto = tempScript.injectInto
        newUserScript.grant = tempScript.grant
        newUserScript.require = tempScript.require
        newUserScript.resource = tempScript.resource
        newUserScript.resourceContents = tempScript.resourceContents
        newUserScript.noframes = tempScript.noframes
        // Local imports retain the source metadata in content, but never retain
        // remote endpoints that an updater could fetch.
        newUserScript.updateURL = nil
        newUserScript.downloadURL = nil
        newUserScript.isUserStyle = tempScript.isUserStyle
        newUserScript.category = categoryOverride ?? existingIndex.map { userScripts[$0].category } ?? .scripts

        let dependencies = try await processedDependencies(
            for: newUserScript,
            skipAlreadyBundledRequires: origin == .remoteSync
        )
        let processedContent = dependencies.content
        let resourceContents = dependencies.resources
        newUserScript.replaceContentAndParseMetadata(processedContent, compiledBody: tempScript.compiledStyleBody)
        newUserScript.resourceContents = resourceContents

        if let startingLocalMutationRevision,
           localMutationRevision != startingLocalMutationRevision {
            throw CancellationError()
        }

        // Disk and sidecar writes must succeed before any observable mutation.
        guard writeUserScriptFiles(newUserScript) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if let existingIndex {
            userScripts[existingIndex] = newUserScript
            if origin == .local { recordScriptMutation(newUserScript.id) }
            statusDescription = "\(replacedStatusVerb) \(newUserScript.isUserStyle ? "userstyle" : "userscript"): \(newUserScript.name)"
        } else {
            userScripts.append(newUserScript)
            if origin == .local { recordLocalMutation() }
            statusDescription = "\(importedStatusVerb) \(newUserScript.isUserStyle ? "userstyle" : "userscript"): \(newUserScript.name)"
        }

        NotificationCenter.default.post(
            name: .userScriptManagerDidImportLocalUserScript,
            object: self,
            userInfo: UserScriptManagerNotificationKey.userInfo(
                for: newUserScript, origin: origin, isNewAddition: existingIndex == nil
            )
        )
        NotificationCenter.default.post(
            name: .userScriptManagerDidUpsertUserScript,
            object: self,
            userInfo: UserScriptManagerNotificationKey.userInfo(
                for: newUserScript, origin: origin, isNewAddition: existingIndex == nil
            )
        )

        checkForDuplicatesAndAskForConfirmation()
        await persistUserScriptsNow()
        return newUserScript
    }

    /// Sets the enabled state for a userscript explicitly (idempotent).
    /// The intent is recorded before any download so a newer intent can cancel it.
    public func setUserScript(
        _ userScript: UserScript,
        isEnabled: Bool,
        origin: UserScriptMutationOrigin = .local
    ) async {
        guard self.userScript(withId: userScript.id) != nil else { return }
        let revision = beginUserScriptIntent(
            for: userScript.id,
            desired: isEnabled,
            origin: origin
        )

        guard let current = self.userScript(withId: userScript.id) else {
            finishUserScriptIntent(userScript.id, revision: revision)
            return
        }
        if current.isEnabled == isEnabled {
            // Memory may already show Off while an older save is still in flight.
            // Persist the explicit choice even when the visible value is unchanged.
            await persistUserScriptsNow(explicitEnabledStates: [userScript.id: isEnabled])
            if !isCurrentUserScriptIntent(userScript.id, revision: revision) {
                await persistUserScriptsNow(
                    explicitEnabledStates: latestUserScriptIntentValues.filter { $0.key == userScript.id }
                )
            }
            finishUserScriptIntent(userScript.id, revision: revision)
            return
        }

        if isEnabled {
            let isReady = await ensureScriptReadyForEnabling(scriptID: userScript.id, origin: origin)
            guard isCurrentUserScriptIntent(userScript.id, revision: revision) else { return }
            guard isReady else {
                // The enable did not happen, so the recorded intent must not be
                // replayed by a later data-manager sync as if it had succeeded.
                latestUserScriptIntentValues[userScript.id] = current.isEnabled
                finishUserScriptIntent(userScript.id, revision: revision)
                hasError = true
                if current.isLocal {
                    errorMessage = "Failed to load \(userScript.name). Please re-import it."
                    statusDescription = "Load failed"
                } else {
                    errorMessage = "Failed to download \(userScript.name). Please try again."
                    statusDescription = "Download failed"
                }
                return
            }
        }

        guard isCurrentUserScriptIntent(userScript.id, revision: revision),
              let index = indexOfUserScript(withId: userScript.id),
              userScripts.indices.contains(index)
        else { return }

        userScripts[index].isEnabled = isEnabled
        statusDescription = isEnabled ? "Enabled \(userScript.name)" : "Disabled \(userScript.name)"
        logger.info("💾 Persisting userscript setEnabled for \(userScript.name): \(isEnabled)")
        await persistUserScriptsNow(
            explicitEnabledStates: [userScript.id: isEnabled]
        )
        guard isCurrentUserScriptIntent(userScript.id, revision: revision) else {
            // A newer toggle may have completed while persistence was reading shared state.
            // The winning intent may already have completed and left the pending map.
            await persistUserScriptsNow(
                explicitEnabledStates: latestUserScriptIntentValues.filter { $0.key == userScript.id }
            )
            return
        }
        finishUserScriptIntent(userScript.id, revision: revision)
        logger.info("💾 Userscripts saved after setEnabled")
        if isEnabled,
           Self.startsDownloadsAtLaunch,
           let enabledScript = self.userScript(withId: userScript.id),
           isOfficialAdGuardExtra(enabledScript) {
            Task { @MainActor [weak self] in
                await self?.refreshAdGuardExtraHostManifestIfNeeded(for: enabledScript)
            }
        }
    }

    /// Sets the userscript category used for local organization and sync.
    public func setUserScript(
        _ userScript: UserScript,
        category: FilterListCategory,
        origin: UserScriptMutationOrigin = .local
    ) async {
        guard let index = userScripts.firstIndex(where: { $0.id == userScript.id }) else { return }
        guard category.isUserScriptOnly else { return }
        guard userScripts[index].category != category else { return }

        userScripts[index].category = category
        if origin == .local { recordScriptMutation(userScript.id) }
        await persistUserScriptsNow(invalidateExecutionCache: false)
    }

    /// Puts built-in userscripts back in their default categories and moves custom ones to Other.
    public func resetCategories() async {
        var changed = false
        var scripts = userScripts
        for index in scripts.indices {
            let category: FilterListCategory = isDefaultUserScript(scripts[index]) ? .scripts : .scriptOther
            guard scripts[index].category != category else { continue }
            scripts[index].category = category
            recordScriptMutation(scripts[index].id)
            changed = true
        }
        if changed {
            userScripts = scripts
            await persistUserScriptsNow(invalidateExecutionCache: false)
        }
    }

    /// Sets whether bulk and scheduled updates should include this userscript.
    public func setUserScript(
        _ userScript: UserScript,
        updatesAutomatically: Bool,
        autoUpdateOptIn: Bool = false,
        origin: UserScriptMutationOrigin = .local
    ) async {
        let normalizedOptIn = updatesAutomatically && autoUpdateOptIn
        guard let index = userScripts.firstIndex(where: { $0.id == userScript.id }) else { return }
        guard userScripts[index].updatesAutomatically != updatesAutomatically
                || userScripts[index].autoUpdateOptIn != normalizedOptIn else { return }

        userScripts[index].updatesAutomatically = updatesAutomatically
        userScripts[index].autoUpdateOptIn = normalizedOptIn
        if origin == .local { recordScriptMutation(userScript.id) }
        statusDescription = updatesAutomatically
            ? "Automatic updates enabled for \(userScript.name)"
            : "Automatic updates paused for \(userScript.name)"
        logger.info("💾 Persisting userscript update preference for \(userScript.name): \(updatesAutomatically) (optIn=\(normalizedOptIn))")
        await persistUserScriptsNow(invalidateExecutionCache: false)
        logger.info("💾 Userscripts saved after update preference change")
    }

    public func setUserScript(
        _ userScript: UserScript,
        autoUpdateToggle enabled: Bool,
        categoryEnabled: Bool,
        origin: UserScriptMutationOrigin = .local
    ) async {
        guard let index = userScripts.firstIndex(where: { $0.id == userScript.id }) else { return }
        var updated = userScripts[index]
        updated.applyAutoUpdateToggle(enabled, categoryEnabled: categoryEnabled)
        await setUserScript(
            userScript,
            updatesAutomatically: updated.updatesAutomatically,
            autoUpdateOptIn: updated.autoUpdateOptIn,
            origin: origin
        )
        if !categoryEnabled {
            await SharedAutoUpdateManager.shared.resetScheduleAfterConfigurationChange()
        }
    }

    private func ensureScriptReadyForEnabling(
        scriptID: UUID,
        origin: UserScriptMutationOrigin = .local
    ) async -> Bool {
        guard let index = indexOfUserScript(withId: scriptID),
              userScripts.indices.contains(index)
        else { return false }
        let script = userScripts[index]
        guard script.content.isEmpty else { return true }

        if script.isLocal {
            // Disabled local scripts keep only their disk copy in memory. Rehydrate the
            // source (and any compiled userstyle artifact) before reporting readiness.
            let hydrated = await Task.detached { [script] in
                Self.hydrateUserScriptFromDisk(script)
            }.value
            guard !hydrated.content.isEmpty,
                  let currentIndex = indexOfUserScript(withId: scriptID),
                  userScripts.indices.contains(currentIndex)
            else { return false }
            userScripts[currentIndex] = hydrated
            if let resources = readUserScriptResources(hydrated) {
                userScripts[currentIndex].resourceContents = resources
            }
            return true
        }

        if let diskContent = readUserScriptContent(script), !diskContent.isEmpty {
            userScripts[index].replaceContentAndParseMetadata(diskContent)
            if let resources = readUserScriptResources(script) {
                userScripts[index].resourceContents = resources
            }
            return true
        }

        guard let url = script.url else { return false }
        await downloadUserScriptInBackground(for: scriptID, from: url, origin: origin)

        guard let currentIndex = indexOfUserScript(withId: scriptID),
              userScripts.indices.contains(currentIndex)
        else { return false }
        return userScripts[currentIndex].isDownloaded
    }

    /// Batch apply enabled state using a set of IDs (single persistence write).
    /// Each script gets its own revision so a newer explicit toggle wins.
    public func setEnabledScripts(withIDs enabledIDs: Set<UUID>) async {
        var failedRemoteEnables = Set<String>()
        var batchRevisions: [UUID: UInt64] = [:]
        for script in userScripts {
            batchRevisions[script.id] = beginUserScriptIntent(
                for: script.id,
                desired: enabledIDs.contains(script.id),
                origin: .local
            )
        }

        // Ensure any scripts being enabled have content available. Keep IDs rather than
        // indices because downloads suspend and the array may be synchronized meanwhile.
        let remoteScriptIDsToDownload = userScripts.compactMap { script -> (UUID, URL)? in
            guard enabledIDs.contains(script.id),
                  !script.isEnabled,
                  !script.isLocal,
                  script.content.isEmpty,
                  let url = script.url
            else { return nil }
            return (script.id, url)
        }

        for (scriptID, url) in remoteScriptIDsToDownload {
            guard let revision = batchRevisions[scriptID],
                  isCurrentUserScriptIntent(scriptID, revision: revision)
            else { continue }

            if let index = indexOfUserScript(withId: scriptID),
               userScripts.indices.contains(index),
               let diskContent = readUserScriptContent(userScripts[index]),
               !diskContent.isEmpty
            {
                userScripts[index].replaceContentAndParseMetadata(diskContent)
                if let resources = readUserScriptResources(userScripts[index]) {
                    userScripts[index].resourceContents = resources
                }
                continue
            }

            await downloadUserScriptInBackground(for: scriptID, from: url)

            guard isCurrentUserScriptIntent(scriptID, revision: revision),
                  let currentIndex = indexOfUserScript(withId: scriptID),
                  userScripts.indices.contains(currentIndex)
            else { continue }

            if !userScripts[currentIndex].isDownloaded {
                failedRemoteEnables.insert(userScripts[currentIndex].name)
            }
        }

        var changed = false
        // Edited as one copy: each element write on the published array
        // re-renders every observer.
        var scripts = userScripts
        for i in scripts.indices {
            guard let revision = batchRevisions[scripts[i].id],
                  isCurrentUserScriptIntent(scripts[i].id, revision: revision)
            else { continue }

            let requestedEnable = enabledIDs.contains(scripts[i].id)
            // A script that is already on stays on, as with a single toggle. Only a
            // fresh enable needs its source to exist.
            let canEnable = scripts[i].isLocal || scripts[i].isDownloaded || scripts[i].isEnabled
            let shouldEnable = requestedEnable && canEnable
            // A failed enable must not be replayed as True by a later disk sync.
            latestUserScriptIntentValues[scripts[i].id] = shouldEnable

            if requestedEnable && !canEnable && !scripts[i].isLocal {
                failedRemoteEnables.insert(scripts[i].name)
            }

            if scripts[i].isEnabled != shouldEnable {
                scripts[i].isEnabled = shouldEnable
                changed = true
            }
        }

        if changed {
            userScripts = scripts
            logger.info("💾 Persisting batch userscript enable states for \(enabledIDs.count) scripts")
            await persistUserScriptsNow(
                explicitEnabledStates: Dictionary(
                    uniqueKeysWithValues: userScripts.compactMap { script in
                        guard let revision = batchRevisions[script.id],
                              isCurrentUserScriptIntent(script.id, revision: revision)
                        else { return nil }
                        return (script.id, script.isEnabled)
                    }
                )
            )
            logger.info("💾 Userscripts saved after batch setEnabled")
            if Self.startsDownloadsAtLaunch,
               let adGuardExtra = userScripts.first(where: { isOfficialAdGuardExtra($0) && $0.isEnabled && $0.isDownloaded }) {
                Task { @MainActor [weak self] in
                    await self?.refreshAdGuardExtraHostManifestIfNeeded(for: adGuardExtra)
                }
            }
        } else {
            logger.info("ℹ️ No userscript enable state changes to persist (batch)")
        }

        let batchWasSuperseded = batchRevisions.contains { scriptID, revision in
            !isCurrentUserScriptIntent(scriptID, revision: revision)
        }
        for (scriptID, revision) in batchRevisions {
            finishUserScriptIntent(scriptID, revision: revision)
        }
        if batchWasSuperseded {
            // A newer per-script toggle won while the batch save was suspended. Persist the
            // latest choices once more, including toggles whose saves already completed.
            await persistUserScriptsNow(
                explicitEnabledStates: latestUserScriptIntentValues.filter { batchRevisions[$0.key] != nil }
            )
        }

        if !failedRemoteEnables.isEmpty {
            let names = failedRemoteEnables.sorted()
            let preview = names.prefix(3).joined(separator: ", ")
            let remainingCount = names.count - min(names.count, 3)
            let suffix = remainingCount > 0 ? " (+\(remainingCount) more)" : ""
            hasError = true
            errorMessage =
                "Could not enable some userscripts because they failed to download: \(preview)\(suffix)."
            statusDescription = "Some userscripts could not be enabled"
            logger.error(
                "❌ Failed to enable remote userscripts due to missing content: \(names.joined(separator: ", "))")
        }
    }

    public func removeUserScript(
        _ userScript: UserScript,
        origin: UserScriptMutationOrigin = .local
    ) async {
        if isDefaultUserScript(userScript) {
            statusDescription = "Default userscripts can't be removed"
            logger.info("🛑 Prevented removal of default userscript: '\(userScript.name)'")
            return
        }

        if let index = userScripts.firstIndex(where: { $0.id == userScript.id }) {
            let removedScript = userScripts[index]

            // Remove from memory first so no later save snapshots include this ID.
            userScripts.remove(at: index)
            if origin == .local { recordScriptMutation(removedScript.id) }

            if removedScript.isLocal {
                NotificationCenter.default.post(
                    name: .userScriptManagerDidRemoveLocalUserScript,
                    object: self,
                    userInfo: UserScriptManagerNotificationKey.userInfo(for: removedScript, origin: origin)
                )
            }
            NotificationCenter.default.post(
                name: .userScriptManagerDidRemoveUserScript,
                object: self,
                userInfo: UserScriptManagerNotificationKey.userInfo(for: removedScript, origin: origin)
            )

            // Persist the exact deletion before touching sidecar files or returning. Any
            // stale in-flight upsert is ignored by its ID-based merge, and suspension
            // cannot leave an executable record on disk.
            await withActivePersist {
                await self.dataManager.removeUserScript(withId: removedScript.id)
            }
            removeUserScriptFile(removedScript)

            statusDescription = "Removed \(removedScript.name)"

            logger.info("🗑️ Removed userscript: '\(removedScript.name)'")
        }
    }

    /// Downloads a userscript (and its dependencies) without changing the enabled state.
    @discardableResult
    public func downloadUserScript(_ userScript: UserScript) async -> Bool {
        guard let index = userScripts.firstIndex(where: { $0.id == userScript.id }) else { return false }
        guard !userScripts[index].isLocal else { return true }
        guard userScripts[index].content.isEmpty else { return true }
        guard let url = userScripts[index].url else { return false }

        let scriptID = userScript.id
        let scriptName = userScripts[index].name
        isLoading = true
        statusDescription = "Downloading \(scriptName)..."
        await downloadUserScriptInBackground(for: scriptID, from: url)
        isLoading = false

        guard let currentIndex = indexOfUserScript(withId: scriptID),
              userScripts.indices.contains(currentIndex)
        else {
            statusDescription = "Download failed"
            return false
        }

        if userScripts[currentIndex].isDownloaded {
            statusDescription = "Downloaded \(userScripts[currentIndex].name)"
            return true
        }

        statusDescription = "Download failed"
        return false
    }

    @discardableResult
    public func updateUserScript(
        _ userScript: UserScript,
        showAlerts: Bool = true
    ) async -> Bool {
        guard let index = userScripts.firstIndex(where: { $0.id == userScript.id }),
              !userScripts[index].isLocal,
              userScripts[index].resolvedDownloadURL != nil
        else { return false }

        if showAlerts {
            isLoading = true
            statusDescription = "Updating \(userScript.name)..."
        }

        do {
            let updated = try await updateSingleScript(
                userScripts[index],
                checkRemoteVersion: false,
                persistChanges: true,
                recordMutation: true
            )
            guard updated else {
                if showAlerts { isLoading = false }
                return false
            }
            if showAlerts {
                statusDescription = "Updated \(userScript.name)"
                updateAlertMessage = "\(userScript.name) has been successfully updated."
                showingUpdateSuccessAlert = true
                isLoading = false
            }
            return true
        } catch {
            if showAlerts {
                hasError = true
                errorMessage = "Failed to update userscript: \(error.localizedDescription)"
                statusDescription = "Update failed"
                updateAlertMessage =
                    "Failed to update \(userScript.name): \(error.localizedDescription)"
                showingUpdateErrorAlert = true
                isLoading = false
            }
            return false
        }
    }


    nonisolated private static func expectedPreprocessor(for userScript: UserScript) -> String? {
        if let url = userScript.url,
           let expected = UserStyleSupport.expectedPreprocessor(for: url)
        {
            return expected
        }
        guard let identity = userScript.localImportIdentity,
              identity.hasPrefix("file:")
        else { return nil }
        return UserStyleSupport.expectedPreprocessor(
            forPath: String(identity.dropFirst("file:".count))
        )
    }

    public func saveEditedContent(for scriptId: UUID, newContent rawNewContent: String) async -> String? {
        guard indexOfUserScript(withId: scriptId) != nil else { return nil }
        let newContent: String
        do {
            newContent = try await inlineRemoteStyleImports(in: rawNewContent)
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        // The script list can change while the imports download; resolve by ID afterward.
        guard let existing = indexOfUserScript(withId: scriptId).map({ userScripts[$0] }) else { return nil }
        var candidate = existing
        candidate.replaceContentAndParseMetadata(newContent)
        if existing.isUserStyle && !candidate.isUserStyle {
            return UserScriptImportError.missingMetadata.errorDescription
        }
        if candidate.isUserStyle,
           let metadata = UserStyleSupport.parsed(
               from: newContent, compiledBody: nil, compileSource: false
           ),
           let expected = Self.expectedPreprocessor(for: existing),
           UserStylePreprocessorService.normalize(metadata.preprocessor) != expected
        {
            return UserScriptImportError.stylePreprocessorMismatch(
                expected: expected, declared: metadata.preprocessor
            ).errorDescription
        }
        let editedStyle = await Task.detached(priority: .userInitiated) {
            UserStyleSupport.parsed(from: newContent)
        }.value
        if candidate.isUserStyle,
           let style = editedStyle
        {
            if !style.isPreprocessorSupported {
                return UserScriptImportError.unsupportedStylePreprocessor(style.preprocessor).errorDescription
            }
            if !style.isCompiled {
                return UserScriptImportError.styleCompilationFailed(style.compilationError ?? UserScriptImportError.fallbackCompilerError).errorDescription
            }
            candidate.compiledStyleBody = style.compiledArtifact?.body
        }
        candidate.lastUpdated = Date()
        guard let index = indexOfUserScript(withId: scriptId) else { return nil }
        guard writeUserScriptFiles(candidate) else {
            return String(localized: "Couldn't save the edited source.", comment: "Userstyle editor save error")
        }
        userScripts[index] = candidate
        recordScriptMutation(candidate.id)
        await persistUserScriptsNow()
        logger.info("Saved edited content for \(candidate.name)")
        return nil
    }

    /// Persists display metadata for a custom script without changing its source.
    @discardableResult
    public func setUserScriptMetadataOverrides(
        for scriptId: UUID,
        name: String,
        description: String,
        author: String? = nil,
        homepage: String? = nil,
        origin: UserScriptMutationOrigin = .local
    ) async -> Bool {
        guard let index = indexOfUserScript(withId: scriptId),
              !isDefaultUserScript(userScripts[index]) else { return false }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return false }
        userScripts[index].name = trimmedName
        userScripts[index].description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAuthor = author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHomepage = homepage?.trimmingCharacters(in: .whitespacesAndNewlines)
        userScripts[index].metadataAuthorOverride = trimmedAuthor?.isEmpty == false ? trimmedAuthor : nil
        userScripts[index].metadataHomepageOverride = trimmedHomepage?.isEmpty == false ? trimmedHomepage : nil
        userScripts[index].author = userScripts[index].metadataAuthorOverride
        userScripts[index].homepage = userScripts[index].metadataHomepageOverride
        if origin == .local { recordScriptMutation(userScripts[index].id) }
        await persistUserScriptsNow(invalidateExecutionCache: false)
        return true
    }

    public struct AutoUpdateResult: Sendable {
        public let updated: Int
        public let failed: Int
        public let errors: [String]

        public init(updated: Int, failed: Int, errors: [String] = []) {
            self.updated = updated
            self.failed = failed
            self.errors = errors
        }
    }

    /// Resolves the lightweight metadata URL for a userscript.
    /// Priority: @updateURL > .user.js -> .meta.js derivation > nil (skip meta check).
    private func resolveMetaURL(for script: UserScript) -> URL? {
        guard !script.isLocal else { return nil }
        return script.resolvedMetaURL
    }

    /// Resolves the full script download URL.
    /// Priority: @downloadURL > script.url.
    private func resolveDownloadURL(for script: UserScript) -> URL? {
        guard !script.isLocal else { return nil }
        return script.resolvedDownloadURL
    }

    /// Fetches a URL and parses @version from the metadata block.
    /// Returns nil if fetch fails, content is empty, or no version found.
    private func fetchRemoteVersion(from url: URL) async -> String? {
        do {
            let content = try await downloadUserScriptContent(from: url, recordingModifiedFor: [])
            var temp = UserScript(name: "", content: content)
            temp.parseMetadata()
            return temp.version.isEmpty ? nil : temp.version
        } catch {
            return nil
        }
    }

    /// Auto-updates enabled remote userscripts using a two-phase flow:
    /// first check .meta.js for version changes, then download full script only if needed.
    /// Progress of the auto-update pass, reported per script so the apply sheet can
    /// show "3/12" and the script being checked, like the filter update phase.
    public struct AutoUpdateProgress: Sendable, Equatable {
        public let completed: Int
        public let total: Int
        public let currentScriptName: String

        public init(completed: Int, total: Int, currentScriptName: String) {
            self.completed = completed
            self.total = total
            self.currentScriptName = currentScriptName
        }
    }

    /// Scripts whose last successful check is older than the auto-update
    /// interval, or that were never checked. Mirrors the filter freshness
    /// window so an Apply with up-to-date filters does not still walk every
    /// script (#646). `skipFresh: false` checks every candidate.
    static func scriptsRequiringNetworkCheck(
        _ candidates: [UserScript],
        lastChecked: (UUID) -> Date?,
        interval: TimeInterval,
        now: Date = Date()
    ) -> [UserScript] {
        candidates.filter { script in
            guard let checked = lastChecked(script.id) else { return true }
            return now.timeIntervalSince(checked) >= interval
        }
    }

    private func scriptFreshnessInterval() async -> TimeInterval {
        await dataManager.waitUntilLoaded()
        let hours = dataManager.autoUpdateIntervalHours
        let intervalHours = hours.isFinite && hours > 0 ? min(max(hours, 1), 24 * 7) : 6
        return intervalHours * 3600
    }

    /// Evicts downloaded copies at a successful checkpoint, never local imports or the record.
    @discardableResult
    public func removeDisabledRemoteScriptDownloads(disabledScriptIDs: Set<UUID>) async -> Bool {
        // Another process may have enabled a script since this one loaded (#1041).
        _ = await dataManager.refreshFromDiskIfModified(forceRead: true)
        let persistedDisabledIDs = Set(dataManager.getUserScripts().filter { !$0.isEnabled }.map(\.id))
        let eligibleIDs = Set(userScripts.filter {
            !$0.isEnabled && !$0.isLocal && $0.resolvedDownloadURL != nil
                && disabledScriptIDs.contains($0.id) && persistedDisabledIDs.contains($0.id)
        }.map(\.id))
        var clearedIDs = userScriptsPendingPersistence.intersection(eligibleIDs)
        var succeeded = true
        var scripts = userScripts
        var didClear = false
        for index in scripts.indices {
            let script = scripts[index]
            guard eligibleIDs.contains(script.id), hasDownloadedContent(for: script) else { continue }
            guard removeUserScriptFile(script) else {
                succeeded = false
                continue
            }
            recordScriptMutation(script.id)
            scripts[index].compiledStyleBody = nil
            scripts[index].content = ""
            scripts[index].resourceContents = [:]
            scripts[index].version = ""
            scripts[index].lastUpdated = nil
            clearedIDs.insert(script.id)
            didClear = true
        }
        if didClear { userScripts = scripts }
        if !clearedIDs.isEmpty {
            userScriptsPendingPersistence.formUnion(clearedIDs)
            guard await persistUserScriptsNow() else { return false }
            userScriptsPendingPersistence.subtract(clearedIDs)
        }
        return succeeded
    }

    private func autoUpdateCandidates(skipFresh: Bool) async -> [UserScript] {
        await dataManager.waitUntilLoaded()
        let categoryEnabled = dataManager.autoUpdateUserScriptsEnabled
        var candidates = userScripts.filter {
            $0.isEnabled && $0.effectivelyUpdatesAutomatically(categoryEnabled: categoryEnabled)
        }

        if skipFresh {
            let interval = await scriptFreshnessInterval()
            candidates = Self.scriptsRequiringNetworkCheck(
                candidates,
                lastChecked: { id in
                    dataManager.getScriptLastChecked(id.uuidString)
                        .map { Date(timeIntervalSince1970: TimeInterval($0)) }
                },
                interval: interval
            )
        }
        return candidates
    }

    public func autoUpdateCandidateCount(skipFresh: Bool = false) async -> Int {
        await waitUntilReady()
        return await autoUpdateCandidates(skipFresh: skipFresh).count
    }

    public func autoUpdateEnabledUserScripts(
        skipFresh: Bool = false,
        removeDisabledDownloads: Bool = true,
        progressCallback: (@MainActor (AutoUpdateProgress) async -> Void)? = nil
    ) async -> AutoUpdateResult {
        await waitUntilReady()

        let disabledScriptIDs = Set(userScripts.filter { !$0.isEnabled }.map(\.id))
        let candidates = await autoUpdateCandidates(skipFresh: skipFresh)

        var updatedCount = 0
        var failedCount = 0
        var errors: [String] = []
        var didChange = false
        let total = candidates.count
        var completed = 0
        var verifiedTimes: [String: Int64] = [:]
        var updatedScriptIDs = Set<UUID>()
        let now = Int64(Date().timeIntervalSince1970)

        for candidate in candidates {
            await progressCallback?(
                AutoUpdateProgress(completed: completed, total: total, currentScriptName: candidate.name)
            )
            do {
                let updated = try await updateSingleScript(candidate)
                verifiedTimes[candidate.id.uuidString] = now
                if updated {
                    updatedCount += 1
                    didChange = true
                    updatedScriptIDs.insert(candidate.id)
                }
            } catch {
                failedCount += 1
                errors.append(candidate.name + ": " + error.localizedDescription)
                logger.error("❌ Auto-update userscript failed: \(candidate.name) – \(error.localizedDescription)")
            }
            completed += 1
        }

        await progressCallback?(AutoUpdateProgress(completed: total, total: total, currentScriptName: ""))

        if didChange {
            if !(await persistUserScriptsNow()) {
                userScriptsPendingPersistence.formUnion(updatedScriptIDs)
                for id in updatedScriptIDs {
                    verifiedTimes.removeValue(forKey: id.uuidString)
                }
                errors += candidates.filter { updatedScriptIDs.contains($0.id) }.map {
                    $0.name + ": " + CocoaError(.fileWriteUnknown).localizedDescription
                }
                failedCount += updatedCount
                updatedCount = 0
            } else {
                userScriptsPendingPersistence.subtract(updatedScriptIDs)
            }
        }

        await dataManager.setScriptLastChecked(verifiedTimes)

        if updatedCount > 0 {
            logger.info("✅ Auto-updated \(updatedCount) userscripts (\(failedCount) failed)")
        }

        if removeDisabledDownloads && failedCount == 0,
           !(await removeDisabledRemoteScriptDownloads(disabledScriptIDs: disabledScriptIDs)) {
            failedCount += 1
            errors.append(CocoaError(.fileWriteUnknown).localizedDescription)
        }
        return AutoUpdateResult(updated: updatedCount, failed: failedCount, errors: errors)
    }

    /// Two-phase update for a single script.
    /// Phase 1: fetch meta URL, compare @version. If newer, proceed to phase 2.
    /// Phase 2: download full script, process directives, write if content changed.
    /// Falls back to full download + content comparison if meta check is inconclusive.
    private func updateSingleScript(
        _ candidate: UserScript,
        checkRemoteVersion: Bool = true,
        persistChanges: Bool = false,
        recordMutation: Bool = false
    ) async throws -> Bool {
        guard !candidate.isLocal,
              userScripts.contains(where: { $0.id == candidate.id })
        else { return false }
        let mutationRevision = scriptMutationRevision(candidate.id)
        let needsPersistenceRetry = userScriptsPendingPersistence.contains(candidate.id)

        // Phase 1: Try meta check
        let metaURL = checkRemoteVersion && !needsPersistenceRetry ? resolveMetaURL(for: candidate) : nil
        if let metaURL {
            let remoteVersion = await fetchRemoteVersion(from: metaURL)
            if let remoteVersion = remoteVersion, !candidate.version.isEmpty {
                // Both versions available: compare
                if !UserScript.isVersionNewer(remoteVersion, than: candidate.version) {
                    if isOfficialAdGuardExtra(candidate) {
                        await refreshAdGuardExtraHostManifestIfNeeded(for: candidate)
                    }
                    return false // Not newer, skip
                }
                // Newer version found, proceed to full download
            }
            // If remoteVersion is nil or local version is empty, fall through to full download
        }

        // Phase 2: Full download + content comparison
        guard let downloadURL = resolveDownloadURL(for: candidate) else { return false }

        return try await UserScriptUpdateOperation.run(
            downloadURL: downloadURL,
            fetch: { url in
                try await self.downloadUserScriptContent(
                    from: url,
                    recordingModifiedFor: [url, candidate.url].compactMap { $0 }
                )
            },
            isCurrent: {
                mutationRevision == self.scriptMutationRevision(candidate.id)
                    && self.userScripts.contains(where: { $0.id == candidate.id })
            },
            prepare: { rawContent in
                guard let current = self.userScripts.first(where: { $0.id == candidate.id }) else {
                    throw CancellationError()
                }
                return try await self.preparedDownloadedUserScript(rawContent, replacing: current)
            },
            commit: { parsed, processedContent, resourceContents in
                guard let index = self.userScripts.firstIndex(where: { $0.id == candidate.id }) else {
                    return false
                }

                // Unchanged source is not an update, even when one was requested:
                // a CDN can still serve the old file after .meta.js shows the bump.
                if self.userScripts[index].content == processedContent,
                   self.userScripts[index].resourceContents == resourceContents {
                    if self.isOfficialAdGuardExtra(self.userScripts[index]) {
                        await self.refreshAdGuardExtraHostManifestIfNeeded(for: self.userScripts[index])
                    }
                    if needsPersistenceRetry {
                        return try await self.persistDownloadedUserScript(candidate.id)
                    }
                    return false
                }

                let updated = self.updatedUserScript(
                    self.userScripts[index],
                    from: parsed,
                    content: processedContent,
                    resources: resourceContents
                )
                guard self.writeUserScriptFiles(updated) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                self.userScripts[index] = updated
                if recordMutation {
                    self.recordScriptMutation(candidate.id)
                }
                if self.isOfficialAdGuardExtra(updated) {
                    await self.refreshAdGuardExtraHostManifestIfNeeded(for: updated)
                }
                if persistChanges {
                    return try await self.persistDownloadedUserScript(candidate.id)
                }
                return true
            }
        )
    }

    public func getEnabledUserScriptsForURL(_ url: String) -> [UserScript] {
        guard !BlockingPauseStore.isPaused(.userScripts) else { return [] }
        guard let target = UserScript.MatchTarget(url: url) else { return [] }
        let host = target.parsedURL.host
        guard !areUserScriptsDisabled(onHost: host) else { return [] }

        #if DEBUG
        let enabledScripts = userScripts.filter { $0.isEnabled }
        let matchingScripts = enabledScripts.filter { $0.matches(target: target) }
        let runnableScripts = matchingScripts.filter {
            !isUserScript($0, disabledOnHost: host)
                && !isSuppressedOrOutsideScopedHosts($0, host: host)
        }
        logger.debug(
            "🎯 Userscript match summary for URL \(url, privacy: .public): enabled=\(enabledScripts.count), matched=\(matchingScripts.count), runnable=\(runnableScripts.count)"
        )
        return runnableScripts
        #else
        return userScripts.filter {
            $0.isEnabled
                && !isUserScript($0, disabledOnHost: host)
                && $0.matches(target: target)
                && !isSuppressedOrOutsideScopedHosts($0, host: host)
        }
        #endif
    }

    public func pageUserScripts(for url: String) -> [(script: UserScript, disabledForSite: Bool)] {
        guard !BlockingPauseStore.isPaused(.userScripts) else { return [] }
        guard let target = UserScript.MatchTarget(url: url) else { return [] }
        let host = target.parsedURL.host
        return userScripts
            .filter { $0.isEnabled && $0.matches(target: target) }
            .filter { !isSuppressedOrOutsideScopedHosts($0, host: host) }
            .map { script in
                (script: script, disabledForSite: isUserScript(script, disabledOnHost: host))
            }
    }

    private func isOfficialAdGuardExtra(_ script: UserScript) -> Bool {
        !script.isLocal && script.url?.absoluteString == BuiltInUserScripts.adGuardExtraURL
    }

    private func isStandaloneTinyShield(_ script: UserScript) -> Bool {
        guard !script.isLocal else { return false }
        if script.url?.absoluteString == BuiltInUserScripts.tinyShieldURL {
            return true
        }
        return script.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "tinyshield"
    }

    private var isStandaloneTinyShieldEnabled: Bool {
        userScripts.contains { isStandaloneTinyShield($0) && $0.isEnabled && $0.isDownloaded }
    }

    private func activeAdGuardExtraManifest(for script: UserScript) -> AdGuardExtraHostManifest? {
        guard isOfficialAdGuardExtra(script), !script.version.isEmpty else { return nil }
        guard let manifest = AdGuardExtraHostManifest.loadCached(directories: Self.scriptsDirectoryURLs()),
              manifest.matchesVersion(script.version)
        else { return nil }
        return manifest
    }

    private func currentAdGuardExtraManifestRevisionToken() -> String? {
        guard let adGuardExtra = userScripts.first(where: { isOfficialAdGuardExtra($0) && $0.isEnabled }),
              let manifest = activeAdGuardExtraManifest(for: adGuardExtra)
        else { return nil }
        return manifest.revisionToken
    }

    private func isSuppressedOrOutsideScopedHosts(_ script: UserScript, host: String) -> Bool {
        if isTwitchAdGuardExtraSuppressed(script, host: host) {
            return true
        }

        if isOfficialAdGuardExtra(script),
           let manifest = activeAdGuardExtraManifest(for: script) {
            return !manifest.allowsAdGuardExtra(
                onHost: host,
                standaloneTinyShieldActive: isStandaloneTinyShieldEnabled
            )
        }

        if isStandaloneTinyShield(script),
           let adGuardExtra = userScripts.first(where: { isOfficialAdGuardExtra($0) && $0.isEnabled && $0.isDownloaded }),
           let manifest = activeAdGuardExtraManifest(for: adGuardExtra),
           manifest.matchesExtraHost(host),
           !isUserScript(adGuardExtra, disabledOnHost: host),
           !isTwitchAdGuardExtraSuppressed(adGuardExtra, host: host),
           manifest.shouldSuppressStandaloneTinyShield(onHost: host, adGuardExtraRunningOnHost: true) {
            return true
        }

        return false
    }

    private func isTwitchAdGuardExtraSuppressed(_ script: UserScript, host: String) -> Bool {
        let normalizedHost = host.lowercased()
        let isTwitchHost = normalizedHost == "twitch.tv" || normalizedHost.hasSuffix(".twitch.tv")
        guard isTwitchHost else { return false }
        let name = script.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isAdGuardExtra = name == "adguard extra"
        guard isAdGuardExtra else { return false }
        return userScripts.contains { candidate in
            candidate.isEnabled
                && candidate.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    == "twitchadsolutions (vaft)"
        }
    }

    /// Fetches and caches the version-pinned host manifest for AdGuard Extra so wBlock
    /// can skip injecting the 900+ KB script on non-matching hosts (#1139).
    /// Best-effort: failures leave existing behavior (`*://*/*` fallback) intact.
    @discardableResult
    public func refreshAdGuardExtraHostManifestIfNeeded(
        for explicitScript: UserScript? = nil,
        force: Bool = false
    ) async -> Bool {
        let targetScript = explicitScript
            ?? userScripts.first(where: { isOfficialAdGuardExtra($0) && $0.isEnabled && $0.isDownloaded })
        guard let script = targetScript,
              isOfficialAdGuardExtra(script),
              !script.version.isEmpty
        else { return false }

        let directories = Self.scriptsDirectoryURLs()
        if !force,
           let cached = AdGuardExtraHostManifest.loadCached(directories: directories),
           cached.matchesVersion(script.version) {
            return false
        }

        let manifestURL: URL
        #if DEBUG
        manifestURL = Self.adGuardExtraHostManifestURLOverrideForTesting ?? AdGuardExtraHostManifest.defaultRemoteURL
        #else
        manifestURL = AdGuardExtraHostManifest.defaultRemoteURL
        #endif

        do {
            var request = URLRequest(url: manifestURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await urlSession.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                return false
            }
            guard let manifest = AdGuardExtraHostManifest.decode(data: data) else {
                logger.warning("⚠️ Ignored invalid AdGuard Extra host manifest payload")
                return false
            }
            if let cached = AdGuardExtraHostManifest.loadCached(directories: directories),
               cached.version == manifest.version,
               cached.scriptSha256 == manifest.scriptSha256 {
                return false
            }
            guard AdGuardExtraHostManifest.saveCached(data: data, directories: directories) else {
                return false
            }
            cachedPayloadRevision = nil
            cachedPayloadManifestToken = nil
            Self.invalidateDocumentStartExecutionCache()
            logger.info(
                "✅ Cached AdGuard Extra host manifest v\(manifest.version) (\(manifest.hostCount) hosts, \(manifest.tinyShieldDomainCount) tinyShield domains)"
            )
            return true
        } catch {
            logger.warning("⚠️ Failed to refresh AdGuard Extra host manifest: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    public func setUserScript(
        withId scriptID: UUID,
        disabledOnHost host: String,
        disabled: Bool,
        includingParents: Bool = false
    ) async -> Bool {
        guard indexOfUserScript(withId: scriptID) != nil else { return false }
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else { return false }

        if !disabled {
            var access = dataManager.userScriptSiteAccess(forScriptID: scriptID.uuidString)
            if access.onlySelectedSites && !access.allows(host: normalizedHost) {
                access.hosts.append(normalizedHost)
                guard await setUserScriptSiteAccess(access, for: scriptID) else { return false }
            }
        }
        var disabledHosts = dataManager.getUserScriptDisabledHosts(forScriptID: scriptID.uuidString)
        if disabled {
            disabledHosts.removeAll { $0 == normalizedHost }
            disabledHosts.append(normalizedHost)
        } else if includingParents {
            disabledHosts.removeAll { HostMatcher.matches(host: normalizedHost, domain: $0) }
        } else {
            disabledHosts.removeAll { $0 == normalizedHost }
        }
        return await dataManager.setUserScriptDisabledHosts(disabledHosts.sorted(), forScriptID: scriptID.uuidString)
    }

    /// Per-script host settings and the site-wide userscripts switch (#835)
    /// both stop a script; every execution gate goes through here.
    public func isUserScript(_ userScript: UserScript, disabledOnHost host: String) -> Bool {
        if dataManager.areUserScriptsDisabled(onHost: host) { return true }
        let disabledHosts = dataManager.getUserScriptDisabledHosts(forScriptID: userScript.id.uuidString)
        return !dataManager.userScriptSiteAccess(forScriptID: userScript.id.uuidString)
            .allows(host: host, excludedHosts: disabledHosts)
    }

    func disabledHosts(forScriptID id: UUID) -> [String] {
        dataManager.getUserScriptDisabledHosts(forScriptID: id.uuidString)
    }

    func siteAccess(forScriptID id: UUID) -> UserScriptSiteAccess {
        dataManager.userScriptSiteAccess(forScriptID: id.uuidString)
    }

    func areUserScriptsDisabled(onHost host: String) -> Bool {
        dataManager.areUserScriptsDisabled(onHost: host)
    }

    func isAutoUpdateEnabledFromDisk() async -> Bool {
        await dataManager.waitUntilLoaded()
        _ = await dataManager.refreshFromDiskIfModified()
        return dataManager.hasEffectiveUserScriptAutoUpdate
    }

    @discardableResult
    public func setUserScriptSiteAccess(_ access: UserScriptSiteAccess, for scriptID: UUID) async -> Bool {
        guard indexOfUserScript(withId: scriptID) != nil else { return false }
        let saved = await dataManager.setUserScriptSiteAccess(access, forScriptID: scriptID.uuidString)
        if saved { recordScriptMutation(scriptID) }
        return saved
    }

    /// Confirms removal of pending duplicate userscripts
    public func confirmDuplicateRemoval() {
        let requested = pendingDuplicatesToRemove
        pendingDuplicatesToRemove = []
        showingDuplicatesAlert = false

        Task { @MainActor in
            guard let count = await removeDuplicateUserScripts(requested) else { return }
            statusDescription = "Removed \(count) duplicate userscript\(count == 1 ? "" : "s")"
            logger.info("✅ Removed \(count) duplicate userscripts")
        }
    }

    /// Cancels removal of pending duplicate userscripts
    public func cancelDuplicateRemoval() {
        logger.info("❌ User cancelled removal of duplicate userscripts")
        pendingDuplicatesToRemove = []
        showingDuplicatesAlert = false
        statusDescription = "Duplicate removal cancelled"
    }

    /// Called when userscript initial setup finishes (onboarding completed or a backup
    /// restored). The script set is now settled, so run the duplicate check.
    public func markInitialSetupComplete() {
        logger.info("✅ Initial setup complete; checking for duplicate userscripts")
        checkForDuplicatesAndAskForConfirmation()
    }

    public func simulateFreshInstall() async {
        logger.info("🧪 Simulating fresh install for testing")

        isReady = false
        metadataPrefetchTask?.cancel()
        metadataPrefetchTask = nil

        // Clear all existing userscripts to simulate fresh install
        userScripts.removeAll()

        // Re-run setup as if it's the first time, and do not let onboarding continue
        // until default script placeholders have been recreated.
        await setup()
        isReady = true
        startDeferredStartupMaintenance()

        logger.info("🧪 Fresh install simulation complete")
    }

}
