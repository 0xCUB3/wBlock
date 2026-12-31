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

private final class GMBoundedResponseLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: LocalizedError {
        case tooLarge, invalidResponse
        var errorDescription: String? {
            self == .tooLarge ? "GM_xmlhttpRequest response is too large" : "Invalid HTTP response"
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
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response as? HTTPURLResponse
        overflowed = (self.response?.expectedContentLength ?? 0) > Int64(maximumBytes)
        completionHandler(overflowed ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !overflowed else { return }
        body.append(data)
        if body.count > maximumBytes { overflowed = true; dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirects.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Result<(HTTPURLResponse, Data), Error>
        if overflowed { result = .failure(Failure.tooLarge) }
        else if let error { result = .failure(error) }
        else if let response { result = .success((response, body)) }
        else { result = .failure(Failure.invalidResponse) }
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
        if let override = userScriptManagerOverrideForTesting { return override }
        #endif
        return UserScriptManager.shared
    }
    private static let maximumGMXHRResponseBytes = 25 * 1024 * 1024
    private static let maximumGMXHRRequestBodyBytes = 25 * 1024 * 1024
    private static let maximumGMXHRHeaders = 128

    private static let gmDefaultConfiguration: URLSessionConfiguration = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.timeoutIntervalForResource = 300
        return c
    }()

    // Bytes RFC 3986 permits anywhere in a URL; `%` and `#` depend on position.
    private static let legalURLBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?[]@!$&'()*+,;=".utf8)

    /// Parses a lookup URL from Safari, falling back to RFC 3986 percent-escaping for
    /// pre-iOS 17 / macOS 14 Foundation when raw `|`, `^`, `{`, `}`, stray `%`, or a second `#` appears.
    static func lookupURL(from string: String) -> URL? {
        if let url = URL(string: string) { return url }
        let bytes = Array(string.utf8)
        let isHex = { (i: Int) -> Bool in i < bytes.count && Character(UnicodeScalar(bytes[i])).isHexDigit }
        var escaped: [UInt8] = []
        escaped.reserveCapacity(bytes.count + 8)
        var inFragment = false
        for (i, byte) in bytes.enumerated() {
            let legal: Bool
            switch byte {
            case UInt8(ascii: "%"): legal = isHex(i + 1) && isHex(i + 2)
            case UInt8(ascii: "#"): legal = !inFragment; inFragment = true
            default: legal = legalURLBytes.contains(byte)
            }
            if legal { escaped.append(byte) } else { escaped.append(contentsOf: String(format: "%%%02X", byte).utf8) }
        }
        return URL(string: String(decoding: escaped, as: UTF8.self))
    }

    private static func trimmed(_ message: [String: Any?], _ key: String) -> String {
        (message[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func emptyRulesPayload(disabled: Bool, paused: Bool) -> [String: Any] {
        ["css": [], "procedural": [], "scriptlets": [], "userScripts": [], "engineTimestamp": 0, "disabled": disabled, "paused": paused]
    }

    @MainActor private static func filterDisabledSites(from manager: ProtobufDataManager) -> [String] {
        DisabledSitesNormalizer.effectiveFilterDisabledDomains(master: manager.disabledSites, filterOnly: manager.filterDisabledSites)
    }

    @MainActor private static func currentFilterDisabledSites() async -> [String] {
        filterDisabledSites(from: await freshDataManager())
    }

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
        guard var message = getMessage(from: request) else {
            context.completeRequest(returningItems: [])
            return
        }

        let nativeStart = Int64(Date().timeIntervalSince1970 * 1000)

        if let action = message["action"] as? String {
            switch action {
            case "getYouTubeNetwork": handleGetYouTubeNetwork(message: message, context: context); return
            case "getUserScripts": handleGetUserScriptsRequest(message: message, context: context); return
            case "getUserScriptContentChunk": handleUserScriptChunkRequest(message: message, context: context, kind: .content); return
            case "getPageUserScripts": handleGetPageUserScriptsRequest(message: message, context: context); return
            case "getUserScriptResourceChunk": handleUserScriptChunkRequest(message: message, context: context, kind: .resource); return
            case "getUserScriptRequestPolicy": handleUserScriptRequestPolicy(message: message, context: context); return
            case "validateUserScriptExecutions": handleValidateUserScriptExecution(message: message, context: context); return
            case "setUserScriptStorageValue": handleSetUserScriptStorageValue(message: message, context: context); return
            case "deleteUserScriptStorageValue": handleDeleteUserScriptStorageValue(message: message, context: context); return
            case "setPopupBlockerHost": handleSetPopupBlockerHost(message: message, context: context); return
            case "setUserScriptsSiteDisabled": handleSetUserScriptsSiteDisabled(message: message, context: context); return
            case "setUserScriptSiteDisabledState": handleSetUserScriptSiteDisabledState(message: message, context: context); return
            case "gmXmlhttpRequestNative", "gmXmlhttpRequest": handleNativeGMXmlhttpRequest(message: message, context: context); return
            case "alwaysAllowRedirects": handleAlwaysAllowRedirects(message: message, context: context); return
            case "getBlockingPausedState": reply(context, blockingPausedStatePayload()); return
            case "getPopupState": handleGetPopupState(message: message, context: context); return
            case "resumeBlocking": handleResumeBlocking(context: context); return
            case "openApp": handleOpenApp(message: message, context: context); return
            case "getSiteFilterLists": handleGetSiteFilterLists(message: message, context: context); return
            case "setSiteFilterListState": handleSetSiteFilterListState(message: message, context: context); return
            case "getResumeRequestStatus": handleGetResumeRequestStatus(context: context); return
            case "getBlockingState": handleGetBlockingState(message: message, context: context); return
            case "getSiteDisabledState": handleGetSiteDisabledState(message: message, context: context); return
            case "getSiteFilterDisabledState": handleGetSiteFilterDisabledState(message: message, context: context); return
            case "setAllSiteComponentsDisabled": handleSetSiteDisabledState(message: message, context: context, mode: .allComponents); return
            case "setSiteFilterDisabledState": handleSetSiteDisabledState(message: message, context: context, mode: .filterOnly); return
            case "setSiteDisabledState": handleSetSiteDisabledState(message: message, context: context, mode: .master); return
            case "getSiteCosmeticFilteringState": reply(context, siteCosmeticFilteringStatePayload(for: trimmed(message, "host"))); return
            case "setSiteCosmeticFilteringState": handleSetSiteCosmeticFilteringState(message: message, context: context); return
            case "setSiteFix": handleSetSiteFix(message: message, context: context); return
            case "getSiteReportURL": handleGetSiteReportURL(message: message, context: context); return
            case "getCleanPageURL": handleGetCleanPageURL(message: message, context: context); return
            case "getRemoveParamDNRRules", "getDisabledSitesDNRRules":
                handleGetDNRRules(message: message, context: context, disabledSites: action == "getDisabledSitesDNRRules"); return
            case "getBlockedCountDNRRules": handleGetBlockedCountDNRRules(message: message, context: context); return
            case "reportRedirectDNRStatus": handleReportRedirectDNRStatus(message: message, context: context); return
            case "syncZapperRules": handleSyncZapperRules(message: message, context: context); return
            case "getZapperRules": handleGetZapperRules(message: message, context: context); return
            case "setSiteZapperDisabled": handleSetSiteZapperDisabled(message: message, context: context); return
            case "getNoAutoplayState": handleGetNoAutoplayState(message: message, context: context); return
            case "getGlobalPrivacyControlState": handleGetGlobalPrivacyControlState(context: context); return
            case "getDynamicScriptsState": handleGetDynamicScriptsState(context: context); return
            case "getExtensionStartupState": handleGetExtensionStartupState(message: message, context: context); return
            case "setNoAutoplayEnabled": handleSetNoAutoplayEnabled(message: message, context: context); return
            case "setNoAutoplaySiteAllowed": handleSetNoAutoplaySiteAllowed(message: message, context: context); return
            case "startFilterUpdate": handleStartFilterUpdate(context: context); return
            case "getFilterUpdateStatus": handleGetFilterUpdateStatus(context: context); return
            case "maybeUpdateUserScripts": handleMaybeUpdateUserScripts(context: context); return
            case "maybeStageFilterUpdates": handleMaybeStageFilterUpdates(context: context); return
            case "logExtensionDiagnostic": handleLogExtensionDiagnostic(message: message, context: context); return
            default: break
            }
        }

        let payload = message["payload"] as? [String: Any] ?? [:]
        if let urlString = payload["url"] as? String {
            if let url = lookupURL(from: urlString) {
                Task { @MainActor in
                    var response = message
                    var refreshedManager: ProtobufDataManager?
                    if BlockingPauseStore.isPaused(.filters) {
                        response["payload"] = emptyRulesPayload(disabled: false, paused: true)
                    } else {
                        let topURL = (payload["topUrl"] as? String).flatMap { lookupURL(from: $0) }
                        let lookupTask = Task.detached(priority: .userInitiated) { lookupEnginePayload(url: url, topURL: topURL) }
                        let manager = await freshDataManager()
                        refreshedManager = manager
                        let site = topURL ?? url
                        if HostMatcher.isHostDisabled(host: site.host ?? "", disabledSites: filterDisabledSites(from: manager)) {
                            response["payload"] = emptyRulesPayload(disabled: true, paused: false)
                        } else {
                            let lookup = await lookupTask.value
                            if let errorMessage = lookup.error {
                                os_log(.error, "%@", errorMessage)
                                response["payload"] = nil
                                response["state"] = "error"
                                response["error"] = errorMessage
                            } else if var enginePayload = lookup.payload {
                                let cosmeticFiltering = CosmeticFilteringPreference.isEnabled(onHost: site.host ?? "")
                                if !cosmeticFiltering {
                                    enginePayload["css"] = []
                                    enginePayload["styles"] = []
                                    enginePayload["procedural"] = []
                                }
                                enginePayload["cosmeticFiltering"] = cosmeticFiltering
                                response["payload"] = enginePayload
                            } else {
                                response["payload"] = nil
                            }
                        }
                    }

                    if response["includeUserScripts"] as? Bool == true {
                        let manager: ProtobufDataManager
                        if let refreshedManager { manager = refreshedManager } else { manager = await freshDataManager() }
                        response["zapper"] = zapperRulesPayload(hostname: url.host ?? "", manager: manager)
                        let scripts = await getUserScripts(message: response, refreshedDataManager: manager)
                        response["userScripts"] = scripts["userScripts"] ?? []
                        response["userScriptsError"] = scripts["error"] ?? nil
                    }
                    finishRulesReply(response, nativeStart: nativeStart, context: context)
                }
                return
            }
            // An unparsable lookup URL must return an error, never echo the request payload back.
            message["payload"] = nil
            message["state"] = "error"
            message["error"] = "Page URL could not be parsed"
        }

        finishRulesReply(message, nativeStart: nativeStart, context: context)
    }

    private static func finishRulesReply(_ message: [String: Any?], nativeStart: Int64, context: NSExtensionContext) {
        var response = message
        if var trace = response["trace"] as? [String: Int64] {
            trace["nativeStart"] = nativeStart
            trace["nativeEnd"] = Int64(Date().timeIntervalSince1970 * 1000)
            response["trace"] = trace
        }
        #if DEBUG
        response["verbose"] = true
        #else
        response["verbose"] = false
        #endif
        reply(context, response)
    }

    private static func handleGetYouTubeNetwork(message: [String: Any?], context: NSExtensionContext) {
        let host = message["host"] as? String ?? ""
        Task { @MainActor in
            let manager = await freshDataManager()
            guard !host.isEmpty, !BlockingPauseStore.isPaused(), !manager.areAllSiteComponentsDisabled(onHost: host) else {
                reply(context, [:])
                return
            }
            let monitor = NWPathMonitor()
            let paths = AsyncStream<NWPath> { c in monitor.pathUpdateHandler = { c.yield($0) } }
            monitor.start(queue: .global(qos: .utility))
            defer { monitor.cancel() }
            for await path in paths {
                guard path.status == .satisfied else { break }
                reply(context, ["expensive": path.isExpensive || path.usesInterfaceType(.cellular)])
                return
            }
            reply(context, [:])
        }
    }

    private static func handleGetCleanPageURL(message: [String: Any?], context: NSExtensionContext) {
        Task { @MainActor in
            let original = message["url"] as? String ?? ""
            let disabled = await currentFilterDisabledSites()
            let host = URL(string: original)?.host ?? ""
            var clean = original
            if !BlockingPauseStore.isPaused(.filters), !HostMatcher.isHostDisabled(host: host, disabledSites: disabled),
               let container = GroupIdentifier.shared.sharedContainerURL {
                clean = await Task.detached(priority: .userInitiated) {
                    RemoveParamDNRRuleGenerator.cleanSavedPageURL(original, containerURL: container)
                }.value
            }
            reply(context, ["ok": true, "cleanUrl": clean])
        }
    }

    private static func lookupEnginePayload(url: URL, topURL: URL?) -> (payload: [String: Any]?, error: String?) {
        do {
            guard var payload = try FilterEngineStore.lookup(url: url, topURL: topURL, groupIdentifier: GroupIdentifier.shared.value) else {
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

    private static func reply(_ context: NSExtensionContext, _ json: [String: Any?]) {
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: json]
        context.completeRequest(returningItems: [response])
    }

    private static func replyError(_ context: NSExtensionContext, _ error: String) {
        reply(context, ["ok": false, "error": error])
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

    private static func getMessage(from request: NSExtensionItem?) -> [String: Any?]? {
        guard let request else { return nil }
        let profile: UUID?
        if #available(iOS 17.0, macOS 14.0, *) {
            profile = request.userInfo?[SFExtensionProfileKey] as? UUID
        } else {
            profile = request.userInfo?["profile"] as? UUID
        }
        let message = request.userInfo?[SFExtensionMessageKey]
        let dict = message as? [String: Any?]
        #if DEBUG
        os_log(.info, "Received message from browser.runtime.sendNativeMessage: %@ (profile: %@)", String(describing: message), profile?.uuidString ?? "none")
        #else
        os_log(.info, "Received message from browser.runtime.sendNativeMessage: action=%{public}@ (profile: %@)", (dict?["action"] as? String) ?? "rules", profile?.uuidString ?? "none")
        #endif
        return dict
    }

    private enum UserScriptChunkKind { case content, resource }

    private static func handleGetSiteDisabledState(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        guard !host.isEmpty else { reply(context, ["disabled": false]); return }
        Task { @MainActor in
            let disabledSites = await freshDataManager().disabledSites
            reply(context, ["disabled": HostMatcher.isHostDisabled(host: host, disabledSites: disabledSites)])
        }
    }

    @MainActor
    private static func siteFilterDisabledStatePayload(for host: String, manager: ProtobufDataManager) -> [String: Any] {
        guard !host.isEmpty else { return ["disabled": false, "whitelisted": false] }
        let master = manager.disabledSites
        let filterOnly = DisabledSitesNormalizer.effectiveFilterDisabledDomains(master: master, filterOnly: manager.filterDisabledSites)
        return [
            "disabled": HostMatcher.isHostDisabled(host: host, disabledSites: filterOnly),
            "whitelisted": HostMatcher.isHostDisabled(host: host, disabledSites: master),
            "allDisabled": manager.areAllSiteComponentsDisabled(onHost: host)
        ]
    }

    private static func handleGetSiteFilterDisabledState(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        guard !host.isEmpty else { reply(context, ["disabled": false, "whitelisted": false]); return }
        Task { @MainActor in
            reply(context, siteFilterDisabledStatePayload(for: host, manager: await freshDataManager()))
        }
    }

    private static var currentPlatform: Platform {
        #if os(macOS)
        return .macOS
        #else
        return .iOS
        #endif
    }

    private enum SiteDisableMode { case master, filterOnly, allComponents }

    @MainActor
    private static func reloadAfterSiteDisabledChange(
        disabled: Bool,
        includeOK: Bool,
        cosmeticDisabledSites: [String]? = nil,
        manager: ProtobufDataManager
    ) async -> [String: Any?] {
        let effectiveDisabledSites = filterDisabledSites(from: manager)
        let groupID = GroupIdentifier.shared.value
        // Write only the disabled-site DNR slice concurrently with the content blocker
        // reload; migrate pre-schema-15 base files once if needed.
        let dnrTask = Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                return try RemoveParamDNRRuleGenerator.saveDisabledSiteRules(effectiveDisabledSites, groupIdentifier: groupID).needsBaseMigration
            } catch {
                os_log(.error, "Failed to save disabled-site DNR rules: %@", error.localizedDescription)
                return false
            }
        }
        let platform = currentPlatform
        let applyStart = Date()
        let summary = await Task.detached(priority: .userInitiated) {
            await applyDisabledSitesFastPath(disabledSites: effectiveDisabledSites, cosmeticDisabledSites: cosmeticDisabledSites, platform: platform)
        }.value
        if await dnrTask.value, UpgradeStateStore.unappliedFilterChangesToken() == nil {
            let selectedFilters = manager.getFilterLists().filter { $0.isSelected }
            let blockedCount = manager.isBlockedRequestCountEnabled
            await Task.detached(priority: .userInitiated) {
                do {
                    _ = try RemoveParamDNRRuleGenerator.saveRules(
                        for: selectedFilters, disabledSites: effectiveDisabledSites, blockedCount: blockedCount, groupIdentifier: groupID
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

    private static func handleSetSiteDisabledState(message: [String: Any?], context: NSExtensionContext, mode: SiteDisableMode) {
        let host = trimmed(message, "host")
        let disabled = message["disabled"] as? Bool ?? false
        let normalizedHost: String
        switch mode {
        case .master:
            guard !host.isEmpty else { reply(context, ["disabled": false, "error": "Missing host"]); return }
            normalizedHost = host.lowercased()
        case .filterOnly, .allComponents:
            guard let domain = DisabledSitesNormalizer.normalizedDomain(host) else {
                reply(context, ["disabled": false, "error": "Invalid host"]); return
            }
            normalizedHost = domain
        }

        Task { @MainActor in
            let manager = await freshDataManager()
            if mode == .allComponents && (BlockingPauseStore.isPaused() || HostMatcher.isHostDisabled(host: normalizedHost, disabledSites: manager.disabledSites)) {
                replyError(context, "Site controls are locked"); return
            }

            var list = mode == .master ? manager.disabledSites : manager.filterDisabledSites
            let previousList = list
            if mode == .master {
                if disabled {
                    if !list.contains(host) { list.append(host) }
                } else {
                    list.removeAll {
                        let e = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        return e.isEmpty || e == normalizedHost || normalizedHost.hasSuffix("." + e)
                    }
                }
            } else {
                ProtobufDataManager.setSiteDisabled(disabled, onHost: normalizedHost, in: &list, includingParents: true)
            }

            guard mode == .allComponents || list != previousList else {
                reply(context, unchangedSiteDisabledPayload(disabled: HostMatcher.isHostDisabled(host: host, disabledSites: list)))
                return
            }

            let groupID = GroupIdentifier.shared.value
            ContentBlockerService.markDisabledSitesApplyStarted(groupIdentifier: groupID)
            defer { ContentBlockerService.markDisabledSitesApplyFinished(groupIdentifier: groupID) }

            switch mode {
            case .master: await manager.setWhitelistedDomains(list)
            case .filterOnly: await manager.setFilterDisabledDomains(list)
            case .allComponents:
                guard await manager.setAllSiteComponentsDisabled(disabled, onHost: normalizedHost) else {
                    replyError(context, "Failed to save site settings"); return
                }
            }
            reply(context, await reloadAfterSiteDisabledChange(disabled: disabled, includeOK: mode != .master, manager: manager))
        }
    }

    // MARK: - Fix This Site (#1289)

    @MainActor
    private static func siteFixPayload(for rawHost: String, manager: ProtobufDataManager) -> [String: Any] {
        guard let host = DisabledSitesNormalizer.normalizedDomain(rawHost),
              let fix = SiteFix.active(SiteFix.saved(for: host), for: host, in: manager.appData, cosmeticSites: CosmeticFilteringPreference.sites()) else {
            return ["done": false]
        }
        return [
            "done": true, "changed": !fix.isEmpty,
            "needsApp": fix.needsApply && UpgradeStateStore.hasUnappliedFilterChanges(),
            "more": !SiteFix.extraLists(for: host, in: manager.appData, defaultLists: DefaultFilterLists.published()).isEmpty,
        ]
    }

    private static func handleSetSiteFix(message: [String: Any?], context: NSExtensionContext) {
        let undo = message["undo"] as? Bool ?? false, more = message["more"] as? Bool ?? false
        guard let host = DisabledSitesNormalizer.normalizedDomain(trimmed(message, "host")) else {
            replyError(context, "Invalid host"); return
        }
        Task { @MainActor in
            let manager = await freshDataManager()
            let cosmeticSites = CosmeticFilteringPreference.sites()
            let saved = SiteFix.saved(for: host)
            let defaultLists = DefaultFilterLists.published()
            let fix = if undo {
                SiteFix.active(saved, for: host, in: manager.appData, cosmeticSites: cosmeticSites)
            } else if more {
                SiteFix.continuing(for: host, in: manager.appData, cosmeticSites: cosmeticSites, saved: saved, defaultLists: defaultLists)
            } else {
                SiteFix.starting(for: host, in: manager.appData, cosmeticSites: cosmeticSites, saved: saved, defaultLists: defaultLists)
            }
            guard let fix, !BlockingPauseStore.isPaused() else {
                reply(context, siteFixReply(for: host, applying: false, manager: manager)); return
            }
            // Saved before anything is cleared, so closing the popover mid-fix loses nothing.
            if !undo { SiteFix.save(fix, for: host) }

            let groupID = GroupIdentifier.shared.value
            ContentBlockerService.markDisabledSitesApplyStarted(groupIdentifier: groupID)
            defer { ContentBlockerService.markDisabledSitesApplyFinished(groupIdentifier: groupID) }

            let hadCompiledZapperRules = !undo && fix.zapperWasOff == false && SiteFix.hasCompiledZapperRules(for: host, in: manager.appData)
            if !fix.isEmpty {
                let saved = await manager.updateDataImmediately { data in
                    if undo { fix.restore(to: &data, host: host) } else { fix.clear(from: &data, host: host) }
                }
                guard saved else { replyError(context, "Failed to save site settings"); return }
                UserScriptManager.invalidateDocumentStartExecutionCache()
            }
            // Zapper rules and list scopes are compiled in; only the app can recompile them.
            var needsApply = !fix.lists.isEmpty || !fix.listsTurnedOff.isEmpty || hadCompiledZapperRules
            var cosmeticDisabledSites: [String]?
            if !fix.cosmetic.isEmpty {
                let nextSites = undo
                    ? fix.restoredCosmeticSites(cosmeticSites)
                    : CosmeticFilteringPreference.clearingOverride(sites: cosmeticSites, onHost: host)
                CosmeticFilteringPreference.setSites(nextSites)
                let isEnabled = CosmeticFilteringPreference.isEnabled(), compiledSites = CosmeticFilteringPreference.compiledSites()
                cosmeticDisabledSites = CosmeticFilteringPreference.fastPathDisabledSites(isEnabled: isEnabled, sites: nextSites, compiledSites: compiledSites)
                if CosmeticFilteringPreference.isEnabled(onHost: host, isEnabled: isEnabled, sites: nextSites),
                   CosmeticFilteringPreference.requiresFullApply(enablingHost: host, compiledSites: compiledSites) {
                    needsApply = true
                }
            }
            if fix.changesDisabledSites, !more {
                let outcome = await reloadAfterSiteDisabledChange(
                    disabled: false, includeOK: true, cosmeticDisabledSites: cosmeticDisabledSites, manager: manager
                )
                if outcome["requiresFullApply"] as? Bool == true || (outcome["failedTargets"] as? Int ?? 0) > 0 { needsApply = true }
            }
            if needsApply { UpgradeStateStore.markUnappliedFilterChanges() }

            if undo {
                SiteFix.save(nil, for: host)
            } else {
                var finished = fix
                finished.finished = true
                finished.needsApply = needsApply
                SiteFix.save(finished, for: host)
            }
            #if os(macOS)
            let applying = needsApply ? await requestUpdateFromApp() : false
            #else
            let applying = false
            #endif
            var payload = siteFixReply(for: host, applying: applying, manager: manager)
            payload["requiresFullApply"] = needsApply
            reply(context, payload)
        }
    }

    @MainActor
    private static func siteFixReply(for host: String, applying: Bool, manager: ProtobufDataManager) -> [String: Any?] {
        [
            "ok": true, "siteFix": siteFixPayload(for: host, manager: manager),
            "applying": applying, "zapperDisabled": manager.isZapperDisabled(forHost: host),
        ]
    }

    private static func handleGetSiteReportURL(message: [String: Any?], context: NSExtensionContext) {
        let host = DisabledSitesNormalizer.normalizedDomain(trimmed(message, "host"))
        #if os(macOS)
        let platform = "macOS"
        #else
        let platform = "iOS"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))"
        Task { @MainActor in
            let url = SiteReport.url(
                host: host, lists: await freshDataManager().getFilterLists(),
                extraListsOff: host.flatMap { SiteFix.saved(for: $0) }?.listsTurnedOff.isEmpty == false,
                system: "\(platform) \(os.majorVersion).\(os.minorVersion)", version: version
            )
            reply(context, ["ok": url != nil, "url": url?.absoluteString])
        }
    }

    private static func siteCosmeticFilteringStatePayload(for host: String) -> [String: Any] {
        let globalEnabled = CosmeticFilteringPreference.isEnabled()
        let sites = CosmeticFilteringPreference.sites()
        let enabled = host.isEmpty ? globalEnabled : CosmeticFilteringPreference.isEnabled(onHost: host, isEnabled: globalEnabled, sites: sites)
        let overrideState = host.isEmpty ? CosmeticFilteringPreference.OverrideState.none : CosmeticFilteringPreference.overrideState(onHost: host, isEnabled: globalEnabled, sites: sites)
        return ["ok": true, "enabled": enabled, "globalEnabled": globalEnabled, "overrideState": overrideState.rawValue]
    }

    private static func handleSetSiteCosmeticFilteringState(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        let reset = message["reset"] as? Bool ?? false
        let requestedEnabled = message["enabled"] as? Bool ?? true
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(host) else {
            replyError(context, "Invalid host"); return
        }

        Task { @MainActor in
            let globalEnabled = CosmeticFilteringPreference.isEnabled()
            let previousSites = CosmeticFilteringPreference.sites()
            let nextSites = reset
                ? CosmeticFilteringPreference.clearingOverride(sites: previousSites, onHost: normalizedHost)
                : CosmeticFilteringPreference.updating(sites: previousSites, enabled: requestedEnabled, onHost: normalizedHost, globalEnabled: globalEnabled)
            let nextEnabled = CosmeticFilteringPreference.isEnabled(onHost: normalizedHost, isEnabled: globalEnabled, sites: nextSites)
            let nextOverrideState = CosmeticFilteringPreference.overrideState(onHost: normalizedHost, isEnabled: globalEnabled, sites: nextSites)
            let compiledSites = CosmeticFilteringPreference.compiledSites()
            let needsFullApplyForEnable = nextEnabled && CosmeticFilteringPreference.requiresFullApply(enablingHost: normalizedHost, compiledSites: compiledSites)

            guard nextSites != previousSites else {
                reply(context, [
                    "ok": true, "enabled": nextEnabled, "globalEnabled": globalEnabled, "overrideState": nextOverrideState.rawValue,
                    "changed": false, "reloadedTargets": 0, "skippedTargets": 0, "failedTargets": 0, "requiresFullApply": needsFullApplyForEnable
                ])
                return
            }

            CosmeticFilteringPreference.setSites(nextSites)
            let effectiveDisabledSites = await currentFilterDisabledSites()
            let cosmeticDisabledSites = CosmeticFilteringPreference.fastPathDisabledSites(isEnabled: globalEnabled, sites: nextSites, compiledSites: compiledSites)
            let platform = currentPlatform
            let summary = await Task.detached(priority: .userInitiated) {
                await applyDisabledSitesFastPath(disabledSites: effectiveDisabledSites, cosmeticDisabledSites: cosmeticDisabledSites, platform: platform)
            }.value
            let needsFullApply = summary.requiresFullApply || needsFullApplyForEnable
            if needsFullApply || summary.failedTargets > 0 { UpgradeStateStore.markUnappliedFilterChanges() }
            reply(context, [
                "ok": true, "enabled": nextEnabled, "globalEnabled": globalEnabled, "overrideState": nextOverrideState.rawValue,
                "changed": true, "reloadedTargets": summary.reloadedTargets, "skippedTargets": summary.skippedTargets,
                "failedTargets": summary.failedTargets, "requiresFullApply": needsFullApply
            ])
        }
    }

    private static func blockingPausedStatePayload() -> [String: Any] {
        let components = BlockingPauseStore.pausedComponents()
        #if os(macOS)
        let resumeAvailable = NSRunningApplication.runningApplications(withBundleIdentifier: "skula.wBlock").contains { !$0.isTerminated }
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
            "resuming": !components.isEmpty && BlockingPauseStore.resumeStatus().status == .applying,
            "resumeAvailable": resumeAvailable,
            "needsAppUpgrade": needsAppUpgrade
        ]
    }

    private static func handleGetPopupState(message: [String: Any?], context: NSExtensionContext) {
        let rawHost = trimmed(message, "host")
        let rawURL = trimmed(message, "url")
        let urlString = rawURL.isEmpty ? nil : rawURL
        let host = rawHost.isEmpty ? (urlString.flatMap(URL.init(string:))?.host ?? "") : rawHost

        Task { @MainActor in
            let manager = await freshDataManager()
            let siteFilterLists: [String: Any] = DisabledSitesNormalizer.normalizedDomain(host).map {
                siteFilterListsPayload(for: $0, from: manager.getFilterLists())
            } ?? ["ok": true, "categories": [[String: Any]](), "lists": [[String: Any]]()]
            let zapperState: [String: Any] = host.isEmpty
                ? ["ok": true, "rules": [String](), "inheritedRules": [String](), "disabled": false, "paused": BlockingPauseStore.isPaused(.elementZapper)]
                : zapperRulesPayload(hostname: host, manager: manager)
            reply(context, [
                "ok": true,
                "pauseState": blockingPausedStatePayload(),
                "siteState": siteFilterDisabledStatePayload(for: host, manager: manager),
                "siteFilterLists": siteFilterLists,
                "zapperState": zapperState,
                "noAutoplayState": noAutoplayStatePayload(for: host, manager: manager),
                "cosmeticState": siteCosmeticFilteringStatePayload(for: host),
                "pageUserScripts": await pageUserScriptsPayload(for: urlString, refreshedDataManager: manager),
                "siteFix": siteFixPayload(for: host, manager: manager),
            ])
        }
    }

    private static func handleResumeBlocking(context: NSExtensionContext) {
        let paused = BlockingPauseStore.isPaused()
        if paused { BlockingPauseStore.requestResume() }
        let resumeStatus = BlockingPauseStore.resumeStatus()
        reply(context, [
            "ok": true,
            "requested": paused,
            "paused": BlockingPauseStore.isPaused(),
            "status": paused ? resumeStatus.status.rawValue : BlockingPauseStore.ResumeStatus.succeeded.rawValue,
            "error": resumeStatus.error,
            "wakeSupported": !paused,
            "wakeAttempted": false,
            "wakeSucceeded": !paused
        ])
    }

    private static func handleOpenApp(message: [String: Any?], context: NSExtensionContext) {
        #if os(macOS)
        let destination = trimmed(message, "destination")
        let targetURL: URL
        if destination == "subscribe" {
            guard let rawLocation = message["location"] as? String,
                  let validatedLocation = FilterListURLSupport.validatedRemoteURL(from: rawLocation),
                  let subscribeURL = FilterListSubscriptionLink.appURL(location: validatedLocation, title: message["title"] as? String) else {
                replyError(context, "Invalid filter list subscription URL."); return
            }
            targetURL = subscribeURL
        } else {
            var components = URLComponents()
            components.scheme = "wblockapp"
            if destination == "site-overrides" {
                components.host = "site-overrides"
                let host = trimmed(message, "host")
                if !host.isEmpty { components.queryItems = [URLQueryItem(name: "host", value: host)] }
            } else {
                components.host = "open"
            }
            targetURL = components.url ?? URL(string: "wblockapp://open")!
        }
        let opened = NSWorkspace.shared.open(targetURL)
        reply(context, ["ok": opened, "error": opened ? nil : "Could not open wBlock."])
        #else
        replyError(context, "Opening wBlock from the popup is unavailable on this platform.")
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
                listsPayload.append([
                    "id": list.id.uuidString,
                    "name": list.name,
                    "category": category.rawValue,
                    "categoryName": categoryDisplayName,
                    "enabled": list.onlySelectedSites ? inSelected : !inExcluded,
                    "overridden": list.onlySelectedSites ? inSelected : inExcluded,
                    "onlySelectedSites": list.onlySelectedSites,
                ])
            }
        }
        return ["ok": true, "lists": listsPayload]
    }

    private static func updatingFilterList(_ list: FilterList, enabled: Bool, onHost normalizedHost: String) -> FilterList {
        func toggle(_ entries: [String], include: Bool) -> [String] {
            var next = entries
            if include {
                if !CosmeticFilteringPreference.matchesHost(normalizedHost, entries: next) { next.append(normalizedHost) }
            } else {
                next.removeAll { CosmeticFilteringPreference.matchesHost(normalizedHost, entries: [$0]) }
            }
            return FilterListSiteExclusion.normalizedDomains(from: next)
        }
        var updated = list
        if list.onlySelectedSites { updated.selectedSites = toggle(list.selectedSites, include: enabled) }
        else { updated.excludedSites = toggle(list.excludedSites, include: !enabled) }
        return updated
    }

    private static func handleGetSiteFilterLists(message: [String: Any?], context: NSExtensionContext) {
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(trimmed(message, "host")) else {
            reply(context, ["ok": true, "categories": [], "lists": []]); return
        }
        Task { @MainActor in
            let lists = await freshDataManager().getFilterLists()
            reply(context, siteFilterListsPayload(for: normalizedHost, from: lists))
        }
    }

    private static func handleSetSiteFilterListState(message: [String: Any?], context: NSExtensionContext) {
        let enabled = message["enabled"] as? Bool ?? true
        guard let normalizedHost = DisabledSitesNormalizer.normalizedDomain(trimmed(message, "host")),
              let filterID = UUID(uuidString: trimmed(message, "filterId")) else {
            replyError(context, "Invalid filter list request"); return
        }
        Task { @MainActor in
            _ = await freshDataManager()
            var lists = ProtobufDataManager.shared.getFilterLists()
            guard let index = lists.firstIndex(where: { $0.id == filterID }) else {
                replyError(context, "Filter list not found"); return
            }
            let updated = updatingFilterList(lists[index], enabled: enabled, onHost: normalizedHost)
            let changed = updated.excludedSites != lists[index].excludedSites || updated.selectedSites != lists[index].selectedSites
            if changed {
                lists[index] = updated
                guard await ProtobufDataManager.shared.updateFilterLists(lists) else {
                    replyError(context, "Failed to save filter list settings"); return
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
        reply(context, ["ok": true, "status": resumeStatus.status.rawValue, "error": resumeStatus.error, "paused": BlockingPauseStore.isPaused()])
    }

    private static func handleGetBlockingState(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        Task { @MainActor in
            let paused = BlockingPauseStore.isPaused(.filters)
            let disabled: Bool = if host.isEmpty { false } else { HostMatcher.isHostDisabled(host: host, disabledSites: await currentFilterDisabledSites()) }
            reply(context, [
                "disabled": disabled, "paused": paused,
                "engineTimestamp": FilterEngineStore.currentTimestamp(groupIdentifier: GroupIdentifier.shared.value),
                "cosmeticFiltering": CosmeticFilteringPreference.isEnabled(onHost: host)
            ])
        }
    }

    private static func dnrSlicePayload(
        disabledSites: Bool, paused: Bool, groupIdentifier: String, offset: Int, limit: Int, knownVersion: String?
    ) -> [String: Any] {
        if paused {
            return disabledSites
                ? RemoveParamDNRRuleGenerator.emptyDisabledSiteRulesPayload(offset: offset, limit: limit, knownVersion: knownVersion)
                : RemoveParamDNRRuleGenerator.emptyRulesPayload(offset: offset, limit: limit, knownVersion: knownVersion)
        }
        return disabledSites
            ? RemoveParamDNRRuleGenerator.loadDisabledSiteRulesPayload(groupIdentifier: groupIdentifier, offset: offset, limit: limit, knownVersion: knownVersion)
            : RemoveParamDNRRuleGenerator.loadRulesPayload(groupIdentifier: groupIdentifier, offset: offset, limit: limit, knownVersion: knownVersion)
    }

    private static func handleGetDNRRules(message: [String: Any?], context: NSExtensionContext, disabledSites: Bool) {
        let offset = message["offset"] as? Int ?? 0
        let limit = message["limit"] as? Int ?? 250
        let knownVersion = message["knownVersion"] as? String
        let groupIdentifier = GroupIdentifier.shared.value
        Task.detached(priority: .userInitiated) {
            let paused = BlockingPauseStore.isPaused(.filters)
            var payload = dnrSlicePayload(
                disabledSites: disabledSites, paused: paused, groupIdentifier: groupIdentifier,
                offset: offset, limit: limit, knownVersion: knownVersion
            )
            if !disabledSites && offset == 0 {
                payload["searchRedirects"] = paused ? [] : RegexRedirectPreference.safariAddressBarRedirectEntries(groupIdentifier: groupIdentifier)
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
    /// Asks the app, launching it hidden if needed, to update and apply. False when it can't start now.
    private static func requestUpdateFromApp() async -> Bool {
        guard let claim = FilterUpdatePopupStatus.requestUpdate() else { return false }
        if NSRunningApplication.runningApplications(withBundleIdentifier: "skula.wBlock").contains(where: { !$0.isTerminated }) { return true }
        if await launchContainingAppHeadless(reason: .popupUpdate) { return true }
        _ = FilterUpdatePopupStatus.finish(.failed(message: "Open wBlock to update filters."), claim: claim)
        return false
    }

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
            reply(context, ["ok": true, "accepted": false, "state": FilterUpdatePopupStatus.State.failed.rawValue, "error": "Open wBlock to finish updating."])
            return
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: "skula.wBlock").contains(where: { !$0.isTerminated }) {
            reply(context, ["ok": true, "accepted": FilterUpdatePopupStatus.requestUpdate() != nil, "state": FilterUpdatePopupStatus.State.running.rawValue])
            return
        }
        Task {
            switch await FilterUpdateClient.shared.startFilterUpdate() {
            case .started:
                reply(context, ["ok": true, "accepted": true, "state": FilterUpdatePopupStatus.State.running.rawValue])
            case .alreadyRunning:
                reply(context, ["ok": true, "accepted": false, "state": FilterUpdatePopupStatus.State.running.rawValue])
            case .timedOut, .unavailable:
                let started = await requestUpdateFromApp()
                reply(context, ["ok": true, "accepted": started, "state": (started ? FilterUpdatePopupStatus.State.running : .failed).rawValue])
            }
        }
        #else
        reply(context, ["ok": false, "accepted": false, "state": FilterUpdatePopupStatus.State.failed.rawValue, "error": "Background filter updates are unavailable on this platform."])
        #endif
    }

    private static let userScriptRefreshQueue = ExtensionUserScriptRefreshGate()

    private static func handleMaybeUpdateUserScripts(context: NSExtensionContext) {
        Task { @MainActor in
            let manager = activeUserScriptManager
            guard !BlockingPauseStore.isPaused(.userScripts), await manager.isAutoUpdateEnabledFromDisk() else {
                reply(context, ["ok": true, "skipped": "disabled"]); return
            }
            guard await userScriptRefreshQueue.begin() else {
                reply(context, ["ok": true, "skipped": "running"]); return
            }
            await manager.refreshFromDiskForExecution()
            let result = await manager.autoUpdateEnabledUserScripts(skipFresh: true)
            await userScriptRefreshQueue.finish()
            reply(context, ["ok": true, "updated": result.updated, "failed": result.failed])
        }
    }

    private static func handleMaybeStageFilterUpdates(context: NSExtensionContext) {
        Task {
            guard SharedAutoUpdateManager.appHasAppliedCurrentVersion() else {
                reply(context, ["ok": true, "skipped": "awaiting_app_upgrade"]); return
            }
            var payload: [String: Any] = ["ok": true]
            switch await SharedAutoUpdateManager.shared.stageFilterDownloadsFromExtension(trigger: "SafariBrowsing") {
            case let .staged(updated, checked, hadErrors):
                payload["staged"] = updated; payload["checked"] = checked; payload["errors"] = hadErrors
                #if os(macOS)
                if updated > 0, await HeadlessLaunch.shouldAutoRebuildAfterStaging() {
                    let launched = await launchContainingAppHeadless(reason: .stagedDownloads)
                    payload["rebuildLaunched"] = launched
                    if !launched { HeadlessLaunch.recordAutoRebuildLaunchOutcome(.launchFailed) }
                }
                #endif
            case let .noUpdates(checked, hadErrors):
                payload["staged"] = 0; payload["checked"] = checked; payload["errors"] = hadErrors
            case let .skipped(reason):
                payload["skipped"] = reason
            }
            reply(context, payload)
        }
    }

    private static func handleGetFilterUpdateStatus(context: NSExtensionContext) {
        let status = FilterUpdatePopupStatus.consumeSnapshot()
        reply(context, [
            "ok": true, "state": status.state.rawValue, "startedAt": status.startedAt, "finishedAt": status.finishedAt,
            "checkedFilters": status.checkedFilters, "updatedFilters": status.updatedFilters,
            "error": (status.state == .failed && status.error == nil) ? "The background update did not complete." : status.error
        ])
    }

    private static func shouldIgnoreExtensionDiagnostic(_ fields: [String: String]) -> Bool {
        fields["event"] == "support_decision" && fields["source"] == "background" && fields["outcome"] == "unsupported"
            && (fields["reason"] == "missing_url" || (fields["reason"] == "unsupported_scheme" && fields["protocol"] == "favorites:"))
    }

    private static func handleLogExtensionDiagnostic(message: [String: Any?], context: NSExtensionContext) {
        let fields = (message["fields"] as? [String: Any])?.mapValues { String(describing: $0) } ?? [:]
        reply(context, ["ok": true])
        guard !fields.isEmpty, !shouldIgnoreExtensionDiagnostic(fields) else { return }
        DispatchQueue.global(qos: .utility).async {
            let line = fields.map { "\($0.key)=\($0.value.replacingOccurrences(of: " ", with: "_"))" }.sorted().joined(separator: " ")
            SharedLogFile.append("diagnostic \(line)", to: sharedWebExtensionLogFilename)
            os_log(.info, "Web extension diagnostic: %@", fields.description)
        }
    }

    private static func applyDisabledSitesFastPath(
        disabledSites: [String], cosmeticDisabledSites: [String]? = nil, platform: Platform
    ) async -> (reloadedTargets: Int, skippedTargets: Int, failedTargets: Int, requiresFullApply: Bool) {
        let groupID = GroupIdentifier.shared.value
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: platform)
        // Never fast-reload bases left half-written by an interrupted multi-blocker rebuild.
        if ContentBlockerService.hasIncompleteRebuild(groupIdentifier: groupID) {
            return (0, targets.count, 0, true)
        }

        var targetsToReload: [ContentBlockerTargetInfo] = []
        var updateFailures = 0, fullApplyTargets = 0
        for target in targets {
            do {
                _ = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
                    groupIdentifier: groupID, targetRulesFilename: target.rulesFilename,
                    disabledSites: disabledSites, cosmeticDisabledSites: cosmeticDisabledSites, includeAdvancedRules: false
                )
                targetsToReload.append(target)
            } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                fullApplyTargets += 1
            } catch {
                updateFailures += 1
            }
        }

        let unchangedTargets = max(targets.count - targetsToReload.count - updateFailures - fullApplyTargets, 0)
        guard !targetsToReload.isEmpty else { return (0, unchangedTargets, updateFailures, fullApplyTargets > 0) }
        let results = await reloadTargetsWithRetry(targetsToReload)
        return (results.reloadedTargets, unchangedTargets + results.skippedTargets, results.failedTargets + updateFailures, fullApplyTargets > 0)
    }

    private static func reloadTargetsWithRetry(_ targets: [ContentBlockerTargetInfo]) async -> (reloadedTargets: Int, skippedTargets: Int, failedTargets: Int) {
        let groupID = GroupIdentifier.shared.value
        return await withTaskGroup(of: ContentBlockerService.ReloadAttemptResult.self) { group in
            for target in targets {
                group.addTask {
                    await ContentBlockerService.reloadIfNeeded(identifier: target.bundleIdentifier, targetRulesFilename: target.rulesFilename, groupIdentifier: groupID)
                }
            }
            var reloaded = 0, skipped = 0, failed = 0
            for await result in group {
                if !result.success { failed += 1 } else if result.skipped { skipped += 1 } else { reloaded += 1 }
            }
            return (reloaded, skipped, failed)
        }
    }

    private static func handleGetUserScriptsRequest(message: [String: Any?], context: NSExtensionContext) {
        Task { @MainActor in reply(context, await getUserScripts(message: message)) }
    }

    @MainActor
    private static func getUserScripts(
        message: [String: Any?], retryCount: Int = 0, refreshedDataManager: ProtobufDataManager? = nil
    ) async -> [String: Any?] {
        guard !BlockingPauseStore.isPaused(.userScripts),
              let urlString = message["url"] as? String,
              let page = URL(string: urlString), page.host?.isEmpty == false,
              ["http", "https"].contains(page.scheme?.lowercased() ?? "") else {
            return userScriptsResponse(userScripts: [])
        }

        let includeContent = message["includeContent"] as? Bool == true
        let maxInlineContentBytes = message["maxInlineContentBytes"] as? Int ?? Int.max
        let cachedContent = message["cachedContent"] as? [String: String] ?? [:]
        let userScriptManager = activeUserScriptManager
        await userScriptManager.refreshFromDiskForExecution(alreadyRefreshedDataManager: refreshedDataManager)
        let payloadMutationRevision = userScriptManager.payloadMutationRevision
        // The extension's own redirect-guard.js runs in place of the downloaded copy.
        let matchedScripts = userScriptManager.getEnabledUserScriptsForURL(urlString).filter { !BuiltInUserScripts.isRedirectGuard($0) }
        let userScripts = matchedScripts.filter { !$0.noframes || message["isTopFrame"] as? Bool == true }

        let documentStartInlineCap = max(maxInlineContentBytes, Self.documentStartInlineContentCap)
        var remainingInlineBudget = Self.totalInlineResponseBudget
        let inlineOrder = userScripts.indices.sorted {
            let lhsStart = userScripts[$0].runAt == "document-start", rhsStart = userScripts[$1].runAt == "document-start"
            return lhsStart != rhsStart ? lhsStart : $0 < $1
        }
        var descriptorsByIndex = [Int: [String: Any]](minimumCapacity: userScripts.count)

        for index in inlineOrder {
            let script = userScripts[index]
            if script.isUserStyle {
                guard let css = UserStyleSupport.effectiveCSS(forContent: script.content, compiledBody: script.compiledStyleBody, url: urlString) else { continue }
                var descriptor: [String: Any] = [
                    "id": script.id.uuidString, "kind": "style", "name": script.name, "version": script.version,
                    "description": script.description, "runAt": "document-start", "noframes": false,
                    "updateURL": script.updateURL ?? "", "downloadURL": script.downloadURL ?? ""
                ]
                if includeContent {
                    let cssBytes = css.utf8.count
                    if cssBytes <= documentStartInlineCap, cssBytes <= remainingInlineBudget {
                        descriptor["content"] = css
                        remainingInlineBudget -= cssBytes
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
                ? userScriptPreparedPayloadCache.payload(for: script, payloadRevision: payloadMutationRevision, runtimePrefix: runtimePrefix)
                : nil
            var descriptor = userScriptDescriptor(
                script, payloadRevision: payloadMutationRevision,
                contentDigest: runtimePrefix != nil ? prepared?.contentDigest(from: script.content) : nil
            )
            descriptor["disabledHosts"] = userScriptManager.disabledHosts(forScriptID: script.id)
            if let runtimeFeatures = runtimeFeaturesPayload(for: script) { descriptor["runtimeFeatures"] = runtimeFeatures }
            let siteAccess = userScriptManager.siteAccess(forScriptID: script.id)
            if siteAccess.onlySelectedSites { descriptor["allowedHosts"] = siteAccess.hosts }
            if script.usesGMStorage {
                descriptor["storageSnapshot"] = await UserScriptStorageManager.shared.snapshot(for: script.id.uuidString)
            }
            if shouldInline, let prepared {
                let inlinePayloadBytes = prepared.utf8ByteCount + script.resourceContents.values.reduce(0) { $0 + $1.utf8.count }
                let perScriptCap = script.runAt == "document-start" ? documentStartInlineCap : maxInlineContentBytes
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

    private static func omitCachedContent(_ descriptor: inout [String: Any], cachedContent: [String: String]) {
        guard let content = descriptor["content"] as? String, descriptor["resources"] == nil,
              let id = descriptor["id"] as? String else { return }
        let key = (descriptor["contentDigest"] as? String) ?? UserStylePreprocessorService.digest(content)
        descriptor["contentKey"] = key
        if cachedContent[id] == key { descriptor.removeValue(forKey: "content") }
    }

    private static func userScriptsResponse(userScripts: [[String: Any]], error: String? = nil, emptySubframes: Bool = false) -> [String: Any?] {
        var response: [String: Any?] = ["userScripts": userScripts, "emptySubframes": emptySubframes]
        if let error { response["error"] = error }
        return response
    }

    private static func runtimeConfigurationPrefix(for script: UserScript) -> String? {
        if DarkReaderAppearancePreference.matches(scriptURL: script.url) {
            return DarkReaderAppearancePreference.configuredExecutableContent(
                "", followsSystemAppearance: DarkReaderAppearancePreference.followsSystemAppearance(), pureBlack: DarkReaderAppearancePreference.pureBlack()
            )
        }
        if DeArrowPreference.matches(scriptURL: script.url) {
            return DeArrowPreference.configuredExecutableContent("", settings: TubeCleanerDeArrowPreference.settings())
        }
        if PlayerCleanerPreference.matches(scriptURL: script.url) {
            return PlayerCleanerPreference.configuredExecutableContent("", features: PlayerCleanerPreference.features())
        }
        if TubeCleanerDeArrowPreference.matches(scriptURL: script.url) {
            var legacySettings = TubeCleanerDeArrowPreference.settings()
            legacySettings.enabled = false
            return TubeCleanerDeArrowPreference.configuredExecutableContent("", settings: legacySettings, features: TubeCleanerDeArrowPreference.features())
        }
        return nil
    }

    private static func runtimeFeaturesPayload(for script: UserScript) -> [String: Bool]? {
        if PlayerCleanerPreference.matches(scriptURL: script.url) {
            let f = PlayerCleanerPreference.features()
            return ["autoPictureInPicture": f.autoPictureInPicture, "backgroundPlayback": f.backgroundPlayback]
        }
        if TubeCleanerDeArrowPreference.matches(scriptURL: script.url) {
            let f = TubeCleanerDeArrowPreference.features()
            return [
                "chapters": f.chapters, "captions": f.captions, "pictureInPicture": f.pictureInPicture,
                "backgroundPlayback": f.backgroundPlayback, "sponsorBlock": f.sponsorBlock, "resumePosition": f.resumePosition,
                "toolbar": f.toolbar, "hideShorts": f.hideShorts, "disableAutoplay": f.disableAutoplay,
                "disableStableVolume": f.disableStableVolume, "disableAmbientMode": f.disableAmbientMode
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
        if let cached = cachedNamespaces[script.id] { return cached }
        let namespace = UserScriptMetadataParser.extractValue(for: "namespace", from: script.content) ?? ""
        cachedNamespaces[script.id] = namespace
        return namespace
    }

    @MainActor
    private static func userScriptDescriptor(_ script: UserScript, payloadRevision: UInt64, contentDigest: String? = nil) -> [String: Any] {
        let resourceNames = (!script.resourceContents.isEmpty ? Array(script.resourceContents.keys) : Array(Set(script.resource.map(\.name)))).sorted()
        let prefersPageWorld = script.grant.contains { $0.caseInsensitiveCompare("unsafeWindow") == .orderedSame }
            || (!script.grant.isEmpty && script.grant.allSatisfy { $0.caseInsensitiveCompare("none") == .orderedSame })
        var descriptor: [String: Any] = [
            "id": script.id.uuidString, "name": script.name,
            "namespace": cachedNamespace(for: script, payloadRevision: payloadRevision),
            "version": script.version, "description": script.description,
            "sourceURL": script.url?.absoluteString ?? "", "isLocal": script.isLocal, "isEnabled": script.isEnabled,
            "runAt": script.runAt, "noframes": script.noframes,
            "injectInto": (script.injectInto == "auto" && prefersPageWorld) ? "page" : script.injectInto,
            "grant": script.grant, "connect": script.connect, "require": script.require,
            "resourceURLs": script.resource.map { "\($0.name)=\($0.url)" },
            "matches": script.matches, "excludeMatches": script.excludeMatches,
            "includes": script.includes, "excludes": script.excludes,
            "updateURL": script.updateURL ?? "", "downloadURL": script.downloadURL ?? "", "resourceNames": resourceNames
        ]
        if let contentDigest { descriptor["contentDigest"] = contentDigest }
        return descriptor
    }

    private static let documentStartInlineContentCap = 4 * 1024 * 1024
    private static let totalInlineResponseBudget = 16 * 1024 * 1024

    @MainActor
    private static func pageUserScriptsPayload(for urlString: String?, refreshedDataManager: ProtobufDataManager? = nil) async -> [String: Any] {
        guard !BlockingPauseStore.isPaused(.userScripts), let urlString, !urlString.isEmpty else {
            return ["userScripts": [[String: Any]](), "siteDisabled": false]
        }
        let manager = activeUserScriptManager
        await manager.refreshFromDiskForExecution(alreadyRefreshedDataManager: refreshedDataManager)
        let descriptors: [[String: Any]] = manager.pageUserScripts(for: urlString).map {
            [
                "id": $0.script.id.uuidString, "kind": $0.script.isUserStyle ? "style" : "script",
                "name": $0.script.name, "version": $0.script.version, "description": $0.script.description,
                "disabledForSite": $0.disabledForSite, "running": !$0.disabledForSite
            ]
        }
        return ["userScripts": descriptors, "siteDisabled": manager.areUserScriptsDisabled(onHost: URL(string: urlString)?.host ?? "")]
    }

    private static func handleGetPageUserScriptsRequest(message: [String: Any?], context: NSExtensionContext) {
        guard !BlockingPauseStore.isPaused(.userScripts), let urlString = message["url"] as? String else {
            reply(context, ["userScripts": []]); return
        }
        Task { @MainActor in reply(context, await pageUserScriptsPayload(for: urlString)) }
    }

    private static func handleSetUserScriptsSiteDisabled(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        guard DisabledSitesNormalizer.normalizedDomain(host) != nil else { replyError(context, "Invalid host"); return }
        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            _ = await freshDataManager()
            let ok = await ProtobufDataManager.shared.setUserScriptsDisabled(disabled, onHost: host, includingParents: true)
            reply(context, ["ok": ok, "disabled": ProtobufDataManager.shared.areUserScriptsDisabled(onHost: host)])
        }
    }

    private static func handleSetUserScriptSiteDisabledState(message: [String: Any?], context: NSExtensionContext) {
        guard let scriptIDString = message["scriptId"] as? String, let scriptID = UUID(uuidString: scriptIDString),
              let host = message["host"] as? String else {
            replyError(context, "Missing userscript site setting payload"); return
        }
        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            let ok = await manager.setUserScript(withId: scriptID, disabledOnHost: host, disabled: disabled, includingParents: true)
            reply(context, ok ? ["ok": true] : ["ok": false, "error": "Userscript not found"])
        }
    }

    /// "Always Allow" on the blocked-redirect banner turns the script off for that
    /// site, the same setting as its switch in the popup, so it syncs and can be undone there.
    private static func handleAlwaysAllowRedirects(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            guard let script = manager.userScripts.first(where: BuiltInUserScripts.isRedirectGuard) else {
                replyError(context, "Userscript not found"); return
            }
            reply(context, ["ok": await manager.setUserScript(withId: script.id, disabledOnHost: host, disabled: true)])
        }
    }

    private static func withAuthorizedUserScriptStorage(
        message: [String: Any?], context: NSExtensionContext,
        operation: @escaping @MainActor (UserScript, String, String) async -> (ok: Bool, error: String?)
    ) {
        guard let scriptID = message["scriptId"] as? String, let key = message["key"] as? String else {
            replyError(context, "Missing userscript storage payload"); return
        }
        Task { @MainActor in
            let manager = activeUserScriptManager
            await manager.refreshFromDiskForExecution()
            guard let scriptUUID = UUID(uuidString: scriptID), let script = manager.userScript(withId: scriptUUID),
                  script.usesGMStorage, scriptAllowsFrame(script, message: message, manager: manager) else {
                replyError(context, "Userscript storage is not authorized"); return
            }
            let result = await operation(script, scriptID, key)
            reply(context, result.ok ? ["ok": true] : ["ok": false, "error": result.error ?? "Failed to persist userscript storage"])
        }
    }

    private static func handleSetUserScriptStorageValue(message: [String: Any?], context: NSExtensionContext) {
        guard let rawValue = message["rawValue"] as? String else { replyError(context, "Missing userscript storage payload"); return }
        withAuthorizedUserScriptStorage(message: message, context: context) { _, scriptID, key in
            await UserScriptStorageManager.shared.setSerializedValue(rawValue, forKey: key, scriptID: scriptID)
        }
    }

    private static func handleDeleteUserScriptStorageValue(message: [String: Any?], context: NSExtensionContext) {
        withAuthorizedUserScriptStorage(message: message, context: context) { _, scriptID, key in
            await UserScriptStorageManager.shared.deleteValue(forKey: key, scriptID: scriptID)
        }
    }

    /// AdGuard Popup Blocker shares the page's world, so an ordinary page may only
    /// list or unlist its own verified host in the stored allow/silence lists.
    private static func handleSetPopupBlockerHost(message: [String: Any?], context: NSExtensionContext) {
        guard let listed = message["listed"] as? Bool,
              let pageURL = message["pageURL"] as? String,
              let host = URL(string: pageURL)?.host?.lowercased() else {
            replyError(context, "Missing userscript storage payload"); return
        }
        withAuthorizedUserScriptStorage(message: message, context: context) { script, scriptID, key in
            guard !script.isLocal,
                  BuiltInUserScripts.popupBlockerURLs.contains(script.url?.absoluteString ?? ""),
                  key == "allowed" || key == "silenced" else {
                return (false, "Userscript storage is not authorized")
            }
            return await UserScriptStorageManager.shared.setHost(host, listed: listed, inListForKey: key, scriptID: scriptID)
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
            // Never forward a script-supplied Host header; @connect vetted the URL's host.
            guard key.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare("Host") != .orderedSame else { return }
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
        let hostname = trimmed(message, "hostname")
        guard !hostname.isEmpty else { replyError(context, "Missing hostname"); return }
        Task { @MainActor in
            _ = await freshDataManager()
            let added = message["added"] as? [String], removed = message["removed"] as? [String]
            let rules: [String]? = (added != nil || removed != nil)
                ? await ProtobufDataManager.shared.applyZapperRuleDelta(forHost: hostname, added: added ?? [], removed: removed ?? [])
                : await ProtobufDataManager.shared.synchronizeZapperRules(forHost: hostname, rules: message["rules"] as? [String] ?? [])
            if let rules { reply(context, ["ok": true, "rules": rules]) } else { replyError(context, "Failed to save zapper rules") }
        }
    }

    private static func handleGetZapperRules(message: [String: Any?], context: NSExtensionContext) {
        let hostname = trimmed(message, "hostname")
        guard !hostname.isEmpty else { replyError(context, "Missing hostname"); return }
        Task { @MainActor in reply(context, zapperRulesPayload(hostname: hostname, manager: await freshDataManager())) }
    }

    @MainActor
    private static func zapperRulesPayload(hostname: String, manager: ProtobufDataManager) -> [String: Any] {
        [
            "ok": true, "rules": manager.getZapperRules(forHost: hostname),
            "inheritedRules": manager.getInheritedZapperRules(forHost: hostname),
            "disabled": manager.isZapperDisabled(forHost: hostname),
            "paused": BlockingPauseStore.isPaused(.elementZapper)
        ]
    }

    private static func handleSetSiteZapperDisabled(message: [String: Any?], context: NSExtensionContext) {
        let hostname = trimmed(message, "hostname")
        guard !hostname.isEmpty else { replyError(context, "Missing hostname"); return }
        let disabled = message["disabled"] as? Bool ?? false
        Task { @MainActor in
            let manager = await freshDataManager()
            let needsApply = disabled && !manager.isZapperDisabled(forHost: hostname) && SiteFix.hasCompiledZapperRules(for: hostname, in: manager.appData)
            await manager.setZapperRulesDisabled(disabled, forHost: hostname)
            let isDisabled = manager.isZapperDisabled(forHost: hostname)
            guard needsApply, isDisabled else {
                reply(context, ["ok": true, "disabled": isDisabled]); return
            }
            UpgradeStateStore.markUnappliedFilterChanges()
            #if os(macOS)
            // Only the popover asks; the page itself also sends this when it migrates an old setting.
            let applying = message["apply"] as? Bool == true ? await requestUpdateFromApp() : false
            #else
            let applying = false
            #endif
            reply(context, ["ok": true, "disabled": isDisabled, "requiresFullApply": true, "applying": applying])
        }
    }

    @MainActor
    private static func noAutoplayStatePayload(for host: String, manager: ProtobufDataManager) -> [String: Any] {
        let allPaused = BlockingPauseStore.pausedComponents() == .all
        let effectiveBlocked = !allPaused && (host.isEmpty ? manager.isNoAutoplayEnabled : !manager.isAutoplayAllowed(onHost: host))
        return [
            "enabled": effectiveBlocked,
            "siteAllowed": !host.isEmpty && !effectiveBlocked,
            "globalEnabled": manager.isNoAutoplayEnabled,
            "overrideState": host.isEmpty ? "none" : manager.autoplayOverrideState(onHost: host),
            "active": !allPaused && (manager.isNoAutoplayEnabled || !manager.noAutoplayBlockedSites.isEmpty),
        ]
    }

    private static func handleGetNoAutoplayState(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        Task { @MainActor in reply(context, noAutoplayStatePayload(for: host, manager: await freshDataManager())) }
    }

    private static func handleGetGlobalPrivacyControlState(context: NSExtensionContext) {
        Task { @MainActor in
            _ = await freshDataManager()
            reply(context, ["enabled": ProtobufDataManager.shared.isGlobalPrivacyControlEnabled && !ProtobufDataManager.safariHasGlobalPrivacyControl])
        }
    }

    @MainActor
    private static func dynamicScriptsStatePayload(manager: ProtobufDataManager) -> [String: Any] {
        let userScripts: [UserScript]
        if BlockingPauseStore.isPaused(.userScripts) {
            userScripts = []
        } else {
            #if DEBUG
            userScripts = userScriptManagerOverrideForTesting?.userScripts ?? manager.getUserScripts(includePersistedContent: false)
            #else
            userScripts = manager.getUserScripts(includePersistedContent: false)
            #endif
        }

        var redirectGuardActive = false, redirectGuardOnlySelected = false
        var redirectGuardAllowedHosts: [String] = [], redirectGuardExcludedHosts: [String] = []
        if BuiltInUserScripts.supportsNavigationAPI,
           let script = userScripts.first(where: { $0.isEnabled && BuiltInUserScripts.isRedirectGuard($0) }) {
            let siteAccess = manager.userScriptSiteAccess(forScriptID: script.id.uuidString)
            let disabledHosts = manager.getUserScriptDisabledHosts()[script.id.uuidString] ?? []
            redirectGuardExcludedHosts = Set((disabledHosts + manager.userScriptsDisabledSites + manager.disabledSites).compactMap(DisabledSitesNormalizer.normalizedDomain)).sorted()
            redirectGuardOnlySelected = siteAccess.onlySelectedSites
            if siteAccess.onlySelectedSites {
                redirectGuardAllowedHosts = Set(siteAccess.hosts.compactMap(DisabledSitesNormalizer.normalizedDomain)).sorted()
                redirectGuardActive = !redirectGuardAllowedHosts.isEmpty
            } else {
                redirectGuardActive = true
            }
        }

        let zapperPaused = BlockingPauseStore.isPaused(.elementZapper)
        let activeZapperHosts = zapperPaused ? [] : Set(
            manager.getActiveZapperRulesByHost().keys.map { ZapperContentBlockerRuleGenerator.scope(forHost: $0) }.filter { !$0.isEmpty }
        ).sorted()
        let filtersPaused = BlockingPauseStore.isPaused(.filters)
        let warmDisabledHosts = Set((manager.disabledSites + manager.filterDisabledSites).compactMap(DisabledSitesNormalizer.normalizedDomain)).sorted()
        return [
            "ok": true, "userScriptsActive": userScripts.contains(where: \.isEnabled),
            "redirectGuardActive": redirectGuardActive, "redirectGuardOnlySelected": redirectGuardOnlySelected,
            "redirectGuardAllowedHosts": redirectGuardAllowedHosts, "redirectGuardExcludedHosts": redirectGuardExcludedHosts,
            "zapperActive": !activeZapperHosts.isEmpty, "zapperHosts": activeZapperHosts, "zapperPaused": zapperPaused,
            "hasAnyZapperHostState": !manager.getZapperDomains().isEmpty,
            "zapperMenuEnabled": ZapperMenuPreference.isEnabled(),
            "filtersPaused": filtersPaused, "warmFilterStateKey": filtersPaused ? "paused" : warmDisabledHosts.joined(separator: ","),
        ]
    }

    private static func handleGetDynamicScriptsState(context: NSExtensionContext) {
        Task { @MainActor in reply(context, dynamicScriptsStatePayload(manager: await freshDataManager()).mapValues { Optional($0) }) }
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
            let filtersPaused = BlockingPauseStore.isPaused(.filters)
            let bcEnabled = manager.isBlockedRequestCountEnabled && !filtersPaused
            let dnrPayloads = await Task.detached(priority: .userInitiated) {
                (
                    removeParam: dnrSlicePayload(disabledSites: false, paused: filtersPaused, groupIdentifier: groupIdentifier, offset: 0, limit: rpLimit, knownVersion: knownRPVersion),
                    disabledSites: dnrSlicePayload(disabledSites: true, paused: filtersPaused, groupIdentifier: groupIdentifier, offset: 0, limit: dsLimit, knownVersion: knownDSVersion),
                    blockedCount: includeBlockedCount ? RemoveParamDNRRuleGenerator.loadBlockedCountRulesPayload(groupIdentifier: groupIdentifier, enabled: bcEnabled, offset: 0, limit: bcLimit, knownVersion: knownBCVersion) : nil
                )
            }.value
            var result: [String: Any?] = [
                "ok": true, "dynamicScripts": dynamicScriptsStatePayload(manager: manager),
                "noAutoplay": noAutoplayStatePayload(for: "", manager: manager),
                "globalPrivacyControl": ["enabled": manager.isGlobalPrivacyControlEnabled && !ProtobufDataManager.safariHasGlobalPrivacyControl],
                "removeParamDNR": dnrPayloads.removeParam, "disabledSitesDNR": dnrPayloads.disabledSites,
                "searchRedirects": filtersPaused ? [] : RegexRedirectPreference.safariAddressBarRedirectEntries(groupIdentifier: groupIdentifier),
            ]
            if let bcPayload = dnrPayloads.blockedCount { result["blockedCountDNR"] = bcPayload }
            reply(context, result)
        }
    }

    private static func handleSetNoAutoplayEnabled(message: [String: Any?], context: NSExtensionContext) {
        let enabled = message["enabled"] as? Bool ?? false
        Task { @MainActor in
            _ = await freshDataManager()
            let persisted = await ProtobufDataManager.shared.setNoAutoplayEnabled(enabled)
            var payload: [String: Any?] = ["ok": persisted, "enabled": ProtobufDataManager.shared.isNoAutoplayEnabled]
            if !persisted { payload["error"] = "Failed to save" }
            reply(context, payload)
        }
    }

    private static func handleSetNoAutoplaySiteAllowed(message: [String: Any?], context: NSExtensionContext) {
        let host = trimmed(message, "host")
        guard !host.isEmpty else { replyError(context, "Missing host"); return }
        guard DisabledSitesNormalizer.normalizedDomain(host) != nil else { replyError(context, "Invalid host"); return }
        let reset = message["reset"] as? Bool ?? false, allowed = message["allowed"] as? Bool ?? false
        Task { @MainActor in
            _ = await freshDataManager()
            let persisted = reset
                ? await ProtobufDataManager.shared.clearAutoplayOverride(onHost: host, includingParents: true)
                : await ProtobufDataManager.shared.setAutoplayAllowed(allowed, onHost: host)
            let siteAllowed = ProtobufDataManager.shared.isAutoplayAllowed(onHost: host)
            var payload: [String: Any?] = [
                "ok": persisted, "enabled": !siteAllowed, "siteAllowed": siteAllowed,
                "globalEnabled": ProtobufDataManager.shared.isNoAutoplayEnabled,
                "overrideState": ProtobufDataManager.shared.autoplayOverrideState(onHost: host),
            ]
            if !persisted { payload["error"] = "Failed to save" }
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
