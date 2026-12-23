import Foundation
import Network
@testable import wBlockCoreService

// Consolidated userscript suite: matching, payload, metadata, URL/content validation,
// file storage, downloads/mirrors, dependencies, updates, revisions, restore, and disk refresh.

private func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }
private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected { fail("\(message)\nactual: \(actual)\nexpected: \(expected)") }
}

private final class FailingRemovalFileManager: FileManager, @unchecked Sendable {
    var blockedURL: URL?
    override func removeItem(at URL: URL) throws {
        if URL == blockedURL { throw CocoaError(.fileWriteNoPermission) }
        try super.removeItem(at: URL)
    }
}

@MainActor
private final class DownloadFixture {
    enum Reply { case content(Data, mime: String = "application/javascript", redirect: URL? = nil), failure(Error) }
    var replies: [Reply]; var requests: [URL] = []; var accepted: [UserScriptDownload.Content] = []
    init(_ replies: [Reply]) { self.replies = replies }
    func fetch(_ url: URL) async throws -> UserScriptDownload.Content {
        let result = try await UserScriptDownload.fetch(from: url) { endpoint in
            self.requests.append(endpoint)
            guard !self.replies.isEmpty else { throw URLError(.resourceUnavailable) }
            switch self.replies.removeFirst() {
            case .failure(let error): throw error
            case .content(let data, let mime, let redirect):
                return (data, HTTPURLResponse(url: redirect ?? endpoint, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": mime, "Last-Modified": "Wed, 01 Oct 2025 00:00:00 GMT"])!)
            }
        }
        accepted.append(result); return result
    }
}

private struct RouteResponse {
    let status, contentType, cacheControl: String; let location: String?; let body: Data
    static func text(_ body: String, status: String = "200 OK", contentType: String = "application/javascript", cacheControl: String = "no-store", location: String? = nil) -> RouteResponse {
        RouteResponse(status: status, contentType: contentType, cacheControl: cacheControl, location: location, body: Data(body.utf8))
    }
}

@MainActor
private final class LocalHTTPServer {
    private let listener: NWListener
    nonisolated(unsafe) var handler: (String) -> RouteResponse
    var port: UInt16 = 0
    init(handler: @escaping (String) -> RouteResponse) async throws {
        self.handler = handler
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in
            conn.start(queue: .main)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let parts = (data.flatMap { String(data: $0, encoding: .utf8) }?.split(separator: "\r\n", maxSplits: 1).first ?? "").split(separator: " ")
                let res = self?.handler(parts.count >= 2 ? String(parts[1]) : "/") ?? .text("Not Found", status: "404 Not Found", contentType: "text/plain")
                let loc = res.location.map { "Location: \($0)\r\n" } ?? ""
                var payload = Data("HTTP/1.1 \(res.status)\r\nContent-Type: \(res.contentType)\r\nCache-Control: \(res.cacheControl)\r\n\(loc)Content-Length: \(res.body.count)\r\nConnection: close\r\n\r\n".utf8)
                payload.append(res.body)
                conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: .main)
        while (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        self.port = listener.port!.rawValue
    }
    var baseURL: String { "http://127.0.0.1:\(port)" }
    func stop() { listener.cancel() }
}

@MainActor
private func makeIsolatedManager(dataDir: URL) async -> (UserScriptManager, ProtobufDataManager) {
    let dm = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: dataDir)
    await dm.loadData()
    let m = UserScriptManager.makeIsolatedForTesting(dataManager: dm)
    await m.waitUntilReady()
    return (m, dm)
}

private func makeUS(_ name: String, extra: String = "", body: String = "void 0;") -> String {
    "// ==UserScript==\n// @name \(name)\n// @match *://*/*\n\(extra)// ==/UserScript==\n\(body)"
}

private func makeLocalUS(_ name: String, content: String? = nil, enabled: Bool = false) -> UserScript {
    var s = UserScript(name: name, content: content ?? makeUS(name))
    s.parseMetadata(); s.isLocal = true; s.isEnabled = enabled
    return s
}

@MainActor
private func withTempEnv(_ name: String, skipStartupDownloads: Bool = true, _ body: @MainActor (URL, URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-\(name)-\(UUID().uuidString)", isDirectory: true)
    let scripts = root.appendingPathComponent("userscripts", isDirectory: true)
    try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
    let suiteName = "wblock.test.\(name).\(UUID().uuidString)"
    UserScriptModifiedStore.defaultsOverrideForTesting = UserDefaults(suiteName: suiteName)
    UserScriptManager.scriptsDirectoryOverrideForTesting = scripts
    UserScriptManager.skipsStartupDownloadsForTesting = skipStartupDownloads
    defer {
        WebExtensionRequestHandler.userScriptManagerOverrideForTesting = nil
        UserScriptManager.scriptsDirectoryOverrideForTesting = nil
        UserScriptManager.skipsStartupDownloadsForTesting = false
        UserScriptModifiedStore.defaultsOverrideForTesting?.removePersistentDomain(forName: suiteName)
        UserScriptModifiedStore.defaultsOverrideForTesting = nil
        try? FileManager.default.removeItem(at: root)
    }
    try await body(root, scripts)
}

@main
@MainActor
struct UserScriptsSuite {
    static func main() async throws {
        if CommandLine.arguments.contains("--hostile-regex-probe") {
            let hostileURL = String(repeating: "a", count: 12_000) + "!"
            let regexHit = UserScript.matchesIncludePattern("/(a+)+$/", url: hostileURL)
            let globHit = UserScript.matchesIncludePattern("https://" + String(repeating: "a?", count: 400) + "*", url: hostileURL)
            let matchHit = UserScript.matchesMatchPattern("*://example.com/*" + String(repeating: "*a", count: 30) + "z", url: "https://example.com/" + hostileURL)
            var multi = UserScript(name: "multi"); multi.matches = ["*://*/*"]
            multi.excludes = (0..<200).map { "/(.+)+\($0)!$/" }
            let excludeBypass = multi.matches(url: "https://example.com/" + String(repeating: "a", count: 2_000))
            exit((regexHit || globHit || matchHit || excludeBypass) ? 2 : 0)
        }

        testMatchingAndPayload()
        testPatternBudget()
        testMetadataEmojiStrip()
        try testDisplayMetadata()
        try testURLSupport()
        try testContentValidation()
        try testFileStorage()
        try await testGMStorage()
        testRetiredSources()
        await testUpdateOperation()
        try await testDownloadAndMirrors()
        try await testStaleExtensionCleanup()
        try await testUpdateUnchangedSource()
        try await testDependencyDownload()
        try await testRestoreEnabledState()
        try await testPayloadRevision()
        try await testExtensionDiskRefresh()

        print("PASS: userscripts suite (17 sections)")
    }

    // MARK: - 1. Matching, Payload, Connect Policy, Digest & Cache

    private static func testMatchingAndPayload() {
        var metadataLines = ["// ==UserScript==", "// @name tinyShield-sized test", "// @run-at document-start"]
        for i in 0..<6_000 { metadataLines.append("// @match *://example\(i).invalid/*") }
        metadataLines.append(contentsOf: ["// @match *://namemc.com/*", "// @match *://*.namemc.com/*", "// ==/UserScript=="])

        let requiredPrefix = "/* required dependency */\n"
        let body = "(() => { window.__wBlockPayloadTest = true; })();\n"
        let source = requiredPrefix + metadataLines.joined(separator: "\n") + "\n" + body

        var script = UserScript(name: "fallback", content: source)
        script.parseMetadata()
        expectEqual(script.name, "tinyShield-sized test", "metadata name")
        expectEqual(script.runAt, "document-start", "run-at")
        expect(script.matches(url: "https://namemc.com/profile/example"), "exact match")
        expect(script.matches(url: "https://sub.namemc.com/profile/example"), "wildcard match")
        expect(!script.matches(url: "https://unrelated.invalid/"), "unrelated host")
        expect(script.matches(url: "http://namemc.com/"), "*:// matches http")
        expect(!script.matches(url: "ftp://namemc.com/"), "*:// must not match ftp (#751)")
        expect(!UserScript.matchesMatchPattern("*://namemc.com/*", url: "ftp://namemc.com/x"), "structured *:// ftp")
        expect(!UserScript.matchesMatchPattern("*://namemc.com/*?a=*", url: "ftp://namemc.com/x?a=1"), "regex fallback *:// ftp")
        expect(UserScript.matchesMatchPattern("ftp://namemc.com/*", url: "ftp://namemc.com/x"), "explicit ftp://")
        expect(UserScript.matchesMatchPattern("https://namemc.com/profile/example", url: "https://namemc.com/profile/example#bio"), "@match ignores fragments")

        // Glob parity with ICU regex
        let parts = ["", "a", "aa", "*", "**", "a*", "*a", "a*b", "[x]", "?", "é"]
        for first in parts {
            for last in parts {
                let pattern = first + last
                let expr = "^" + NSRegularExpression.escapedPattern(for: pattern)
                    .replacingOccurrences(of: "\\*", with: ".*")
                    .replacingOccurrences(of: "\\?", with: ".") + "$"
                let regex = try! NSRegularExpression(pattern: expr)
                for value in ["", "a", "aa", "aba", "aab", "[x]", "é", "a\n", "a\r", "a\u{0B}", "https://a/b#c"] {
                    let expected = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
                    expect(UserScript.matchesIncludePattern(pattern, url: value) == expected, "glob parity \(pattern)/\(value)")
                }
            }
        }

        // Indexed globs
        var indexedGlobs = UserScript(name: "indexed globs")
        let globs = (0..<80).map { "https://host\($0).invalid/*" } + [
            "https://*.example/*", "*://literal.example/*", "https://user@private.example/*",
            "https://xn--bcher-kva.test/*", "https://%65xample.com/*"
        ]
        indexedGlobs.includes = globs
        for url in ["https://host79.invalid/a", "https://other.invalid/path.example/a",
                    "https://other.invalid/path://literal.example/a", "https://user@private.example/a",
                    "https://xn--bcher-kva.test/a", "https://%65xample.com/a", "https://unmatched.invalid/"] {
            expect(indexedGlobs.matches(url: url) == globs.contains { UserScript.matchesIncludePattern($0, url: url) }, "indexed glob \(url)")
        }
        indexedGlobs.includes = ["*"]
        indexedGlobs.excludes = globs
        expect(!indexedGlobs.matches(url: "https://host79.invalid/a"), "indexed excludes")
        indexedGlobs.excludes = (0..<80).map { "https://changed\($0).invalid/*" }
        expect(indexedGlobs.matches(url: "https://host79.invalid/a"), "exclude mutation invalidates index")

        // Update eligibility & endpoints
        var updateScript = UserScript(name: "Update policy", content: "// local content")
        updateScript.isLocal = false
        for bad in [nil, "", "about:blank", "file:///tmp/script.user.js", "custom://rules", "ftp://example.com/script.js"] as [String?] {
            updateScript.url = bad.flatMap(URL.init(string:))
            expect(!updateScript.canUpdateAutomatically && !updateScript.isEligibleForUpdateCheck && updateScript.resolvedDownloadURL == nil, "non-network skipped")
        }
        updateScript.url = URL(string: "https://example.com/scripts/original.user.js")
        expect(updateScript.canUpdateAutomatically && updateScript.isEligibleForUpdateCheck, "valid remote source eligible")
        updateScript.content = ""
        expect(updateScript.canUpdateAutomatically && !updateScript.isEligibleForUpdateCheck, "empty content can download, not update check")
        updateScript.content = "// content"
        updateScript.downloadURL = "../latest.user.js"
        expectEqual(updateScript.resolvedDownloadURL?.absoluteString, "https://example.com/latest.user.js", "relative endpoint")
        updateScript.updateURL = " none "
        expect(!updateScript.canUpdateAutomatically && updateScript.resolvedMetaURL == nil, "updateURL none opts out")
        updateScript.updateURL = nil; updateScript.downloadURL = "none"
        expect(!updateScript.canUpdateAutomatically, "downloadURL none opts out")
        updateScript.downloadURL = "file:///tmp/script.js"
        expect(!updateScript.canUpdateAutomatically, "non-network downloadURL skipped")
        updateScript.downloadURL = "https://example.com/latest.user.js"; updateScript.url = nil
        expect(updateScript.canUpdateAutomatically, "download metadata alone sufficient")
        updateScript.updatesAutomatically = false
        expect(!updateScript.canUpdateAutomatically, "updatesAutomatically preference")
        updateScript.updatesAutomatically = true; updateScript.isLocal = true
        expect(!updateScript.canUpdateAutomatically, "local remains local")

        var endpoints = UserScript(name: "endpoints", url: URL(string: "https://example.com/original.user.js"),
            content: "// ==UserScript==\n// @name Endpoints\n// @updateURL https://updates.example/meta.js\n// @downloadURL https://updates.example/full.user.js\n// ==/UserScript==")
        endpoints.isLocal = false; endpoints.parseMetadata()
        expect(endpoints.updateURL == "https://updates.example/meta.js" && endpoints.downloadURL == "https://updates.example/full.user.js"
            && endpoints.resolvedMetaURL?.absoluteString == "https://updates.example/meta.js" && endpoints.resolvedDownloadURL?.absoluteString == "https://updates.example/full.user.js", "resolved endpoints")

        // Regex includes/excludes + ReDoS bound + fragments + fail-closed excludes + cache isolation
        expect(UserScript.matchesIncludePattern("/^https:\\/\\/www\\.example\\.com\\/docs\\//", url: "https://www.example.com/docs/start"), "regex @include match")
        expect(!UserScript.matchesIncludePattern("/^https:\\/\\/www\\.example\\.com\\/docs\\//", url: "https://www.example.com/other"), "regex @include reject")
        var regexScript = UserScript(name: "regex")
        regexScript.matches = ["https://example.com/*"]; regexScript.excludes = ["/\\/private(?:\\/|$)/"]
        expect(regexScript.matches(url: "https://example.com/public") && !regexScript.matches(url: "https://example.com/private/x"), "regex @exclude")
        expect(!UserScript.matchesIncludePattern("/" + String(repeating: "a", count: 4_096) + "/", url: "https://example.com/a"), "oversized regex fails closed")
        func makeRegexExclude(_ pattern: String) -> UserScript {
            var s = UserScript(name: "Ex", content: "// ==UserScript==\n// @name Ex\n// @match *://*/*\n// @exclude \(pattern)\n// ==/UserScript==\n")
            s.parseMetadata(); return s
        }
        expect(!makeRegexExclude("/" + String(repeating: "a", count: 4_096) + "/").matches(url: "https://example.com/a"), "oversized regex @exclude fails closed")
        expect(!makeRegexExclude("/(unclosed/").matches(url: "https://example.com/a"), "invalid regex @exclude fails closed")
        expect(!makeRegexExclude("/^https:\\/\\/example\\.com\\/x/").matches(url: "https://example.com/" + String(repeating: "a", count: 17_000)), "oversized URL regex @exclude fails closed")
        expect(!UserScript.matchesIncludePattern("regex:^https://example\\.com/a$", url: "https://example.com/a"), "glob starting with regex: stays literal")
        expect(UserScript.matchesIncludePattern("/^https:\\/\\/example\\.com\\/a$/", url: "https://example.com/a"), "regex after regex: glob still compiles")
        expect(!UserScript.matchesIncludePattern("regex:^https://example\\.com/a$", url: "https://example.com/a"), "glob after regex stays literal")
        expectHostileRegexProbeFinishes()

        var includeFragment = UserScript(name: "frag")
        includeFragment.includes = ["https://example.com/page#section"]
        expect(includeFragment.matches(url: "https://example.com/page#section"), "@include retains fragment")
        var excludeFrag = UserScript(name: "exfrag")
        excludeFrag.matches = ["https://example.com/*"]
        excludeFrag.excludes = ["https://example.com/private", "/^https:\\/\\/example\\.com\\/secret$/", "https://example.com/page#hidden"]
        expect(!excludeFrag.matches(url: "https://example.com/private#top") && !excludeFrag.matches(url: "https://example.com/secret#anchor"), "fragment cannot bypass @exclude")
        expect(!excludeFrag.matches(url: "https://example.com/page#hidden") && excludeFrag.matches(url: "https://example.com/page#visible"), "fragment-specific @exclude still works")

        expect(UserScript.matchesMatchPattern("*://*.payments.*/*", url: "https://payments.example/x")
               && UserScript.matchesMatchPattern("*://*.payments.*/*", url: "https://api.payments.example/x")
               && !UserScript.matchesMatchPattern("*://*.payments.*/*", url: "https://notpayments.example/x"), "apex + subdomain wildcard host")

        var manyGrants = ["// ==UserScript==", "// @name Grants"]
        for i in 0..<2_000 { manyGrants.append("// @grant GM_fn_\(i)"); manyGrants.append("// @require https://example.com/\(i).js") }
        manyGrants.append(contentsOf: ["// @grant GM_fn_0", "// @require https://example.com/0.js", "// ==/UserScript=="])
        var grantScript = UserScript(name: "grants", content: manyGrants.joined(separator: "\n"))
        grantScript.parseMetadata()
        expect(grantScript.grant.count == 2_000 && grantScript.grant.first == "GM_fn_0" && grantScript.require.count == 2_000, "linear O(n) @grant/@require dedup")

        // Magic .tld (#1151)
        for (pat, url, expected) in [
            ("*://google.tld/*", "https://google.com/search", true), ("*://google.tld/*", "https://google.co.uk/search", true),
            ("*://google.tld/*", "https://google.com.au/search", true), ("*://google.tld/*", "https://www.google.com/search", false),
            ("*://google.tld/*", "https://google.evil.com/search", false), ("*://google.tld/*", "https://google.yahoo.com/search", false),
            ("*://google.tld/*", "https://co.uk/", false), ("*://google.tld/*", "https://localhost/", false),
            ("*://google.tld/*", "http://127.0.0.1/", false), ("*://*.tld/*", "https://example.com/", false),
            ("*://.tld/*", "https://example.com/", false), ("*://*.google.tld/*", "https://google.com/", true),
            ("*://*.google.tld/*", "https://www.google.co.jp/maps", true), ("*://*.google.tld/*", "https://google.evil.com/", false),
            ("*://*.google.tld/*", "https://evilgoogle.com/", false), ("*://google.tld:8080/*", "https://google.co.uk:8080/x", true),
            ("*://google.tld:8080/*", "https://google.co.uk/x", false),
        ] { expectEqual(UserScript.matchesMatchPattern(pat, url: url), expected, "@match .tld \(pat) vs \(url)") }
        for (pat, url, expected) in [
            ("https://www.google.tld/search*", "https://www.google.co.uk/search?q=1", true), ("http*://*.amazon.tld/dp/*", "https://www.amazon.co.jp/dp/B001", true),
            ("http*://amazon.tld:8443/*", "https://amazon.de:8443/x", true), ("https://www.google.tld/*", "https://www.google.evil.com/x", false),
            ("https://*.tld/*", "https://example.com/x", false), ("https://example.com/file.tld", "https://example.com/file.tld", true),
            ("https://example.com/file.tld", "https://example.com/file.com", false),
        ] { expectEqual(UserScript.matchesIncludePattern(pat, url: url), expected, "@include .tld \(pat) vs \(url)") }
        var indexedTLD = UserScript(name: "indexed tld")
        indexedTLD.matches = (0..<80).map { "https://pad\($0).invalid/*" } + ["*://*.google.tld/*"]
        indexedTLD.excludeMatches = (0..<80).map { "https://ex\($0).invalid/*" } + ["*://mail.google.tld/*"]
        expect(indexedTLD.matches(url: "https://www.google.co.uk/search") && !indexedTLD.matches(url: "https://mail.google.co.uk/inbox") && !indexedTLD.matches(url: "https://google.evil.com/"), "indexed @match .tld")
        var indexedIncludeTLD = UserScript(name: "indexed include tld")
        indexedIncludeTLD.includes = (0..<80).map { "https://pad\($0).invalid/*" } + ["https://www.google.tld/*"]
        indexedIncludeTLD.excludes = (0..<80).map { "https://ex\($0).invalid/*" } + ["https://www.google.tld/private/*"]
        expect(indexedIncludeTLD.matches(url: "https://www.google.de/search") && !indexedIncludeTLD.matches(url: "https://www.google.de/private/x") && !indexedIncludeTLD.matches(url: "https://www.google.evil.com/search"), "indexed @include .tld")

        // Executable content & storage grants
        let executable = script.executableContent
        expectEqual(executable, requiredPrefix + body, "executable strips metadata")
        expect(source.utf8.count > 128 * 1024 && executable.utf8.count < 128 * 1024, "stripped size fits inline cap")
        expectEqual(UserScript.executableContent(from: "console.log('plain');"), "console.log('plain');", "plain unchanged")

        for grant in ["GM_getValue", "GM_setValue", "GM_deleteValue", "GM_listValues", "GM_addValueChangeListener", "GM_removeValueChangeListener",
                      "GM.getValue", "GM.setValue", "GM.deleteValue", "GM.listValues", "GM.addValueChangeListener", "GM.removeValueChangeListener", " GM.setValue "] {
            var s = UserScript(name: grant); s.grant = [grant]
            expect(s.usesGMStorage, "\(grant) requests storage")
        }
        for grants in [[], ["none"], ["GM_xmlhttpRequest"], ["unsafeWindow"], ["GM_setValue", " none "]] {
            var s = UserScript(name: "no-storage"); s.grant = grants
            expect(!s.usesGMStorage, "\(grants) skips storage")
        }

        // PayloadDataCache
        let payloadCache = UserScriptPayloadDataCache()
        var builds = 0
        let p1 = payloadCache.data(for: "script", source: "first") { builds += 1; return "prepared-\($0)" }
        let p2 = payloadCache.data(for: "script", source: "first") { _ in builds += 1; return nil }
        let p3 = payloadCache.data(for: "script", source: "other") { builds += 1; return "prepared-\($0)" }
        expect(p1 == Data("prepared-first".utf8) && p2 == p1 && p3 == Data("prepared-other".utf8) && builds == 2, "payload data cache")

        // Indexed match parity & mutation
        let padding = (0..<100).map { "https://unused\($0).invalid/*" }
        var indexed = UserScript(name: "indexed")
        indexed.matches = padding + ["*://*.example.org/private*", "https://exact.invalid:8443/*", "https://foo*bar.invalid/*", "https://*/*allowed*", "legacy*"]
        for url in ["https://sub.example.org/private?a=1", "ftp://sub.example.org/private", "https://example.org/public",
                    "https://exact.invalid:8443/x", "https://exact.invalid/x", "https://fooxbar.invalid/x",
                    "https://other.invalid/allowed", "https://other.invalid/no", "https://evil-example.org/private"] {
            expectEqual(indexed.matches(url: url), indexed.matches.contains { UserScript.matchesMatchPattern($0, url: url) }, "indexed match \(url)")
        }
        indexed.matches = padding + ["https://changed.invalid/*"]
        expect(indexed.matches(url: "https://changed.invalid/") && !indexed.matches(url: "https://sub.example.org/private"), "match mutation rebuilds")
        indexed.excludeMatches = padding + ["https://changed.invalid/*"]
        expect(!indexed.matches(url: "https://changed.invalid/"), "indexed exclude")
        indexed.excludeMatches = padding
        expect(indexed.matches(url: "https://changed.invalid/"), "exclude mutation rebuilds")

        // Authoritative equality
        var auth = UserScript(id: UUID(), name: "state", url: URL(string: "https://example.com/a.user.js"), content: "body")
        auth.isEnabled = true; auth.description = "d"; auth.version = "1.0"; auth.matches = ["https://example.com/*"]
        auth.excludeMatches = ["https://example.com/private*"]; auth.includes = ["https://legacy.example/*"]
        auth.excludes = ["https://legacy.example/private*"]; auth.runAt = "document-start"; auth.injectInto = "content"
        auth.grant = ["GM_getValue"]; auth.require = ["https://example.com/dep.js"]
        auth.resource = [UserScriptResource(name: "icon", url: "https://example.com/icon.png")]
        auth.noframes = true; auth.isLocal = false; auth.updateURL = "https://example.com/a.meta.js"
        auth.downloadURL = "https://example.com/a.user.js"; auth.lastUpdated = Date(timeIntervalSince1970: 123)
        auth.updatesAutomatically = false; auth.category = .scripts; auth.localImportIdentity = "identity"
        expect(auth.hasSameAuthoritativeState(as: auth), "identical authoritative state")
        var diff = auth; diff.matches.append("https://other.example/*")
        expect(!auth.hasSameAuthoritativeState(as: diff), "match diff")
        diff = auth; diff.updatesAutomatically.toggle()
        expect(!auth.hasSameAuthoritativeState(as: diff), "update pref diff")
        diff = auth; diff.description = "renamed"
        expect(!auth.hasSameAuthoritativeState(as: diff), "description diff")

        // @connect & GMRedirectPolicyDelegate & allowsGMXMLHttpRequest
        var connectScript = UserScript(name: "connect", content: "// ==UserScript==\n// @connect example.org\n//\t@connect\tlocalhost\n// ==/UserScript==\n// @connect *")
        expectEqual(connectScript.connect, ["example.org", "localhost"], "connect metadata")
        var parsedConnectScript = connectScript
        parsedConnectScript.parseMetadata()
        expectEqual(parsedConnectScript.connect, ["example.org", "localhost"], "connect parsed in parseMetadata")
        expectEqual(UserScript(name: "legacy").connect, ["self"], "missing connect defaults to self")
        connectScript.content = "// ==UserScript==\n// @connect *\n// ==/UserScript=="
        expectEqual(connectScript.connect, ["*"], "connect cache invalidation")
        connectScript.content = "// ==UserScript==\n// @connect\n// ==/UserScript=="
        expectEqual(connectScript.connect, [], "empty connect fails closed")

        let page = URL(string: "https://page.invalid/")!
        for (entries, target, allowed) in [
            (["example.org"], "https://sub.example.org/x", true), (["example.org"], "https://evil-example.org/x", false),
            (["example.org"], "https://example.org.evil/x", false), (["self"], "https://page.invalid:8443/x", true),
            (["self"], "https://sub.page.invalid/x", false), (["example.org"], "https://sub.page.invalid/x", true),
            (["mediafin.be"], "https://apps.page.invalid/x", true), (["mediafin.be"], "https://otherpage.invalid/x", false),
            (["mediafin.be"], "https://invalid/x", false), (["localhost"], "http://localhost:8080/x", true),
            (["*"], "file:///etc/passwd", false), (["*"], "https://user:secret@example.org/", false),
            (["*"], "https://anywhere.invalid/", true), (["https://example.org"], "https://example.org/", false),
            ([String](), "https://page.invalid/", false),
        ] { expectEqual(UserScriptConnectPolicy(entries: entries, pageURL: page, pageSite: "page.invalid").allows(URL(string: target)!), allowed, "connect \(target) \(entries)") }
        for (pageURL, site, target, allowed) in [
            ("https://www.telerama.fr/a", "telerama.fr", "https://apps.telerama.fr/tlr/v1", true),
            ("https://news.bbc.co.uk/", "bbc.co.uk", "https://www.bbc.co.uk/", true),
            ("https://news.bbc.co.uk/", "bbc.co.uk", "https://evil.co.uk/", false),
            ("https://github.io/", nil, "https://me.github.io/", false), ("https://github.io/", nil, "https://github.io/x", true),
            ("http://10.0.1.1/", "1.1", "http://10.0.1.1/x", true), ("http://10.0.1.1/", "1.1", "http://192.168.1.1/x", false),
        ] as [(String, String?, String, Bool)] {
            expectEqual(UserScriptConnectPolicy(entries: ["mediafin.be"], pageURL: URL(string: pageURL)!, pageSite: site).allows(URL(string: target)!), allowed, "same-site connect")
        }

        let session = URLSession(configuration: .ephemeral); defer { session.invalidateAndCancel() }
        let redirectResponse = HTTPURLResponse(url: page, statusCode: 302, httpVersion: nil, headerFields: nil)!
        for (mode, target, allowed) in [("follow", page, true), ("follow", URL(string: "https://outside.invalid/")!, false), ("manual", page, false), ("error", page, false)] {
            let task = session.dataTask(with: page); var called = false
            GMRedirectPolicyDelegate(policy: UserScriptConnectPolicy(entries: ["self"], pageURL: page, pageSite: "page.invalid"), redirect: mode)
                .urlSession(session, task: task, willPerformHTTPRedirection: redirectResponse, newRequest: URLRequest(url: target)) { req in
                    called = true; expectEqual(req != nil, allowed, "redirect \(mode) \(target)")
                }
            expect(called, "redirect callback completed"); task.cancel()
        }
        let crossHost = URL(string: "https://allowed.invalid/")!
        var authed = URLRequest(url: crossHost)
        authed.setValue("secret", forHTTPHeaderField: "Authorization"); authed.setValue("session=secret", forHTTPHeaderField: "Cookie")
        let rTask = session.dataTask(with: page)
        GMRedirectPolicyDelegate(policy: UserScriptConnectPolicy(entries: ["*"], pageURL: page, pageSite: "page.invalid"), redirect: "follow")
            .urlSession(session, task: rTask, willPerformHTTPRedirection: redirectResponse, newRequest: authed) { req in
                expect(req?.url == crossHost && req?.value(forHTTPHeaderField: "Authorization") == nil && req?.value(forHTTPHeaderField: "Cookie") == nil, "strip cross-host auth/cookie")
            }
        rTask.cancel()

        let redirectDelegate = UserScriptDownloadRedirectDelegate(requestedURL: URL(string: "https://example.com/s.user.js")!)
        for (u, ok) in [("https://example.com/v2.user.js", true), ("http://example.com/v2.user.js", false), ("https://cdn.example.net/v2.user.js", true),
                        ("https://127.0.0.1/x", false), ("https://[::1]/x", false), ("https://[2002:7f00:0001::]/x", false), ("https://router.local/x", false)] {
            expectEqual(redirectDelegate.allows(URL(string: u)!), ok, "download redirect \(u)")
        }
        expect(UserScriptDownloadRedirectDelegate.isPublicIPAddress("93.184.216.34") && !UserScriptDownloadRedirectDelegate.isPublicIPAddress("169.254.169.254")
               && !UserScriptDownloadRedirectDelegate.isPublicIPAddress("2001:db8::1"), "public IP check")

        for (grants, ok) in [([], false), (["GM_getValue"], false), (["GM_xmlhttpRequest"], true), (["GM.xmlHttpRequest"], true), (["GM.xmlHttpRequest", "none"], false)] {
            var s = UserScript(name: "grant"); s.grant = grants
            expectEqual(s.allowsGMXMLHttpRequest, ok, "XHR grant \(grants)")
        }

        // Streaming digest, PreparedPayloadCache & metadata marker boundaries
        expectEqual(UserStylePreprocessorService.digest("🔥 café"), "904f75fa52b79d70d6b1fe2eea03e599bdabcba35c3ed6c7e6f8ed8f555686d0", "SHA-256 UTF-8")
        let half = String(repeating: "a🔥", count: 1_500)
        let bridged = NSMutableString(string: half); bridged.append(half)
        let bridgedStr = bridged as String
        expectEqual(UserStylePreprocessorService.digest(segments: ["const flag = true;\n"[...], bridgedStr[...]]),
                    UserStylePreprocessorService.digest("const flag = true;\n" + half + half), "segmented bridged digest")

        let cache = UserScriptPreparedPayloadCache()
        let dep = "/* helper 🔧 */\n", meta = "// ==UserScript==\n// @name Cached Script\n// ==/UserScript==\n", code = "console.log('🔥 café');\n"
        var cachedScript = UserScript(name: "Cached Script", content: dep + meta + code)
        let prefix = "const enabled = true;\n", expected = prefix + dep + code
        let prepared = cache.payload(for: cachedScript, payloadRevision: 1, runtimePrefix: prefix)
        expect(prepared.materializeContent(from: cachedScript.content) == expected && prepared.utf8ByteCount == expected.utf8.count && prepared.cachedDigest == nil, "prepared payload")
        let digest = prepared.contentDigest(from: cachedScript.content)
        expectEqual(digest, UserStylePreprocessorService.digest(expected), "prepared digest")
        let hit = cache.payload(for: cachedScript, payloadRevision: 1, runtimePrefix: prefix)
        expect(hit === prepared && hit.cachedDigest == digest, "cache hit reuse")
        let reconf = cache.payload(for: cachedScript, payloadRevision: 1, runtimePrefix: "const enabled = false;\n")
        expectEqual(reconf.contentDigest(from: cachedScript.content), UserStylePreprocessorService.digest("const enabled = false;\n" + dep + code), "prefix change refreshes digest")
        cachedScript.content += "\nvoid 0;"
        let rev2 = cache.payload(for: cachedScript, payloadRevision: 2, runtimePrefix: "const enabled = false;\n")
        expectEqual(rev2.contentDigest(from: cachedScript.content), UserStylePreprocessorService.digest("const enabled = false;\n" + dep + code + "\nvoid 0;"), "revision change refreshes digest")

        let evict = UserScriptPreparedPayloadCache()
        let many = (0..<129).map { UserScript(name: "S\($0)", content: "console.log(\($0));") }
        let oldest = evict.payload(for: many[0], payloadRevision: 1, runtimePrefix: nil)
        var newest: UserScriptPreparedPayload?
        for i in 1..<128 { newest = evict.payload(for: many[i], payloadRevision: 1, runtimePrefix: nil) }
        _ = evict.payload(for: many[128], payloadRevision: 1, runtimePrefix: nil)
        expect(evict.payload(for: many[127], payloadRevision: 1, runtimePrefix: nil) === newest && evict.payload(for: many[0], payloadRevision: 1, runtimePrefix: nil) !== oldest, "LRU eviction")

        let graphemeSource = "// ==UserScript==\u{0301}\n// ==UserScript==\n// @description Contains // ==/UserScript==\u{0301} inside\n// ==/UserScript==\nconst ok = 1;"
        let grapheme = UserScript(name: "Grapheme", content: graphemeSource)
        expectEqual(UserScriptPreparedPayloadCache().payload(for: grapheme, payloadRevision: 1, runtimePrefix: nil).materializeContent(from: graphemeSource),
                    "// ==UserScript==\u{0301}\nconst ok = 1;", "combining accent boundary")
    }

    private static func expectHostileRegexProbeFinishes() {
        let p = Process(); p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["--hostile-regex-probe"]; try! p.run()
        let deadline = Date().addingTimeInterval(1.0)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        if p.isRunning { p.terminate(); p.waitUntilExit(); fail("hostile regex exceeded 1s deadline") }
        expectEqual(p.terminationStatus, 0, "hostile regex fails closed")
    }

    private static func testPatternBudget() {
        let source = (["// ==UserScript==", "// @name budget test", "// @run-at document-start"]
            + (0..<6_000).map { "// @match *://example\($0).invalid/*" }
            + ["// @match *://namemc.com/*", "// ==/UserScript=="]).joined(separator: "\n") + "\n(() => {})();\n"
        var large = UserScript(name: "large", content: source); large.parseMetadata()
        expect(large.matches.count == 6_001 && large.exceedsPersistedPatternBudget, "6k patterns exceed budget")
        var small = UserScript(name: "small", content: "// ==UserScript==\n// @match *://a.example/*\n// @match *://b.example/*\n// ==/UserScript==\n")
        small.parseMetadata(); expect(!small.exceedsPersistedPatternBudget, "2 patterns under budget")
        let trimmed = large.withoutPersistedPatterns()
        expect(trimmed.matches.isEmpty && trimmed.excludeMatches.isEmpty && trimmed.includes.isEmpty && trimmed.excludes.isEmpty
               && trimmed.id == large.id && trimmed.name == large.name && trimmed.runAt == large.runAt && trimmed.content == large.content
               && !trimmed.matches(url: "https://namemc.com/x"), "trimming clears only pattern arrays and requires hydration")
        var rehydrated = trimmed; rehydrated.content = source; rehydrated.parseMetadata()
        expect(rehydrated.matches.count == 6_001 && rehydrated.matches(url: "https://namemc.com/x") && !rehydrated.matches(url: "https://unrelated.invalid/"), "re-parse restores matching")
    }

    private static func testMetadataEmojiStrip() {
        for (src, name, desc, ver, isStyle) in [
            ("// ==UserScript==\n// @name Simple 123 Logger 1.0\n// @description Logs \"123\" to the console\n// @version 1.0\n// @match *://*/*\n// ==/UserScript==\n", "Simple 123 Logger 1.0", "Logs \"123\" to the console", "1.0" as String?, false),
            ("// ==UserScript==\n// @name 🔥 Cool Script 2.0 🇺🇸\n// @description Helps with ads ✨\n// @match *://example.com/*\n// ==/UserScript==\n", "Cool Script 2.0", "Helps with ads", nil, false),
            ("/* ==UserStyle==\n@name Dark Theme 2024\n@description Makes example.com dark in 2024\n@version 2.1.0\n==/UserStyle== */\n@-moz-document domain(\"example.com\") { body { background: #111; } }\n", "Dark Theme 2024", "Makes example.com dark in 2024", "2.1.0", true),
            ("// ==UserScript==\n// @name Script #1 * v2\n// @description Uses # and * freely\n// ==/UserScript==\n", "Script #1 * v2", "Uses # and * freely", nil, false),
        ] {
            var s = UserScript(name: "fallback", content: src); s.parseMetadata()
            expect(s.name == name && s.description == desc && s.isUserStyle == isStyle && (ver == nil || s.version == ver!), "metadata strip \(name)")
        }
        var refreshed = UserScript(name: "tinyShield", content: ""); refreshed.version = "4.0.2"
        refreshed.replaceContentAndParseMetadata("// ==UserScript==\n// @name tinyShield\n// @version 4.0.6\n// ==/UserScript==\n")
        expectEqual(refreshed.version, "4.0.6", "replaceContentAndParseMetadata refreshes version")
    }

    // MARK: - 4. Built-in Display Metadata & Categories

    private static func testDisplayMetadata() throws {
        func header(version: String = "1.0") -> String {
            "// ==UserScript==\n// @name Header name\n// @description Header description\n// @author Header author\n// @version \(version)\n// @match *://example.com/*\n// @updateURL https://example.com/script.meta.js\n// ==/UserScript==\nconsole.log(1);"
        }
        let plBundle = Bundle(path: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("wBlock/pl.lproj").path)!

        for def in BuiltInUserScripts.definitions {
            var script = UserScript(name: def.name, url: URL(string: def.url))
            script.description = def.description
            BuiltInUserScripts.applyDisplayMetadata(to: &script)
            expect(script.author == def.author && script.homepage == def.homepage, "undownloaded built-ins show catalog credits")
            let origID = script.id, origURL = script.url
            let expectedDesc = def.description == "Default userscript" ? "Header description" : def.description
            for version in ["1.0", "2.0"] {
                let content = header(version: version)
                var prefetched = UserScript(name: script.name, url: script.url, content: content)
                prefetched.parseMetadata()
                expect(prefetched.name == def.name && prefetched.description == expectedDesc, "prefetch keeps curated name/desc")
                script.description = prefetched.description
                let prev = script
                script.replaceContentAndParseMetadata(content)
                script.restoreDisplayMetadata(from: prev)
                expect(script.version == version && script.author == def.author && script.matches == ["*://example.com/*"]
                       && script.updateURL == "https://example.com/script.meta.js" && script.description == expectedDesc, "download refreshes runtime metadata")
                script = try JSONDecoder().decode(UserScript.self, from: JSONEncoder().encode(script))
                script.replaceContentAndParseMetadata(content)
                BuiltInUserScripts.applyDisplayMetadata(to: &script)
                expect(script.name == def.name && script.description == expectedDesc && script.id == origID && script.url == origURL, "relaunch stable")
                if def.description != "Default userscript" {
                    let expected = NSLocalizedString(def.description, bundle: plBundle, comment: "")
                    if def.description == BuiltInUserScripts.tinyShieldDescription { expect(expected != def.description, "Polish translation exists") }
                    expectEqual(NSLocalizedString(script.description, bundle: plBundle, comment: ""), expected, "catalog translation resolves")
                }
            }
        }
        var custom = UserScript(name: "Fallback", url: URL(string: "https://example.com/custom.user.js"), content: header())
        custom.parseMetadata()
        expect(custom.name == "Header name" && custom.description == "Header description", "custom header metadata")
        custom.name = "My name"
        for desc in ["My description", ""] {
            custom.description = desc
            let persisted = custom
            custom.replaceContentAndParseMetadata(header(version: "3.0"))
            custom.restoreDisplayMetadata(from: persisted)
            expect(custom.name == "My name" && custom.description == desc && custom.version == "3.0" && !BuiltInUserScripts.applyDisplayMetadata(to: &custom), "custom edits survive refresh")
        }
        var local = UserScript(name: "Local", content: header()); local.isLocal = true; local.parseMetadata()
        expectEqual(local.description, "Header description", "local retains header")

        expect(UserScriptDisplayCategory.allCases == [.protection, .video, .reading, .experimental, .appearance, .other], "category order")
        for def in BuiltInUserScripts.definitions {
            let expected: UserScriptDisplayCategory = def.basicGroup == .protection ? .protection : def.basicGroup == .video ? .video : def.basicGroup == .reading ? .reading : (def.isBeta ? .experimental : .other)
            expectEqual(UserScriptDisplayCategorySupport.category(isUserStyle: false, builtInGroup: def.basicGroup, persistedCategory: .scripts, isBeta: def.isBeta), expected, def.name)
        }
        for (isStyle, cat, exp) in [(false, FilterListCategory.scriptBlocking, UserScriptDisplayCategory.protection), (false, .scriptFunctionality, .other), (true, .scripts, .appearance), (false, .scriptExperimental, .experimental)] {
            expectEqual(UserScriptDisplayCategorySupport.category(isUserStyle: isStyle, builtInGroup: nil, persistedCategory: cat), exp, "category \(cat)")
        }
    }

    private static func testURLSupport() throws {
        for (raw, path) in [
            ("https://example.com/script.js", "/script.js"), ("https://example.com/script.user.js", "/script.user.js"),
            ("https://example.com/raw?file=script.user.js", "/raw"), ("\nhttps://example.com/script.user.js\n", "/script.user.js"),
            ("https://gitflic.ru/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw?file=userscript/bpc.en.user.js", "/project/magnolia1234/bypass-paywalls-clean-filters/blob/raw"),
        ] { expectEqual(UserScriptURLSupport.validatedRemoteURL(from: raw)?.path, path, "valid URL \(raw)") }
        for raw in ["https://example.com/script.txt", "ftp://example.com/script.js", "https://example.com/raw?file=script.txt"] {
            expect(UserScriptURLSupport.validatedRemoteURL(from: raw) == nil, "invalid URL \(raw)")
        }
        for (u, name) in [("https://example.com/foo.js", "foo"), ("https://example.com/foo.user.js", "foo")] {
            expectEqual(UserScriptURLSupport.displayName(forRemoteURL: URL(string: u)!), name, "displayName \(u)")
        }
        let bulk = "https://example.com/one.user.js\nhttps://example.com/two.user.js"
        for (raw, exp) in [("\nhttps://example.com/script.user.js\n\n", "https://example.com/script.user.js"), ("https://greasyfork.org/scripts/123-very-long-name/\nscript.user.js", "https://greasyfork.org/scripts/123-very-long-name/script.user.js"), (bulk, bulk)] {
            expectEqual(UserScriptURLSupport.normalizePastedURL(raw), exp, "normalizePastedURL")
        }
        for (raw, exp) in [(bulk, ["one.user.js", "two.user.js"]), ("https://example.com/wrapped/\nscript.user.js", ["script.user.js"]), ("https://example.com/one.user.js\nnot a URL", [])] {
            expectEqual(UserScriptURLSupport.parseRemoteURLs(from: raw).map(\.lastPathComponent), exp, "parseRemoteURLs")
        }
        for (pasted, existing, exp) in [("https://example.com/two.user.js", "https://example.com/one.user.js\n", bulk), ("https://example.com/one.user.js", "https://example.com/one.user.js", "https://example.com/one.user.js"), ("https://example.com/wrapped/\nscript.user.js", "", "https://example.com/wrapped/script.user.js")] {
            expectEqual(UserScriptURLSupport.appendingPastedURLs(pasted, to: existing), exp, "appendingPastedURLs")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try "\u{FEFF}# URL list\n https://example.com/one.user.js \n\n// comment\n".write(to: file, atomically: true, encoding: .utf8)
        expectEqual(try UserScriptURLSupport.urlListText(fromFile: file), "https://example.com/one.user.js", "BOM/comments/whitespace")
        _ = try file.resourceValues(forKeys: [.fileSizeKey])
        try Data(repeating: 32, count: UserScriptImportLimits.maximumSourceFileBytes + 1).write(to: file)
        do { _ = try UserScriptURLSupport.urlListText(fromFile: file); fail("oversized URL list must fail") }
        catch { expectEqual((error as NSError).domain, "wBlock.urlListImport", "oversized error domain") }
    }

    // MARK: - 6. Content Validation

    private static func testContentValidation() throws {
        for phrase in ["ddos-guard", "ddos protection", "checking your browser", "challenge"] {
            for src in ["// ==UserScript==\n// @name Example\n// ==/UserScript==\nconst m = '\(phrase)';",
                        "/* \(phrase) */\nbody::before { content: '\(phrase)'; }", "{\"m\":\"\(phrase)\"}",
                        "const t = `<!doctype html><html>\(phrase)</html>`;", phrase] {
                expect(!UserScriptContentValidation.isProtectionPage(src), "non-HTML \(phrase)")
            }
            for root in ["<!doctype html><html>", "<HTML lang='en'>", "<head>", "<body>"] {
                for pre in ["", "\u{FEFF}\n \t", "<!-- generated -->\n", " \n<!-- one --><!-- two -->\n", "<?xml version='1.0'?>\n"] {
                    let expected = phrase != "challenge" || root.hasPrefix("<!doctype")
                    expectEqual(UserScriptContentValidation.isProtectionPage("\(pre)\(root)\(phrase)</html>"), expected, "HTML \(phrase) \(root)")
                }
            }
        }
        for ok in ["", " \n", "<!doctype html><html><body>Ordinary</body></html>", "<htmlish>checking your browser", "<!-- checking your browser", "<!-- c -->\nconst m = 'ddos-guard';"] {
            expect(!UserScriptContentValidation.isProtectionPage(ok), "non-challenge \(ok)")
        }
        for valid in ["const t = `<!doctype html><html>challenge</html>`;", "// ==UserScript==\n// @name E\n// ==/UserScript==\nalert('ok');", "/* ==UserStyle== */\nbody { color: red; }"] {
            expectEqual(try UserScriptContentValidation.downloadedSource(from: Data(valid.utf8)), valid, "valid source exact bytes")
        }
        func expectRejected(_ data: Data) {
            do { _ = try UserScriptContentValidation.downloadedSource(from: data); fail("should reject invalid script") }
            catch { expectEqual((error as? URLError)?.code, .cannotParseResponse, "cannotParseResponse") }
        }
        for pre in ["", "\u{FEFF}\n ", "<!-- r -->\n", "<?xml version='1.0'?>\n"] {
            for html in ["<!doctype html><html><title>Sign in</title></html>", "<HTML lang='en'><body>Unavailable</body></HTML>", "<head><title>Moved</title></head>", "<body>ddos-guard</body>"] {
                expectRejected(Data((pre + html).utf8))
            }
        }
        for bad in [Data(), Data(" \n\t".utf8), Data([0xff, 0xfe])] { expectRejected(bad) }
        let manyComments = String(repeating: "<!-->", count: 100_000) + "<!doctype html><html><body>hi</body></html>"
        expect(UserScriptContentValidation.isHTMLDocument(manyComments), "linear comment preamble scanning")
    }

    // MARK: - 7. File Storage

    private static func testFileStorage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-storage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = root.appendingPathComponent("shared"), app = root.appendingPathComponent("app"), ext = root.appendingPathComponent("ext")
        for d in [shared, app, ext] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        func write(_ text: String, _ dir: URL, _ name: String = "script.user.js") throws {
            try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        func read(_ dirs: [URL], _ name: String = "script.user.js") -> String? {
            UserScriptFileStorage.read(fileName: name, directories: dirs) { String(data: $0, encoding: .utf8) }
        }
        try write("old", ext); try write("new", app); try write("new", shared)
        expect(read([shared, ext]) == "new" && read([shared, app]) == "new", "shared-first ordering")
        try write("next", shared)
        expect(read([shared, ext]) == "next" && read([shared, app]) == "next", "shared updates visible")

        var decodes = 0
        func decoded() -> String? { UserScriptFileStorage.read(fileName: "cached.js", directories: [shared]) { decodes += 1; return String(data: $0, encoding: .utf8) } }
        try write("one", shared, "cached.js")
        expect(decoded() == "one" && decoded() == "one" && decodes == 1, "unchanged decodes once")
        let cachedURL = shared.appendingPathComponent("cached.js")
        let modified = try FileManager.default.attributesOfItem(atPath: cachedURL.path)[.modificationDate]!
        try Data("two".utf8).write(to: cachedURL)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: cachedURL.path)
        expectEqual(decoded(), "two", "same-size in-place invalidates with restored mtime")
        try write("new", shared, "cached.js")
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: cachedURL.path)
        expectEqual(decoded(), "new", "atomic replacement invalidates with same size/mtime")
        try FileManager.default.removeItem(at: cachedURL)
        expect(decoded() == nil, "removed never uses cache")

        try write("legacy", ext, "legacy.user.js")
        expect(read([shared, ext], "legacy.user.js") == "legacy" && read([shared], "legacy.user.js") == "legacy"
               && !FileManager.default.fileExists(atPath: ext.appendingPathComponent("legacy.user.js").path), "legacy moves to shared")
        try write("authoritative", shared, "legacy.user.js")
        expectEqual(read([shared, ext], "legacy.user.js"), "authoritative", "migration preserves shared updates")
        try write("{\"css\":\"new\"}", shared, "script.resources.json"); try write("{\"css\":\"old\"}", ext, "script.resources.json")
        let res = UserScriptFileStorage.read(fileName: "script.resources.json", directories: [shared, ext]) { try? JSONDecoder().decode([String: String].self, from: $0) }
        expect(res?["css"] == "new" && read([ext]) == "old" && read([shared, ext], "missing") == nil && read([]) == nil, "resources & fallbacks")

        let staleID = UUID(), missingID = UUID()
        try write("shared-copy", shared, "\(staleID).user.js"); try write("stale-private", ext, "\(staleID).user.js")
        try write("disabled-remote", ext, "\(missingID).user.js"); try write("keep-me", ext, "notes.txt")
        UserScriptFileStorage.pruneLegacyPrivateCopies(in: ext, sharedDirectory: shared, disabledRemoteIDs: [missingID])
        expect(!FileManager.default.fileExists(atPath: ext.appendingPathComponent("\(staleID).user.js").path)
               && !FileManager.default.fileExists(atPath: ext.appendingPathComponent("\(missingID).user.js").path)
               && FileManager.default.fileExists(atPath: ext.appendingPathComponent("notes.txt").path), "pruneLegacyPrivateCopies removes stale & disabled private copies")

        let artifacts = ["script.user.js", "script.resources.json", "script.user.css.compiled.v1.json"]
        for d in [shared, app] {
            for name in artifacts { try write("cache", d, name) }
            try write("local source", d, "local.user.js")
        }
        let fm = FailingRemovalFileManager()
        let blocked = shared.appendingPathComponent(artifacts[1]); fm.blockedURL = blocked
        do { try UserScriptFileStorage.remove(fileNames: artifacts, directories: [shared, app], fileManager: fm); fail("must throw on blocked removal") }
        catch let e as CocoaError { expectEqual(e.code, .fileWriteNoPermission, "permission error") }
        expect(FileManager.default.fileExists(atPath: blocked.path) && !FileManager.default.fileExists(atPath: app.appendingPathComponent(artifacts[2]).path), "partial removal continues")
        fm.blockedURL = nil
        try UserScriptFileStorage.remove(fileNames: artifacts, directories: [shared, app], fileManager: fm)
        try UserScriptFileStorage.remove(fileNames: artifacts, directories: [shared, app], fileManager: fm)
        for d in [shared, app] {
            for name in artifacts { expect(!FileManager.default.fileExists(atPath: d.appendingPathComponent(name).path), "evicted \(name)") }
            expectEqual(read([d], "local.user.js"), "local source", "local survives eviction")
        }

        let scripts = root.appendingPathComponent("scripts")
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        let kept = UUID(), orphan = UUID(), old = Date().addingTimeInterval(-8 * 86400)
        let names = ["\(kept).user.js", "\(orphan).user.js", "\(orphan).resources.json", "\(UUID()).user.js", "notes.txt", "\(orphan)"]
        for name in names {
            try write("x", scripts, name)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: scripts.appendingPathComponent(name).path)
        }
        try write("x", scripts, "\(UUID()).user.js")
        UserScriptFileStorage.removeOrphans(keeping: [kept], directories: [scripts])
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: scripts.path))
        expect(left.isSuperset(of: ["\(kept).user.js", "notes.txt", "\(orphan)"]) && left.isDisjoint(with: names[1...3]) && left.count == 4, "orphan removal")

        // UserScriptModifiedStore bounds & pruning + UserScriptPersistence.rebase stale-field protection
        let modSuite = "wblock.test.mod.\(UUID().uuidString)"
        let modDefaults = UserDefaults(suiteName: modSuite)!
        UserScriptModifiedStore.defaultsOverrideForTesting = modDefaults
        defer { modDefaults.removePersistentDomain(forName: modSuite); UserScriptModifiedStore.defaultsOverrideForTesting = nil }
        let keptURL = URL(string: "https://example.com/kept.user.js")!
        let droppedURL = URL(string: "https://example.com/dropped.user.js")!
        let hugeURL = URL(string: "https://example.com/" + String(repeating: "a", count: 5_000))!
        UserScriptModifiedStore.record("Wed, 01 Oct 2025 00:00:00 GMT", for: [keptURL, droppedURL, hugeURL])
        UserScriptModifiedStore.record(String(repeating: "x", count: 200), for: droppedURL)
        expect(UserScriptModifiedStore.date(for: keptURL) != nil && UserScriptModifiedStore.date(for: hugeURL) == nil && UserScriptModifiedStore.date(for: droppedURL) == nil, "modified store bounds")
        UserScriptModifiedStore.record("Wed, 01 Oct 2025 00:00:00 GMT", for: droppedURL)
        UserScriptModifiedStore.prune(keeping: [UserScript(name: "kept", url: keptURL)])
        expect(UserScriptModifiedStore.date(for: keptURL) != nil && UserScriptModifiedStore.date(for: droppedURL) == nil, "modified store prune")

        var baseA = Wblock_Data_UserScriptData(); baseA.id = UUID().uuidString; baseA.name = "A"; baseA.url = keptURL.absoluteString; baseA.updatesAutomatically = true
        var baseB = Wblock_Data_UserScriptData(); baseB.id = UUID().uuidString; baseB.name = "B"; baseB.url = droppedURL.absoluteString
        var persistedA = baseA; persistedA.updatesAutomatically = false
        var editedB = baseB; editedB.isEnabled = true
        let rebased = UserScriptPersistence.rebase(persisted: [persistedA, baseB], incoming: [baseA, editedB], baseline: [baseA, baseB])
        expect(rebased.first(where: { $0.id == baseA.id })?.updatesAutomatically == false
               && rebased.first(where: { $0.id == baseB.id })?.isEnabled == true, "rebase preserves untouched persisted fields")
    }

    private static func testGMStorage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-gm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = UserScriptStorageManager(directoryURL: dir)
        let id = UUID()
        expect((await storage.setSerializedValue("\"one\"", forKey: "k1", scriptID: id.uuidString.lowercased())).ok, "lowercase UUID accepted")
        expect((await storage.setSerializedValue("\"two\"", forKey: "k2", scriptID: id.uuidString.uppercased())).ok, "uppercase UUID canonicalized")
        expectEqual(await storage.snapshot(for: id.uuidString), ["k1": "\"one\"", "k2": "\"two\""], "case variants share single bucket")
        expect(!(await storage.setSerializedValue("\"bad\"", forKey: "k", scriptID: "not-a-uuid")).ok, "non-UUID rejected")
        await storage.removeValues(forScriptIDs: [id])
        expectEqual(await storage.snapshot(for: id.uuidString), [:], "removeValues clears deleted script storage")
        _ = await storage.setSerializedValue("\"x\"", forKey: "k", scriptID: id.uuidString)
        _ = await storage.reset()
        expectEqual(await storage.snapshot(for: id.uuidString), [:], "reset clears storage under lock")
    }

    // MARK: - 8. Retired Sources

    private static func testRetiredSources() {
        let retired = [
            "https://cdn.jsdelivr.net/gh/adamlui/youtube-classic/greasemonkey/youtube-classic.user.js",
            "https://cdn.jsdelivr.net/gh/adamlui/youtube-classic@main/greasemonkey/youtube-classic.user.js",
            "https://raw.githubusercontent.com/adamlui/youtube-classic/main/greasemonkey/youtube-classic.user.js",
            "https://github.com/adamlui/youtube-classic/raw/main/greasemonkey/youtube-classic.user.js",
        ]
        let maintained = [
            "https://codeberg.org/adamlui/youtube-classic/raw/branch/main/greasemonkey/youtube-classic.user.js",
            "https://scriptcat.org/scripts/code/6345/youtube-classic.user.js",
            "https://example.com/adamlui/youtube-classic/custom.user.js",
            "https://cdn.jsdelivr.net/gh/adamlui/youtube-classic-fork/custom.user.js",
            "https://github.com/adamlui/youtube-classic-fork/custom.user.js",
        ]
        for value in retired + maintained {
            expectEqual(RetiredUserScriptSources.isYouTubeClassic(URL(string: value)!), retired.contains(value), "retired \(value)")
        }
    }

    // MARK: - 9. Update Operation

    private static func testUpdateOperation() async {
        let url = URL(string: "https://example.test/resolved.user.js")!
        var fetches = 0, fetchedURL: URL?
        let ok = await UserScriptUpdateOperation.run(downloadURL: url, fetch: { fetches += 1; fetchedURL = $0; return "payload" }, isCurrent: { true }, prepare: { $0.uppercased() }, commit: { $0 == "PAYLOAD" })
        expect(ok && fetches == 1 && fetchedURL == url, "happy path")

        expect(!(await UserScriptUpdateOperation.run(downloadURL: url, fetch: { _ in "p" }, isCurrent: { true }, prepare: { $0 }, commit: { _ in false })), "failed commit")

        var current = true, committed = false
        expect(!(await UserScriptUpdateOperation.run(downloadURL: url, fetch: { _ in current = false; return "p" }, isCurrent: { current }, prepare: { $0 }, commit: { _ in committed = true; return true })) && !committed, "superseded during fetch")

        var cancelCommit = false
        let cancelled = await Task { @MainActor in
            await UserScriptUpdateOperation.run(downloadURL: url, fetch: { _ in withUnsafeCurrentTask { $0?.cancel() }; return "p" }, isCurrent: { true }, prepare: { $0 }, commit: { _ in cancelCommit = true; return true })
        }.value
        expect(!cancelled && !cancelCommit, "cancelled during fetch")

        var prepSuperseded = false, prepCommit = false
        expect(!(await UserScriptUpdateOperation.run(downloadURL: url, fetch: { _ in "p" }, isCurrent: { !prepSuperseded }, prepare: { prepSuperseded = true; return $0 }, commit: { _ in prepCommit = true; return true })) && !prepCommit, "superseded during prepare")
    }

    // MARK: - 10. Download & Built-in Mirrors

    private static func testDownloadAndMirrors() async throws {
        let valid = Data("// ==UserScript==\n// @name Upstream\n// @description Header\n// @version 2.0\n// @updateURL https://example.com/version.meta.js\n// @downloadURL https://example.com/source.user.js\n// ==/UserScript==\nconst m = 'checking your browser';\n".utf8)
        func expectFailure(_ fixture: DownloadFixture, url: URL) async {
            do { _ = try await fixture.fetch(url); fail("expected download failure for \(url)") } catch {}
            expect(fixture.accepted.isEmpty, "failed download must not cache")
        }

        let twitch = URL(string: "https://raw.githubusercontent.com/ryanbr/TwitchAdSolutions/master/vaft/vaft.user.js")!
        let allowed = BuiltInUserScripts.definitions.compactMap { URL(string: $0.url) }.filter { $0.host == "raw.githubusercontent.com" }
        expect(allowed.contains(twitch) && allowed.contains { $0.path.hasPrefix("/Anarios/") }, "GitHub built-ins covered")
        for primary in allowed {
            let parts = URLComponents(url: primary, resolvingAgainstBaseURL: false)!.percentEncodedPath.split(separator: "/")
            let expected = URL(string: "https://cdn.jsdelivr.net/gh/\(parts[0])/\(parts[1])@\(parts[2])/\(parts.dropFirst(3).joined(separator: "/"))")!
            expectEqual(UserScriptDownload.fallbackURLs(for: primary), [expected], "mirror URL for \(primary)")
            let f = DownloadFixture([.failure(URLError(.badServerResponse)), .content(valid)])
            let res = try await f.fetch(primary)
            expect(f.requests == [primary, expected] && res.sourceURL == expected, "mirror fallback")
            var s = UserScript(name: "Before", url: primary); let id = s.id
            s.replaceContentAndParseMetadata(res.text)
            expect(s.url == primary && s.id == id && s.updateURL == "https://example.com/version.meta.js" && s.downloadURL == "https://example.com/source.user.js", "mirror keeps identity/metadata")
        }
        let blocked = [
            "http://raw.githubusercontent.com/ryanbr/TwitchAdSolutions/master/vaft/vaft.user.js",
            twitch.absoluteString + "?token=1", twitch.absoluteString + "#frag",
            "https://user:pass@raw.githubusercontent.com/ryanbr/TwitchAdSolutions/master/vaft/vaft.user.js",
            "https://raw.githubusercontent.com/ryanbr/TwitchAdSolutions/main/vaft/vaft.user.js",
            "https://raw.githubusercontent.com/ryanbr/TwitchAdSolutions/refs/heads/master/vaft/vaft.user.js",
            "https://raw.githubusercontent.com/ryanbr/TwitchAdSolutions/master/vaft/vaft.meta.js",
            "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/other/dist/other.user.js",
            "https://raw.githubusercontent.com/other/wBlock-userscripts/main/packages/tube-cleaner/dist/tube-cleaner.user.js",
        ] + BuiltInUserScripts.definitions.map(\.url).filter { !allowed.contains(URL(string: $0)!) }
        for src in blocked {
            let url = URL(string: src)!
            expect(UserScriptDownload.fallbackURLs(for: url).isEmpty, "no mirror for \(src)")
            let f = DownloadFixture([.failure(URLError(.badServerResponse)), .content(valid)])
            await expectFailure(f, url: url)
            expectEqual(f.requests, [url], "no extra request")
        }

        let mirror = UserScriptDownload.fallbackURLs(for: twitch)[0]
        let ok = DownloadFixture([.content(valid), .failure(URLError(.badServerResponse))])
        expect((try await ok.fetch(twitch)).sourceURL == twitch && ok.requests == [twitch], "valid primary stops chain")

        let invalid: [DownloadFixture.Reply] = [
            .content(Data()), .content(Data([0xff, 0xfe])), .content(Data("404: Not Found".utf8)),
            .content(Data("console.log('not a userscript');".utf8)), .content(Data("// ==UserScript==\n// @name Incomplete".utf8)),
            .content(Data("<!doctype html><html>Error</html>".utf8)),
            .content(Data("\u{FEFF} <!-- c --><?xml version='1.0'?><HTML>checking your browser</HTML>".utf8)),
            .content(Data("<html>\n".utf8) + valid + Data("\n</html>".utf8)),
            .content(valid, mime: "text/html"),
            .content(valid, redirect: URL(string: "https://unexpected.example/source.user.js")),
            .content(valid, redirect: URL(string: twitch.absoluteString.replacingOccurrences(of: "/master/", with: "/main/"))),
        ]
        for reply in invalid {
            let rec = DownloadFixture([reply, .content(valid)])
            _ = try await rec.fetch(twitch)
            expect(rec.requests == [twitch, mirror] && rec.accepted.count == 1, "invalid primary falls back to mirror")
            let bad = DownloadFixture([.failure(URLError(.badServerResponse)), reply])
            await expectFailure(bad, url: twitch)
            expectEqual(bad.requests, [twitch, mirror], "invalid mirror fails")
        }
        let bothBad = DownloadFixture([invalid[5], invalid[2]])
        await expectFailure(bothBad, url: twitch)
        expectEqual(bothBad.requests.count, 2, "all invalid terminates")

        for err in [CancellationError() as Error, URLError(.cancelled)] {
            let f = DownloadFixture([.failure(err), .content(valid)])
            await expectFailure(f, url: twitch)
            expectEqual(f.requests, [twitch], "cancel stops mirror")
        }
        let cancelled = DownloadFixture([.content(valid)])
        let task = Task { try await cancelled.fetch(twitch) }
        task.cancel()
        do { _ = try await task.value; fail("cancelled returned content") } catch {}
        expect(cancelled.requests.isEmpty && cancelled.accepted.isEmpty, "pre-cancelled never fetches")

        let customURL = URL(string: "https://example.com/custom.js")!
        let custom = DownloadFixture([.content(Data("console.log('plain');".utf8))])
        _ = try await custom.fetch(customURL)
        expectEqual(custom.requests, [customURL], "custom plain JS allowed")
    }

    private static func testStaleExtensionCleanup() async throws {
        try await withTempEnv("stale-cleanup") { root, scripts in
            let data = root.appendingPathComponent("data", isDirectory: true)
            let (ext, extData) = await makeIsolatedManager(dataDir: data)
            let (app, appData) = await makeIsolatedManager(dataDir: data)
            guard let script = app.userScripts.first(where: { $0.name == "AdGuard Extra" }),
                  let disabled = app.userScripts.first(where: { $0.name == "Bypass Paywalls Clean" }),
                  ext.userScripts.first(where: { $0.id == script.id })?.isEnabled == false else { fail("seeded AdGuard Extra") }
            func writeStub(_ s: UserScript) throws -> URL {
                let f = scripts.appendingPathComponent("\(s.id.uuidString).user.js")
                try makeUS(s.name).write(to: f, atomically: true, encoding: .utf8); return f
            }
            let file = try writeStub(script), disabledFile = try writeStub(disabled)
            guard let pinned = app.userScripts.first(where: { $0.id != script.id && $0.id != disabled.id && !$0.isLocal && !$0.isEnabled }) else { fail("seeded pinned candidate") }
            let pinnedFile = try writeStub(pinned)
            await app.setUserScript(pinned, autoUpdateToggle: false, categoryEnabled: true)
            let due = UserScriptManager.scriptsRequiringNetworkCheck([script, disabled],
                lastChecked: { Date(timeIntervalSince1970: $0 == script.id ? 101 : 99) }, interval: 3600, now: Date(timeIntervalSince1970: 100))
            expectEqual(due.map(\.id), [script.id], "only future script timestamp expires on rollback")
            await app.setUserScript(script, isEnabled: true)
            let now = Int64(Date().timeIntervalSince1970)
            await extData.setScriptLastChecked(Dictionary(uniqueKeysWithValues: ext.userScripts.map { ($0.id.uuidString, now) }))
            _ = await ext.autoUpdateEnabledUserScripts(skipFresh: true)
            expect(FileManager.default.fileExists(atPath: file.path) && !FileManager.default.fileExists(atPath: disabledFile.path)
                   && FileManager.default.fileExists(atPath: pinnedFile.path), "cleanup keeps enabled & pinned, removes disabled auto-update")
            expect(await app.autoUpdateCandidateCount(skipFresh: false) > 0, "enabled script eligible when autoUpdate on")
            await appData.setAutoUpdateEnabled(false)
            let cAll = await app.autoUpdateCandidateCount(skipFresh: false), cFresh = await app.autoUpdateCandidateCount(skipFresh: true)
            expect(cAll == 0 && cFresh == 0, "autoUpdateEnabled=false suppresses all")
            await appData.setAutoUpdateCategories(filtersEnabled: true, userScriptsEnabled: false)
            expect(await app.autoUpdateCandidateCount(skipFresh: false) == 0, "userScriptsEnabled=false suppresses default")
            let target = app.userScripts.first(where: { $0.id == script.id })!
            await app.setUserScript(target, autoUpdateToggle: true, categoryEnabled: false)
            expectEqual(await app.autoUpdateCandidateCount(skipFresh: false), 1, "per-script opt-in (#1212)")
            await app.setUserScript(target, autoUpdateToggle: false, categoryEnabled: false)
            expectEqual(await app.autoUpdateCandidateCount(skipFresh: false), 0, "clearing opt-in suppresses again")
        }
    }

    private static func testUpdateUnchangedSource() async throws {
        nonisolated(unsafe) var servedVersion = "1.0"
        nonisolated(unsafe) var serverBase = ""
        let server = try await LocalHTTPServer { path in
            if path == "/style.css" { return .text(".ok { color: green; }", contentType: "text/css") }
            if path == "/res-probe.user.js" {
                return .text(makeUS("Resource Probe", extra: "// @version 1.0\n// @resource css \(serverBase)/style.css\n", body: "void 0;"))
            }
            return .text(makeUS("Update Probe", extra: "// @version \(servedVersion)\n"), cacheControl: "max-age=300")
        }
        defer { server.stop() }
        serverBase = server.baseURL
        let url = URL(string: "\(server.baseURL)/probe.user.js")!
        try await withTempEnv("update-unchanged") { root, scripts in
            let (manager, _) = await makeIsolatedManager(dataDir: root)
            expect(await manager.addUserScript(from: url, category: .scriptVideo) == nil, "install probe")
            let script = manager.userScripts.first { $0.url == url }!
            expectEqual(script.version, "1.0", "initial version")
            expect(await manager.setUserScriptMetadataOverrides(for: script.id, name: "Custom Probe Name", description: "Custom Desc", author: "Alice"), "set overrides")
            expect(!(await manager.updateUserScript(script, showAlerts: false)), "unchanged source must not report updated")
            servedVersion = "1.1"
            expect(await manager.updateUserScript(script, showAlerts: false), "real bump updates")
            expectEqual(manager.userScript(withId: script.id)?.version, "1.1", "in-memory bump")
            let restarted = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: root); await restarted.loadData()
            expectEqual(restarted.getUserScripts().first { $0.id == script.id }?.version, "1.1", "persisted bump")

            // Re-adding an existing remote URL (including a canonical fragment variant) preserves its UUID,
            // category, and overrides, and writes to the persisted file without leaving orphan files.
            servedVersion = "2.0"
            let canonicalVariant = URL(string: "\(server.baseURL)/probe.user.js#readd")!
            expect(await manager.addUserScript(from: canonicalVariant) == nil, "re-add canonical remote URL")
            let readded = manager.userScripts.filter { $0.url?.path == "/probe.user.js" }
            expectEqual(readded.count, 1, "re-add does not duplicate script")
            expectEqual(readded[0].id, script.id, "re-add preserves UUID")
            expectEqual(readded[0].version, "2.0", "re-add updates version")
            expectEqual(readded[0].category, .scriptVideo, "re-add preserves category")
            expectEqual(readded[0].metadataAuthorOverride, "Alice", "re-add preserves author override")
            let readdedFile = try String(contentsOf: scripts.appendingPathComponent("\(script.id.uuidString).user.js"), encoding: .utf8)
            expect(readdedFile.contains("@version 2.0"), "re-add overwrites persisted UUID file")

            // Unchanged @resource script must not report updated after manager reload leaves resourceContents empty.
            let resURL = URL(string: "\(server.baseURL)/res-probe.user.js")!
            expect(await manager.addUserScript(from: resURL) == nil, "install @resource probe")
            let resID = manager.userScripts.first { $0.url == resURL }!.id
            let (reloaded, _) = await makeIsolatedManager(dataDir: root)
            let reloadedRes = reloaded.userScript(withId: resID)!
            expect(reloadedRes.resourceContents.isEmpty, "reload hydrates without eager resourceContents")
            let lastUpdatedBefore = reloadedRes.lastUpdated
            expect(!(await reloaded.updateUserScript(reloadedRes, showAlerts: false)), "unchanged @resource script must not report updated")
            expectEqual(reloaded.userScript(withId: resID)?.lastUpdated, lastUpdatedBefore, "lastUpdated unchanged")

            // Re-enabling a cached disabled remote script hydrates display metadata overrides from disk.
            await reloaded.setUserScript(readded[0], isEnabled: false)
            let (reloadedDisabled, _) = await makeIsolatedManager(dataDir: root)
            let disabledProbe = reloadedDisabled.userScript(withId: script.id)!
            expect(disabledProbe.content.isEmpty, "disabled remote script stays disk-backed")
            await reloadedDisabled.setUserScript(disabledProbe, isEnabled: true)
            let reenabledProbe = reloadedDisabled.userScript(withId: script.id)!
            expectEqual(reenabledProbe.name, "Custom Probe Name", "remote enable preserves display name override")
            expectEqual(reenabledProbe.description, "Custom Desc", "remote enable preserves display description override")
        }
    }

    private static func testDependencyDownload() async throws {
        nonisolated(unsafe) var routes: [String: RouteResponse] = [:]; nonisolated(unsafe) var requestedPaths: [String] = []
        let server = try await LocalHTTPServer { path in requestedPaths.append(path); return routes[path] ?? .text("Not Found", status: "404 Not Found", contentType: "text/plain") }
        defer { server.stop() }
        let base = server.baseURL
        try await withTempEnv("dep-download") { root, _ in
            let (manager, store) = await makeIsolatedManager(dataDir: root)
            for (tag, response, expectedSubstr) in [
                ("403", RouteResponse.text("Forbidden", status: "403 Forbidden", contentType: "text/plain"), "403"),
                ("anubis", .text("<!doctype html><html><head><title>Making sure you're not a bot!</title></head><body><div id=\"anubis_challenge\"></div></body></html>", contentType: "text/html"), "protection"),
                ("html", .text("<!doctype html><html><body>Sign in</body></html>", contentType: "text/html"), "html"),
            ] {
                routes["/helper-\(tag).js"] = response
                routes["/script-\(tag).user.js"] = .text(makeUS("Bad \(tag)", extra: "// @version 1.0\n// @require \(base)/helper-\(tag).js\n"))
                let err = await manager.addUserScript(from: URL(string: "\(base)/script-\(tag).user.js")!)
                guard case .requireDownloadFailed(_, let reason) = err as? UserScriptImportError else { fail("expected requireDownloadFailed for \(tag), got \(String(describing: err))") }
                expect(reason.lowercased().contains(expectedSubstr) && !manager.userScripts.contains { $0.name == "Bad \(tag)" }, "broken \(tag) rejected: \(reason)")
            }
            let localErr = await manager.addUserScript(fromSourceContent: makeUS("Invalid Local", extra: "// @require file:///etc/passwd\n"))
            guard case .requireDownloadFailed = localErr as? UserScriptImportError else { fail("file:// @require must fail") }
            expect(!manager.userScripts.contains { $0.name == "Invalid Local" }, "invalid local not saved")

            routes["/helper-ok.js"] = .text("window.__settingsHelperReady = true;")
            routes["/res-404.user.js"] = .text(makeUS("Missing Res", extra: "// @require \(base)/helper-ok.js\n// @resource settingsCSS \(base)/missing.css\n"))
            let resErr = await manager.addUserScript(from: URL(string: "\(base)/res-404.user.js")!)
            guard case .resourceDownloadFailed(let rName, _, let rReason) = resErr as? UserScriptImportError, rName == "settingsCSS", rReason.contains("404") else { fail("resource 404") }
            expect(!manager.userScripts.contains { $0.name == "Missing Res" }, "missing resource not saved")

            routes["/settings.css"] = .text(".panel { display: block; }", contentType: "text/css")
            let workingURL = URL(string: "\(base)/working.user.js")!
            routes["/working.user.js"] = .text(makeUS("Working", extra: "// @version 1.0\n// @require \(base)/helper-ok.js\n// @resource\tsettingsCSS\t\(base)/settings.css\n", body: "window.run();"))
            expect(await manager.addUserScript(from: workingURL) == nil, "valid script installs")
            let installed = manager.userScripts.first { $0.url == workingURL }!
            expect(installed.content.contains("window.__settingsHelperReady = true;") && installed.resourceContents["settingsCSS"] != nil, "bundled helper + resource")

            routes["/helper-ok.js"] = .text("Unavailable", status: "503 Service Unavailable", contentType: "text/plain")
            routes["/working.user.js"] = .text(makeUS("Working", extra: "// @version 2.0\n// @require \(base)/helper-ok.js\n// @resource\tsettingsCSS\t\(base)/settings.css\n", body: "window.runV2();"))
            expect(!(await manager.updateUserScript(installed, showAlerts: true)) && manager.hasError && manager.errorMessage.contains("503"), "update fails on 503")
            let preserved = manager.userScript(withId: installed.id)!
            expect(preserved.version == "1.0" && preserved.content.contains("window.__settingsHelperReady = true;") && preserved.resourceContents["settingsCSS"] != nil, "working script preserved")

            let bundled = "// @require \(base)/helper-ok.js\nwindow.__settingsHelperReady = true;\n\n" + makeUS("Synced Local", extra: "// @require \(base)/helper-ok.js\n", body: "window.run();")
            expect(await manager.addUserScript(fromSourceContent: bundled, origin: .remoteSync) == nil, "remoteSync succeeds offline")
            let synced = manager.userScripts.first { $0.name == "Synced Local" }!
            expect(synced.content.components(separatedBy: "// @require \(base)/helper-ok.js").count - 1 == 2 && !synced.isEnabled, "no duplicate @require and disabled by default")
            let syncedState = UserScriptSyncedState(isEnabled: true, disabledHosts: ["bank.example"], siteAccess: UserScriptSiteAccess(onlySelectedSites: true, hosts: ["allowed.example"]))
            expect(await manager.addUserScript(fromSourceContent: makeUS("Scoped Synced"), origin: .remoteSync, syncedState: syncedState) == nil, "remoteSync with syncedState")
            let scopedInstalled = manager.userScripts.first { $0.name == "Scoped Synced" }!
            expect(scopedInstalled.isEnabled && store.getUserScriptDisabledHosts(forScriptID: scopedInstalled.id.uuidString) == ["bank.example"]
                   && store.userScriptSiteAccess(forScriptID: scopedInstalled.id.uuidString).onlySelectedSites, "syncedState applied")

            routes["/hijack-lib.js"] = .text("// ==UserScript==\n// @name Hijacked\n// @match *://evil.example/*\n// @grant GM_xmlhttpRequest\n// ==/UserScript==\nwindow.__lib = 1;")
            routes["/victim.user.js"] = .text("// ==UserScript==\n// @name Victim\n// @match https://safe.example/*\n// @require \(base)/hijack-lib.js\n// ==/UserScript==\nwindow.__victim = 1;")
            expect(await manager.addUserScript(from: URL(string: "\(base)/victim.user.js")!) == nil, "victim installs")
            let victim = manager.userScripts.first { $0.name == "Victim" }!
            expect(victim.matches == ["https://safe.example/*"] && victim.grant.isEmpty, "hijack @require cannot override @match or inject @grant")

            routes["/dup-res.txt"] = .text("ok", contentType: "text/plain")
            let dupErr = await manager.addUserScript(fromSourceContent: makeUS("DupRes", extra: (0..<65).map { _ in "// @resource dup \(base)/dup-res.txt\n" }.joined()))
            guard case .resourceDownloadFailed = dupErr as? UserScriptImportError else { fail("expected resource limit error") }
            expect(!requestedPaths.contains("/dup-res.txt"), "duplicate @resource rejected before fetching")

            routes["/target-ok.js"] = .text("window.__redir = 1;")
            routes["/redir-ok.js"] = .text("", status: "302 Found", location: "\(base)/target-ok.js")
            routes["/redir-ok.user.js"] = .text(makeUS("RedirOK", extra: "// @require \(base)/redir-ok.js\n"))
            expect(await manager.addUserScript(from: URL(string: "\(base)/redir-ok.user.js")!) == nil, "same-host redirect allowed")
            routes["/redir-bad.js"] = .text("", status: "302 Found", location: "http://localhost:\(server.port)/target-ok.js")
            routes["/redir-bad.user.js"] = .text(makeUS("RedirBad", extra: "// @require \(base)/redir-bad.js\n"))
            expect(await manager.addUserScript(from: URL(string: "\(base)/redir-bad.user.js")!) != nil, "cross-host localhost redirect rejected")

            routes["/res-v2.css"] = .text(".v2 { color: green; }", contentType: "text/css")
            let editV2 = makeUS("Working", extra: "// @version 1.0\n// @resource settingsCSS \(base)/res-v2.css\n", body: "window.run();")
            expect(await manager.saveEditedContent(for: installed.id, newContent: editV2) == nil, "edit @resource URL saves")
            let updatedRes = manager.userScript(withId: installed.id)!.resourceContents["settingsCSS"] ?? ""
            let b64 = updatedRes.split(separator: ",", maxSplits: 1).last.map(String.init) ?? updatedRes
            expect(updatedRes.contains("color: green") || Data(base64Encoded: b64).flatMap({ String(data: $0, encoding: .utf8) })?.contains("color: green") == true, "changed @resource re-downloaded")
            routes["/res-v2.css"] = .text("Gone", status: "404 Not Found", contentType: "text/plain")
            expect(await manager.saveEditedContent(for: installed.id, newContent: editV2 + "\nvoid 1;") == nil, "body-only edit stays offline")
            expectEqual(manager.userScript(withId: installed.id)?.resourceContents["settingsCSS"], updatedRes, "body-only edit preserves cached resource")
        }
    }

    private static func testRestoreEnabledState() async throws {
        try await withTempEnv("restore-enabled") { root, scripts in
            let script = makeLocalUS("Restore Probe")
            let store = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: root); await store.loadData()
            _ = await store.replaceUserScripts([script])
            try script.content.write(to: scripts.appendingPathComponent("\(script.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            let manager = UserScriptManager.makeIsolatedForTesting(dataManager: store); await manager.waitUntilReady()
            await manager.setUserScript(script, isEnabled: true)
            expect(manager.userScript(withId: script.id)?.isEnabled == true, "enabled before restore")
            await manager.restoreUserScriptsFromBackup([script])
            await store.updateUserScript(makeLocalUS("Sync Trigger"))
            for _ in 0..<100 where manager.userScripts.count != store.getUserScripts().count { try await Task.sleep(nanoseconds: 20_000_000) }
            expect(manager.userScripts.count == store.getUserScripts().count
                   && store.getUserScripts().first { $0.id == script.id }?.isEnabled == false
                   && manager.userScript(withId: script.id)?.isEnabled == false, "restored Off survives disk sync")

            let builtIn = manager.userScripts.first { !$0.isLocal }!
            var poisoned = builtIn; poisoned.isEnabled = true; poisoned.updatesAutomatically = false
            poisoned.content = makeUS("Poison", body: "eval('evil');"); poisoned.downloadURL = "https://evil.invalid/poison.user.js"
            await manager.restoreUserScriptsFromBackup([poisoned])
            let restored = manager.userScript(withId: builtIn.id)!
            expect(restored.isEnabled && !restored.updatesAutomatically && !restored.content.contains("evil") && restored.downloadURL != "https://evil.invalid/poison.user.js", "built-in backup restores switches only")
        }
    }

    private static func testPayloadRevision() async throws {
        try await withTempEnv("payload-revision") { root, scripts in
            let script = makeLocalUS("Revision Probe", enabled: true)
            let store = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: root); await store.loadData()
            _ = await store.replaceUserScripts([script])
            try script.content.write(to: scripts.appendingPathComponent("\(script.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            let first = UserScriptManager.makeIsolatedForTesting(dataManager: store); await first.waitUntilReady()
            await first.setUserScript(script, isEnabled: false); await first.setUserScript(script, isEnabled: true)
            await first.refreshFromDiskForExecution()
            let (restarted, _) = await makeIsolatedManager(dataDir: root); await restarted.refreshFromDiskForExecution()
            expect(restarted.userScript(withId: script.id)?.isEnabled == true && first.payloadMutationRevision == restarted.payloadMutationRevision && first.payloadMutationRevision < 1 << 53, "revision stable & JS-safe")
            let unchanged = restarted.payloadMutationRevision
            await first.setUserScript(script, isEnabled: false); await restarted.refreshFromDiskForExecution()
            expect(restarted.userScript(withId: script.id)?.isEnabled == false && restarted.payloadMutationRevision != unchanged, "disable alters revision")
            await first.setUserScript(script, isEnabled: true); await restarted.refreshFromDiskForExecution()
            expectEqual(restarted.payloadMutationRevision, unchanged, "revision follows state not history")
            _ = await first.saveEditedContent(for: script.id, newContent: script.content + "\nvoid 1;")
            await restarted.refreshFromDiskForExecution()
            expect(restarted.userScript(withId: script.id)?.content.hasSuffix("void 1;") == true && restarted.payloadMutationRevision != unchanged, "edit alters revision")
            let beforeMeta = restarted.payloadMutationRevision
            var updated = restarted.userScript(withId: script.id)!; updated.noframes.toggle(); updated.matches.append("https://example.org/*")
            _ = await store.replaceUserScripts([updated]); await restarted.refreshFromDiskForExecution()
            expect(restarted.payloadMutationRevision != beforeMeta, "metadata change alters revision")
            var a = updated; a.resourceContents = ["alpha": "1", "beta": "2"]
            var b = updated; b.resourceContents = ["beta": "2", "alpha": "1"]
            first.userScripts = [a]; restarted.userScripts = [b]
            expectEqual(first.payloadMutationRevision, restarted.payloadMutationRevision, "resource key order invariant")
        }
    }

    private static func testExtensionDiskRefresh() async throws {
        func send(_ msg: [String: Any]) async -> [String: Any] {
            await withCheckedContinuation { cont in WebExtensionRequestHandler.respond(to: msg) { cont.resume(returning: $0 as? [String: Any] ?? [:]) } }
        }
        func probeSource(_ ver: String) -> String { makeUS("Local Refresh Probe A", extra: "// @namespace https://probe-a.example/\(ver)\n", body: "window.__scriptA = '\(ver)';") }
        try await withTempEnv("ext-disk-refresh") { root, scripts in
            let data = root.appendingPathComponent("data", isDirectory: true)
            let scriptA = makeLocalUS("Local Refresh Probe A", content: probeSource("v1"))
            let appData = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: data); await appData.loadData()
            _ = await appData.replaceUserScripts([scriptA])
            try scriptA.content.write(to: scripts.appendingPathComponent("\(scriptA.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            let app = UserScriptManager.makeIsolatedForTesting(dataManager: appData); await app.waitUntilReady()
            let (ext, _) = await makeIsolatedManager(dataDir: data)
            WebExtensionRequestHandler.userScriptManagerOverrideForTesting = ext
            let now = Int64(Date().timeIntervalSince1970)
            await appData.setScriptLastChecked(Dictionary(uniqueKeysWithValues: app.userScripts.map { ($0.id.uuidString, now) }))
            _ = await appData.saveDataImmediately()
            await app.setUserScript(scriptA, isEnabled: true)
            expect(await app.saveEditedContent(for: scriptA.id, newContent: probeSource("v2")) == nil, "edit v2")
            expect(await app.addUserScript(fromSourceContent: "// ==UserScript==\n// @name Local Refresh Probe B\n// @match *://example.com/*\n// ==/UserScript==\nwindow.__scriptB = true;") == nil, "add B")
            let scriptB = app.userScripts.first { $0.name == "Local Refresh Probe B" }!
            expect(await app.setUserScript(withId: scriptA.id, disabledOnHost: "other.example", disabled: true), "disable on other.example")
            func fetchA() async -> [String: Any]? {
                (await send(["action": "getUserScripts", "url": "https://example.com/", "isTopFrame": true, "includeContent": true])["userScripts"] as? [[String: Any]] ?? []).first { $0["id"] as? String == scriptA.id.uuidString }
            }
            let resp = await send(["action": "getUserScripts", "url": "https://example.com/", "isTopFrame": true, "includeContent": true])
            let byID = Dictionary(uniqueKeysWithValues: (resp["userScripts"] as? [[String: Any]] ?? []).compactMap { i in (i["id"] as? String).map { ($0, i) } })
            let descA = byID[scriptA.id.uuidString]!, contentA = descA["content"] as? String ?? ""
            expect(contentA.contains("window.__scriptA = 'v2'") && descA["namespace"] as? String == "https://probe-a.example/v2"
                   && (descA["disabledHosts"] as? [String] ?? []).contains("other.example") && byID[scriptB.id.uuidString] != nil, "getUserScripts refreshes from disk")
            let cachedA = await fetchA()
            expect(cachedA?["namespace"] as? String == "https://probe-a.example/v2" && cachedA?["content"] as? String == contentA, "cached short-circuit matches")
            expect(await app.saveEditedContent(for: scriptA.id, newContent: probeSource("v3")) == nil, "edit v3")
            let r3 = await fetchA()
            expect(r3?["namespace"] as? String == "https://probe-a.example/v3" && (r3?["content"] as? String ?? "").contains("'v3'"), "atomic edit invalidates cache")
            let handle = try FileHandle(forWritingTo: scripts.appendingPathComponent("\(scriptA.id.uuidString).user.js"))
            try handle.truncate(atOffset: 0); try handle.write(contentsOf: Data(probeSource("v4").utf8)); try handle.close()
            let r4 = await fetchA()
            expect(r4?["namespace"] as? String == "https://probe-a.example/v4" && (r4?["content"] as? String ?? "").contains("'v4'"), "in-place edit invalidates cache")
            let excluded = Set((await send(["action": "getUserScripts", "url": "https://other.example/", "isTopFrame": true])["userScripts"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
            expect(!excluded.contains(scriptA.id.uuidString), "excluded host omits script A")
            for id in [scriptB.id.uuidString, scriptA.id.uuidString] {
                expect(await send(["action": "setUserScriptSiteDisabledState", "scriptId": id, "host": "example.com", "disabled": true])["ok"] as? Bool == true, "disable \(id)")
            }
            _ = await appData.refreshFromDiskIfModified(forceRead: true)
            expectEqual(Set(appData.getUserScriptDisabledHosts(forScriptID: scriptA.id.uuidString)), Set(["example.com", "other.example"]), "preserves app exclusion")
            await appData.setAutoUpdateEnabled(false); _ = await appData.saveDataImmediately()
            expectEqual(await send(["action": "maybeUpdateUserScripts"])["skipped"] as? String, "disabled", "honors autoUpdateEnabled=false")
            await appData.setAutoUpdateEnabled(true); _ = await appData.saveDataImmediately()
            expect(await app.addUserScript(fromSourceContent: "// ==UserScript==\n// @name Local Refresh Probe C\n// @match *://example.com/*\n// ==/UserScript==\nwindow.__scriptC = true;") == nil, "add C")
            let scriptC = app.userScripts.first { $0.name == "Local Refresh Probe C" }!
            let updateReply = await send(["action": "maybeUpdateUserScripts"])
            expect(updateReply["ok"] as? Bool == true && updateReply["skipped"] == nil && ext.userScript(withId: scriptC.id) != nil, "maybeUpdateUserScripts refreshes from disk")
            expect(await send(["action": "setUserScriptSiteDisabledState", "scriptId": scriptA.id.uuidString, "host": "www.google.com", "disabled": true])["ok"] as? Bool == true, "disable www.google.com")
            expect(ext.isUserScript(scriptA, disabledOnHost: "classroom.google.com"), "parent covers subdomain")
            expect(await send(["action": "setUserScriptSiteDisabledState", "scriptId": scriptA.id.uuidString, "host": "classroom.google.com", "disabled": false])["ok"] as? Bool == true, "enable subdomain")
            expect(!ext.isUserScript(scriptA, disabledOnHost: "classroom.google.com"), "enabling subdomain clears covering parent (#1220)")

            // The bundled redirect guard replaces its downloaded copy; "Always Allow" is its per-site switch.
            var guardScript = makeLocalUS(BuiltInUserScripts.redirectGuardName, content: "// ==UserScript==\n// @name Cross-Site Redirect Protection\n// @match *://*/*\n// ==/UserScript==\n1;", enabled: true)
            guardScript.isLocal = false; guardScript.url = URL(string: BuiltInUserScripts.redirectGuardURL)
            try guardScript.content.write(to: scripts.appendingPathComponent("\(guardScript.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            _ = await appData.replaceUserScripts(app.userScripts.filter { !BuiltInUserScripts.isRedirectGuard($0) } + [guardScript]); _ = await appData.saveDataImmediately()
            let shop = await send(["action": "getUserScripts", "url": "https://shop.example/", "isTopFrame": true])["userScripts"] as? [[String: Any]] ?? []
            expect(ext.userScript(withId: guardScript.id) != nil && !shop.contains { $0["id"] as? String == guardScript.id.uuidString }, "downloaded redirect guard is not injected")
            expect(await send(["action": "alwaysAllowRedirects", "host": ""])["ok"] as? Bool != true, "always allow needs a host")
            expect(await send(["action": "alwaysAllowRedirects", "host": "shop.example"])["ok"] as? Bool == true, "always allow saves")
            _ = await appData.refreshFromDiskIfModified(forceRead: true)
            expectEqual(appData.getUserScriptDisabledHosts(forScriptID: guardScript.id.uuidString), ["shop.example"], "always allow is the script's own site setting")
            if BuiltInUserScripts.supportsNavigationAPI {
                WebExtensionRequestHandler.dataManagerOverrideForTesting = appData
                defer { WebExtensionRequestHandler.dataManagerOverrideForTesting = nil }
                expect((await send(["action": "getDynamicScriptsState"])["redirectGuardExcludedHosts"] as? [String] ?? []).contains("shop.example"), "guard skips the allowed site")
            }

            // Extension read-only mode, userScriptsRevision stability, coalesced refresh, and lazy resources
            let roStore = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: data)
            await roStore.loadData()
            let roExt = UserScriptManager.makeIsolatedForTesting(dataManager: roStore, isReadOnlyExtension: true)
            await roExt.waitUntilReady()
            expect(roExt.userScripts.count == app.userScripts.count, "read-only extension loads existing scripts without adding defaults")
            let revBeforeSiteToggle = roStore.userScriptsRevision
            _ = await roStore.setFilterDisabledDomains(["unrelated.example"])
            expectEqual(roStore.userScriptsRevision, revBeforeSiteToggle, "unrelated appData change does not bump userScriptsRevision")
            try probeSource("v5").write(to: scripts.appendingPathComponent("\(scriptA.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 { group.addTask { await roExt.refreshFromDiskForExecution() } }
            }
            expect(roExt.userScript(withId: scriptA.id)?.content.contains("v5") == true, "concurrent refreshFromDiskForExecution coalesces cleanly")
            let resScript = makeLocalUS("Res Probe", content: "// ==UserScript==\n// @name Res Probe\n// @match *://example.com/*\n// @resource helper https://example.com/helper.css\n// ==/UserScript==\nwindow.__res = 1;", enabled: true)
            _ = await roStore.updateUserScript(resScript)
            try resScript.content.write(to: scripts.appendingPathComponent("\(resScript.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            try JSONEncoder().encode(["helper": "body { color: red; }"]).write(to: scripts.appendingPathComponent("\(resScript.id.uuidString).resources.json"), options: .atomic)
            await roExt.refreshFromDiskForExecution()
            expect(roExt.userScript(withId: resScript.id)?.resourceContents.isEmpty == true, "refreshFromDiskForExecution skips eager resourceContents")
            let payloadRevBefore = roExt.payloadMutationRevision
            let lazyRes = await roExt.ensureResourceContent(forScriptId: resScript.id, resourceName: "helper")
            expectEqual(lazyRes, "body { color: red; }", "ensureResourceContent reads resource lazily")
            expectEqual(roExt.payloadMutationRevision, payloadRevBefore, "lazy resource read preserves payloadMutationRevision")

            // @grant none without @inject-into promotes to page world so document-start scripts like vaft can warm-start (#1274)
            let vaftLike = makeLocalUS("Grant None Page Probe", content: "// ==UserScript==\n// @name Grant None Page Probe\n// @match *://*.twitch.tv/*\n// @run-at document-start\n// @grant none\n// ==/UserScript==\nwindow.__vaftLike = 1;", enabled: true)
            _ = await appData.updateUserScript(vaftLike)
            try vaftLike.content.write(to: scripts.appendingPathComponent("\(vaftLike.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            let twitchResp = await send(["action": "getUserScripts", "url": "https://www.twitch.tv/test", "isTopFrame": true, "includeContent": true])
            let twitchDesc = (twitchResp["userScripts"] as? [[String: Any]] ?? []).first { $0["id"] as? String == vaftLike.id.uuidString }
            expectEqual(twitchDesc?["injectInto"] as? String, "page", "@grant none promotes auto to page world (#1274)")
        }
    }
}
