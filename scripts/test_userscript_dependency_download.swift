import Foundation
import Network
@testable import wBlockCoreService

// Installing or updating a userscript must fail with an explicit error when any
// @require or @resource dependency cannot be downloaded or returns HTML/protection
// content, rather than silently saving a broken script or overwriting a working one.
@main
@MainActor
struct UserScriptDependencyDownloadRegression {
    struct RouteResponse {
        let status: String
        let contentType: String
        let body: Data
    }

    nonisolated(unsafe) static var routes: [String: RouteResponse] = [:]

    nonisolated private static func textResponse(
        _ body: String,
        status: String = "200 OK",
        contentType: String = "application/javascript"
    ) -> RouteResponse {
        RouteResponse(status: status, contentType: contentType, body: Data(body.utf8))
    }

    static func main() async throws {
        UserScriptManager.skipsStartupDownloadsForTesting = true

        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let requestLine = data
                    .flatMap { String(data: $0, encoding: .utf8) }?
                    .split(separator: "\r\n", maxSplits: 1)
                    .first ?? ""
                let parts = requestLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : "/"
                let response = routes[path] ?? textResponse(
                    "Not Found", status: "404 Not Found", contentType: "text/plain"
                )
                let head = "HTTP/1.1 \(response.status)\r\n"
                    + "Content-Type: \(response.contentType)\r\n"
                    + "Cache-Control: no-store\r\n"
                    + "Content-Length: \(response.body.count)\r\n"
                    + "Connection: close\r\n\r\n"
                var payload = Data(head.utf8)
                payload.append(response.body)
                connection.send(content: payload, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        listener.start(queue: .main)
        while (listener.port?.rawValue ?? 0) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        defer { listener.cancel() }
        let base = "http://127.0.0.1:\(listener.port!.rawValue)"

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-dep-download-\(UUID())")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("userscripts"),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        UserScriptManager.scriptsDirectoryOverrideForTesting = root.appendingPathComponent("userscripts")
        let store = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: root)
        await store.loadData()
        let manager = UserScriptManager.makeIsolatedForTesting(dataManager: store)
        await manager.waitUntilReady()

        // 1. @require HTTP 403 fails install and does not save the script.
        routes["/helper-403.js"] = textResponse("Forbidden", status: "403 Forbidden", contentType: "text/plain")
        routes["/script-403.user.js"] = textResponse("""
        // ==UserScript==
        // @name Shortlinks 403
        // @version 1.0
        // @match *://*/*
        // @require \(base)/helper-403.js
        // ==/UserScript==
        window.initSettings();
        """)
        let err403 = await manager.addUserScript(from: URL(string: "\(base)/script-403.user.js")!)
        guard case .requireDownloadFailed(_, let reason403) = err403 as? UserScriptImportError else {
            fatalError("Expected requireDownloadFailed for 403, got: \(String(describing: err403))")
        }
        precondition(reason403.contains("403"), "Expected HTTP 403 in reason, got: \(reason403)")
        precondition(!manager.userScripts.contains { $0.name == "Shortlinks 403" },
                     "Broken script must not be saved when @require returns 403")

        // 2. @require bot/DDoS protection HTML page fails install cleanly.
        routes["/helper-anubis.js"] = textResponse(
            "<!doctype html><html><head><title>Making sure you're not a bot!</title></head><body><div id=\"anubis_challenge\"></div></body></html>",
            contentType: "text/html"
        )
        routes["/script-anubis.user.js"] = textResponse("""
        // ==UserScript==
        // @name Shortlinks Anubis
        // @version 1.0
        // @match *://*/*
        // @require \(base)/helper-anubis.js
        // ==/UserScript==
        window.initSettings();
        """)
        let errAnubis = await manager.addUserScript(from: URL(string: "\(base)/script-anubis.user.js")!)
        guard case .requireDownloadFailed(_, let reasonAnubis) = errAnubis as? UserScriptImportError else {
            fatalError("Expected requireDownloadFailed for protection page, got: \(String(describing: errAnubis))")
        }
        precondition(reasonAnubis.lowercased().contains("protection"), "Expected protection reason, got: \(reasonAnubis)")
        precondition(!manager.userScripts.contains { $0.name == "Shortlinks Anubis" },
                     "Broken script must not be saved when @require returns protection page")

        // 3. @require ordinary HTML page (200 OK) fails install cleanly.
        routes["/helper-html.js"] = textResponse(
            "<!doctype html><html><body>Sign in to Codeberg</body></html>",
            contentType: "text/html"
        )
        routes["/script-html.user.js"] = textResponse("""
        // ==UserScript==
        // @name Shortlinks HTML
        // @version 1.0
        // @match *://*/*
        // @require \(base)/helper-html.js
        // ==/UserScript==
        window.initSettings();
        """)
        let errHTML = await manager.addUserScript(from: URL(string: "\(base)/script-html.user.js")!)
        guard case .requireDownloadFailed(_, let reasonHTML) = errHTML as? UserScriptImportError else {
            fatalError("Expected requireDownloadFailed for HTML page, got: \(String(describing: errHTML))")
        }
        precondition(reasonHTML.lowercased().contains("html"), "Expected HTML reason, got: \(reasonHTML)")
        precondition(!manager.userScripts.contains { $0.name == "Shortlinks HTML" },
                     "Broken script must not be saved when @require returns HTML")

        // 4. Local import rejects invalid/non-HTTP @require URL (e.g. file://).
        let errLocalInvalid = await manager.addUserScript(fromSourceContent: """
        // ==UserScript==
        // @name Invalid Require Local
        // @version 1.0
        // @match *://*/*
        // @require file:///etc/passwd
        // ==/UserScript==
        void 0;
        """)
        guard case .requireDownloadFailed = errLocalInvalid as? UserScriptImportError else {
            fatalError("Expected requireDownloadFailed for file:// @require, got: \(String(describing: errLocalInvalid))")
        }
        precondition(!manager.userScripts.contains { $0.name == "Invalid Require Local" },
                     "Local script with invalid @require must not be saved")

        // 5. @resource HTTP 404 fails install and does not save the script.
        routes["/helper-ok.js"] = textResponse("window.__settingsHelperReady = true;")
        routes["/script-resource-404.user.js"] = textResponse("""
        // ==UserScript==
        // @name Missing Resource Script
        // @version 1.0
        // @match *://*/*
        // @require \(base)/helper-ok.js
        // @resource settingsCSS \(base)/missing.css
        // ==/UserScript==
        void 0;
        """)
        let errRes = await manager.addUserScript(from: URL(string: "\(base)/script-resource-404.user.js")!)
        guard case .resourceDownloadFailed(let resName, _, let resReason) = errRes as? UserScriptImportError else {
            fatalError("Expected resourceDownloadFailed for 404 resource, got: \(String(describing: errRes))")
        }
        precondition(resName == "settingsCSS" && resReason.contains("404"),
                     "Expected settingsCSS 404 failure, got \(resName): \(resReason)")
        precondition(!manager.userScripts.contains { $0.name == "Missing Resource Script" },
                     "Script with failing @resource must not be saved")

        // 6. Valid @require and tab-separated @resource install succeeds with bundled content.
        routes["/settings.css"] = textResponse(".panel { display: block; }", contentType: "text/css")
        let workingURL = URL(string: "\(base)/working.user.js")!
        routes["/working.user.js"] = textResponse("""
        // ==UserScript==
        // @name Working Shortlinks
        // @version 1.0
        // @match *://*/*
        // @require \(base)/helper-ok.js
        // @resource\tsettingsCSS\t\(base)/settings.css
        // ==/UserScript==
        window.runShortlinks();
        """)
        let workingErr = await manager.addUserScript(from: workingURL)
        precondition(workingErr == nil, "Valid script with @require and @resource must install: \(String(describing: workingErr))")
        guard let installed = manager.userScripts.first(where: { $0.url == workingURL }) else {
            fatalError("Installed working script not found")
        }
        precondition(installed.content.contains("window.__settingsHelperReady = true;"),
                     "Bundled @require code must be included in installed content")
        precondition(installed.resourceContents["settingsCSS"] != nil,
                     "Tab-separated @resource must be downloaded and cached")

        // 7. Updating a working script fails safely without overwriting when @require breaks.
        routes["/helper-ok.js"] = textResponse("Service Unavailable", status: "503 Service Unavailable", contentType: "text/plain")
        routes["/working.user.js"] = textResponse("""
        // ==UserScript==
        // @name Working Shortlinks
        // @version 2.0
        // @match *://*/*
        // @require \(base)/helper-ok.js
        // @resource\tsettingsCSS\t\(base)/settings.css
        // ==/UserScript==
        window.runShortlinksV2();
        """)
        let updated = await manager.updateUserScript(installed, showAlerts: true)
        precondition(!updated, "Update must fail when @require fails")
        precondition(manager.hasError && manager.errorMessage.contains("503"),
                     "Update failure must surface HTTP 503 error, got: \(manager.errorMessage)")
        let preserved = manager.userScript(withId: installed.id)!
        precondition(preserved.version == "1.0", "Existing version must remain intact after failed update")
        precondition(preserved.content.contains("window.__settingsHelperReady = true;"),
                     "Existing bundled helper must remain intact after failed update")
        precondition(preserved.resourceContents["settingsCSS"] != nil,
                     "Existing cached resource must remain intact after failed update")

        // 8. CloudSync remoteSync import of already-bundled local script succeeds offline/without double-bundling.
        let alreadyBundledContent = """
        // @require \(base)/helper-ok.js
        window.__settingsHelperReady = true;

        // ==UserScript==
        // @name Synced Local Script
        // @version 1.0
        // @match *://*/*
        // @require \(base)/helper-ok.js
        // ==/UserScript==
        window.runSynced();
        """
        let syncErr = await manager.addUserScript(
            fromSourceContent: alreadyBundledContent,
            origin: .remoteSync
        )
        precondition(syncErr == nil, "remoteSync of already-bundled local script must succeed: \(String(describing: syncErr))")
        let synced = manager.userScripts.first { $0.name == "Synced Local Script" }!
        let requireMarkerCount = synced.content.components(separatedBy: "// @require \(base)/helper-ok.js").count - 1
        precondition(requireMarkerCount == 2, // 1 prepended header + 1 metadata line
                     "remoteSync must not duplicate already-bundled @require (found \(requireMarkerCount) markers)")

        print("PASS: userscript @require and @resource failures abort install/update cleanly")
    }
}
