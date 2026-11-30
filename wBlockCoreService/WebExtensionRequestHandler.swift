//
//  WebExtensionRequestHandler.swift
//  safari-blocker
//
//  Created by Andrey Meshkov on 11/04/2025.
//

import Foundation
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
    #if DEBUG
    @MainActor static var userScriptManagerOverrideForTesting: UserScriptManager?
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
    private static let maximumGMXHRRequestBodyBytes = 2 * 1024 * 1024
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
        await ProtobufDataManager.shared.waitUntilLoaded()
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        return ProtobufDataManager.shared.disabledSites
    }

    /// Normalized union used exclusively for content filtering and RemoveParam.
    @MainActor
    private static func currentFilterDisabledSites() async -> [String] {
        await ProtobufDataManager.shared.waitUntilLoaded()
        _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
        return DisabledSitesNormalizer.effectiveFilterDisabledDomains(
            master: ProtobufDataManager.shared.disabledSites,
            filterOnly: ProtobufDataManager.shared.filterDisabledSites
        )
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
            case "resumeBlocking":
                handleResumeBlocking(context: context)
                return
            case "openApp":
                handleOpenApp(context: context)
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
                handleSetSiteFilterDisabledState(message: message!, context: context, allComponents: true)
                return
            case "setSiteFilterDisabledState":
                handleSetSiteFilterDisabledState(message: message!, context: context)
                return
            case "setSiteDisabledState":
                handleSetSiteDisabledState(message: message!, context: context)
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
                       let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value) {
                        // A cold call reads and decodes the page rules; keep it
                        // off the main actor, as the engine lookup is.
                        clean = await Task.detached(priority: .userInitiated) {
                            RemoveParamDNRRuleGenerator.cleanSavedPageURL(original, containerURL: container)
                        }.value
                    }
                    context.completeRequest(returningItems: [createResponse(with: ["ok": true, "cleanUrl": clean])])
                }
                return
            case "getRemoveParamDNRRules":
                handleGetRemoveParamDNRRules(message: message!, context: context)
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
                        let disabledSites = await currentFilterDisabledSites()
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
                                if !CosmeticFilteringPreference.isEnabled(onHost: site.host ?? "") {
                                    payload["css"] = []
                                    payload["styles"] = []
                                    payload["procedural"] = []
                                }
                                message?["payload"] = payload
                            } else {
                                message?["payload"] = nil
                            }
                        }
                    }

                    if message?["includeUserScripts"] as? Bool == true, let request = message {
                        message?["zapper"] = await getZapperRules(hostname: url.host ?? "")
                        let scripts = await getUserScripts(message: request)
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
                        let response = createResponse(with: safeMessage)
                        context.completeRequest(returningItems: [response], completionHandler: nil)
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
            let response = createResponse(with: safeMessage)
            context.completeRequest(returningItems: [response], completionHandler: nil)
        } else {
            context.completeRequest(returningItems: [], completionHandler: nil)
        }
    }

    // The engine is replaced by atomic rename, so reading it takes no app group
    // flock and needs no suspension shield.
    private static func lookupEnginePayload(url: URL, topURL: URL?) -> (payload: [String: Any]?, error: String?) {
        do {
            guard var payload = try FilterEngineStore.lookup(url: url, topURL: topURL, groupIdentifier: GroupIdentifier.shared.value) else {
                return (nil, "No filter engine published")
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

        os_log(
            .info,
            "Received message from browser.runtime.sendNativeMessage: %@ (profile: %@)",
            String(describing: message),
            profile?.uuidString ?? "none"
        )

        if message is [String: Any?] {
            return message as? [String: Any?]
        }

        return nil
    }

    private enum UserScriptChunkKind {
        case content
        case resource
    }

    private static func handleGetSiteDisabledState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if host.isEmpty {
            let response = createResponse(with: ["disabled": false])
            context.completeRequest(returningItems: [response])
            return
        }

        Task { @MainActor in
            let disabledSites = await currentDisabledSites()
            let disabled = HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)
            let response = createResponse(with: ["disabled": disabled])
            context.completeRequest(returningItems: [response])
        }
    }

    /// Content Filtering switch in the popup (#835). It only touches the
    /// filter-only list, so userscripts and the zapper keep running; the
    /// master whitelist stays reachable from Site Settings for whole-site opt out.
    private static func handleGetSiteFilterDisabledState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !host.isEmpty else {
            context.completeRequest(returningItems: [createResponse(with: ["disabled": false, "whitelisted": false])])
            return
        }
        Task { @MainActor in
            let master = await currentDisabledSites()
            let filterOnly = await currentFilterDisabledSites()
            let response = createResponse(with: [
                "disabled": HostMatcher.isHostDisabled(host: host, disabledSites: filterOnly),
                "whitelisted": HostMatcher.isHostDisabled(host: host, disabledSites: master),
                "allDisabled": ProtobufDataManager.shared.areAllSiteComponentsDisabled(onHost: host)
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleSetSiteFilterDisabledState(message: [String: Any?], context: NSExtensionContext, allComponents: Bool = false) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let disabled = message["disabled"] as? Bool ?? false
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            context.completeRequest(returningItems: [createResponse(with: ["disabled": false, "error": "Invalid host"])])
            return
        }

        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            if allComponents && (BlockingPauseStore.isPaused()
                || HostMatcher.isHostDisabled(host: normalizedHost, disabledSites: ProtobufDataManager.shared.disabledSites)) {
                context.completeRequest(returningItems: [createResponse(with: ["ok": false, "error": "Site controls are locked"])])
                return
            }
            var list = ProtobufDataManager.shared.filterDisabledSites
            let previousList = list
            ProtobufDataManager.setSiteDisabled(disabled, onHost: normalizedHost, in: &list, includingParents: true)
            guard allComponents || list != previousList else {
                let response = createResponse(with: [
                    "disabled": HostMatcher.isHostDisabled(host: host, disabledSites: list),
                    "changed": false,
                    "reloadDurationMs": 0,
                    "reloadedTargets": 0,
                    "skippedTargets": 0,
                    "failedTargets": 0,
                    "requiresFullApply": false
                ])
                context.completeRequest(returningItems: [response])
                return
            }

            let groupID = GroupIdentifier.shared.value
            ContentBlockerService.markDisabledSitesApplyStarted(groupIdentifier: groupID)
            defer { ContentBlockerService.markDisabledSitesApplyFinished(groupIdentifier: groupID) }

            if allComponents {
                guard await ProtobufDataManager.shared.setAllSiteComponentsDisabled(disabled, onHost: normalizedHost) else {
                    context.completeRequest(returningItems: [createResponse(with: ["ok": false, "error": "Failed to save site settings"])])
                    return
                }
            } else {
                await ProtobufDataManager.shared.setFilterDisabledDomains(list)
            }

            let selectedFilters = ProtobufDataManager.shared.getFilterLists().filter { $0.isSelected }
            let effectiveDisabledSites = await currentFilterDisabledSites()
            let blockedCount = ProtobufDataManager.shared.isBlockedRequestCountEnabled
            // Regenerate DNR rules concurrently with the content blocker reload and
            // wait for both so popup cache-clear and tab reload see the updated files.
            let dnrTask = Task.detached(priority: .userInitiated) {
                do {
                    _ = try RemoveParamDNRRuleGenerator.saveRules(
                        for: selectedFilters,
                        disabledSites: effectiveDisabledSites,
                        blockedCount: blockedCount,
                        groupIdentifier: GroupIdentifier.shared.value
                    )
                } catch {
                    os_log(.error, "Failed to refresh removeparam DNR rules for filter-disabled site change: %@", error.localizedDescription)
                }
            }

            #if os(macOS)
            let platform: Platform = .macOS
            #else
            let platform: Platform = .iOS
            #endif
            let applyStart = Date()
            let summary = await Task.detached(priority: .userInitiated) {
                await applyDisabledSitesFastPath(disabledSites: effectiveDisabledSites, platform: platform)
            }.value
            await dnrTask.value
            let response = createResponse(with: [
                "ok": true,
                "disabled": disabled,
                "changed": true,
                "reloadDurationMs": Int(Date().timeIntervalSince(applyStart) * 1000),
                "reloadedTargets": summary.reloadedTargets,
                "skippedTargets": summary.skippedTargets,
                "failedTargets": summary.failedTargets,
                "requiresFullApply": summary.requiresFullApply
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleGetSiteCosmeticFilteringState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let globalEnabled = CosmeticFilteringPreference.isEnabled()
        let enabled = host.isEmpty
            ? globalEnabled
            : CosmeticFilteringPreference.isEnabled(onHost: host)
        context.completeRequest(returningItems: [createResponse(with: [
            "ok": true,
            "enabled": enabled,
            "globalEnabled": globalEnabled
        ])])
    }

    private static func handleSetSiteCosmeticFilteringState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let enabled = message["enabled"] as? Bool ?? true
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            context.completeRequest(returningItems: [createResponse(with: ["ok": false, "error": "Invalid host"])])
            return
        }
        guard CosmeticFilteringPreference.isEnabled() else {
            context.completeRequest(returningItems: [createResponse(with: [
                "ok": false,
                "enabled": false,
                "globalEnabled": false,
                "error": "Cosmetic filtering is disabled globally"
            ])])
            return
        }

        Task { @MainActor in
            let previousSites = CosmeticFilteringPreference.sites()
            let nextSites = CosmeticFilteringPreference.updating(
                sites: previousSites,
                enabled: enabled,
                onHost: normalizedHost
            )
            let compiledSites = CosmeticFilteringPreference.compiledSites()
            let needsFullApplyForEnable = enabled
                && CosmeticFilteringPreference.requiresFullApply(enablingHost: normalizedHost, compiledSites: compiledSites)

            guard nextSites != previousSites else {
                context.completeRequest(returningItems: [createResponse(with: [
                    "ok": true,
                    "enabled": CosmeticFilteringPreference.isEnabled(onHost: normalizedHost),
                    "globalEnabled": true,
                    "changed": false,
                    "reloadedTargets": 0,
                    "skippedTargets": 0,
                    "failedTargets": 0,
                    "requiresFullApply": needsFullApplyForEnable
                ])])
                return
            }

            CosmeticFilteringPreference.setSites(nextSites)
            let effectiveDisabledSites = await currentFilterDisabledSites()
            let cosmeticDisabledSites = CosmeticFilteringPreference.fastPathDisabledSites(
                isEnabled: true,
                sites: nextSites,
                compiledSites: compiledSites
            )
            #if os(macOS)
            let platform: Platform = .macOS
            #else
            let platform: Platform = .iOS
            #endif
            let summary = await Task.detached(priority: .userInitiated) {
                await applyDisabledSitesFastPath(
                    disabledSites: effectiveDisabledSites,
                    cosmeticDisabledSites: cosmeticDisabledSites,
                    platform: platform
                )
            }.value
            context.completeRequest(returningItems: [createResponse(with: [
                "ok": true,
                "enabled": CosmeticFilteringPreference.isEnabled(onHost: normalizedHost),
                "globalEnabled": true,
                "changed": true,
                "reloadedTargets": summary.reloadedTargets,
                "skippedTargets": summary.skippedTargets,
                "failedTargets": summary.failedTargets,
                "requiresFullApply": summary.requiresFullApply || needsFullApplyForEnable
            ])])
        }
    }

    private static func handleSetSiteDisabledState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let disabled = message["disabled"] as? Bool ?? false

        guard !host.isEmpty else {
            let response = createResponse(with: ["disabled": false, "error": "Missing host"])
            context.completeRequest(returningItems: [response])
            return
        }

        Task { @MainActor in
            var list = await currentDisabledSites()
            let previousList = list
            if disabled {
                if !list.contains(host) { list.append(host) }
            } else {
                // If a parent domain is disabled, remove it as well so the current host is active.
                let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                list.removeAll { entry in
                    let normalizedEntry = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if normalizedEntry.isEmpty { return true }
                    if normalizedEntry == normalizedHost { return true }
                    return normalizedHost.hasSuffix("." + normalizedEntry)
                }
            }

            // No-op writes/reloads are expensive; skip if nothing actually changed.
            guard list != previousList else {
                let effectiveDisabled = HostMatcher.isHostDisabled(host: host, disabledSites: list)
                let response = createResponse(with: [
                    "disabled": effectiveDisabled,
                    "changed": false,
                    "reloadDurationMs": 0,
                    "reloadedTargets": 0,
                    "skippedTargets": 0,
                    "failedTargets": 0,
                    "requiresFullApply": false
                ])
                context.completeRequest(returningItems: [response])
                return
            }

            let groupID = GroupIdentifier.shared.value
            ContentBlockerService.markDisabledSitesApplyStarted(groupIdentifier: groupID)
            defer {
                ContentBlockerService.markDisabledSitesApplyFinished(groupIdentifier: groupID)
            }

            await ProtobufDataManager.shared.setWhitelistedDomains(list)

            // Regenerate DNR rules concurrently with the content blocker reload and
            // wait for both so popup cache-clear and tab reload see the updated files.
            let selectedFilters = ProtobufDataManager.shared.getFilterLists().filter { $0.isSelected }
            let effectiveDisabledSites = await currentFilterDisabledSites()
            let blockedCount = ProtobufDataManager.shared.isBlockedRequestCountEnabled
            let dnrTask = Task.detached(priority: .userInitiated) {
                do {
                    _ = try RemoveParamDNRRuleGenerator.saveRules(
                        for: selectedFilters,
                        disabledSites: effectiveDisabledSites,
                        blockedCount: blockedCount,
                        groupIdentifier: GroupIdentifier.shared.value
                    )
                } catch {
                    os_log(.error, "Failed to refresh removeparam DNR rules for disabled site change: %@", error.localizedDescription)
                }
            }

            // Apply the change immediately by fast-updating the existing blocker JSON
            // and reloading each relevant content blocker target for the current platform.
            #if os(macOS)
            let platform: Platform = .macOS
            #else
            let platform: Platform = .iOS
            #endif

            let applyStart = Date()
            let summary = await Task.detached(priority: .userInitiated) {
                await applyDisabledSitesFastPath(disabledSites: effectiveDisabledSites, platform: platform)
            }.value
            await dnrTask.value
            let applyDurationMs = Int(Date().timeIntervalSince(applyStart) * 1000)

            let response = createResponse(with: [
                "disabled": disabled,
                "changed": true,
                "reloadDurationMs": applyDurationMs,
                "reloadedTargets": summary.reloadedTargets,
                "skippedTargets": summary.skippedTargets,
                "failedTargets": summary.failedTargets,
                "requiresFullApply": summary.requiresFullApply
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleGetBlockingPausedState(context: NSExtensionContext) {
        let components = BlockingPauseStore.pausedComponents()
        #if os(macOS)
        let resumeAvailable = NSRunningApplication.runningApplications(
            withBundleIdentifier: "skula.wBlock"
        ).contains { !$0.isTerminated }
        #else
        let resumeAvailable = false
        #endif
        let response = createResponse(with: [
            "paused": !components.isEmpty,
            "filtersPaused": components.contains(.filters),
            "userScriptsPaused": components.contains(.userScripts),
            "elementZapperPaused": components.contains(.elementZapper),
            // A resume keeps every component paused until its reload commits, which
            // can take a minute; the popup says Resuming instead of Paused then.
            "resuming": !components.isEmpty && BlockingPauseStore.resumeStatus().status == .applying,
            "resumeAvailable": resumeAvailable
        ])
        context.completeRequest(returningItems: [response])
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
        let response = createResponse(with: [
            "ok": true,
            "requested": paused,
            "paused": BlockingPauseStore.isPaused(),
            "status": paused ? resumeStatus.status.rawValue : BlockingPauseStore.ResumeStatus.succeeded.rawValue,
            "error": resumeStatus.error,
            "wakeSupported": wake.supported,
            "wakeAttempted": wake.attempted,
            "wakeSucceeded": wake.succeeded
        ])
        context.completeRequest(returningItems: [response])
    }

    private static func handleOpenApp(context: NSExtensionContext) {
        #if os(macOS)
        let opened = NSWorkspace.shared.open(URL(string: "wblockapp://open")!)
        let response = createResponse(with: [
            "ok": opened,
            "error": opened ? nil : "Could not open wBlock."
        ])
        #else
        let response = createResponse(with: [
            "ok": false,
            "error": "Opening wBlock from the popup is unavailable on this platform."
        ])
        #endif
        context.completeRequest(returningItems: [response])
    }

    private static func handleGetResumeRequestStatus(context: NSExtensionContext) {
        let resumeStatus = BlockingPauseStore.resumeStatus()
        let response = createResponse(with: [
            "ok": true,
            "status": resumeStatus.status.rawValue,
            "error": resumeStatus.error,
            "paused": BlockingPauseStore.isPaused()
        ])
        context.completeRequest(returningItems: [response])
    }

    private static func handleGetBlockingState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        Task { @MainActor in
            let paused = BlockingPauseStore.isPaused(.filters)
            // Mirrors the advanced-rules gate above: filter-only sites report disabled
            // here so cached configurations are not replayed on them.
            let disabledSites = await currentFilterDisabledSites()
            let disabled = !host.isEmpty && HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)
            let response = createResponse(with: ["disabled": disabled, "paused": paused])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleGetRemoveParamDNRRules(message: [String: Any?], context: NSExtensionContext) {
        let offset = message["offset"] as? Int ?? 0
        let limit = message["limit"] as? Int ?? 250
        let knownVersion = message["knownVersion"] as? String
        let payload: [String: Any]
        if BlockingPauseStore.isPaused(.filters) {
            payload = RemoveParamDNRRuleGenerator.emptyRulesPayload(
                offset: offset,
                limit: limit,
                knownVersion: knownVersion
            )
        } else {
            payload = RemoveParamDNRRuleGenerator.loadRulesPayload(
                groupIdentifier: GroupIdentifier.shared.value,
                offset: offset,
                limit: limit,
                knownVersion: knownVersion
            )
        }
        let response = createResponse(with: payload.mapValues { Optional($0) })
        context.completeRequest(returningItems: [response])
    }

    private static func handleGetBlockedCountDNRRules(message: [String: Any?], context: NSExtensionContext) {
        let offset = message["offset"] as? Int ?? 0
        let limit = message["limit"] as? Int ?? 50
        let knownVersion = message["knownVersion"] as? String
        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            let enabled = ProtobufDataManager.shared.isBlockedRequestCountEnabled && !BlockingPauseStore.isPaused(.filters)
            let groupIdentifier = GroupIdentifier.shared.value
            let response = await Task.detached(priority: .userInitiated) {
                let payload = RemoveParamDNRRuleGenerator.loadBlockedCountRulesPayload(
                    groupIdentifier: groupIdentifier,
                    enabled: enabled,
                    offset: offset,
                    limit: limit,
                    knownVersion: knownVersion
                )
                return createResponse(with: payload.mapValues { Optional($0) })
            }.value
            context.completeRequest(returningItems: [response])
        }
    }

    /// Records whether wBlock Scripts serves its redirects, which decides
    /// whether the next Apply may lift native blocks for them.
    private static func handleReportRedirectDNRStatus(message: [String: Any?], context: NSExtensionContext) {
        var ok = false
        if let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value
        ) {
            let status = RemoveParamDNRRuleGenerator.RedirectStatus(
                installedRedirects: message["installedRedirects"] as? Int ?? 0,
                hostAccess: message["hostAccess"] as? Bool ?? false,
                privateAccess: message["privateAccess"] as? Bool,
                reportedAt: Date()
            )
            ok = (try? RemoveParamDNRRuleGenerator.saveRedirectStatus(status, containerURL: containerURL)) != nil
            os_log(.info, "Redirect DNR status: %d installed, host access %d, saved %d",
                   status.installedRedirects, status.hostAccess ? 1 : 0, ok ? 1 : 0)
        }
        context.completeRequest(returningItems: [createResponse(with: ["ok": ok])])
    }

    #if os(macOS)
    /// Launches the containing app as a headless helper: no Dock icon, no
    /// window, no activation. The app runs the queued rebuild and quits
    /// itself (#528). Falls back to a plain URL open if the launch API stalls.
    private static func launchContainingAppHeadless(reason: HeadlessLaunch.Reason) -> Bool {
        guard let appURL = HeadlessLaunch.containingAppURL() else {
            return NSWorkspace.shared.open(URL(string: "wblockapp://update-filters")!)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.promptsUserIfNeeded = false
        configuration.createsNewApplicationInstance = false
        configuration.arguments = HeadlessLaunch.arguments(for: reason)
        let semaphore = DispatchSemaphore(value: 0)
        var opened = false
        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, error in
            opened = app != nil && error == nil
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 5) == .timedOut {
            return NSWorkspace.shared.open(URL(string: "wblockapp://update-filters")!)
        }
        return opened
    }
    #endif

    private static func handleStartFilterUpdate(context: NSExtensionContext) {
        #if os(macOS)
        let containingAppIsRunning = NSRunningApplication.runningApplications(
            withBundleIdentifier: "skula.wBlock"
        ).contains { !$0.isTerminated }
        if containingAppIsRunning {
            let accepted = FilterUpdatePopupStatus.requestUpdate() != nil
            let response = createResponse(with: [
                "ok": true,
                "accepted": accepted,
                "state": FilterUpdatePopupStatus.State.running.rawValue
            ])
            context.completeRequest(returningItems: [response])
            return
        }

        Task {
            switch await FilterUpdateClient.shared.startFilterUpdate() {
            case .started:
                let response = createResponse(with: [
                    "ok": true,
                    "accepted": true,
                    "state": FilterUpdatePopupStatus.State.running.rawValue
                ])
                context.completeRequest(returningItems: [response])
            case .alreadyRunning:
                let response = createResponse(with: [
                    "ok": true,
                    "accepted": false,
                    "state": FilterUpdatePopupStatus.State.running.rawValue
                ])
                context.completeRequest(returningItems: [response])
            case .timedOut, .unavailable:
                // No agent and no running app. The shared manager refuses to
                // run inside an extension (safe mode), so queue the request
                // and wake the app; it consumes the request on launch and
                // reports back through the popup status (#676).
                let claim = FilterUpdatePopupStatus.requestUpdate()
                let accepted = claim != nil
                let opened = accepted && Self.launchContainingAppHeadless(reason: .popupUpdate)
                if let claim, !opened {
                    _ = FilterUpdatePopupStatus.finish(
                        .failed(message: "Open wBlock to update filters."),
                        claim: claim
                    )
                }
                let response = createResponse(with: [
                    "ok": true,
                    "accepted": accepted && opened,
                    "state": (accepted && opened
                        ? FilterUpdatePopupStatus.State.running
                        : FilterUpdatePopupStatus.State.failed).rawValue
                ])
                context.completeRequest(returningItems: [response])
            }
        }
        #else
        let response = createResponse(with: [
            "ok": false,
            "accepted": false,
            "state": FilterUpdatePopupStatus.State.failed.rawValue,
            "error": "Background filter updates are unavailable on this platform."
        ])
        context.completeRequest(returningItems: [response])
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
                context.completeRequest(returningItems: [createResponse(with: ["ok": true, "skipped": "disabled"])])
                return
            }
            let manager = activeUserScriptManager
            guard await manager.isAutoUpdateEnabledFromDisk() else {
                context.completeRequest(returningItems: [createResponse(with: ["ok": true, "skipped": "disabled"])])
                return
            }
            guard await userScriptRefreshQueue.begin() else {
                context.completeRequest(returningItems: [createResponse(with: ["ok": true, "skipped": "running"])])
                return
            }
            await manager.refreshFromDiskForExecution()
            let result = await manager.autoUpdateEnabledUserScripts(skipFresh: true)
            await userScriptRefreshQueue.finish()
            context.completeRequest(returningItems: [createResponse(with: [
                "ok": true,
                "updated": result.updated,
                "failed": result.failed
            ])])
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
                context.completeRequest(returningItems: [createResponse(with: ["ok": true, "skipped": "awaiting_app_upgrade"])])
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
                    let launched = launchContainingAppHeadless(reason: .stagedDownloads)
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
            context.completeRequest(returningItems: [createResponse(with: payload)])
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
        let response = createResponse(with: payload)
        context.completeRequest(returningItems: [response])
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
            let response = createResponse(with: ["ok": true])
            context.completeRequest(returningItems: [response])
            return
        }

        let response = createResponse(with: ["ok": true])
        context.completeRequest(returningItems: [response])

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
                    cosmeticDisabledSites: cosmeticDisabledSites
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
            context.completeRequest(returningItems: [createResponse(with: result)])
        }
    }

    @MainActor
    private static func getUserScripts(message: [String: Any?], retryCount: Int = 0) async -> [String: Any?] {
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
        await userScriptManager.refreshFromDiskForExecution()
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
                contentDigest: runtimePrefix != nil ? prepared?.contentDigest(from: script.content) : nil
            )
            descriptor["disabledHosts"] = userScriptManager.disabledHosts(forScriptID: script.id)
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

    private static func userScriptDescriptor(
        _ script: UserScript,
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
            "namespace": UserScriptMetadataParser.extractValue(
                for: "namespace", from: script.content
            ) ?? "",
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


    private static func handleGetPageUserScriptsRequest(message: [String: Any?], context: NSExtensionContext) {
        // Mirrors the pause check above so the page‑level userscript listing also reports none.
        if BlockingPauseStore.isPaused(.userScripts) {
            let response = createResponse(with: ["userScripts": []])
            context.completeRequest(returningItems: [response])
            return
        }

        guard let urlString = message["url"] as? String else {
            let response = createResponse(with: ["userScripts": []])
            context.completeRequest(returningItems: [response])
            return
        }

        Task { @MainActor in
            // Keep the settings list visible when the site is disabled. Per-script
            // disabled-host settings are the only site-specific userscript gate.
            let manager = activeUserScriptManager
            // The extension process can outlive an app-side userscript update.
            // Reload shared-container records before listing versions/names.
            await manager.refreshFromDiskForExecution()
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
            let response = createResponse(with: [
                "userScripts": descriptors,
                "siteDisabled": manager.areUserScriptsDisabled(onHost: host)
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    /// Site-wide userscript switch from the popup (#835).
    private static func handleSetUserScriptsSiteDisabled(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard DisabledSitesNormalizer.normalizedDomain(host) != nil else {
            let response = createResponse(with: ["ok": false, "error": "Invalid host"])
            context.completeRequest(returningItems: [response])
            return
        }
        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            let ok = await ProtobufDataManager.shared.setUserScriptsDisabled(disabled, onHost: host)
            let response = createResponse(with: [
                "ok": ok,
                "disabled": ProtobufDataManager.shared.areUserScriptsDisabled(onHost: host)
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleSetUserScriptSiteDisabledState(message: [String: Any?], context: NSExtensionContext) {
        guard let scriptIDString = message["scriptId"] as? String,
              let scriptID = UUID(uuidString: scriptIDString),
              let host = message["host"] as? String
        else {
            let response = createResponse(with: ["ok": false, "error": "Missing userscript site setting payload"])
            context.completeRequest(returningItems: [response])
            return
        }

        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            let ok = await manager.setUserScript(
                withId: scriptID,
                disabledOnHost: host,
                disabled: disabled
            )
            let response = createResponse(with: ok
                ? ["ok": true]
                : ["ok": false, "error": "Userscript not found"])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleSetUserScriptStorageValue(message: [String: Any?], context: NSExtensionContext) {
        guard let scriptID = message["scriptId"] as? String,
              let key = message["key"] as? String,
              let rawValue = message["rawValue"] as? String
        else {
            let response = createResponse(with: ["ok": false, "error": "Missing userscript storage payload"])
            context.completeRequest(returningItems: [response])
            return
        }

        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            guard let scriptUUID = UUID(uuidString: scriptID),
                  let script = manager.userScript(withId: scriptUUID),
                  script.usesGMStorage,
                  scriptAllowsFrame(script, message: message, manager: manager) else {
                let response = createResponse(with: ["ok": false, "error": "Userscript storage is not authorized"])
                context.completeRequest(returningItems: [response])
                return
            }
            let result = await UserScriptStorageManager.shared.setSerializedValue(rawValue, forKey: key, scriptID: scriptID)
            let response = createResponse(with: result.ok
                ? ["ok": true]
                : ["ok": false, "error": result.error ?? "Failed to persist userscript storage"] )
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleDeleteUserScriptStorageValue(message: [String: Any?], context: NSExtensionContext) {
        guard let scriptID = message["scriptId"] as? String,
              let key = message["key"] as? String
        else {
            let response = createResponse(with: ["ok": false, "error": "Missing userscript storage payload"])
            context.completeRequest(returningItems: [response])
            return
        }

        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            guard let scriptUUID = UUID(uuidString: scriptID),
                  let script = manager.userScript(withId: scriptUUID),
                  script.usesGMStorage,
                  scriptAllowsFrame(script, message: message, manager: manager) else {
                let response = createResponse(with: ["ok": false, "error": "Userscript storage is not authorized"])
                context.completeRequest(returningItems: [response])
                return
            }
            let result = await UserScriptStorageManager.shared.deleteValue(forKey: key, scriptID: scriptID)
            let response = createResponse(with: result.ok
                ? ["ok": true]
                : ["ok": false, "error": result.error ?? "Failed to persist userscript storage"] )
            context.completeRequest(returningItems: [response])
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
                context.completeRequest(returningItems: [createResponse(with: ["ok": false])])
                return
            }
            context.completeRequest(returningItems: [createResponse(with: ["ok": true, "connect": policy.entries])])
        }
    }

    private static func handleNativeGMXmlhttpRequest(message: [String: Any?], context: NSExtensionContext) {
        guard let urlString = message["url"] as? String,
              let url = URL(string: urlString)
        else {
            let response = createResponse(with: ["error": "Missing or invalid URL"])
            context.completeRequest(returningItems: [response])
            return
        }

        let method = ((message["method"] as? String) ?? "GET")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let rawHeaders = message["headers"] as? [String: Any] ?? [:]
        guard rawHeaders.count <= maximumGMXHRHeaders else {
            let response = createResponse(with: ["error": "Too many request headers"])
            context.completeRequest(returningItems: [response])
            return
        }
        let headers = rawHeaders.reduce(into: [String: String]()) { partial, entry in
            partial[entry.key] = String(describing: entry.value)
        }
        let body = message["body"] as? String
        guard body?.utf8.count ?? 0 <= maximumGMXHRRequestBodyBytes else {
            let response = createResponse(with: ["error": "Request body is too large"])
            context.completeRequest(returningItems: [response])
            return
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
                context.completeRequest(returningItems: [createResponse(with: ["error": "GM_xmlhttpRequest blocked by @connect"])])
                return
            }
            let result = await performNativeGMXmlhttpRequest(
                policy: policy,
                redirect: message["redirect"] as? String ?? "follow",
                url: url,
                method: method.isEmpty ? "GET" : method,
                headers: headers,
                body: body,
                anonymous: anonymous,
                responseType: responseType,
                overrideMimeType: overrideMimeType,
                timeoutMilliseconds: timeoutMilliseconds
            )
            let response = createResponse(with: result)
            context.completeRequest(returningItems: [response])
        }
    }

    private static func performNativeGMXmlhttpRequest(
        policy: UserScriptConnectPolicy,
        redirect: String,
        url: URL,
        method: String,
        headers: [String: String],
        body: String?,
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
        if let body, !body.isEmpty, method != "GET", method != "HEAD" {
            request.httpBody = Data(body.utf8)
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
            let response = createResponse(with: ["ok": false, "error": "Missing hostname"])
            context.completeRequest(returningItems: [response])
            return
        }

        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()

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
                let response = createResponse(with: ["ok": true, "rules": rules])
                context.completeRequest(returningItems: [response])
            } else {
                let response = createResponse(with: ["ok": false, "error": "Failed to save zapper rules"])
                context.completeRequest(returningItems: [response])
            }
        }
    }

    private static func handleGetZapperRules(message: [String: Any?], context: NSExtensionContext) {
        let hostname = (message["hostname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hostname.isEmpty else {
            let response = createResponse(with: ["ok": false, "error": "Missing hostname", "rules": [String]()])
            context.completeRequest(returningItems: [response])
            return
        }

        Task { @MainActor in
            let rules = await getZapperRules(hostname: hostname)
            context.completeRequest(returningItems: [createResponse(with: rules)])
        }
    }

    @MainActor
    private static func getZapperRules(hostname: String) async -> [String: Any?] {
        let manager = ProtobufDataManager.shared
        await manager.waitUntilLoaded()
        _ = await manager.refreshFromDiskIfModified()
        return ["ok": true, "rules": manager.getZapperRules(forHost: hostname),
                "inheritedRules": manager.getInheritedZapperRules(forHost: hostname),
                // The site switch and the global pause stay separate. Folding the pause
                // into `disabled` made the popup and page cache read the site as off
                // after a resume committed between two native reads.
                "disabled": manager.isZapperDisabled(forHost: hostname),
                "paused": BlockingPauseStore.isPaused(.elementZapper)]
    }

    private static func handleSetSiteZapperDisabled(message: [String: Any?], context: NSExtensionContext) {
        let hostname = (message["hostname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hostname.isEmpty else {
            let response = createResponse(with: ["ok": false, "error": "Missing hostname"])
            context.completeRequest(returningItems: [response])
            return
        }

        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            await ProtobufDataManager.shared.setZapperRulesDisabled(disabled, forHost: hostname)
            let response = createResponse(with: [
                "ok": true,
                "disabled": ProtobufDataManager.shared.isZapperDisabled(forHost: hostname),
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleGetNoAutoplayState(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            // With a host, `enabled` becomes the effective per-site answer
            // (gate armed) and `siteAllowed` its complement, so the gate and
            // popup need no knowledge of the override lists (#835). Without a
            // host the global switch is reported as before.
            let manager = ProtobufDataManager.shared
            let effectiveBlocked = host.isEmpty
                ? manager.isNoAutoplayEnabled
                : !manager.isAutoplayAllowed(onHost: host)
            let response = createResponse(with: [
                "enabled": effectiveBlocked,
                "siteAllowed": !host.isEmpty && !effectiveBlocked,
                "globalEnabled": manager.isNoAutoplayEnabled,
                // Whether any site blocks autoplay; the extension loads its
                // No Autoplay scripts only then.
                "active": manager.isNoAutoplayEnabled || !manager.noAutoplayBlockedSites.isEmpty,
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleGetGlobalPrivacyControlState(context: NSExtensionContext) {
        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            let response = createResponse(with: [
                "enabled": ProtobufDataManager.shared.isGlobalPrivacyControlEnabled
                    && !ProtobufDataManager.safariHasGlobalPrivacyControl,
            ])
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleSetNoAutoplayEnabled(message: [String: Any?], context: NSExtensionContext) {
        let enabled = message["enabled"] as? Bool ?? false
        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            let persisted = await ProtobufDataManager.shared.setNoAutoplayEnabled(enabled)
            var payload: [String: Any?] = [
                "ok": persisted,
                "enabled": ProtobufDataManager.shared.isNoAutoplayEnabled,
            ]
            if !persisted {
                payload["error"] = "Failed to save"
            }
            let response = createResponse(with: payload)
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleSetNoAutoplaySiteAllowed(message: [String: Any?], context: NSExtensionContext) {
        let host = (message["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !host.isEmpty else {
            let response = createResponse(with: ["ok": false, "error": "Missing host"])
            context.completeRequest(returningItems: [response])
            return
        }

        guard DisabledSitesNormalizer.normalizedDomain(host) != nil else {
            let response = createResponse(with: ["ok": false, "error": "Invalid host"])
            context.completeRequest(returningItems: [response])
            return
        }

        let allowed = message["allowed"] as? Bool ?? false
        Task { @MainActor in
            await ProtobufDataManager.shared.waitUntilLoaded()
            _ = await ProtobufDataManager.shared.refreshFromDiskIfModified()
            let persisted = await ProtobufDataManager.shared.setAutoplayAllowed(allowed, onHost: host)
            let siteAllowed = ProtobufDataManager.shared.isAutoplayAllowed(onHost: host)
            var payload: [String: Any?] = [
                "ok": persisted,
                "enabled": !siteAllowed,
                "siteAllowed": siteAllowed,
                "globalEnabled": ProtobufDataManager.shared.isNoAutoplayEnabled,
            ]
            if !persisted {
                payload["error"] = "Failed to save"
            }
            let response = createResponse(with: payload)
            context.completeRequest(returningItems: [response])
        }
    }

    private static func handleValidateUserScriptExecution(
        message: [String: Any?],
        context: NSExtensionContext
    ) {
        guard let requests = message["scripts"] as? [[String: Any]],
              !requests.isEmpty, requests.count <= 256 else {
            context.completeRequest(returningItems: [createResponse(with: ["ok": false])])
            return
        }
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            // One authoritative snapshot authorizes the batch. No suspension occurs
            // between the revision, frame and digest checks for its members.
            let results = requests.map { request -> [String: Any] in
                guard !BlockingPauseStore.isPaused(.userScripts),
                      let scriptIDString = request["scriptId"] as? String,
                      let scriptID = UUID(uuidString: scriptIDString),
                      let pageURL = message["url"] as? String,
                      let revision = request["payloadRevision"] as? Int, revision >= 0,
                      UInt64(revision) == manager.payloadMutationRevision,
                      let script = manager.userScript(withId: scriptID),
                      scriptAllowsFrame(script, message: message, manager: manager) else {
                    return ["ok": false, "error": "userscript-state-changed",
                            "payloadRevision": manager.payloadMutationRevision]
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
                            payloadRevision: manager.payloadMutationRevision,
                            runtimePrefix: runtimePrefix
                        ).contentDigest(from: script.content)
                    } else {
                        expectedDigest = nil
                    }
                    guard let expectedDigest, let digest = request["contentDigest"] as? String,
                          digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                          digest == expectedDigest else {
                        return ["ok": false, "error": "userscript-integrity-mismatch",
                                "payloadRevision": manager.payloadMutationRevision]
                    }
                }
                return ["ok": true, "payloadRevision": manager.payloadMutationRevision]
            }
            context.completeRequest(returningItems: [createResponse(with: ["results": results])])
        }
    }

    private static func handleUserScriptChunkRequest(
        message: [String: Any?],
        context: NSExtensionContext,
        kind: UserScriptChunkKind
    ) {
        guard let scriptIdString = message["scriptId"] as? String, let scriptId = UUID(uuidString: scriptIdString) else {
            let response = createResponse(with: ["error": "Missing or invalid scriptId"])
            context.completeRequest(returningItems: [response])
            return
        }

        let chunkIndex = message["chunkIndex"] as? Int ?? 0
        let requestedChunkSize = message["chunkSize"] as? Int ?? 512 * 1024
        let chunkSize = min(requestedChunkSize, 512 * 1024)

        if chunkIndex < 0 || requestedChunkSize <= 0 || requestedChunkSize > 512 * 1024 {
            let response = createResponse(with: ["error": "Invalid chunkIndex/chunkSize"])
            context.completeRequest(returningItems: [response])
            return
        }

        let resourceName: String?
        switch kind {
        case .content:
            resourceName = nil
        case .resource:
            resourceName = message["resourceName"] as? String
            if resourceName == nil || resourceName?.isEmpty == true {
                let response = createResponse(with: ["error": "Missing resourceName"])
                context.completeRequest(returningItems: [response])
                return
            }
        }

        Task { @MainActor in
            guard !BlockingPauseStore.isPaused(.userScripts) else {
                let response = createResponse(with: ["error": "Requested content not available"])
                context.completeRequest(returningItems: [response])
                return
            }
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            guard let requestedRevision = message["payloadRevision"] as? Int,
                  requestedRevision >= 0,
                  UInt64(requestedRevision) == manager.payloadMutationRevision else {
                let response = createResponse(with: [
                    "error": "userscript-state-changed",
                    "payloadRevision": manager.payloadMutationRevision
                ])
                context.completeRequest(returningItems: [response])
                return
            }
            let payloadRevision = UInt64(requestedRevision)
            guard let pageURL = message["url"] as? String, !pageURL.isEmpty,
                  let script = manager.userScript(withId: scriptId),
                  scriptAllowsFrame(script, message: message, manager: manager) else {
                let response = createResponse(with: ["error": "Userscript is no longer enabled for this page"])
                context.completeRequest(returningItems: [response])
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
                let response = createResponse(with: ["error": "Requested content not available"])
                context.completeRequest(returningItems: [response])
                return
            }
            guard payloadRevision == manager.payloadMutationRevision else {
                let response = createResponse(with: ["error": "userscript-state-changed", "payloadRevision": manager.payloadMutationRevision])
                context.completeRequest(returningItems: [response])
                return
            }
            let fullChunks = data.count / chunkSize
            let remainderChunk = data.count % chunkSize == 0 ? 0 : 1
            let (totalChunks, totalOverflow) = fullChunks.addingReportingOverflow(remainderChunk)
            guard !totalOverflow, totalChunks > 0, chunkIndex < totalChunks else {
                let response = createResponse(with: ["error": "chunkIndex out of range", "totalChunks": totalOverflow ? 0 : totalChunks])
                context.completeRequest(returningItems: [response])
                return
            }

            let (start, startOverflow) = chunkIndex.multipliedReportingOverflow(by: chunkSize)
            let (proposedEnd, endOverflow) = start.addingReportingOverflow(chunkSize)
            guard !startOverflow, start < data.count else {
                let response = createResponse(with: ["error": "chunkIndex out of range", "totalChunks": totalChunks])
                context.completeRequest(returningItems: [response])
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

            let response = createResponse(with: responsePayload)
            context.completeRequest(returningItems: [response])
        }
    }
}
