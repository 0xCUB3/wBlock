//
//  WebExtensionRequestHandler.swift
//  safari-blocker
//
//  Created by Andrey Meshkov on 11/04/2025.
//

import Foundation
import Network
internal import WBEngine
#if os(macOS)
import AppKit
#endif
import SafariServices
import os.log

/// WebExtensionRequestHandler processes requests from Safari Web Extensions and provides
/// content blocking configuration for web pages.
///
/// This handler receives requests from the extension's background page, looks up the
/// appropriate blocking rules for the requested URL, and returns the configuration
/// back to the extension.
/// Collects a GM_xmlhttpRequest body from data-task chunks. The old per-byte
/// async iteration suspended once per byte; a 25 MB reply meant 25 million awaits.
/// Redirects still go through GMRedirectPolicyDelegate.
private final class GMBoundedResponseLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: LocalizedError {
        case tooLarge
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "GM_xmlhttpRequest response is too large"
            case .invalidResponse: return "Invalid HTTP response"
            }
        }
    }

    private let redirects: GMRedirectPolicyDelegate
    private let maximumBytes: Int
    private var continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var overflowed = false

    private init(redirects: GMRedirectPolicyDelegate, maximumBytes: Int) {
        self.redirects = redirects
        self.maximumBytes = maximumBytes
    }

    static func load(
        _ request: URLRequest,
        configuration: URLSessionConfiguration,
        redirects: GMRedirectPolicyDelegate,
        maximumBytes: Int
    ) async throws -> (HTTPURLResponse, Data) {
        let loader = GMBoundedResponseLoader(redirects: redirects, maximumBytes: maximumBytes)
        let session = URLSession(configuration: configuration, delegate: loader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                loader.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response as? HTTPURLResponse
        // A declared length over the limit is refused before any body arrives.
        overflowed = (self.response?.expectedContentLength ?? 0) > Int64(maximumBytes)
        completionHandler(overflowed ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !overflowed else { return }
        body.append(data)
        if body.count > maximumBytes {
            overflowed = true
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirects.urlSession(session, task: task, willPerformHTTPRedirection: response,
                             newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Result<(HTTPURLResponse, Data), Error>
        if overflowed {
            result = .failure(Failure.tooLarge)
        } else if let error {
            result = .failure(error)
        } else if let response {
            result = .success((response, body))
        } else {
            result = .failure(Failure.invalidResponse)
        }
        continuation?.resume(with: result)
        continuation = nil
    }
}

public enum WebExtensionRequestHandler {
    private static let sharedWebExtensionLogFilename = "web_extension.log"
    private static let userScriptPayloadDataCache = UserScriptPayloadDataCache()
    @MainActor private static let userScriptPreparedPayloadCache = UserScriptPreparedPayloadCache()
    @MainActor private static var cachedNamespacesRevision: UInt64?
    @MainActor private static var cachedNamespaces: [UUID: String] = [:]
    #if DEBUG
    @MainActor static var userScriptManagerOverrideForTesting: UserScriptManager?
    @MainActor static var dataManagerOverrideForTesting: ProtobufDataManager?
    #endif

    @MainActor
    private static var activeUserScriptManager: UserScriptManager {
        #if DEBUG
        if let override = userScriptManagerOverrideForTesting {
            return override
        }
        #endif
        return UserScriptManager.shared
    }
    private static let maximumGMXHRResponseBytes = 25 * 1024 * 1024
    private static let maximumGMXHRRequestBodyBytes = 25 * 1024 * 1024
    private static let maximumGMXHRHeaders = 128

    // Reuse one stateless session. Native fallback must not inherit the app
    // cookie jar or credential storage; it cannot access Safari's cookie store.
    private static let gmDefaultConfiguration: URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 300
        return configuration
    }()

    private static func emptyRulesPayload(disabled: Bool, paused: Bool) -> [String: Any] {
        [
            "css": [],
            "procedural": [],
            "scriptlets": [],
            "userScripts": [],
            "engineTimestamp": 0,
            "disabled": disabled,
            "paused": paused
        ]
    }

    @MainActor
    private static func currentDisabledSites() async -> [String] {
        let manager = await freshDataManager()
        return manager.disabledSites
    }

    /// Normalized union used exclusively for content filtering and RemoveParam.
    @MainActor
    private static func filterDisabledSites(from manager: ProtobufDataManager) -> [String] {
        DisabledSitesNormalizer.effectiveFilterDisabledDomains(
            master: manager.disabledSites,
            filterOnly: manager.filterDisabledSites
        )
    }

    @MainActor
    private static func currentFilterDisabledSites() async -> [String] {
        filterDisabledSites(from: await freshDataManager())
    }

    /// Processes an extension request and provides content blocking configuration.
    ///
    /// This method extracts the URL from the request, looks up the appropriate blocking
    /// rules using WebExtension, and returns the configuration back to the extension.
    ///
    /// - Parameters:
    ///   - context: The extension context containing the request from the extension.
    /// Answers a native message from outside Safari, such as the share sheet
    /// Zapper's web view (#1074), through the same handlers Safari uses.
    public static func respond(to message: [String: Any], reply: @escaping (Any?) -> Void) {
        beginRequest(with: ReplyContext(message: message, reply: reply))
    }

    private final class ReplyContext: NSExtensionContext {
        private let item = NSExtensionItem()
        private let reply: (Any?) -> Void

        init(message: [String: Any], reply: @escaping (Any?) -> Void) {
            item.userInfo = [SFExtensionMessageKey: message]
            self.reply = reply
            super.init()
        }

        override var inputItems: [Any] { [item] }

        override func completeRequest(returningItems items: [Any]?, completionHandler: ((Bool) -> Void)? = nil) {
            reply((items?.first as? NSExtensionItem)?.userInfo?[SFExtensionMessageKey])
            completionHandler?(true)
        }
    }

    public static func beginRequest(with context: NSExtensionContext) {
        let request = context.inputItems.first as? NSExtensionItem

        var message = getMessage(from: request)

        if message == nil {
            context.completeRequest(returningItems: [])

            return
        }

        let nativeStart = Int64(Date().timeIntervalSince1970 * 1000)
        
        // Check if this is a userscript-related request
        if let action = message?["action"] as? String {
            switch action {
            case "getYouTubeNetwork":
                let host = message?["host"] as? String ?? ""
                Task { @MainActor in
                    let manager = await freshDataManager()
                    guard !host.isEmpty, !BlockingPauseStore.isPaused(),
                          !manager.areAllSiteComponentsDisabled(onHost: host) else {
                        reply(context, [:])
                        return
                    }
                    // Personal Hotspot can be Wi-Fi and expensive at the same time.
                    let monitor = NWPathMonitor()
                    let paths = AsyncStream<NWPath> { continuation in
                        monitor.pathUpdateHandler = { path in continuation.yield(path) }
                    }
                    monitor.start(queue: .global(qos: .utility))
                    defer { monitor.cancel() }
                    for await path in paths {
                        guard path.status == .satisfied else { break }
                        reply(context, ["expensive": path.isExpensive || path.usesInterfaceType(.cellular)])
                        return
                    }
                    reply(context, [:])
                }
                return
            case "getUserScripts":
                handleGetUserScriptsRequest(message: message!, context: context)
                return
            case "getUserScriptContentChunk":
                handleUserScriptChunkRequest(message: message!, context: context, kind: .content)
                return
            case "getPageUserScripts":
                handleGetPageUserScriptsRequest(message: message!, context: context)
                return
            case "getUserScriptResourceChunk":
                handleUserScriptChunkRequest(message: message!, context: context, kind: .resource)
                return
            case "getUserScriptRequestPolicy":
                handleUserScriptRequestPolicy(message: message!, context: context)
                return
            case "validateUserScriptExecutions":
                handleValidateUserScriptExecution(message: message!, context: context)
                return
            case "setUserScriptStorageValue":
                handleSetUserScriptStorageValue(message: message!, context: context)
                return
            case "deleteUserScriptStorageValue":
                handleDeleteUserScriptStorageValue(message: message!, context: context)
                return
            case "setUserScriptsSiteDisabled":
                handleSetUserScriptsSiteDisabled(message: message!, context: context)
                return
            case "setUserScriptSiteDisabledState":
                handleSetUserScriptSiteDisabledState(message: message!, context: context)
                return
            case "gmXmlhttpRequestNative", "gmXmlhttpRequest":
                handleNativeGMXmlhttpRequest(message: message!, context: context)
                return
            case "getBlockingPausedState":
                handleGetBlockingPausedState(context: context)
                return
            case "getPopupState":
                handleGetPopupState(message: message!, context: context)
                return
            case "resumeBlocking":
                handleResumeBlocking(context: context)
                return
            case "openApp":
                handleOpenApp(message: message!, context: context)
                return
            case "getSiteFilterLists":
                handleGetSiteFilterLists(message: message!, context: context)
                return
            case "setSiteFilterListState":
                handleSetSiteFilterListState(message: message!, context: context)
                return
            case "getResumeRequestStatus":
                handleGetResumeRequestStatus(context: context)
                return
            case "getBlockingState":
                handleGetBlockingState(message: message!, context: context)
                return
            case "getSiteDisabledState":
                handleGetSiteDisabledState(message: message!, context: context)
                return
            case "getSiteFilterDisabledState":
                handleGetSiteFilterDisabledState(message: message!, context: context)
                return
            case "setAllSiteComponentsDisabled":
                handleSetSiteDisabledState(message: message!, context: context, mode: .allComponents)
                return
            case "setSiteFilterDisabledState":
                handleSetSiteDisabledState(message: message!, context: context, mode: .filterOnly)
                return
            case "setSiteDisabledState":
                handleSetSiteDisabledState(message: message!, context: context, mode: .master)
                return
            case "getSiteCosmeticFilteringState":
                handleGetSiteCosmeticFilteringState(message: message!, context: context)
                return
            case "setSiteCosmeticFilteringState":
                handleSetSiteCosmeticFilteringState(message: message!, context: context)
                return
            case "getCleanPageURL":
                Task { @MainActor in
                    let original = message?["url"] as? String ?? ""
                    let disabled = await currentFilterDisabledSites()
                    let host = URL(string: original)?.host ?? ""
                    var clean = original
                    if !BlockingPauseStore.isPaused(.filters), !HostMatcher.isHostDisabled(host: host, disabledSites: disabled),
                       let container = GroupIdentifier.shared.sharedContainerURL {
                        // A cold call reads and decodes the page rules; keep it
                        // off the main actor, as the engine lookup is.
                        clean = await Task.detached(priority: .userInitiated) {
                            RemoveParamDNRRuleGenerator.cleanSavedPageURL(original, containerURL: container)
                        }.value
                    }
                    reply(context, ["ok": true, "cleanUrl": clean])
                }
                return
            case "getRemoveParamDNRRules":
                handleGetRemoveParamDNRRules(message: message!, context: context)
                return
            case "getDisabledSitesDNRRules":
                handleGetDisabledSitesDNRRules(message: message!, context: context)
                return
            case "getBlockedCountDNRRules":
                handleGetBlockedCountDNRRules(message: message!, context: context)
                return
            case "reportRedirectDNRStatus":
                handleReportRedirectDNRStatus(message: message!, context: context)
                return
            case "syncZapperRules":
                handleSyncZapperRules(message: message!, context: context)
                return
            case "getZapperRules":
                handleGetZapperRules(message: message!, context: context)
                return
            case "setSiteZapperDisabled":
                handleSetSiteZapperDisabled(message: message!, context: context)
                return
            case "getNoAutoplayState":
                handleGetNoAutoplayState(message: message!, context: context)
                return
            case "getGlobalPrivacyControlState":
                handleGetGlobalPrivacyControlState(context: context)
                return
            case "getDynamicScriptsState":
                handleGetDynamicScriptsState(context: context)
                return
            case "getExtensionStartupState":
                handleGetExtensionStartupState(message: message!, context: context)
                return

            case "setNoAutoplayEnabled":
                handleSetNoAutoplayEnabled(message: message!, context: context)
                return
            case "setNoAutoplaySiteAllowed":
                handleSetNoAutoplaySiteAllowed(message: message!, context: context)
                return
            case "startFilterUpdate":
                handleStartFilterUpdate(context: context)
                return
            case "getFilterUpdateStatus":
                handleGetFilterUpdateStatus(context: context)
                return
            case "maybeUpdateUserScripts":
                handleMaybeUpdateUserScripts(context: context)
                return
            case "maybeStageFilterUpdates":
                handleMaybeStageFilterUpdates(context: context)
                return
            case "logExtensionDiagnostic":
                handleLogExtensionDiagnostic(message: message!, context: context)
                return
            default:
                break
            }
        }

        let payload = message?["payload"] as? [String: Any] ?? [:]
        if let urlString = payload["url"] as? String {
            if let url = URL(string: urlString) {
                // Respect the filter pause and per-site disable immediately for advanced rules.
                Task { @MainActor in
                    let paused = BlockingPauseStore.isPaused(.filters)
                    var refreshedManager: ProtobufDataManager?
                    if paused {
                        message?["payload"] = emptyRulesPayload(disabled: false, paused: true)
                    } else {
                        // A cold engine load reads a file; keep it off the main
                        // actor so state and userscript requests are not stuck
                        // behind it, and overlap it with loading the site state.
                        // Cosmetic rules follow the frame URL, as in uBO; the
                        // top URL only selects `name>>` scriptlets.
                        let topURL = (payload["topUrl"] as? String).flatMap(URL.init(string:))
                        let lookupTask = Task.detached(priority: .userInitiated) {
                            lookupEnginePayload(url: url, topURL: topURL)
                        }
                        // Advanced rules are a filtering component, so a filter-only
                        // exception must silence them too (issue #652). Like the
                        // native if-domain rule and uBO's per-site switch, it
                        // covers the site's frames too.
                        let manager = await freshDataManager()
                        refreshedManager = manager
                        let disabledSites = filterDisabledSites(from: manager)
                        let site = topURL ?? url
                        let disabled = HostMatcher.isHostDisabled(host: site.host ?? "", disabledSites: disabledSites)
                        if disabled {
                            message?["payload"] = emptyRulesPayload(disabled: true, paused: false)
                        } else {
                            let lookup = await lookupTask.value
                            if let errorMessage = lookup.error {
                                os_log(.error, "%@", errorMessage)
                                message?["payload"] = nil
                                message?["state"] = "error"
                                message?["error"] = errorMessage
                            } else if var payload = lookup.payload {
                                // Honor per-site cosmetic filtering immediately without stripping scriptlets.
                                let cosmeticFiltering = CosmeticFilteringPreference.isEnabled(onHost: site.host ?? "")
                                if !cosmeticFiltering {
                                    payload["css"] = []
                                    payload["styles"] = []
                                    payload["procedural"] = []
                                }
                                payload["cosmeticFiltering"] = cosmeticFiltering
                                message?["payload"] = payload
                            } else {
                                message?["payload"] = nil
                            }
                        }
                    }

                    if message?["includeUserScripts"] as? Bool == true, let request = message {
                        let manager: ProtobufDataManager
                        if let refreshedManager {
                            manager = refreshedManager
                        } else {
                            manager = await freshDataManager()
                        }
                        message?["zapper"] = zapperRulesPayload(hostname: url.host ?? "", manager: manager)
                        let scripts = await getUserScripts(message: request, refreshedDataManager: manager)
                        message?["userScripts"] = scripts["userScripts"] ?? []
                        message?["userScriptsError"] = scripts["error"] ?? nil
                    }

                    if var trace = message?["trace"] as? [String: Int64] {
                        trace["nativeStart"] = nativeStart
                        trace["nativeEnd"] = Int64(Date().timeIntervalSince1970 * 1000)
                        message?["trace"] = trace
                    }

                    // Enable verbose logging in the content script only in debug builds
                    #if DEBUG
                    message?["verbose"] = true
                    #else
                    message?["verbose"] = false
                    #endif

                    if let safeMessage = message {
                        reply(context, safeMessage)
                    } else {
                        context.completeRequest(returningItems: [], completionHandler: nil)
                    }
                }
                return
            }
        }

        if var trace = message?["trace"] as? [String: Int64] {
            trace["nativeStart"] = nativeStart
            trace["nativeEnd"] = Int64(Date().timeIntervalSince1970 * 1000)
            message?["trace"] = trace  // Reassign the modified dictionary back
        }

        // Enable verbose logging in the content script only in debug builds
        #if DEBUG
        message?["verbose"] = true
        #else
        message?["verbose"] = false
        #endif

        if let safeMessage = message {
            reply(context, safeMessage)
        } else {
            context.completeRequest(returningItems: [], completionHandler: nil)
        }
    }

    // The engine is replaced by atomic rename, so reading it takes no app group
    // flock and needs no suspension shield.
    private static func lookupEnginePayload(url: URL, topURL: URL?) -> (payload: [String: Any]?, error: String?) {
        do {
            guard var payload = try FilterEngineStore.lookup(url: url, topURL: topURL, groupIdentifier: GroupIdentifier.shared.value) else {
                // Before the first 4.0 app launch (or right after reset), no .wbe
                // snapshot exists yet. Return an inert payload instead of an error
                // so content scripts do not retry 4x per frame or drop iframe userscripts.
                var unavailable = emptyRulesPayload(disabled: false, paused: false)
                unavailable["engineUnavailable"] = true
                return (unavailable, nil)
            }
            payload["disabled"] = false
            payload["paused"] = false
            return (payload, nil)
        } catch {
            return (nil, "Filter engine lookup failed: \(error.localizedDescription)")
        }
    }

    /// Creates an NSExtensionItem response with the provided JSON payload.
    ///
    /// - Parameters:
    ///   - json: The JSON payload to include in the response.
    /// - Returns: An NSExtensionItem containing the response message.
    private static func createResponse(with json: [String: Any?]) -> NSExtensionItem {
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: json]
        return response
    }

    private static func reply(_ context: NSExtensionContext, _ json: [String: Any?]) {
        context.completeRequest(returningItems: [createResponse(with: json)])
    }

    @MainActor
    private static func freshDataManager() async -> ProtobufDataManager {
        #if DEBUG
        let manager = dataManagerOverrideForTesting ?? ProtobufDataManager.shared
        #else
        let manager = ProtobufDataManager.shared
        #endif
        await manager.waitUntilLoaded()
        _ = await manager.refreshFromDiskIfModified()
        return manager
    }

    /// Extracts the message from an extension request.
    ///
    /// This method handles different Safari versions by using the appropriate
    /// keys for accessing the message and profile information.
    ///
    /// - Parameters:
    ///   - request: The NSExtensionItem containing the request from the extension.
    /// - Returns: The message dictionary or nil if no valid message was found.
    private static func getMessage(from request: NSExtensionItem?) -> [String: Any?]? {
        if request == nil {
            return nil
        }

        let profile: UUID?
        if #available(iOS 17.0, macOS 14.0, *) {
            profile = request?.userInfo?[SFExtensionProfileKey] as? UUID
        } else {
            profile = request?.userInfo?["profile"] as? UUID
        }

        let message = request?.userInfo?[SFExtensionMessageKey]
        let dict = message as? [String: Any?]

        #if DEBUG
        os_log(
            .info,
            "Received message from browser.runtime.sendNativeMessage: %@ (profile: %@)",
            String(describing: message),
            profile?.uuidString ?? "none"
        )
        #else
        let action = (dict?["action"] as? String) ?? "rules"
        os_log(
            .info,
            "Received message from browser.runtime.sendNativeMessage: action=%{public}@ (profile: %@)",
            action,
            profile?.uuidString ?? "none"
        )
        #endif

        return dict
    }

    private enum UserScriptChunkKind {
        case content
        case resource
    }

    private static func handleGetSiteDisabledState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if host.isEmpty {
            reply(context, ["disabled": false])
            return
        }

        Task { @MainActor in
            let disabledSites = await currentDisabledSites()
            let disabled = HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)
            reply(context, ["disabled": disabled])
        }
    }

    /// Content Filtering switch in the popup (#835). It only touches the
    /// filter-only list, so userscripts and the zapper keep running; the
    /// master whitelist stays reachable from Site Settings for whole-site opt out.
    @MainActor
    private static func siteFilterDisabledStatePayload(for host: String, manager: ProtobufDataManager) -> [String: Any] {
        guard !host.isEmpty else {
            return ["disabled": false, "whitelisted": false]
        }
        let master = manager.disabledSites
        let filterOnly = DisabledSitesNormalizer.effectiveFilterDisabledDomains(
            master: master,
            filterOnly: manager.filterDisabledSites
        )
        return [
            "disabled": HostMatcher.isHostDisabled(host: host, disabledSites: filterOnly),
            "whitelisted": HostMatcher.isHostDisabled(host: host, disabledSites: master),
            "allDisabled": manager.areAllSiteComponentsDisabled(onHost: host)
        ]
    }

    private static func handleGetSiteFilterDisabledState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !host.isEmpty else {
            reply(context, ["disabled": false, "whitelisted": false])
            return
        }
        Task { @MainActor in
            let manager = await freshDataManager()
            reply(context, siteFilterDisabledStatePayload(for: host, manager: manager))
        }
    }

    private static var currentPlatform: Platform {
        #if os(macOS)
        return .macOS
        #else
        return .iOS
        #endif
    }

    private enum SiteDisableMode {
        case master
        case filterOnly
        case allComponents
    }

    @MainActor
    private static func reloadAfterSiteDisabledChange(
        disabled: Bool,
        includeOK: Bool,
        manager: ProtobufDataManager
    ) async -> [String: Any?] {
        let effectiveDisabledSites = filterDisabledSites(from: manager)
        let groupID = GroupIdentifier.shared.value
        // Write only the disabled-site DNR slice concurrently with the content blocker
        // reload so popup cache-clear and tab reload see the updated file without
        // regenerating base rules; migrate pre-schema-15 base files once if needed.
        let dnrTask = Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                let result = try RemoveParamDNRRuleGenerator.saveDisabledSiteRules(
                    effectiveDisabledSites,
                    groupIdentifier: groupID
                )
                return result.needsBaseMigration
            } catch {
                os_log(.error, "Failed to save disabled-site DNR rules: %@", error.localizedDescription)
                return false
            }
        }
        let platform = currentPlatform
        let applyStart = Date()
        let summary = await Task.detached(priority: .userInitiated) {
            await applyDisabledSitesFastPath(disabledSites: effectiveDisabledSites, platform: platform)
        }.value
        let needsBaseMigration = await dnrTask.value
        if needsBaseMigration {
            let selectedFilters = manager.getFilterLists().filter { $0.isSelected }
            let blockedCount = manager.isBlockedRequestCountEnabled
            await Task.detached(priority: .userInitiated) {
                do {
                    _ = try RemoveParamDNRRuleGenerator.saveRules(
                        for: selectedFilters,
                        disabledSites: effectiveDisabledSites,
                        blockedCount: blockedCount,
                        groupIdentifier: groupID
                    )
                } catch {
                    os_log(.error, "Failed to migrate base DNR rules for site change: %@", error.localizedDescription)
                }
            }.value
        }
        if summary.requiresFullApply || summary.failedTargets > 0 {
            UpgradeStateStore.markUnappliedFilterChanges()
        }
        var payload: [String: Any?] = [
            "disabled": disabled, "changed": true,
            "reloadDurationMs": Int(Date().timeIntervalSince(applyStart) * 1000),
            "reloadedTargets": summary.reloadedTargets, "skippedTargets": summary.skippedTargets,
            "failedTargets": summary.failedTargets, "requiresFullApply": summary.requiresFullApply
        ]
        if includeOK { payload["ok"] = true }
        return payload
    }

    private static func unchangedSiteDisabledPayload(disabled: Bool) -> [String: Any?] {
        ["disabled": disabled, "changed": false, "reloadDurationMs": 0,
         "reloadedTargets": 0, "skippedTargets": 0, "failedTargets": 0, "requiresFullApply": false]
    }

    private static func handleSetSiteDisabledState(
        message: [String: Any?],
        context: NSExtensionContext,
        mode: SiteDisableMode
    ) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let disabled = message["disabled"] as? Bool ?? false
        let normalizedHost: String
        switch mode {
        case .master:
            guard !host.isEmpty else {
                reply(context, ["disabled": false, "error": "Missing host"])
                return
            }
            normalizedHost = host.lowercased()
        case .filterOnly, .allComponents:
            guard let domain = DisabledSitesNormalizer.normalizedDomain(host) else {
                reply(context, ["disabled": false, "error": "Invalid host"])
                return
            }
            normalizedHost = domain
        }

        Task { @MainActor in
            let manager = await freshDataManager()
            if mode == .allComponents && (BlockingPauseStore.isPaused()
                || HostMatcher.isHostDisabled(host: normalizedHost, disabledSites: manager.disabledSites)) {
                reply(context, ["ok": false, "error": "Site controls are locked"])
                return
            }

            var list = mode == .master ? manager.disabledSites : manager.filterDisabledSites
            let previousList = list
            if mode == .master {
                if disabled {
                    if !list.contains(host) { list.append(host) }
                } else {
                    // If a parent domain is disabled, remove it as well so the current host is active.
                    list.removeAll { entry in
                        let normalizedEntry = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        return normalizedEntry.isEmpty
                            || normalizedEntry == normalizedHost
                            || normalizedHost.hasSuffix("." + normalizedEntry)
                    }
                }
            } else {
                ProtobufDataManager.setSiteDisabled(disabled, onHost: normalizedHost, in: &list, includingParents: true)
            }

            // No-op writes/reloads are expensive; skip if nothing actually changed.
            guard mode == .allComponents || list != previousList else {
                reply(context, unchangedSiteDisabledPayload(disabled: HostMatcher.isHostDisabled(host: host, disabledSites: list)))
                return
            }

            let groupID = GroupIdentifier.shared.value
            ContentBlockerService.markDisabledSitesApplyStarted(groupIdentifier: groupID)
            defer { ContentBlockerService.markDisabledSitesApplyFinished(groupIdentifier: groupID) }

            switch mode {
            case .master:
                await manager.setWhitelistedDomains(list)
            case .filterOnly:
                await manager.setFilterDisabledDomains(list)
            case .allComponents:
                guard await manager.setAllSiteComponentsDisabled(disabled, onHost: normalizedHost) else {
                    reply(context, ["ok": false, "error": "Failed to save site settings"])
                    return
                }
            }
            reply(context, await reloadAfterSiteDisabledChange(disabled: disabled, includeOK: mode != .master, manager: manager))
        }
    }

    private static func siteCosmeticFilteringStatePayload(for host: String) -> [String: Any] {
        let globalEnabled = CosmeticFilteringPreference.isEnabled()
        let sites = CosmeticFilteringPreference.sites()
        let enabled = host.isEmpty ? globalEnabled : CosmeticFilteringPreference.isEnabled(onHost: host, isEnabled: globalEnabled, sites: sites)
        let overrideState = host.isEmpty ? CosmeticFilteringPreference.OverrideState.none : CosmeticFilteringPreference.overrideState(onHost: host, isEnabled: globalEnabled, sites: sites)
        return [
            "ok": true,
            "enabled": enabled,
            "globalEnabled": globalEnabled,
            "overrideState": overrideState.rawValue,
        ]
    }

    private static func handleGetSiteCosmeticFilteringState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        reply(context, siteCosmeticFilteringStatePayload(for: host))
    }

    private static func handleSetSiteCosmeticFilteringState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reset = message["reset"] as? Bool ?? false
        let requestedEnabled = message["enabled"] as? Bool ?? true
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            reply(context, ["ok": false, "error": "Invalid host"])
            return
        }

        Task { @MainActor in
            let globalEnabled = CosmeticFilteringPreference.isEnabled()
            let previousSites = CosmeticFilteringPreference.sites()
            let nextSites = reset
                ? CosmeticFilteringPreference.clearingOverride(sites: previousSites, onHost: normalizedHost)
                : CosmeticFilteringPreference.updating(
                    sites: previousSites,
                    enabled: requestedEnabled,
                    onHost: normalizedHost,
                    globalEnabled: globalEnabled
                )
            let nextEnabled = CosmeticFilteringPreference.isEnabled(onHost: normalizedHost, isEnabled: globalEnabled, sites: nextSites)
            let nextOverrideState = CosmeticFilteringPreference.overrideState(onHost: normalizedHost, isEnabled: globalEnabled, sites: nextSites)
            let compiledSites = CosmeticFilteringPreference.compiledSites()
            let needsFullApplyForEnable = nextEnabled
                && CosmeticFilteringPreference.requiresFullApply(enablingHost: normalizedHost, compiledSites: compiledSites)

            guard nextSites != previousSites else {
                reply(context, [
                    "ok": true, "enabled": nextEnabled, "globalEnabled": globalEnabled,
                    "overrideState": nextOverrideState.rawValue,
                    "changed": false, "reloadedTargets": 0, "skippedTargets": 0,
                    "failedTargets": 0, "requiresFullApply": needsFullApplyForEnable
                ])
                return
            }

            CosmeticFilteringPreference.setSites(nextSites)
            let effectiveDisabledSites = await currentFilterDisabledSites()
            let cosmeticDisabledSites = CosmeticFilteringPreference.fastPathDisabledSites(
                isEnabled: globalEnabled, sites: nextSites, compiledSites: compiledSites
            )
            let platform = currentPlatform
            let summary = await Task.detached(priority: .userInitiated) {
                await applyDisabledSitesFastPath(
                    disabledSites: effectiveDisabledSites,
                    cosmeticDisabledSites: cosmeticDisabledSites,
                    platform: platform
                )
            }.value
            let needsFullApply = summary.requiresFullApply || needsFullApplyForEnable
            if needsFullApply || summary.failedTargets > 0 {
                UpgradeStateStore.markUnappliedFilterChanges()
            }
            reply(context, [
                "ok": true, "enabled": nextEnabled, "globalEnabled": globalEnabled,
                "overrideState": nextOverrideState.rawValue,
                "changed": true, "reloadedTargets": summary.reloadedTargets,
                "skippedTargets": summary.skippedTargets, "failedTargets": summary.failedTargets,
                "requiresFullApply": needsFullApply
            ])
        }
    }

    private static func blockingPausedStatePayload() -> [String: Any] {
        let components = BlockingPauseStore.pausedComponents()
        #if os(macOS)
        let resumeAvailable = NSRunningApplication.runningApplications(
            withBundleIdentifier: "skula.wBlock"
        ).contains { !$0.isTerminated }
        #else
        let resumeAvailable = false
        #endif
        let needsAppUpgrade = !SharedAutoUpdateManager.appHasAppliedCurrentVersion()
            && !ContentBlockerService.hasPublishedFilterEngine(groupIdentifier: GroupIdentifier.shared.value)
        return [
            "paused": !components.isEmpty,
            "filtersPaused": components.contains(.filters),
            "userScriptsPaused": components.contains(.userScripts),
            "elementZapperPaused": components.contains(.elementZapper),
            // A resume keeps every component paused until its reload commits, which
            // can take a minute; the popup says Resuming instead of Paused then.
            "resuming": !components.isEmpty && BlockingPauseStore.resumeStatus().status == .applying,
            "resumeAvailable": resumeAvailable,
            "needsAppUpgrade": needsAppUpgrade
        ]
    }

    private static func handleGetBlockingPausedState(context: NSExtensionContext) {
        reply(context, blockingPausedStatePayload())
    }

    private static func handleGetPopupState(message: [String: Any?], context: NSExtensionContext) {
        let rawHost = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawURL = (message["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let urlString = rawURL.isEmpty ? nil : rawURL
        let host = rawHost.isEmpty ? (urlString.flatMap(URL.init(string:))?.host ?? "") : rawHost

        Task { @MainActor in
            let manager = await freshDataManager()
            let pauseState = blockingPausedStatePayload()
            let siteState = siteFilterDisabledStatePayload(for: host, manager: manager)
            let siteFilterLists: [String: Any]
            if let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) {
                siteFilterLists = siteFilterListsPayload(for: normalizedHost, from: manager.getFilterLists())
            } else {
                siteFilterLists = ["ok": true, "categories": [[String: Any]](), "lists": [[String: Any]]()]
            }
            let zapperState: [String: Any] = host.isEmpty
                ? [
                    "ok": true,
                    "rules": [String](),
                    "inheritedRules": [String](),
                    "disabled": false,
                    "paused": BlockingPauseStore.isPaused(.elementZapper),
                ]
                : zapperRulesPayload(hostname: host, manager: manager)
            let noAutoplayState = noAutoplayStatePayload(for: host, manager: manager)
            let cosmeticState = siteCosmeticFilteringStatePayload(for: host)
            let pageUserScripts = await pageUserScriptsPayload(for: urlString, refreshedDataManager: manager)

            reply(context, [
                "ok": true,
                "pauseState": pauseState,
                "siteState": siteState,
                "siteFilterLists": siteFilterLists,
                "zapperState": zapperState,
                "noAutoplayState": noAutoplayState,
                "cosmeticState": cosmeticState,
                "pageUserScripts": pageUserScripts,
            ])
        }
    }

    private static func handleResumeBlocking(context: NSExtensionContext) {
        let paused = BlockingPauseStore.isPaused()
        let wake: (supported: Bool, attempted: Bool, succeeded: Bool, error: String?)
        if paused {
            // Darwin notification reaches a resident containing app without changing its
            // activation state. A terminated app cannot be resumed from Safari's native
            // messaging host; the popup must keep the paused state and offer an explicit
            // Open wBlock action instead of foregrounding the app as a side effect.
            BlockingPauseStore.requestResume()
            wake = (false, false, false, nil)
        } else {
            wake = (true, false, true, nil)
        }
        let resumeStatus = BlockingPauseStore.resumeStatus()
        reply(context, [
            "ok": true,
            "requested": paused,
            "paused": BlockingPauseStore.isPaused(),
            "status": paused ? resumeStatus.status.rawValue : BlockingPauseStore.ResumeStatus.succeeded.rawValue,
            "error": resumeStatus.error,
            "wakeSupported": wake.supported,
            "wakeAttempted": wake.attempted,
            "wakeSucceeded": wake.succeeded
        ])
    }

    private static func handleOpenApp(message: [String: Any?], context: NSExtensionContext) {
        #if os(macOS)
        let destination = (message["destination"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if destination == "subscribe" {
            guard let rawLocation = message["location"] as? String,
                  let validatedLocation = FilterListURLSupport.validatedRemoteURL(from: rawLocation),
                  let targetURL = FilterListSubscriptionLink.appURL(
                      location: validatedLocation,
                      title: message["title"] as? String
                  ) else {
                reply(context, ["ok": false, "error": "Invalid filter list subscription URL."])
                return
            }
            let opened = NSWorkspace.shared.open(targetURL)
            reply(context, ["ok": opened, "error": opened ? nil : "Could not open wBlock."])
            return
        }
        var components = URLComponents()
        components.scheme = "wblockapp"
        if destination == "site-overrides" {
            components.host = "site-overrides"
            if let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
                components.queryItems = [URLQueryItem(name: "host", value: host)]
            }
        } else {
            components.host = "open"
        }
        let targetURL = components.url ?? URL(string: "wblockapp://open")!
        let opened = NSWorkspace.shared.open(targetURL)
        reply(context, ["ok": opened, "error": opened ? nil : "Could not open wBlock."])
        #else
        reply(context, ["ok": false, "error": "Opening wBlock from the popup is unavailable on this platform."])
        #endif
    }

    private static func siteFilterListsPayload(for normalizedHost: String, from allLists: [FilterList]) -> [String: Any] {
        let selected = allLists.filter(\.isSelected)
        let categoryOrder: [FilterListCategory] = [.ads, .privacy, .security, .multipurpose, .annoyances, .foreign, .experimental, .custom]
        var listsPayload: [[String: Any]] = []

        for category in categoryOrder {
            let group = selected.filter { $0.category == category }
            guard !group.isEmpty else { continue }
            let categoryDisplayName = category == .foreign ? "Regional" : category.rawValue
            for list in group {
                let inExcluded = CosmeticFilteringPreference.matchesHost(normalizedHost, entries: list.excludedSites)
                let inSelected = CosmeticFilteringPreference.matchesHost(normalizedHost, entries: list.selectedSites)
                let enabled = list.onlySelectedSites ? inSelected : !inExcluded
                let overridden = list.onlySelectedSites ? inSelected : inExcluded
                listsPayload.append([
                    "id": list.id.uuidString,
                    "name": list.name,
                    "category": category.rawValue,
                    "categoryName": categoryDisplayName,
                    "enabled": enabled,
                    "overridden": overridden,
                    "onlySelectedSites": list.onlySelectedSites,
                ])
            }
        }

        return [
            "ok": true,
            "lists": listsPayload,
        ]
    }

    private static func updatingFilterList(_ list: FilterList, enabled: Bool, onHost normalizedHost: String) -> FilterList {
        var updated = list
        if list.onlySelectedSites {
            var selected = list.selectedSites
            if enabled {
                if !CosmeticFilteringPreference.matchesHost(normalizedHost, entries: selected) {
                    selected.append(normalizedHost)
                }
            } else {
                selected.removeAll { CosmeticFilteringPreference.matchesHost(normalizedHost, entries: [$0]) }
            }
            updated.selectedSites = FilterListSiteExclusion.normalizedDomains(from: selected)
        } else {
            var excluded = list.excludedSites
            if enabled {
                excluded.removeAll { CosmeticFilteringPreference.matchesHost(normalizedHost, entries: [$0]) }
            } else {
                if !CosmeticFilteringPreference.matchesHost(normalizedHost, entries: excluded) {
                    excluded.append(normalizedHost)
                }
            }
            updated.excludedSites = FilterListSiteExclusion.normalizedDomains(from: excluded)
        }
        return updated
    }

    private static func handleGetSiteFilterLists(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            reply(context, ["ok": true, "categories": [], "lists": []])
            return
        }
        Task { @MainActor in
            let manager = await freshDataManager()
            let lists = manager.getFilterLists()
            reply(context, siteFilterListsPayload(for: normalizedHost, from: lists))
        }
    }

    private static func handleSetSiteFilterListState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filterIDString = (message["filterId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let enabled = message["enabled"] as? Bool ?? true
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host),
              let filterID = UUID(uuidString: filterIDString) else {
            reply(context, ["ok": false, "error": "Invalid filter list request"])
            return
        }
        Task { @MainActor in
            _ = await freshDataManager()
            var lists = ProtobufDataManager.shared.getFilterLists()
            guard let index = lists.firstIndex(where: { $0.id == filterID }) else {
                reply(context, ["ok": false, "error": "Filter list not found"])
                return
            }
            let updated = updatingFilterList(lists[index], enabled: enabled, onHost: normalizedHost)
            let changed = updated.excludedSites != lists[index].excludedSites || updated.selectedSites != lists[index].selectedSites
            if changed {
                lists[index] = updated
                let saved = await ProtobufDataManager.shared.updateFilterLists(lists)
                guard saved else {
                    reply(context, ["ok": false, "error": "Failed to save filter list settings"])
                    return
                }
                UpgradeStateStore.markUnappliedFilterChanges()
            }
            var payload = siteFilterListsPayload(for: normalizedHost, from: lists)
            payload["changed"] = changed
            payload["requiresFullApply"] = changed
            reply(context, payload)
        }
    }

    private static func handleGetResumeRequestStatus(context: NSExtensionContext) {
        let resumeStatus = BlockingPauseStore.resumeStatus()
        reply(context, [
            "ok": true,
            "status": resumeStatus.status.rawValue,
            "error": resumeStatus.error,
            "paused": BlockingPauseStore.isPaused()
        ])
    }

    private static func handleGetBlockingState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        Task { @MainActor in
            let paused = BlockingPauseStore.isPaused(.filters)
            // Mirrors the advanced-rules gate above: filter-only sites report disabled
            // here so cached configurations are not replayed on them.
            let disabledSites = await currentFilterDisabledSites()
            let disabled = !host.isEmpty && HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)
            reply(context, [
                "disabled": disabled, "paused": paused,
                "engineTimestamp": FilterEngineStore.currentTimestamp(groupIdentifier: GroupIdentifier.shared.value),
                "cosmeticFiltering": CosmeticFilteringPreference.isEnabled(onHost: host)
            ])
        }
    }

    private static func handleGetDisabledSitesDNRRules(message: [String: Any?], context: NSExtensionContext) {
        let offset = message["offset"] as? Int ?? 0
        let limit = message["limit"] as? Int ?? 250
        let knownVersion = message["knownVersion"] as? String
        let groupIdentifier = GroupIdentifier.shared.value
        Task.detached(priority: .userInitiated) {
            let payload = BlockingPauseStore.isPaused(.filters)
                ? RemoveParamDNRRuleGenerator.emptyDisabledSiteRulesPayload(
                    offset: offset,
                    limit: limit,
                    knownVersion: knownVersion
                )
                : RemoveParamDNRRuleGenerator.loadDisabledSiteRulesPayload(
                    groupIdentifier: groupIdentifier,
                    offset: offset,
                    limit: limit,
                    knownVersion: knownVersion
                )
            reply(context, payload.mapValues { Optional($0) })
        }
    }

    private static func handleGetRemoveParamDNRRules(message: [String: Any?], context: NSExtensionContext) {
        let offset = message["offset"] as? Int ?? 0
        let limit = message["limit"] as? Int ?? 250
        let knownVersion = message["knownVersion"] as? String
        let groupIdentifier = GroupIdentifier.shared.value
        Task.detached(priority: .userInitiated) {
            var payload: [String: Any]
            let paused = BlockingPauseStore.isPaused(.filters)
            if paused {
                payload = RemoveParamDNRRuleGenerator.emptyRulesPayload(
                    offset: offset,
                    limit: limit,
                    knownVersion: knownVersion
                )
            } else {
                payload = RemoveParamDNRRuleGenerator.loadRulesPayload(
                    groupIdentifier: groupIdentifier,
                    offset: offset,
                    limit: limit,
                    knownVersion: knownVersion
                )
            }
            if offset == 0 {
                payload["searchRedirects"] = paused
                    ? []
                    : RegexRedirectPreference.safariAddressBarRedirectEntries(groupIdentifier: groupIdentifier)
            }
            reply(context, payload.mapValues { Optional($0) })
        }
    }

    private static func handleGetBlockedCountDNRRules(message: [String: Any?], context: NSExtensionContext) {
        let offset = message["offset"] as? Int ?? 0
        let limit = message["limit"] as? Int ?? 50
        let knownVersion = message["knownVersion"] as? String
        Task { @MainActor in
            _ = await freshDataManager()
            let enabled = ProtobufDataManager.shared.isBlockedRequestCountEnabled && !BlockingPauseStore.isPaused(.filters)
            let groupIdentifier = GroupIdentifier.shared.value
            Task.detached(priority: .userInitiated) {
                let payload = RemoveParamDNRRuleGenerator.loadBlockedCountRulesPayload(
                    groupIdentifier: groupIdentifier,
                    enabled: enabled,
                    offset: offset,
                    limit: limit,
                    knownVersion: knownVersion
                )
                reply(context, payload.mapValues { Optional($0) })
            }
        }
    }

    /// Records whether wBlock Scripts serves its redirects, which decides
    /// whether the next Apply may lift native blocks for them.
    private static func handleReportRedirectDNRStatus(message: [String: Any?], context: NSExtensionContext) {
        var ok = false
        if let containerURL = GroupIdentifier.shared.sharedContainerURL {
            let status = RemoveParamDNRRuleGenerator.RedirectStatus(
                installedRedirects: message["installedRedirects"] as? Int ?? 0,
                hostAccess: message["hostAccess"] as? Bool ?? false,
                privateAccess: message["privateAccess"] as? Bool,
                reportedAt: Date(), version: message["version"] as? String
            )
            ok = (try? RemoveParamDNRRuleGenerator.saveRedirectStatus(status, containerURL: containerURL)) != nil
            os_log(.info, "Redirect DNR status: %d installed, host access %d, saved %d",
                   status.installedRedirects, status.hostAccess ? 1 : 0, ok ? 1 : 0)
        }
        reply(context, ["ok": ok])
    }

    #if os(macOS)
    /// Launches the containing app as a headless helper: no Dock icon, no
    /// window, no activation. The app runs the queued rebuild and quits
    /// itself (#528). Falls back to a plain URL open if the launch API stalls.
    private static func launchContainingAppHeadless(reason: HeadlessLaunch.Reason) async -> Bool {
        guard let appURL = HeadlessLaunch.containingAppURL() else {
            return NSWorkspace.shared.open(URL(string: "wblockapp://update-filters")!)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.promptsUserIfNeeded = false
        configuration.createsNewApplicationInstance = false
        configuration.arguments = HeadlessLaunch.arguments(for: reason)
        let opened: Bool? = await withCheckedContinuation { continuation in
            final class ResumeOnce: @unchecked Sendable {
                private let lock = NSLock()
                private var continuation: CheckedContinuation<Bool?, Never>?
                init(_ continuation: CheckedContinuation<Bool?, Never>) { self.continuation = continuation }
                func resume(_ value: Bool?) {
                    lock.lock()
                    let pending = continuation
                    continuation = nil
                    lock.unlock()
                    pending?.resume(returning: value)
                }
            }
            let gate = ResumeOnce(continuation)
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, error in
                gate.resume(app != nil && error == nil)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                gate.resume(nil)
            }
        }
        return opened ?? NSWorkspace.shared.open(URL(string: "wblockapp://update-filters")!)
    }
    #endif

    private static func handleStartFilterUpdate(context: NSExtensionContext) {
        #if os(macOS)
        guard SharedAutoUpdateManager.appHasAppliedCurrentVersion() else {
            reply(context, [
                "ok": true,
                "accepted": false,
                "state": FilterUpdatePopupStatus.State.failed.rawValue,
                "error": "Open wBlock to finish updating."
            ])
            return
        }

        let containingAppIsRunning = NSRunningApplication.runningApplications(
            withBundleIdentifier: "skula.wBlock"
        ).contains { !$0.isTerminated }
        if containingAppIsRunning {
            let accepted = FilterUpdatePopupStatus.requestUpdate() != nil
            reply(context, [
                "ok": true,
                "accepted": accepted,
                "state": FilterUpdatePopupStatus.State.running.rawValue
            ])
            return
        }

        Task {
            switch await FilterUpdateClient.shared.startFilterUpdate() {
            case .started:
                reply(context, [
                    "ok": true,
                    "accepted": true,
                    "state": FilterUpdatePopupStatus.State.running.rawValue
                ])
            case .alreadyRunning:
                reply(context, [
                    "ok": true,
                    "accepted": false,
                    "state": FilterUpdatePopupStatus.State.running.rawValue
                ])
            case .timedOut, .unavailable:
                // No agent and no running app. The shared manager refuses to
                // run inside an extension (safe mode), so queue the request
                // and wake the app; it consumes the request on launch and
                // reports back through the popup status (#676).
                let claim = FilterUpdatePopupStatus.requestUpdate()
                let accepted = claim != nil
                let opened = accepted ? await Self.launchContainingAppHeadless(reason: .popupUpdate) : false
                if let claim, !opened {
                    _ = FilterUpdatePopupStatus.finish(
                        .failed(message: "Open wBlock to update filters."),
                        claim: claim
                    )
                }
                reply(context, [
                    "ok": true,
                    "accepted": accepted && opened,
                    "state": (accepted && opened
                        ? FilterUpdatePopupStatus.State.running
                        : FilterUpdatePopupStatus.State.failed).rawValue
                ])
            }
        }
        #else
        reply(context, [
            "ok": false,
            "accepted": false,
            "state": FilterUpdatePopupStatus.State.failed.rawValue,
            "error": "Background filter updates are unavailable on this platform."
        ])
        #endif
    }

    /// Opportunistic userscript refresh while Safari is in use (#611). Filters
    /// stay in extension safe mode because rebuilding them takes shared file
    /// locks that iOS kills a suspended process for; a script update is a
    /// small download plus one protobuf write, the same as the toggles the
    /// popup already performs from this process. Scripts checked inside the
    /// auto-update interval are skipped, so pages that call this often cost
    /// nothing beyond a store read.
    private static let userScriptRefreshQueue = ExtensionUserScriptRefreshGate()

    private static func handleMaybeUpdateUserScripts(context: NSExtensionContext) {
        Task { @MainActor in
            guard !BlockingPauseStore.isPaused(.userScripts) else {
                reply(context, ["ok": true, "skipped": "disabled"])
                return
            }
            let manager = activeUserScriptManager
            guard await manager.isAutoUpdateEnabledFromDisk() else {
                reply(context, ["ok": true, "skipped": "disabled"])
                return
            }
            guard await userScriptRefreshQueue.begin() else {
                reply(context, ["ok": true, "skipped": "running"])
                return
            }
            await manager.refreshFromDiskForExecution()
            let result = await manager.autoUpdateEnabledUserScripts(skipFresh: true)
            await userScriptRefreshQueue.finish()
            reply(context, ["ok": true, "updated": result.updated, "failed": result.failed])
        }
    }

    /// Opportunistic filter download while Safari is in use (#528). Only the
    /// conditional GETs and per-list file writes run here; the rebuild waits
    /// for the app, which the shared manager flags through `forceNext` and a
    /// staged-downloads marker.
    private static func handleMaybeStageFilterUpdates(context: NSExtensionContext) {
        Task {
            // Until the app has applied this version once, its first apply owns the
            // downloads, so nothing is staged and no headless launch follows.
            guard SharedAutoUpdateManager.appHasAppliedCurrentVersion() else {
                reply(context, ["ok": true, "skipped": "awaiting_app_upgrade"])
                return
            }
            let outcome = await SharedAutoUpdateManager.shared.stageFilterDownloadsFromExtension(trigger: "SafariBrowsing")
            var payload: [String: Any] = ["ok": true]
            switch outcome {
            case let .staged(updated, checked, hadErrors):
                payload["staged"] = updated
                payload["checked"] = checked
                payload["errors"] = hadErrors
                #if os(macOS)
                // With the agent off nothing else would rebuild until the user
                // opens the app, so finish the job with a headless launch.
                if updated > 0, await HeadlessLaunch.shouldAutoRebuildAfterStaging() {
                    let launched = await launchContainingAppHeadless(reason: .stagedDownloads)
                    payload["rebuildLaunched"] = launched
                    if !launched {
                        HeadlessLaunch.recordAutoRebuildLaunchOutcome(.launchFailed)
                    }
                }
                #endif
            case let .noUpdates(checked, hadErrors):
                payload["staged"] = 0
                payload["checked"] = checked
                payload["errors"] = hadErrors
            case let .skipped(reason):
                payload["skipped"] = reason
            }
            reply(context, payload)
        }
    }

    private static func handleGetFilterUpdateStatus(context: NSExtensionContext) {
        let status = FilterUpdatePopupStatus.consumeSnapshot()
        var payload: [String: Any?] = [
            "ok": true,
            "state": status.state.rawValue,
            "startedAt": status.startedAt,
            "finishedAt": status.finishedAt,
            "checkedFilters": status.checkedFilters,
            "updatedFilters": status.updatedFilters,
            "error": status.error
        ]
        if status.state == .failed, status.error == nil {
            payload["error"] = "The background update did not complete."
        }
        reply(context, payload)
    }

    private static func shouldIgnoreExtensionDiagnostic(_ fields: [String: String]) -> Bool {
        guard fields["event"] == "support_decision",
              fields["source"] == "background",
              fields["outcome"] == "unsupported" else { return false }
        return fields["reason"] == "missing_url"
            || (fields["reason"] == "unsupported_scheme" && fields["protocol"] == "favorites:")
    }


    private static func handleLogExtensionDiagnostic(message: [String: Any?], context: NSExtensionContext) {
        let rawFields = message["fields"] as? [String: Any]
        let fields = rawFields?.reduce(into: [String: String]()) { partial, entry in
            partial[entry.key] = String(describing: entry.value)
        } ?? [:]
        guard !shouldIgnoreExtensionDiagnostic(fields) else {
            reply(context, ["ok": true])
            return
        }

        reply(context, ["ok": true])

        if !fields.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                appendSharedWebExtensionDiagnostic(fields)
                os_log(.info, "Web extension diagnostic: %@", fields.description)
            }
        }
    }

    private static func appendSharedWebExtensionDiagnostic(_ fields: [String: String]) {
        let payload = fields
            .map { key, value in
                let normalized = value.replacingOccurrences(of: " ", with: "_")
                return "\(key)=\(normalized)"
            }
            .sorted()
            .joined(separator: " ")
        appendSharedWebExtensionLog("diagnostic \(payload)")
    }

    private static func appendSharedWebExtensionLog(_ line: String) {
        SharedLogFile.append(line, to: sharedWebExtensionLogFilename)
    }

    private static func applyDisabledSitesFastPath(
        disabledSites: [String],
        cosmeticDisabledSites: [String]? = nil,
        platform: Platform
    ) async -> (
        reloadedTargets: Int,
        skippedTargets: Int,
        failedTargets: Int,
        requiresFullApply: Bool
    ) {
        let groupID = GroupIdentifier.shared.value
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: platform)

        // Update JSON for all targets, then let reloadIfNeeded reload any target
        // whose bytes changed or whose reload marker is stale.
        var targetsToReload: [ContentBlockerTargetInfo] = []
        var updateFailures = 0
        var fullApplyTargets = 0
        for target in targets {
            do {
                _ = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
                    groupIdentifier: groupID,
                    targetRulesFilename: target.rulesFilename,
                    disabledSites: disabledSites,
                    cosmeticDisabledSites: cosmeticDisabledSites,
                    includeAdvancedRules: false
                )
                targetsToReload.append(target)
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                fullApplyTargets += 1
            } catch {
                updateFailures += 1
            }
        }

        let unchangedTargets = max(
            targets.count - targetsToReload.count - updateFailures - fullApplyTargets,
            0
        )
        guard !targetsToReload.isEmpty else {
            return (
                reloadedTargets: 0,
                skippedTargets: unchangedTargets,
                failedTargets: updateFailures,
                requiresFullApply: fullApplyTargets > 0
            )
        }

        let results = await reloadTargetsWithRetry(targetsToReload)
        return (
            reloadedTargets: results.reloadedTargets,
            skippedTargets: unchangedTargets + results.skippedTargets,
            failedTargets: results.failedTargets + updateFailures,
            requiresFullApply: fullApplyTargets > 0
        )
    }

    private static func reloadTargetsWithRetry(_ targets: [ContentBlockerTargetInfo]) async -> (
        reloadedTargets: Int,
        skippedTargets: Int,
        failedTargets: Int
    ) {
        let groupID = GroupIdentifier.shared.value
        // Safari reloads distinct content blocker identifiers independently, so reload
        // them concurrently instead of serially. Behind the popup's 10s toggle timeout
        // a sequential loop (`for target in targets { await ... }`) was the dominant
        // cost and the reason Disable-on-this-site intermittently reported failure on
        // profiles with several selected filter lists.
        return await withTaskGroup(of: ContentBlockerService.ReloadAttemptResult.self) { group in
            for target in targets {
                group.addTask {
                    await ContentBlockerService.reloadIfNeeded(
                        identifier: target.bundleIdentifier,
                        targetRulesFilename: target.rulesFilename,
                        groupIdentifier: groupID
                    )
                }
            }
            var reloadedTargets = 0
            var skippedTargets = 0
            var failedTargets = 0
            for await result in group {
                if result.success {
                    if result.skipped {
                        skippedTargets += 1
                    } else {
                        reloadedTargets += 1
                    }
                } else {
                    failedTargets += 1
                }
            }
            return (
                reloadedTargets: reloadedTargets,
                skippedTargets: skippedTargets,
                failedTargets: failedTargets
            )
        }
    }

    /// Returns enabled userscripts for a URL. By default this uses lightweight descriptors,
    /// but callers can request hydrated payloads to avoid repeated native chunk messages.
    private static func handleGetUserScriptsRequest(
        message: [String: Any?],
        context: NSExtensionContext
    ) {
        Task { @MainActor in
            let result = await getUserScripts(message: message)
            reply(context, result)
        }
    }

    @MainActor
    private static func getUserScripts(
        message: [String: Any?],
        retryCount: Int = 0,
        refreshedDataManager: ProtobufDataManager? = nil
    ) async -> [String: Any?] {
        // While the userscript component is paused, serve no userscripts or userstyles.
        if BlockingPauseStore.isPaused(.userScripts) {
            return userScriptsResponse(userScripts: [])
        }

        guard let urlString = message["url"] as? String,
              let page = URL(string: urlString), page.host?.isEmpty == false,
              ["http", "https"].contains(page.scheme?.lowercased() ?? "") else {
            return userScriptsResponse(userScripts: [])
        }

        let includeContent = message["includeContent"] as? Bool == true
        let maxInlineContentBytes = message["maxInlineContentBytes"] as? Int ?? Int.max
        let cachedContent = message["cachedContent"] as? [String: String] ?? [:]
        // Site disable affects content filtering and scriptlets. Userscripts keep
        // running unless the global userscript pause or per-script site toggle says
        // otherwise, so the popup controls stay available on disabled sites.
        let userScriptManager = activeUserScriptManager
        await userScriptManager.refreshFromDiskForExecution(
            alreadyRefreshedDataManager: refreshedDataManager
        )
        let payloadMutationRevision = userScriptManager.payloadMutationRevision
        let matchedScripts = userScriptManager.getEnabledUserScriptsForURL(urlString)
        let userScripts = matchedScripts.filter {
            !$0.noframes || message["isTopFrame"] as? Bool == true
        }

        // Inlining content in this single response lets the injector run a script
        // without extra native round-trips. That timing matters most for
        // `document-start` scripts (for example anti-adblock shims), which must
        // execute before the page's own code. The payload uses executable userscript
        // content with the metadata block removed; matching and UI metadata stay on
        // the native side.
        let documentStartInlineCap = max(maxInlineContentBytes, Self.documentStartInlineContentCap)
        var remainingInlineBudget = Self.totalInlineResponseBudget

        // Process timing-critical scripts first so they win the inline budget, but emit
        // descriptors in the original order the manager returned.
        let inlineOrder = userScripts.indices.sorted { lhs, rhs in
            let lhsStart = userScripts[lhs].runAt == "document-start"
            let rhsStart = userScripts[rhs].runAt == "document-start"
            if lhsStart != rhsStart { return lhsStart }
            return lhs < rhs
        }

        var descriptorsByIndex = [Int: [String: Any]](minimumCapacity: userScripts.count)

        for index in inlineOrder {
            let script = userScripts[index]

            if script.isUserStyle {
                // Userstyles inline the effective CSS for this URL up front; there is
                // no GM machinery, no resources, and no namespace to ship. Oversized
                // payloads hydrate through the chunk path, which recomputes the same
                // effective CSS from the page URL.
                guard let css = UserStyleSupport.effectiveCSS(forContent: script.content, compiledBody: script.compiledStyleBody, url: urlString) else {
                    continue
                }
                var descriptor: [String: Any] = [
                    "id": script.id.uuidString,
                    "kind": "style",
                    "name": script.name,
                    "version": script.version,
                    "description": script.description,
                    "runAt": "document-start",
                    "noframes": false,
                    "updateURL": script.updateURL ?? "",
                    "downloadURL": script.downloadURL ?? ""
                ]
                if includeContent {
                    let cssBytes = css.utf8.count
                    if cssBytes <= documentStartInlineCap, cssBytes <= remainingInlineBudget {
                        descriptor["content"] = css
                        remainingInlineBudget -= cssBytes
                        // Lets the injector warm-start this CSS from its page cache
                        // before first paint (#670); validation recomputes the digest
                        // for the page URL and rejects a stale copy.
                        descriptor["contentDigest"] = UserStylePreprocessorService.digest(css)
                    }
                }
                omitCachedContent(&descriptor, cachedContent: cachedContent)
                descriptor["payloadRevision"] = payloadMutationRevision
                descriptorsByIndex[index] = descriptor
                continue
            }

            let runtimePrefix = runtimeConfigurationPrefix(for: script)
            let shouldInline = includeContent && !script.content.isEmpty
            let prepared = (runtimePrefix != nil || shouldInline)
                ? userScriptPreparedPayloadCache.payload(
                    for: script,
                    payloadRevision: payloadMutationRevision,
                    runtimePrefix: runtimePrefix
                )
                : nil

            var descriptor = userScriptDescriptor(
                script,
                payloadRevision: payloadMutationRevision,
                contentDigest: runtimePrefix != nil ? prepared?.contentDigest(from: script.content) : nil
            )
            descriptor["disabledHosts"] = userScriptManager.disabledHosts(forScriptID: script.id)
            if let runtimeFeatures = runtimeFeaturesPayload(for: script) {
                descriptor["runtimeFeatures"] = runtimeFeatures
            }
            let siteAccess = userScriptManager.siteAccess(forScriptID: script.id)
            if siteAccess.onlySelectedSites { descriptor["allowedHosts"] = siteAccess.hosts }
            if script.usesGMStorage {
                descriptor["storageSnapshot"] = await UserScriptStorageManager.shared.snapshot(
                    for: script.id.uuidString
                )
            }
            if shouldInline, let prepared {
                let inlinePayloadBytes = prepared.utf8ByteCount
                    + script.resourceContents.values.reduce(0) { $0 + $1.utf8.count }
                let perScriptCap = script.runAt == "document-start"
                    ? documentStartInlineCap
                    : maxInlineContentBytes
                if inlinePayloadBytes <= perScriptCap, inlinePayloadBytes <= remainingInlineBudget {
                    remainingInlineBudget -= inlinePayloadBytes
                    if script.resourceContents.isEmpty {
                        let digest = prepared.contentDigest(from: script.content)
                        descriptor["contentKey"] = digest
                        if cachedContent[script.id.uuidString] != digest {
                            descriptor["content"] = prepared.materializeContent(from: script.content)
                        }
                    } else {
                        descriptor["content"] = prepared.materializeContent(from: script.content)
                        descriptor["resources"] = script.resourceContents
                    }
                }
            }

            descriptor["payloadRevision"] = payloadMutationRevision
            descriptorsByIndex[index] = descriptor
        }

        guard payloadMutationRevision == userScriptManager.payloadMutationRevision else {
            return retryCount == 0
                ? await getUserScripts(message: message, retryCount: 1)
                : userScriptsResponse(userScripts: [], error: "userscript-state-changed")
        }
        return userScriptsResponse(
            userScripts: userScripts.indices.compactMap { descriptorsByIndex[$0] },
            emptySubframes: matchedScripts.allSatisfy(\.noframes)
        )
    }

    /// The background keeps each inlined payload under its digest and lists the
    /// digests it holds; a payload it already has is sent as the digest alone.
    private static func omitCachedContent(_ descriptor: inout [String: Any], cachedContent: [String: String]) {
        guard let content = descriptor["content"] as? String, descriptor["resources"] == nil,
              let id = descriptor["id"] as? String else { return }
        let key = (descriptor["contentDigest"] as? String) ?? UserStylePreprocessorService.digest(content)
        descriptor["contentKey"] = key
        if cachedContent[id] == key {
            descriptor.removeValue(forKey: "content")
        }
    }

    private static func userScriptsResponse(
        userScripts: [[String: Any]],
        error: String? = nil,
        emptySubframes: Bool = false
    ) -> [String: Any?] {
        var response: [String: Any?] = ["userScripts": userScripts, "emptySubframes": emptySubframes]
        if let error {
            response["error"] = error
        }
        return response
    }

    /// App settings as JavaScript constants for built-ins that read them at startup.
    private static func runtimeConfigurationPrefix(for script: UserScript) -> String? {
        if DarkReaderAppearancePreference.matches(scriptURL: script.url) {
            return DarkReaderAppearancePreference.configuredExecutableContent(
                "",
                followsSystemAppearance: DarkReaderAppearancePreference.followsSystemAppearance(),
                pureBlack: DarkReaderAppearancePreference.pureBlack()
            )
        }
        if DeArrowPreference.matches(scriptURL: script.url) {
            return DeArrowPreference.configuredExecutableContent(
                "",
                settings: TubeCleanerDeArrowPreference.settings()
            )
        }
        if PlayerCleanerPreference.matches(scriptURL: script.url) {
            return PlayerCleanerPreference.configuredExecutableContent(
                "",
                features: PlayerCleanerPreference.features()
            )
        }
        if TubeCleanerDeArrowPreference.matches(scriptURL: script.url) {
            // Older downloaded Tube Cleaner versions must not run a second branding engine.
            var legacySettings = TubeCleanerDeArrowPreference.settings()
            legacySettings.enabled = false
            return TubeCleanerDeArrowPreference.configuredExecutableContent(
                "",
                settings: legacySettings,
                features: TubeCleanerDeArrowPreference.features()
            )
        }
        return nil
    }

    private static func runtimeFeaturesPayload(for script: UserScript) -> [String: Bool]? {
        if PlayerCleanerPreference.matches(scriptURL: script.url) {
            let f = PlayerCleanerPreference.features()
            return [
                "autoPictureInPicture": f.autoPictureInPicture,
                "backgroundPlayback": f.backgroundPlayback
            ]
        }
        if TubeCleanerDeArrowPreference.matches(scriptURL: script.url) {
            let f = TubeCleanerDeArrowPreference.features()
            return [
                "chapters": f.chapters,
                "captions": f.captions,
                "pictureInPicture": f.pictureInPicture,
                "backgroundPlayback": f.backgroundPlayback,
                "sponsorBlock": f.sponsorBlock,
                "resumePosition": f.resumePosition,
                "toolbar": f.toolbar,
                "hideShorts": f.hideShorts,
                "disableAutoplay": f.disableAutoplay,
                "disableStableVolume": f.disableStableVolume,
                "disableAmbientMode": f.disableAmbientMode
            ]
        }
        return nil
    }

    @MainActor
    private static func cachedNamespace(for script: UserScript, payloadRevision: UInt64) -> String {
        if cachedNamespacesRevision != payloadRevision {
            cachedNamespaces.removeAll(keepingCapacity: true)
            cachedNamespacesRevision = payloadRevision
        }
        if let cached = cachedNamespaces[script.id] {
            return cached
        }
        let namespace = UserScriptMetadataParser.extractValue(
            for: "namespace", from: script.content
        ) ?? ""
        cachedNamespaces[script.id] = namespace
        return namespace
    }

    @MainActor
    private static func userScriptDescriptor(
        _ script: UserScript,
        payloadRevision: UInt64,
        contentDigest: String? = nil
    ) -> [String: Any] {
        let resourceNames = !script.resourceContents.isEmpty
            ? Array(script.resourceContents.keys).sorted()
            : Array(Set(script.resource.map(\.name))).sorted()
        let hasUnsafeWindowGrant = script.grant.contains {
            $0.caseInsensitiveCompare("unsafeWindow") == .orderedSame
        }
        let injectInto = script.injectInto == "auto" && hasUnsafeWindowGrant
            ? "page" : script.injectInto
        var descriptor: [String: Any] = [
            "id": script.id.uuidString,
            "name": script.name,
            "namespace": cachedNamespace(for: script, payloadRevision: payloadRevision),
            "version": script.version,
            "description": script.description,
            "sourceURL": script.url?.absoluteString ?? "",
            "isLocal": script.isLocal,
            "isEnabled": script.isEnabled,
            "runAt": script.runAt,
            "noframes": script.noframes,
            "injectInto": injectInto,
            "grant": script.grant,
            "connect": script.connect,
            "require": script.require,
            "resourceURLs": script.resource.map { "\($0.name)=\($0.url)" },
            "matches": script.matches,
            "excludeMatches": script.excludeMatches,
            "includes": script.includes,
            "excludes": script.excludes,
            "updateURL": script.updateURL ?? "",
            "downloadURL": script.downloadURL ?? "",
            "resourceNames": resourceNames
        ]
        if let contentDigest {
            descriptor["contentDigest"] = contentDigest
        }
        return descriptor
    }

    /// Per-script inline allowance for `document-start` userscripts. Timing-critical
    /// scripts should arrive in the first response; scripts that still exceed this
    /// after metadata stripping fall back to chunked hydration.
    private static let documentStartInlineContentCap = 4 * 1024 * 1024

    /// Ceiling for the total inlined payload in a single `getUserScripts` response.
    /// This prevents multiple large matching scripts from producing an oversized
    /// native-messaging response.
    private static let totalInlineResponseBudget = 16 * 1024 * 1024


    @MainActor
    private static func pageUserScriptsPayload(
        for urlString: String?,
        refreshedDataManager: ProtobufDataManager? = nil
    ) async -> [String: Any] {
        guard !BlockingPauseStore.isPaused(.userScripts),
              let urlString,
              !urlString.isEmpty
        else {
            return [
                "userScripts": [[String: Any]](),
                "siteDisabled": false
            ]
        }

        // Keep the settings list visible when the site is disabled. Per-script
        // disabled-host settings are the only site-specific userscript gate.
        let manager = activeUserScriptManager
        // The extension process can outlive an app-side userscript update.
        // Reload shared-container records before listing versions/names.
        await manager.refreshFromDiskForExecution(
            alreadyRefreshedDataManager: refreshedDataManager
        )
        let pageScripts = manager.pageUserScripts(for: urlString)
        let descriptors = pageScripts.map { item -> [String: Any] in
            [
                "id": item.script.id.uuidString,
                "kind": item.script.isUserStyle ? "style" : "script",
                "name": item.script.name,
                "version": item.script.version,
                "description": item.script.description,
                "disabledForSite": item.disabledForSite,
                "running": !item.disabledForSite
            ]
        }

        let host = URL(string: urlString)?.host ?? ""
        return [
            "userScripts": descriptors,
            "siteDisabled": manager.areUserScriptsDisabled(onHost: host)
        ]
    }

    private static func handleGetPageUserScriptsRequest(message: [String: Any?], context: NSExtensionContext) {
        // Mirrors the pause check above so the page‑level userscript listing also reports none.
        if BlockingPauseStore.isPaused(.userScripts) {
            reply(context, ["userScripts": []])
            return
        }

        guard let urlString = message["url"] as? String else {
            reply(context, ["userScripts": []])
            return
        }

        Task { @MainActor in
            reply(context, await pageUserScriptsPayload(for: urlString))
        }
    }

    /// Site-wide userscript switch from the popup (#835).
    private static func handleSetUserScriptsSiteDisabled(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard DisabledSitesNormalizer.normalizedDomain(host) != nil else {
            reply(context, ["ok": false, "error": "Invalid host"])
            return
        }
        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            _ = await freshDataManager()
            let ok = await ProtobufDataManager.shared.setUserScriptsDisabled(
                disabled,
                onHost: host,
                includingParents: true
            )
            reply(context, [
                "ok": ok,
                "disabled": ProtobufDataManager.shared.areUserScriptsDisabled(onHost: host)
            ])
        }
    }

    private static func handleSetUserScriptSiteDisabledState(message: [String: Any?], context: NSExtensionContext) {
        guard let scriptIDString = message["scriptId"] as? String,
              let scriptID = UUID(uuidString: scriptIDString),
              let host = message["host"] as? String
        else {
            reply(context, ["ok": false, "error": "Missing userscript site setting payload"])
            return
        }

        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            let ok = await manager.setUserScript(
                withId: scriptID,
                disabledOnHost: host,
                disabled: disabled,
                includingParents: true
            )
            reply(context, ok
                ? ["ok": true]
                : ["ok": false, "error": "Userscript not found"])
        }
    }

    private static func withAuthorizedUserScriptStorage(
        message: [String: Any?],
        context: NSExtensionContext,
        operation: @escaping @MainActor (String, String) async -> (ok: Bool, error: String?)
    ) {
        guard let scriptID = message["scriptId"] as? String, let key = message["key"] as? String else {
            reply(context, ["ok": false, "error": "Missing userscript storage payload"])
            return
        }
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            guard let scriptUUID = UUID(uuidString: scriptID),
                  let script = manager.userScript(withId: scriptUUID),
                  script.usesGMStorage,
                  scriptAllowsFrame(script, message: message, manager: manager) else {
                reply(context, ["ok": false, "error": "Userscript storage is not authorized"])
                return
            }
            let result = await operation(scriptID, key)
            reply(context, result.ok ? ["ok": true] : ["ok": false, "error": result.error ?? "Failed to persist userscript storage"])
        }
    }

    private static func handleSetUserScriptStorageValue(message: [String: Any?], context: NSExtensionContext) {
        guard let rawValue = message["rawValue"] as? String else {
            reply(context, ["ok": false, "error": "Missing userscript storage payload"])
            return
        }
        withAuthorizedUserScriptStorage(message: message, context: context) { scriptID, key in
            await UserScriptStorageManager.shared.setSerializedValue(rawValue, forKey: key, scriptID: scriptID)
        }
    }

    private static func handleDeleteUserScriptStorageValue(message: [String: Any?], context: NSExtensionContext) {
        withAuthorizedUserScriptStorage(message: message, context: context) { scriptID, key in
            await UserScriptStorageManager.shared.deleteValue(forKey: key, scriptID: scriptID)
        }
    }

    @MainActor
    private static func scriptAllowsFrame(
        _ script: UserScript,
        message: [String: Any?],
        manager: UserScriptManager
    ) -> Bool {
        guard let pageURL = (message["pageURL"] as? String) ?? (message["url"] as? String),
              let host = URL(string: pageURL)?.host else { return false }
        return UserScriptFrameAuthorization.allows(
            script, pageURL: pageURL,
            isTopFrame: message["isTopFrame"] as? Bool == true,
            disabledOnSite: manager.isUserScript(script, disabledOnHost: host),
            paused: BlockingPauseStore.isPaused(.userScripts)
        )
    }

    @MainActor
    private static func requestPolicy(message: [String: Any?]) async -> UserScriptConnectPolicy? {
        guard let id = message["scriptId"] as? String, let scriptID = UUID(uuidString: id),
              let pageURL = message["pageURL"] as? String,
              let page = URL(string: pageURL),
              ["http", "https"].contains(page.scheme?.lowercased() ?? ""),
              !BlockingPauseStore.isPaused(.userScripts) else { return nil }
        let manager = activeUserScriptManager
        await manager.refreshFromDiskForExecution()
        guard let script = manager.userScript(withId: scriptID),
              !script.isUserStyle, script.allowsGMXMLHttpRequest,
              scriptAllowsFrame(script, message: message, manager: manager) else { return nil }
        return UserScriptConnectPolicy(
            entries: script.connect, pageURL: page,
            pageSite: page.host.flatMap { WBEngine.registrableDomain(of: $0) }
        )
    }

    private static func handleUserScriptRequestPolicy(message: [String: Any?], context: NSExtensionContext) {
        Task { @MainActor in
            guard let policy = await requestPolicy(message: message) else {
                reply(context, ["ok": false])
                return
            }
            reply(context, ["ok": true, "connect": policy.entries])
        }
    }

    private static func handleNativeGMXmlhttpRequest(message: [String: Any?], context: NSExtensionContext) {
        guard let urlString = message["url"] as? String,
              let url = URL(string: urlString)
        else {
            reply(context, ["error": "Missing or invalid URL"])
            return
        }

        let method = ((message["method"] as? String) ?? "GET")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let rawHeaders = message["headers"] as? [String: Any] ?? [:]
        guard rawHeaders.count <= maximumGMXHRHeaders else {
            reply(context, ["error": "Too many request headers"])
            return
        }
        let headers = rawHeaders.reduce(into: [String: String]()) { partial, entry in
            partial[entry.key] = String(describing: entry.value)
        }
        let bodyData: Data?
        if let bodyBase64 = message["bodyBase64"] as? String {
            guard (bodyBase64.utf8.count * 3) / 4 <= maximumGMXHRRequestBodyBytes + 3 else {
                reply(context, ["error": "Request body is too large"])
                return
            }
            guard let decoded = Data(base64Encoded: bodyBase64) else {
                reply(context, ["error": "Invalid base64 request body"])
                return
            }
            guard decoded.count <= maximumGMXHRRequestBodyBytes else {
                reply(context, ["error": "Request body is too large"])
                return
            }
            bodyData = decoded
        } else if let body = message["body"] as? String {
            guard body.utf8.count <= maximumGMXHRRequestBodyBytes else {
                reply(context, ["error": "Request body is too large"])
                return
            }
            bodyData = Data(body.utf8)
        } else {
            bodyData = nil
        }
        let anonymous = message["anonymous"] as? Bool ?? false
        let responseType = ((message["responseType"] as? String) ?? "text")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let overrideMimeType = (message["overrideMimeType"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let timeoutMilliseconds = message["timeout"] as? Double
            ?? (message["timeout"] as? Int).map(Double.init)
            ?? 0

        Task { @MainActor in
            guard let policy = await requestPolicy(message: message), policy.allows(url) else {
                reply(context, ["error": "GM_xmlhttpRequest blocked by @connect"])
                return
            }
            let result = await performNativeGMXmlhttpRequest(
                policy: policy,
                redirect: message["redirect"] as? String ?? "follow",
                url: url,
                method: method.isEmpty ? "GET" : method,
                headers: headers,
                bodyData: bodyData,
                anonymous: anonymous,
                responseType: responseType,
                overrideMimeType: overrideMimeType,
                timeoutMilliseconds: timeoutMilliseconds
            )
            reply(context, result)
        }
    }

    private static func performNativeGMXmlhttpRequest(
        policy: UserScriptConnectPolicy,
        redirect: String,
        url: URL,
        method: String,
        headers: [String: String],
        bodyData: Data?,
        anonymous: Bool,
        responseType: String,
        overrideMimeType: String?,
        timeoutMilliseconds: Double
    ) async -> [String: Any?] {
        let timeoutSeconds = timeoutMilliseconds > 0 ? max(timeoutMilliseconds / 1000, 0.1) : 30
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
        request.httpMethod = method
        headers.forEach { key, value in
            if !anonymous || key.caseInsensitiveCompare("Cookie") != .orderedSame {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        request.httpShouldHandleCookies = false
        if let bodyData, !bodyData.isEmpty, method != "GET", method != "HEAD" {
            request.httpBody = bodyData
        }

        do {
            let (httpResponse, data) = try await GMBoundedResponseLoader.load(
                request,
                configuration: gmDefaultConfiguration,
                redirects: GMRedirectPolicyDelegate(policy: policy, redirect: redirect),
                maximumBytes: maximumGMXHRResponseBytes
            )
            let expectedLength = httpResponse.expectedContentLength

            let responseHeaders = httpResponse.allHeaderFields
                .compactMap { entry -> String? in
                    guard let key = entry.key as? String else { return nil }
                    return "\(key): \(String(describing: entry.value))"
                }
                .joined(separator: "\r\n")
            let isBinaryResponse = nativeGMXmlhttpResponseIsBinary(responseType)
            let responseText = isBinaryResponse ? "" : decodeNativeGMXmlhttpResponseText(data, overrideMimeType: overrideMimeType, response: httpResponse)
            let responseLength = data.count
            let responseTotal = expectedLength > 0 ? expectedLength : Int64(responseLength)

            return [
                "status": httpResponse.statusCode,
                "statusText": HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode),
                "responseHeaders": responseHeaders,
                "responseText": responseText,
                "response": nativeGMXmlhttpResponseObject(data: data, responseText: responseText, responseType: responseType),
                "responseBase64": isBinaryResponse ? data.base64EncodedString() : nil,
                "responseMimeType": httpResponse.mimeType ?? "",
                "responseLength": responseLength,
                "responseTotal": responseTotal,
                "finalUrl": httpResponse.url?.absoluteString ?? url.absoluteString
            ]
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    private static func nativeGMXmlhttpResponseObject(
        data: Data,
        responseText: String,
        responseType: String
    ) -> Any? {
        if responseType == "json" {
            return try? JSONSerialization.jsonObject(with: data, options: [])
        }
        if nativeGMXmlhttpResponseIsBinary(responseType) {
            return nil
        }
        return responseText
    }

    private static func nativeGMXmlhttpResponseIsBinary(_ responseType: String) -> Bool {
        responseType == "blob" || responseType == "arraybuffer"
    }

    private static func decodeNativeGMXmlhttpResponseText(
        _ data: Data,
        overrideMimeType: String?,
        response: HTTPURLResponse
    ) -> String {
        let charset = charsetName(from: overrideMimeType)
            ?? charsetName(from: response.value(forHTTPHeaderField: "Content-Type"))
        if let charset, let encoding = stringEncoding(forCharset: charset),
           let decoded = String(data: data, encoding: encoding) {
            return decoded
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func charsetName(from contentType: String?) -> String? {
        guard let contentType else { return nil }
        return contentType
            .split(separator: ";")
            .compactMap { part -> String? in
                let pieces = part.split(separator: "=", maxSplits: 1)
                guard pieces.count == 2,
                      pieces[0].trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare("charset") == .orderedSame
                else { return nil }
                return pieces[1]
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
            }
            .first
    }

    private static func stringEncoding(forCharset charset: String) -> String.Encoding? {
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        if cfEncoding != kCFStringEncodingInvalidId {
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        }

        switch charset.lowercased() {
        case "latin1", "latin-1":
            return .isoLatin1
        default:
            return nil
        }
    }

    private static func handleSyncZapperRules(message: [String: Any?], context: NSExtensionContext) {
        let hostname = (message["hostname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hostname.isEmpty else {
            reply(context, ["ok": false, "error": "Missing hostname"])
            return
        }

        Task { @MainActor in
            _ = await freshDataManager()

            // A delta touches only the selectors that changed, so a tab with a
            // stale list cannot wipe out rules added elsewhere (Share Sheet, another tab).
            let added = message["added"] as? [String]
            let removed = message["removed"] as? [String]
            let rules: [String]?
            if added != nil || removed != nil {
                rules = await ProtobufDataManager.shared.applyZapperRuleDelta(
                    forHost: hostname, added: added ?? [], removed: removed ?? [])
            } else {
                let incoming = message["rules"] as? [String] ?? []
                rules = await ProtobufDataManager.shared.synchronizeZapperRules(forHost: hostname, rules: incoming)
            }
            if let rules {
                reply(context, ["ok": true, "rules": rules])
            } else {
                reply(context, ["ok": false, "error": "Failed to save zapper rules"])
            }
        }
    }

    private static func handleGetZapperRules(message: [String: Any?], context: NSExtensionContext) {
        let hostname = (message["hostname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hostname.isEmpty else {
            reply(context, ["ok": false, "error": "Missing hostname", "rules": [String]()])
            return
        }

        Task { @MainActor in
            let rules = await getZapperRules(hostname: hostname)
            reply(context, rules)
        }
    }

    @MainActor
    private static func zapperRulesPayload(hostname: String, manager: ProtobufDataManager) -> [String: Any] {
        ["ok": true, "rules": manager.getZapperRules(forHost: hostname),
         "inheritedRules": manager.getInheritedZapperRules(forHost: hostname),
         // The site switch and the global pause stay separate. Folding the pause
         // into `disabled` made the popup and page cache read the site as off
         // after a resume committed between two native reads.
         "disabled": manager.isZapperDisabled(forHost: hostname),
         "paused": BlockingPauseStore.isPaused(.elementZapper)]
    }

    @MainActor
    private static func getZapperRules(hostname: String) async -> [String: Any] {
        let manager = await freshDataManager()
        return zapperRulesPayload(hostname: hostname, manager: manager)
    }

    private static func handleSetSiteZapperDisabled(message: [String: Any?], context: NSExtensionContext) {
        let hostname = (message["hostname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hostname.isEmpty else {
            reply(context, ["ok": false, "error": "Missing hostname"])
            return
        }

        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            _ = await freshDataManager()
            await ProtobufDataManager.shared.setZapperRulesDisabled(disabled, forHost: hostname)
            reply(context, [
                "ok": true,
                "disabled": ProtobufDataManager.shared.isZapperDisabled(forHost: hostname),
            ])
        }
    }

    @MainActor
    private static func noAutoplayStatePayload(for host: String, manager: ProtobufDataManager) -> [String: Any] {
        // With a host, `enabled` becomes the effective per-site answer
        // (gate armed) and `siteAllowed` its complement, so the gate and
        // popup need no knowledge of the override lists (#835). Without a
        // host the global switch is reported as before.
        let allPaused = BlockingPauseStore.pausedComponents() == .all
        let effectiveBlocked = !allPaused && (host.isEmpty
            ? manager.isNoAutoplayEnabled
            : !manager.isAutoplayAllowed(onHost: host))
        let overrideState = host.isEmpty ? "none" : manager.autoplayOverrideState(onHost: host)
        return [
            "enabled": effectiveBlocked,
            "siteAllowed": !host.isEmpty && !effectiveBlocked,
            "globalEnabled": manager.isNoAutoplayEnabled,
            "overrideState": overrideState,
            // Whether any site blocks autoplay; the extension loads its
            // No Autoplay scripts only then.
            "active": !allPaused && (manager.isNoAutoplayEnabled || !manager.noAutoplayBlockedSites.isEmpty),
        ]
    }

    private static func handleGetNoAutoplayState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        Task { @MainActor in
            let manager = await freshDataManager()
            reply(context, noAutoplayStatePayload(for: host, manager: manager))
        }
    }

    private static func handleGetGlobalPrivacyControlState(context: NSExtensionContext) {
        Task { @MainActor in
            _ = await freshDataManager()
            reply(context, [
                "enabled": ProtobufDataManager.shared.isGlobalPrivacyControlEnabled
                    && !ProtobufDataManager.safariHasGlobalPrivacyControl,
            ])
        }
    }

    @MainActor
    private static func dynamicScriptsStatePayload(manager: ProtobufDataManager) -> [String: Any] {
        let userScriptsPaused = BlockingPauseStore.isPaused(.userScripts)
        let userScripts: [UserScript]
        if userScriptsPaused {
            userScripts = []
        } else {
            #if DEBUG
            if let override = userScriptManagerOverrideForTesting {
                userScripts = override.userScripts
            } else {
                userScripts = manager.getUserScripts(includePersistedContent: false)
            }
            #else
            userScripts = manager.getUserScripts(includePersistedContent: false)
            #endif
        }
        let hasEnabledUserScripts = userScripts.contains(where: \.isEnabled)

        var redirectGuardActive = false
        var redirectGuardOnlySelected = false
        var redirectGuardAllowedHosts: [String] = []
        var redirectGuardExcludedHosts: [String] = []
        if BuiltInUserScripts.supportsNavigationAPI,
           let redirectGuardScript = userScripts.first(where: {
               $0.isEnabled && !$0.isLocal && $0.url?.absoluteString == BuiltInUserScripts.redirectGuardURL
           }) {
            let siteAccess = manager.userScriptSiteAccess(forScriptID: redirectGuardScript.id.uuidString)
            let disabledHosts = manager.getUserScriptDisabledHosts()[redirectGuardScript.id.uuidString] ?? []
            let combinedExcluded = Set(
                (disabledHosts + manager.userScriptsDisabledSites + manager.disabledSites)
                    .compactMap { DisabledSitesNormalizer.normalizedDomain($0) }
            )
            redirectGuardExcludedHosts = Array(combinedExcluded).sorted()
            redirectGuardOnlySelected = siteAccess.onlySelectedSites
            if siteAccess.onlySelectedSites {
                redirectGuardAllowedHosts = Array(Set(
                    siteAccess.hosts.compactMap { DisabledSitesNormalizer.normalizedDomain($0) }
                )).sorted()
                redirectGuardActive = !redirectGuardAllowedHosts.isEmpty
            } else {
                redirectGuardActive = true
            }
        }

        let zapperPaused = BlockingPauseStore.isPaused(.elementZapper)
        let activeZapperHosts: [String]
        if zapperPaused {
            activeZapperHosts = []
        } else {
            activeZapperHosts = Array(Set(
                manager.getActiveZapperRulesByHost().keys
                    .map { ZapperContentBlockerRuleGenerator.scope(forHost: $0) }
                    .filter { !$0.isEmpty }
            )).sorted()
        }
        let hasAnyZapperHostState = !manager.getZapperDomains().isEmpty
        let filtersPaused = BlockingPauseStore.isPaused(.filters)
        let warmDisabledHosts = Array(Set(
            (manager.disabledSites + manager.filterDisabledSites)
                .compactMap { DisabledSitesNormalizer.normalizedDomain($0) }
        )).sorted()
        let warmFilterStateKey = filtersPaused
            ? "paused"
            : warmDisabledHosts.joined(separator: ",")
        return [
            "ok": true,
            "userScriptsActive": hasEnabledUserScripts,
            "redirectGuardActive": redirectGuardActive,
            "redirectGuardOnlySelected": redirectGuardOnlySelected,
            "redirectGuardAllowedHosts": redirectGuardAllowedHosts,
            "redirectGuardExcludedHosts": redirectGuardExcludedHosts,
            "zapperActive": !activeZapperHosts.isEmpty,
            "zapperHosts": activeZapperHosts,
            "zapperPaused": zapperPaused,
            "hasAnyZapperHostState": hasAnyZapperHostState,
            "filtersPaused": filtersPaused,
            "warmFilterStateKey": warmFilterStateKey,
        ]
    }

    private static func handleGetDynamicScriptsState(context: NSExtensionContext) {
        Task { @MainActor in
            let manager = await freshDataManager()
            reply(context, dynamicScriptsStatePayload(manager: manager).mapValues { Optional($0) })
        }
    }

    private static func handleGetExtensionStartupState(message: [String: Any?], context: NSExtensionContext) {
        let knownRPVersion = message["knownRemoveParamVersion"] as? String
        let knownDSVersion = message["knownDisabledSitesVersion"] as? String
        let knownBCVersion = message["knownBlockedCountVersion"] as? String
        let includeBlockedCount = message["includeBlockedCount"] as? Bool ?? false
        let rpLimit = message["removeParamLimit"] as? Int ?? 250
        let dsLimit = message["disabledSitesLimit"] as? Int ?? 250
        let bcLimit = message["blockedCountLimit"] as? Int ?? 1000
        let groupIdentifier = GroupIdentifier.shared.value
        Task { @MainActor in
            let manager = await freshDataManager()
            let dynamicScripts = dynamicScriptsStatePayload(manager: manager)
            let noAutoplay = noAutoplayStatePayload(for: "", manager: manager)
            let globalPrivacyControl: [String: Any] = [
                "enabled": manager.isGlobalPrivacyControlEnabled && !ProtobufDataManager.safariHasGlobalPrivacyControl,
            ]
            let filtersPaused = BlockingPauseStore.isPaused(.filters)
            let bcEnabled = manager.isBlockedRequestCountEnabled && !filtersPaused

            let dnrTask = Task.detached(priority: .userInitiated) { () -> (removeParam: [String: Any], disabledSites: [String: Any], blockedCount: [String: Any]?) in
                let rpPayload: [String: Any]
                let dsPayload: [String: Any]
                if filtersPaused {
                    rpPayload = RemoveParamDNRRuleGenerator.emptyRulesPayload(
                        offset: 0,
                        limit: rpLimit,
                        knownVersion: knownRPVersion
                    )
                    dsPayload = RemoveParamDNRRuleGenerator.emptyDisabledSiteRulesPayload(
                        offset: 0,
                        limit: dsLimit,
                        knownVersion: knownDSVersion
                    )
                } else {
                    rpPayload = RemoveParamDNRRuleGenerator.loadRulesPayload(
                        groupIdentifier: groupIdentifier,
                        offset: 0,
                        limit: rpLimit,
                        knownVersion: knownRPVersion
                    )
                    dsPayload = RemoveParamDNRRuleGenerator.loadDisabledSiteRulesPayload(
                        groupIdentifier: groupIdentifier,
                        offset: 0,
                        limit: dsLimit,
                        knownVersion: knownDSVersion
                    )
                }
                let bcPayload = includeBlockedCount
                    ? RemoveParamDNRRuleGenerator.loadBlockedCountRulesPayload(
                        groupIdentifier: groupIdentifier,
                        enabled: bcEnabled,
                        offset: 0,
                        limit: bcLimit,
                        knownVersion: knownBCVersion
                    )
                    : nil
                return (rpPayload, dsPayload, bcPayload)
            }
            let dnrPayloads = await dnrTask.value
            var result: [String: Any?] = [
                "ok": true,
                "dynamicScripts": dynamicScripts,
                "noAutoplay": noAutoplay,
                "globalPrivacyControl": globalPrivacyControl,
                "removeParamDNR": dnrPayloads.removeParam,
                "disabledSitesDNR": dnrPayloads.disabledSites,
                "searchRedirects": filtersPaused
                    ? []
                    : RegexRedirectPreference.safariAddressBarRedirectEntries(groupIdentifier: groupIdentifier),
            ]
            if let bcPayload = dnrPayloads.blockedCount {
                result["blockedCountDNR"] = bcPayload
            }
            reply(context, result)
        }
    }

    private static func handleSetNoAutoplayEnabled(message: [String: Any?], context: NSExtensionContext) {
        let enabled = message["enabled"] as? Bool ?? false
        Task { @MainActor in
            _ = await freshDataManager()
            let persisted = await ProtobufDataManager.shared.setNoAutoplayEnabled(enabled)
            var payload: [String: Any?] = [
                "ok": persisted,
                "enabled": ProtobufDataManager.shared.isNoAutoplayEnabled,
            ]
            if !persisted {
                payload["error"] = "Failed to save"
            }
            reply(context, payload)
        }
    }

    private static func handleSetNoAutoplaySiteAllowed(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !host.isEmpty else {
            reply(context, ["ok": false, "error": "Missing host"])
            return
        }

        guard DisabledSitesNormalizer.normalizedDomain(host) != nil else {
            reply(context, ["ok": false, "error": "Invalid host"])
            return
        }

        let reset = message["reset"] as? Bool ?? false
        let allowed = message["allowed"] as? Bool ?? false
        Task { @MainActor in
            _ = await freshDataManager()
            let persisted = reset
                ? await ProtobufDataManager.shared.clearAutoplayOverride(onHost: host, includingParents: true)
                : await ProtobufDataManager.shared.setAutoplayAllowed(allowed, onHost: host)
            let siteAllowed = ProtobufDataManager.shared.isAutoplayAllowed(onHost: host)
            var payload: [String: Any?] = [
                "ok": persisted,
                "enabled": !siteAllowed,
                "siteAllowed": siteAllowed,
                "globalEnabled": ProtobufDataManager.shared.isNoAutoplayEnabled,
                "overrideState": ProtobufDataManager.shared.autoplayOverrideState(onHost: host),
            ]
            if !persisted {
                payload["error"] = "Failed to save"
            }
            reply(context, payload)
        }
    }

    private static func handleValidateUserScriptExecution(
        message: [String: Any?],
        context: NSExtensionContext
    ) {
        guard let requests = message["scripts"] as? [[String: Any]],
              !requests.isEmpty, requests.count <= 256 else {
            reply(context, ["ok": false])
            return
        }
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            // One authoritative snapshot authorizes the batch. No suspension occurs
            // between the revision, frame and digest checks for its members.
            let isPaused = BlockingPauseStore.isPaused(.userScripts)
            let currentRevision = manager.payloadMutationRevision
            let results = requests.map { request -> [String: Any] in
                guard !isPaused,
                      let scriptIDString = request["scriptId"] as? String,
                      let scriptID = UUID(uuidString: scriptIDString),
                      let pageURL = message["url"] as? String,
                      let revision = request["payloadRevision"] as? Int, revision >= 0,
                      UInt64(revision) == currentRevision,
                      let script = manager.userScript(withId: scriptID),
                      scriptAllowsFrame(script, message: message, manager: manager) else {
                    return ["ok": false, "error": "userscript-state-changed",
                            "payloadRevision": currentRevision]
                }
                if request.keys.contains("contentDigest") {
                    let expectedDigest: String?
                    if script.isUserStyle {
                        expectedDigest = UserStyleSupport.effectiveCSS(
                            forContent: script.content,
                            compiledBody: script.compiledStyleBody,
                            url: pageURL
                        ).map { UserStylePreprocessorService.digest($0) }
                    } else if let runtimePrefix = runtimeConfigurationPrefix(for: script) {
                        expectedDigest = userScriptPreparedPayloadCache.payload(
                            for: script,
                            payloadRevision: currentRevision,
                            runtimePrefix: runtimePrefix
                        ).contentDigest(from: script.content)
                    } else {
                        expectedDigest = nil
                    }
                    guard let expectedDigest,
                          let digest = request["contentDigest"] as? String,
                          digest == expectedDigest else {
                        return ["ok": false, "error": "userscript-integrity-mismatch",
                                "payloadRevision": currentRevision]
                    }
                }
                return ["ok": true, "payloadRevision": currentRevision]
            }
            reply(context, ["results": results])
        }
    }

    private static func handleUserScriptChunkRequest(
        message: [String: Any?],
        context: NSExtensionContext,
        kind: UserScriptChunkKind
    ) {
        guard let scriptIdString = message["scriptId"] as? String, let scriptId = UUID(uuidString: scriptIdString) else {
            reply(context, ["error": "Missing or invalid scriptId"])
            return
        }

        let chunkIndex = message["chunkIndex"] as? Int ?? 0
        let requestedChunkSize = message["chunkSize"] as? Int ?? 512 * 1024
        let chunkSize = min(requestedChunkSize, 512 * 1024)

        if chunkIndex < 0 || requestedChunkSize <= 0 || requestedChunkSize > 512 * 1024 {
            reply(context, ["error": "Invalid chunkIndex/chunkSize"])
            return
        }

        let resourceName: String?
        switch kind {
        case .content:
            resourceName = nil
        case .resource:
            resourceName = message["resourceName"] as? String
            if resourceName == nil || resourceName?.isEmpty == true {
                reply(context, ["error": "Missing resourceName"])
                return
            }
        }

        Task { @MainActor in
            guard !BlockingPauseStore.isPaused(.userScripts) else {
                reply(context, ["error": "Requested content not available"])
                return
            }
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            guard let requestedRevision = message["payloadRevision"] as? Int,
                  requestedRevision >= 0,
                  UInt64(requestedRevision) == manager.payloadMutationRevision else {
                reply(context, [
                    "error": "userscript-state-changed",
                    "payloadRevision": manager.payloadMutationRevision
                ])
                return
            }
            let payloadRevision = UInt64(requestedRevision)
            guard let pageURL = message["url"] as? String, !pageURL.isEmpty,
                  let script = manager.userScript(withId: scriptId),
                  scriptAllowsFrame(script, message: message, manager: manager) else {
                reply(context, ["error": "Userscript is no longer enabled for this page"])
                return
            }

            let data: Data?
            switch kind {
            case .content:
                if script.isUserStyle {
                    let compiledBody = script.compiledStyleBody
                    let artifactIdentity: String = {
                        guard let compiledBody,
                              let style = UserStyleSupport.parsed(from: script.content, compiledBody: nil, compileSource: false),
                              let revision = UserStylePreprocessorService.compilerRevision(for: style.preprocessor)
                        else { return "none" }
                        return "\(revision):\(UserStylePreprocessorService.digest(compiledBody))"
                    }()
                    let key = "content:\(scriptId.uuidString):\(pageURL):\(artifactIdentity)"
                    data = userScriptPayloadDataCache.data(for: key, source: script.content) { source in
                        UserStyleSupport.effectiveCSS(forContent: source, compiledBody: compiledBody, url: pageURL)
                    }
                } else {
                    let runtimePrefix = runtimeConfigurationPrefix(for: script)
                    let prepared = userScriptPreparedPayloadCache.payload(
                        for: script,
                        payloadRevision: payloadRevision,
                        runtimePrefix: runtimePrefix
                    )
                    // App settings can change while the script source stays the same.
                    let cacheKey = "content:\(scriptId.uuidString)"
                    let key = runtimePrefix != nil
                        ? "\(cacheKey):configured-\(prepared.contentDigest(from: script.content))"
                        : cacheKey
                    data = userScriptPayloadDataCache.data(for: key, source: script.content) { source in
                        prepared.materializeContent(from: source)
                    }
                }
            case .resource:
                // Lazily populate missing resources for scripts installed before caching existed.
                let text = await manager.ensureResourceContent(
                    forScriptId: scriptId,
                    resourceName: resourceName!
                )
                data = text.flatMap {
                    userScriptPayloadDataCache.data(
                        for: "resource:\(scriptId.uuidString):\(resourceName!)",
                        source: $0
                    )
                }
            }

            guard let data, !data.isEmpty else {
                reply(context, ["error": "Requested content not available"])
                return
            }
            guard payloadRevision == manager.payloadMutationRevision else {
                reply(context, ["error": "userscript-state-changed", "payloadRevision": manager.payloadMutationRevision])
                return
            }
            let fullChunks = data.count / chunkSize
            let remainderChunk = data.count % chunkSize == 0 ? 0 : 1
            let (totalChunks, totalOverflow) = fullChunks.addingReportingOverflow(remainderChunk)
            guard !totalOverflow, totalChunks > 0, chunkIndex < totalChunks else {
                reply(context, ["error": "chunkIndex out of range", "totalChunks": totalOverflow ? 0 : totalChunks])
                return
            }

            let (start, startOverflow) = chunkIndex.multipliedReportingOverflow(by: chunkSize)
            let (proposedEnd, endOverflow) = start.addingReportingOverflow(chunkSize)
            guard !startOverflow, start < data.count else {
                reply(context, ["error": "chunkIndex out of range", "totalChunks": totalChunks])
                return
            }
            let end = endOverflow ? data.count : min(proposedEnd, data.count)
            let chunkData = data.subdata(in: start..<end)

            var responsePayload: [String: Any] = [
                "scriptId": scriptId.uuidString,
                "chunkIndex": chunkIndex,
                "totalChunks": totalChunks,
                "payloadRevision": payloadRevision,
                "chunk": chunkData.base64EncodedString()
            ]
            if let resourceName {
                responsePayload["resourceName"] = resourceName
            }

            reply(context, responsePayload)
        }
    }
}
