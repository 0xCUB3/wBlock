import CryptoKit
import Foundation
@testable import wBlockCoreService

// Consolidated filter downloads, validation, diff updates, artifact storage,
// mirrors, metadata loading/policy, user list conditionals, and include resolution suite.

private func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }
private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected { fail("\(message)\nactual: \(actual)\nexpected: \(expected)") }
}
private func waitUntil(_ message: String = "condition timed out", _ condition: () -> Bool) async {
    for _ in 0..<300 { if condition() { return }; try? await Task.sleep(nanoseconds: 10_000_000) }
    fail(message)
}

private final class FilterDownloadProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [URL] = [], statusCode = 200, responseData = Data("||included.example^\n".utf8), responseError: Error?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.append(url)
        if let error = Self.responseError { client?.urlProtocol(self, didFailWithError: error); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: Self.statusCode, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseData); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class ChainProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var statuses: [Int] = [], bodies: [Data?] = [], redirects: [URL?] = [], requests: [URLRequest] = [], holdHosts: Set<String> = [], held: [ChainProtocol] = [], stopped = 0
    private static let lock = NSLock()
    private var isStopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let hold: Bool = Self.lock.withLock {
            Self.requests.append(request)
            let h = Self.holdHosts.contains(request.url?.host ?? ""); if h { Self.held.append(self) }; return h
        }
        if hold { return }
        let status = Self.statuses.isEmpty ? 500 : Self.statuses.removeFirst()
        let body = Self.bodies.isEmpty ? (status == 200 ? Data("||example.com^".utf8) : Data()) : (Self.bodies.removeFirst() ?? Data())
        let redirect = Self.redirects.isEmpty ? nil : Self.redirects.removeFirst()
        if let target = redirect {
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) { [weak self] in
                guard let self, !Self.lock.withLock({ self.isStopped }) else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        respond(status: status, body: body)
    }
    override func stopLoading() {
        Self.lock.withLock {
            self.isStopped = true
            if let idx = Self.held.firstIndex(where: { $0 === self }) { Self.held.remove(at: idx); Self.stopped += 1 }
        }
    }
    private func respond(status: Int, body: Data) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body); client?.urlProtocolDidFinishLoading(self)
    }
    static func releaseHeld(_ body: Data) { for inst in lock.withLock({ let w = held; held = []; return w }) { inst.respond(status: 200, body: body) } }
}

private final class MetadataProtocol: URLProtocol, @unchecked Sendable {
    enum Mode { case partial, ignoredRange, notFound, neverFinishes }
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var _mode: Mode = .partial, _range: String?, _stopped = false, _bytes = 0
    private let streamLock = NSLock(); private var streamStopped = false
    static var mode: Mode { get { stateLock.withLock { _mode } } set { stateLock.withLock { _mode = newValue } } }
    static var requestedRange: String? { get { stateLock.withLock { _range } } set { stateLock.withLock { _range = newValue } } }
    static var stoppedLoading: Bool { get { stateLock.withLock { _stopped } } set { stateLock.withLock { _stopped = newValue } } }
    static var bytesSent: Int { get { stateLock.withLock { _bytes } } set { stateLock.withLock { _bytes = newValue } } }
    static let prefix = "! Title: Remote Test List\n! Description: Metadata from the first lines"
    static let bigBody = prefix + "\n" + String(repeating: "||example.com^\n", count: 2_000)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    static func reset(mode: Mode) { self.mode = mode; requestedRange = nil; stoppedLoading = false; bytesSent = 0 }
    override func startLoading() {
        Self.requestedRange = request.value(forHTTPHeaderField: "Range")
        switch Self.mode {
        case .partial: send(206, Self.prefix + "\n||example.com^\n")
        case .ignoredRange: streamIgnoredRange(0)
        case .notFound: send(404, Self.prefix)
        case .neverFinishes: client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/plain; charset=utf-8"])!, cacheStoragePolicy: .notAllowed)
        }
    }
    override func stopLoading() { streamLock.withLock { streamStopped = true }; Self.stoppedLoading = true }
    private func send(_ code: Int, _ body: String) {
        let data = Data(body.utf8)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "text/plain; charset=utf-8"])!, cacheStoragePolicy: .notAllowed)
        Self.bytesSent += data.count; client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    private func streamIgnoredRange(_ offset: Int) {
        if streamLock.withLock({ streamStopped }) { return }
        if offset == 0 { client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/plain; charset=utf-8"])!, cacheStoragePolicy: .notAllowed) }
        let data = Data(Self.bigBody.utf8)
        guard offset < data.count else { client?.urlProtocolDidFinishLoading(self); return }
        let end = min(offset + 16, data.count); Self.bytesSent += end - offset
        client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { [weak self] in self?.streamIgnoredRange(end) }
    }
}

private final class IncludeFailureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)) }
    override func stopLoading() {}
}

private actor FetchedIncludes { private(set) var urls: [String] = []; func record(_ url: URL) { urls.append(url.absoluteString) } }

@main
struct FilterDownloadsAndValidationSuite {
    static func main() async throws {
        try testArtifactStorage()
        testDiffUpdater()
        try await testDownloadProcessor()
        await testFetchChain()
        testValidationAndSubscriptions()
        try testRemoteMetadataPolicy()
        await testRemoteMetadataLoader()
        testURLMirrors()
        try testUserListConditionals()
        await testIncludeResolver()
        print("PASS: filter downloads & validation suite (10 sections)")
    }

    // MARK: - 1. FilterArtifactStorage

    private static func testArtifactStorage() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("wblock-artifact-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let now = Date()
        func make(_ name: String, in dir: URL? = nil, old: Bool = false, folder: Bool = false) throws -> URL {
            let url = (dir ?? root).appendingPathComponent(name)
            if folder { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
            else { try Data("source".utf8).write(to: url) }
            if old { try fm.setAttributes([.modificationDate: now.addingTimeInterval(-8 * 86400)], ofItemAtPath: url.path) }
            return url
        }
        func excluded(_ url: URL) throws -> Bool { try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true }

        let rules = try make("rules_ads_ios.json")
        expect(try !excluded(rules), "ordinary files backup eligible")
        try FilterArtifactStorage.write(Data("first".utf8), to: rules); expect(try excluded(rules), "excluded on write")
        try FilterArtifactStorage.write(Data("replacement".utf8), to: rules)
        expect(try excluded(rules) && String(contentsOf: rules, encoding: .utf8) == "replacement", "atomic rewrite keeps exclusion")

        let base = root.appendingPathComponent("rules_ads_ios.shared.json")
        let prefix = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try prefix.write(to: base)
        for data in [prefix, prefix + Data("tail".utf8), prefix.prefix(200_000), prefix.prefix(100_000) + Data(count: 50), Data("small".utf8), Data([1]) + prefix] {
            try FilterArtifactStorage.write(data, to: rules, sharingBlocksWith: base)
            expect(try Data(contentsOf: rules) == data && excluded(rules), "block-sharing write exact")
            try FilterArtifactStorage.write(data, to: rules, sharingBlocksWith: rules)
            expect(try Data(contentsOf: rules) == data, "self block-sharing exact")
        }
        try FilterArtifactStorage.write(prefix, to: rules, sharingBlocksWith: root.appendingPathComponent("missing"))
        expect(try Data(contentsOf: rules) == prefix && Data(contentsOf: base) == prefix, "missing sibling fallback")

        let originalStamp = FileStamp.capture(at: base), expectedOut = prefix + Data("tail".utf8)
        try FilterArtifactStorage.write(Data((0..<300_000).map { UInt8(truncatingIfNeeded: ($0 &* 17) ^ 0xA5) }), to: base)
        try FilterArtifactStorage.write(expectedOut, to: rules, sharingBlocksWith: base, knownSharedPrefix: prefix.count, expectedSiblingStamp: originalStamp)
        expect(try Data(contentsOf: rules) == expectedOut, "mismatched sibling stamp must not corrupt output")

        let legacy = try make("rules_ads_ios.base.json")
        let custom = try make("custom-\(UUID()).txt", old: true), settings = try make("ProtobufData", folder: true), unknown = try make("temp_notes.txt", old: true)
        let scratch = root.appendingPathComponent("Library/Caches/FilterCompilation")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        func tempName() -> String { "temp_skula.wBlock.wBlock-Ads-iOS_\(UUID().uuidString).txt" }
        let input = try make(tempName()), scratchInput = try make(tempName(), in: scratch)
        let outside = try make("outside", folder: true), outsideInput = try make(tempName(), in: outside)
        let symlink = root.appendingPathComponent(tempName()); try fm.createSymbolicLink(at: symlink, withDestinationURL: outsideInput)
        let obsolete = [try make("combined-rules.sha256"), try make("engine-rebuild-\(UUID())"), try make(".webext", folder: true)]
        let staleStaging = try make(".pending-filter-\(UUID()).txt", old: true), freshStaging = try make(".pending-filter-\(UUID()).txt")

        FilterArtifactStorage.maintain(container: root, generatedFilenames: [legacy.lastPathComponent, "../outside"])
        for u in obsolete + [staleStaging, input, scratch, scratchInput, symlink] { expect(!fm.fileExists(atPath: u.path), "cleaned \(u.lastPathComponent)") }
        expect(try fm.fileExists(atPath: freshStaging.path) && excluded(legacy), "fresh staging kept, legacy excluded")
        for u in [root, custom, settings, unknown] { expect(try !excluded(u), "authoritative stays backup-eligible") }
        for u in [custom, unknown, outsideInput] { expect(fm.fileExists(atPath: u.path), "preserved \(u.lastPathComponent)") }
        FilterArtifactStorage.maintain(container: root, generatedFilenames: [])
    }

    // MARK: - 2. FilterDiffUpdater

    private static func testDiffUpdater() {
        for (raw, sec) in [("317 minutes", 317 * 60), ("5 days", 5 * 86_400), ("12 hours", 12 * 3_600),
                           ("1 week", 7 * 86_400), ("7", 7 * 86_400), ("garbage", 0), ("", 0), ("0 days", 0)] {
            expectEqual(FilterDiffExpiresParser.parseSeconds(raw), TimeInterval(sec), "expires \(raw)")
        }

        let meta = FilterDiffUpdater.parseMetadata(from: "! Title: EasyList\n! Diff-Path: https://cdn.example/patches/2025.11.10.1.patch#easylist\n! Diff-Expires: 317 minutes\n||example.com^\n")!
        expect(meta.diffPath == "https://cdn.example/patches/2025.11.10.1.patch" && meta.diffName == "easylist" && meta.diffExpiresSeconds == 317 * 60, "diff metadata")
        expect(FilterDiffUpdater.parseMetadata(from: "! Diff-Path: %diffpath%#easylist") == nil, "template not delta-updatable")
        expect(FilterDiffUpdater.parseMetadata(from: "! Diff-Path: https://cdn.example/patches/2025.11.10.1.patch") == nil, "missing diffName")
        expectEqual(FilterDiffUpdater.parseMetadata(from: "! Diff-Path: https://cdn.example/patches/2025.11.10.1.patch\n! Diff-Name: fallback-name")?.diffName, "fallback-name", "Diff-Name fallback")

        let listURL = URL(string: "https://subscribe.example.com/lists/easylist.txt")!
        expectEqual(FilterDiffUpdater.resolvePatchURL(metadata: meta, listURL: listURL)?.absoluteString, "https://cdn.example/patches/2025.11.10.1.patch", "absolute patch URL")
        let rel = FilterDiffMetadata(diffPath: "../patches/2025.11.10.1.patch", diffName: "easylist", diffExpiresSeconds: 0, raw: .init(diffPath: nil, diffName: nil, diffExpires: nil))
        expectEqual(FilterDiffUpdater.resolvePatchURL(metadata: rel, listURL: listURL)?.absoluteString, "https://subscribe.example.com/patches/2025.11.10.1.patch", "relative patch URL")
        let disallowedPatches = [
            "http://127.0.0.1:18081/patch", "https://127.0.0.1:18081/patch", "//127.0.0.1:18081/patch",
            "https://[::1]:18081/patch", "https://localhost:18081/patch", "https://printer.local/patch",
            "https://169.254.169.254/latest/meta-data/", "https://10.0.0.1/patch", "https://192.168.1.1/patch",
            "http://cdn.example/patches/a.patch", "http://subscribe.example.com/patches/a.patch",
            "https://user:pass@cdn.example/patches/a.patch", "file:///etc/passwd",
        ]
        for badPath in disallowedPatches {
            let badMeta = FilterDiffMetadata(diffPath: badPath, diffName: "poc", diffExpiresSeconds: 0, raw: .init(diffPath: nil, diffName: nil, diffExpires: nil))
            expect(FilterDiffUpdater.resolvePatchURL(metadata: badMeta, listURL: listURL) == nil, "rejected Diff-Path \(badPath)")
        }
        let localList = URL(string: "http://127.0.0.1:8080/lists/dev.txt")!
        let portHop = FilterDiffMetadata(diffPath: "http://127.0.0.1:18081/admin", diffName: "poc", diffExpiresSeconds: 0, raw: .init(diffPath: nil, diffName: nil, diffExpires: nil))
        expect(FilterDiffUpdater.resolvePatchURL(metadata: portHop, listURL: localList) == nil, "rejected local port-hop Diff-Path")
        expectEqual(FilterDiffUpdater.resolvePatchURL(metadata: rel, listURL: localList)?.absoluteString, "http://127.0.0.1:8080/patches/2025.11.10.1.patch", "same-origin local relative patch URL")

        var comps = DateComponents(year: 2025, month: 11, day: 10, hour: 0, minute: 0, second: 0)
        comps.timeZone = TimeZone(identifier: "UTC")
        let midnight = Calendar(identifier: .gregorian).date(from: comps)!
        expectEqual(FilterDiffUpdater.patchAvailabilityTime(metadata: meta), midnight.addingTimeInterval(60 + 317 * 60), "patch availability time")
        let noVer = FilterDiffMetadata(diffPath: "https://cdn.example/patches/latest.patch", diffName: "easylist", diffExpiresSeconds: 60, raw: .init(diffPath: nil, diffName: nil, diffExpires: nil))
        expect(FilterDiffUpdater.patchAvailabilityTime(metadata: noVer) == nil, "undated patch has no availability time")

        let baseline = "a\nb\nc\n", expectedPatched = "a\nB\nc\nd\ne\n", fullSha = "d875d7babac21cccbeabd7409e5a596aecd6533a"
        let diffText = "d2 1\na2 1\nB\na3 2\nd\ne"
        let goodBlock = FilterDiffUpdater.parsePatchFile("diff name:easylist lines:6 checksum:d875d7baba\n\(diffText)")!["easylist"]!
        if case .success(let p) = FilterDiffUpdater.applyBlock(goodBlock, to: baseline) { expectEqual(p, expectedPatched, "RCS diff output") }
        else { fail("valid RCS diff failed") }

        let badSum = FilterDiffUpdater.parsePatchFile("diff name:easylist lines:6 checksum:deadbeef\n\(diffText)")!["easylist"]!
        guard case .checksumMismatch = FilterDiffUpdater.applyBlock(badSum, to: baseline) else { fail("expected checksumMismatch") }

        for (cs, valid) in [("", false), ("not-hex", false), (String(repeating: "a", count: 41), false),
                            ("D875d7BaBa", true), (String(fullSha.prefix(1)), true), (fullSha, true)] {
            expect((FilterDiffUpdater.parsePatchFile("diff name:easylist lines:6 checksum:\(cs)\n\(diffText)") != nil) == valid, "parser checksum \(cs)")
            switch FilterDiffUpdater.applyBlock(FilterDiffPatchBlock(name: "easylist", checksum: cs, diffText: diffText), to: baseline) {
            case .success(let p): expect(valid && p == expectedPatched, "direct valid \(cs)")
            case .badPatch: expect(!valid, "direct invalid \(cs)")
            case .checksumMismatch: fail("unexpected mismatch \(cs)")
            }
        }

        let badCmd = FilterDiffUpdater.parsePatchFile("diff name:easylist lines:1 checksum:0000000000\nx2 1")!["easylist"]!
        guard case .badPatch = FilterDiffUpdater.applyBlock(badCmd, to: baseline) else { fail("expected badPatch") }

        let base10 = (1...10).map { "r\($0)" }.joined(separator: "\n") + "\n"
        expectEqual(FilterDiffUpdater.applyRCSDiff("d2 2\na4 1\nX\nd8 1\na10 1\nY", to: base10), "r1\nr4\nX\nr5\nr6\nr7\nr9\nr10\nY\n", "multi-hunk")

        let crlfBase = "a\r\nb\r\nc\r\n", expectedCRLF = "a\r\nX\r\nc\r\n"
        let crlfSum = Insecure.SHA1.hash(data: Data(expectedCRLF.utf8)).map { String(format: "%02x", $0) }.joined()
        let crlfBlock = FilterDiffUpdater.parsePatchFile("diff name:crlf lines:3 checksum:\(crlfSum)\r\nd2 1\r\na2 1\r\nX\r\n")!["crlf"]!
        guard case .success(let actualCRLF) = FilterDiffUpdater.applyBlock(crlfBlock, to: crlfBase), actualCRLF == expectedCRLF else { fail("CRLF patch") }
        expectEqual(FilterDiffUpdater.applyRCSDiff("d2 1\r\na2 1\r\nX\r\n\r\n", to: crlfBase), expectedCRLF, "CRLF blank terminator")
        expectEqual(FilterDiffUpdater.applyRCSDiff("a0 1\nfirst", to: ""), "first\n", "append at 0")
        expectEqual(FilterDiffUpdater.applyRCSDiff("d3 10", to: "1\n2\n3"), "1\n2", "clamped EOF delete")
        for bad in ["d4 1\nd2 1", "d0 1", "d99 1", "a99 1\nx", "d99999999999999999999999 1", "a1 999999999999999999999999\nx", "a1 2\nonly-one", "d1 2\nd3 \(Int.max)"] {
            expect(FilterDiffUpdater.applyRCSDiff(bad, to: "1\n2\n3\n4\n5") == nil, "invalid diff \(bad)")
        }
        expectEqual(FilterDiffUpdater.parsePatchFile("diff name:x lines:\(Int.max) checksum:0000000000\nd1 1")?["x"]?.diffText, "d1 1", "lines:Int.max clamps instead of overflowing")
        expect(FilterDiffUpdater.parsePatchFile(String(repeating: "\n", count: FilterDiffUpdater.maxLines)) == nil, "patch exceeding maxLines rejected")
    }

    // MARK: - 3. FilterDownloadProcessor

    private static func testDownloadProcessor() async throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-dlproc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }

        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FilterDownloadProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        FilterDownloadProtocol.requests = []; FilterDownloadProtocol.statusCode = 200
        FilterDownloadProtocol.responseData = Data("||included.example^\n".utf8); FilterDownloadProtocol.responseError = nil

        func publish(_ data: Data, sourceURL: URL, filter: FilterList, dir: URL? = nil, etag: String? = nil, lastModified: String? = nil) async throws -> (filter: FilterList, strippedDirectives: [String]) {
            try await FilterDownloadProcessor.processAndPublish(data: data, sourceURL: sourceURL, filter: filter, containerURL: dir ?? container, etag: etag, lastModified: lastModified, urlSession: session)
        }
        let sourceURL = URL(string: "https://fallback.example/lists/main.txt")!
        let filter = FilterList(name: "My Name", url: URL(string: "https://primary.example/main.txt")!, category: .custom,
                                isCustom: true, description: "My Description", hasUserProvidedName: true, hasUserProvidedDescription: true)
        let raw = "! Title: Remote Name\n! Description: Remote Description\n! Version: 2026.09.07\n! Diff-Path: ../patches/latest.patch#main\n! Diff-Name: main\n!#unsupported foo\n!#include child.txt\n!#if ext_ublock\n||parent.example^\n!#else\n||wrong-engine.example^\n!#endif\n!#if env_firefox\n||wrong-browser.example^\n!#endif\n"
        let processed = try await publish(Data(raw.utf8), sourceURL: sourceURL, filter: filter, etag: "etag-1", lastModified: "Mon, 07 Sep 2026 20:00:00 GMT")
        expect(processed.filter.name == "My Name" && processed.filter.description == "My Description" && processed.filter.version == "2026.09.07"
               && processed.filter.sourceRuleCount == 2 && processed.filter.rawSourceRuleCount == 3 && processed.filter.etag == "etag-1"
               && processed.strippedDirectives.contains("!#unsupported foo") && FilterDownloadProtocol.requests.first?.absoluteString == "https://fallback.example/lists/child.txt", "processed metadata & relative include")

        let filename = ContentBlockerIncrementalCache.localFilename(for: filter)
        let publishedURL = container.appendingPathComponent(filename), baselineURL = container.appendingPathComponent("diff-baseline-\(filename)")
        expect(try publishedURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == false && baselineURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "backup flags")
        let published = try String(contentsOf: publishedURL, encoding: .utf8)
        expect(published.contains("||parent.example^") && !published.contains("wrong-") && published.contains("||included.example^") && !published.contains("!#unsupported"), "published content")

        let revStore = container.appendingPathComponent(PendingFilterUpdateRevisions.filename), savedSource = try Data(contentsOf: publishedURL)
        let digest = FilterListNormalizedDigest.load(for: filter, containerURL: container)
        expectEqual(digest, DigestSupport.sha256Hex(FilterListContentProcessing.normalizedContent(from: raw)), "digest before expansion")
        expect(!FilterUpdateResponseClassifier.contentDiffers(remoteData: Data(raw.utf8), localData: savedSource, localNormalizedDigest: digest), "unchanged include body")
        let bomFilter = FilterList(name: "BOM", url: URL(string: "https://primary.example/bom.txt")!, category: .privacy), bomBody = Data("\u{FEFF}! Title: BOM\n||bom.example^\n".utf8)
        _ = try await publish(bomBody, sourceURL: bomFilter.url, filter: bomFilter)
        expect(!FilterUpdateResponseClassifier.contentDiffers(
            remoteData: bomBody, localData: FilterListContentProcessing.localDataForComparison(filter: bomFilter, containerURL: container),
            localNormalizedDigest: FilterListNormalizedDigest.load(for: bomFilter, containerURL: container)), "unchanged list with a byte-order mark is not an update")
        let savedRevs = PendingFilterUpdateRevisions.load(storeURL: revStore)
        func expectFailedInclude(_ label: String) async {
            do { _ = try await publish(Data("!#include child.txt\n||replacement.example^\n".utf8), sourceURL: sourceURL, filter: processed.filter, etag: "etag-fail"); fail("\(label) must fail") }
            catch { expect((try! Data(contentsOf: publishedURL)) == savedSource && PendingFilterUpdateRevisions.load(storeURL: revStore) == savedRevs, "\(label) preserves published state") }
        }
        FilterDownloadProtocol.statusCode = 503; await expectFailedInclude("HTTP 503")
        FilterDownloadProtocol.statusCode = 200; FilterDownloadProtocol.responseData = Data([0xff, 0xfe]); await expectFailedInclude("bad UTF-8")
        FilterDownloadProtocol.responseData = Data("||included.example^\n".utf8); FilterDownloadProtocol.responseError = URLError(.cannotConnectToHost); await expectFailedInclude("network error")
        FilterDownloadProtocol.responseError = nil

        let cancelledInc = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await publish(Data("!#include child.txt\n||replacement.example^\n".utf8), sourceURL: sourceURL, filter: processed.filter, etag: "etag-c") }
        do { _ = try await cancelledInc.value; fail("cancelled include published") }
        catch is CancellationError { expect((try Data(contentsOf: publishedURL)) == savedSource && PendingFilterUpdateRevisions.load(storeURL: revStore) == savedRevs, "cancelled include preserves state") }

        let emptyDir = container.appendingPathComponent("empty-inc", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true); FilterDownloadProtocol.responseData = Data()
        let emptyFilter = FilterList(name: "Empty", url: URL(string: "https://fallback.example/lists/empty.txt")!, category: .custom, isCustom: true)
        let emptyRes = try await publish(Data("!#include child.txt\n||empty-control.example^\n".utf8), sourceURL: emptyFilter.url, filter: emptyFilter, dir: emptyDir)
        expect(try emptyRes.filter.sourceRuleCount == 1 && String(contentsOf: emptyDir.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: emptyFilter)), encoding: .utf8).contains("||empty-control.example^"), "empty 200 include ok")
        FilterDownloadProtocol.responseData = Data("||included.example^\n".utf8)

        let rev = PendingFilterUpdateRevisions.load(storeURL: revStore)[filter.id.uuidString]
        expect(rev?.etag == "etag-1" && rev?.sourceFilename == filename && rev?.sourceSHA256?.isEmpty == false && PendingFilterUpdateRevisions.isPublished(filterID: filter.id.uuidString, storeURL: revStore), "pending revision recorded")
        expectEqual(try String(contentsOf: baselineURL, encoding: .utf8), raw, "baseline exact body")

        let noDiffRaw = "! Version: 2026.09.08\n||new.example^\n"
        let second = try await publish(Data(noDiffRaw.utf8), sourceURL: sourceURL, filter: processed.filter)
        let rev2 = PendingFilterUpdateRevisions.load(storeURL: revStore)[filter.id.uuidString]
        expectEqual(FilterListNormalizedDigest.load(for: filter, containerURL: container), DigestSupport.sha256Hex(noDiffRaw), "replacement digest")
        expect(second.filter.description == "My Description" && !FileManager.default.fileExists(atPath: baselineURL.path) && rev2 != nil && rev2?.etag == nil && rev2?.lastModified == nil, "non-delta clears baseline & nil validators")

        let validSrc = try Data(contentsOf: publishedURL), validRevs = PendingFilterUpdateRevisions.load(storeURL: revStore)
        for bad in [Data("<html>challenge</html>".utf8), Data([0xff, 0xfe])] {
            do { _ = try await publish(bad, sourceURL: sourceURL, filter: second.filter, etag: "bad"); fail("invalid response published") }
            catch { expect((try Data(contentsOf: publishedURL)) == validSrc && PendingFilterUpdateRevisions.load(storeURL: revStore) == validRevs, "invalid preserves rules") }
        }
        let cancelledPub = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await publish(Data(noDiffRaw.utf8), sourceURL: sourceURL, filter: second.filter, etag: "c") }
        do { _ = try await cancelledPub.value; fail("cancelled published") }
        catch is CancellationError { expect((try Data(contentsOf: publishedURL)) == validSrc && PendingFilterUpdateRevisions.load(storeURL: revStore) == validRevs, "cancelled preserves rules") }

        FilterDownloadProtocol.requests = []
        let opt = FilterList(name: "Optimized", url: URL(string: "https://filters.example/list_optimized.txt")!, category: .ads)
        _ = try await publish(Data("!#include child.txt\n||opt.example^\n".utf8), sourceURL: opt.url, filter: opt)
        let builtInURL = container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: opt))
        expect(try FilterDownloadProtocol.requests.isEmpty && builtInURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "optimized bypasses includes & excludes backup")
        _ = try await publish(Data("||rep.example^\n".utf8), sourceURL: opt.url, filter: opt)
        expect(try builtInURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true && publishedURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == false, "backup flags survive replacement")

        let blockedDir = container.appendingPathComponent("blocked-rev", isDirectory: true)
        try FileManager.default.createDirectory(at: blockedDir.appendingPathComponent(PendingFilterUpdateRevisions.filename, isDirectory: true), withIntermediateDirectories: true)
        let blockedFilter = FilterList(name: "Blocked", url: URL(string: "https://blocked.example/list.txt")!, category: .custom, isCustom: true)
        do { _ = try await publish(Data("||blocked.example^\n".utf8), sourceURL: blockedFilter.url, filter: blockedFilter, dir: blockedDir, etag: "b"); fail("blocked publish should fail") }
        catch {
            expect(LogErrorDescriber.describe(error).contains("Failed to publish filter:"), "preserves cause")
            expectEqual(try FileManager.default.contentsOfDirectory(atPath: blockedDir.path).filter { $0.hasPrefix(".pending-filter-") && $0.hasSuffix(".txt") }, [], "staged file cleaned up")
        }

        // AdGuard Tracking Protection #1294 is larger than the include expansion budget.
        let count = IncludeResolver.maxExpandedLines + 1
        let large = String(repeating: "||tracker.example^\r\n", count: count)
        let imported = try await publish(Data(large.utf8), sourceURL: sourceURL, filter: filter)
        expectEqual(imported.filter.sourceRuleCount, count, "plain custom list keeps every rule")

        let manyUnsupported = (0..<64).map { "!#unsupported \($0)" }.joined(separator: "\n") + "\n||ok.example^\n"
        expectEqual((try await publish(Data(manyUnsupported.utf8), sourceURL: opt.url, filter: opt)).strippedDirectives.count, FilterDownloadProcessor.maxReportedStrippedDirectives, "caps reported stripped directives")
        do {
            var lineFlood = Data(repeating: 0x0A, count: FilterListTooLargeError.maxLines + 1); lineFlood.append(contentsOf: "||a.example^\n".utf8)
            _ = try await publish(lineFlood, sourceURL: opt.url, filter: opt); fail("line-flooded list should be refused")
        } catch is FilterListTooLargeError {}
    }

    // MARK: - 4. FilterListFetchChain

    private static func testFetchChain() async {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ChainProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let primary = URL(string: "https://primary.example/list.txt")!, fallback = URL(string: "https://fallback.example/list.txt")!
        func reset(_ statuses: [Int], _ bodies: [Data?] = [], _ redirects: [URL?] = []) {
            ChainProtocol.statuses = statuses; ChainProtocol.bodies = bodies; ChainProtocol.redirects = redirects; ChainProtocol.requests = []
        }
        func fetch() async throws -> FilterListFetchResult {
            try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [fallback], etag: "old", retryDelay: 0)
        }

        for code in [403, 404, 429, 500] { expect(FilterUpdateResponseClassifier.isRetryable(statusCode: code), "retry \(code)") }
        expect(FilterUpdateResponseClassifier.looksLikeFilterListData(Data("||example.com^".utf8))
               && !FilterUpdateResponseClassifier.looksLikeFilterListData(Data("<html>challenge".utf8))
               && !FilterUpdateResponseClassifier.looksLikeFilterListData(Data("404: Not Found".utf8))
               && !FilterUpdateResponseClassifier.looksLikeFilterListData(Data())
               && !FilterUpdateResponseClassifier.looksLikeFilterListData(Data([0xff, 0xff])), "content sniffing")
        for scalar in ["é", "日", "😀"] {
            for split in 1..<scalar.utf8.count {
                expect(FilterUpdateResponseClassifier.looksLikeFilterListData(Data((String(repeating: "!", count: 2048 - split) + scalar + "\n||example.com^").utf8)), "UTF-8 sniff boundary")
            }
        }
        expect(FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: Data("<html>challenge</html>".utf8), localData: nil) == .invalidContent
               && FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: Data("404: Not Found".utf8), localData: nil) == .invalidContent, "classify invalid")
        var readLocal = false
        expect(FilterUpdateResponseClassifier.classify(statusCode: 304, responseData: nil, localData: { readLocal = true; return nil }()) == .notModified && !readLocal, "304 skips local read")

        let crlf = Data("! Title: T\r\n!#unknown\r\n||a.com^\r\n".utf8)
        let saved = Data(FilterListContentProcessing.normalizedContent(from: String(decoding: crlf, as: UTF8.self)).utf8)
        expect(FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: crlf, localData: saved) == .unchangedContent
               && FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: crlf + Data("||b.com^".utf8), localData: saved) == .updatedContent, "CRLF normalization")

        let installed = Data("! Version: 2.4.99.4\n||a.com^\n||b.com^".utf8), olderCopy = Data("! Version: 2.4.98.98\n||a.com^".utf8)
        expect(!FilterUpdateResponseClassifier.contentDiffers(remoteData: olderCopy, localData: installed, usedFallbackMirror: true)
               && FilterUpdateResponseClassifier.contentDiffers(remoteData: olderCopy, localData: installed)
               && FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: olderCopy, localData: installed, usedFallbackMirror: true) == .unchangedContent
               && FilterUpdateResponseClassifier.contentDiffers(remoteData: Data("! Version: 2.4.99.5\n||a.com^".utf8), localData: installed)
               && FilterUpdateResponseClassifier.contentDiffers(remoteData: Data("! Version: 05 Sep 2026\n||a.com^".utf8), localData: Data("! Version: 06 Sep 2026\n||b.com^".utf8)), "version & fallback mirror guard")

        let remoteInc = "! Version: 1.0\n||a.com^\n!#include child.txt\n", expLocal = Data("! Version: 1.0\n||a.com^\n||included.example^\n".utf8)
        let incDigest = FilterUpdateResponseClassifier.sha256Hex(Data(FilterListContentProcessing.normalizedContent(from: remoteInc).utf8))
        expect(FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: Data(remoteInc.utf8), localData: expLocal, localNormalizedDigest: incDigest) == .unchangedContent
               && FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: Data(remoteInc.utf8), localData: expLocal) == .updatedContent
               && FilterUpdateResponseClassifier.classify(statusCode: 200, responseData: Data((remoteInc + "||b.com^\n").utf8), localData: expLocal, localNormalizedDigest: incDigest) == .updatedContent, "include digest comparison")

        do { reset([304]); let r = try await fetch(); expect(!r.servedFallback && ChainProtocol.requests.count == 1, "304 stops") } catch { fail("304 threw") }
        do { reset([200, 200, 200], [Data("<html>challenge</html>".utf8), Data("<html>challenge</html>".utf8), Data("||ok.com^".utf8)]); let r = try await fetch(); expect(r.servedFallback && r.usedFallbackMirror && ChainProtocol.requests.count == 3, "HTML fallback") } catch { fail("HTML threw") }
        do { reset([200, 200, 200], [Data("rate limit exceeded".utf8), Data("rate limit exceeded".utf8), Data("||ok.com^".utf8)]); let r = try await fetch(); expect(r.servedFallback && ChainProtocol.requests.count == 3, "plain 200 fallback") } catch { fail("plain 200 threw") }
        do { reset([200, 200, 304], [Data("rate limit exceeded".utf8), Data("rate limit exceeded".utf8), Data()]); _ = try await fetch(); fail("fallback 304 succeeded") } catch { expect(ChainProtocol.requests.count == 3, "fallback 304 failed") }
        do { reset([404, 404, 200]); let r = try await fetch(); expect(r.servedFallback && ChainProtocol.requests.count == 3, "404 fallback") } catch { fail("404 threw") }
        do { reset([200]); let r = try await fetch(); expect(!r.servedFallback && ChainProtocol.requests.count == 1, "primary stops") } catch { fail("primary threw") }
        do { reset([500, 500, 500]); _ = try await fetch(); fail("all 500 succeeded") } catch { expect(ChainProtocol.requests.count == 3, "all 500 tried fallback") }
        reset([429, 429, 200]); do { _ = try await fetch() } catch { fail("429 threw") }
        expect(ChainProtocol.requests[0].value(forHTTPHeaderField: "If-None-Match") == "old" && ChainProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match") == nil, "validator primary-only")

        // Non-retryable fails immediately without retry pause
        let started = Date()
        do { reset([410]); _ = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [], retryDelay: 30); fail("410 succeeded") }
        catch { expect(ChainProtocol.requests.count == 1 && Date().timeIntervalSince(started) < 5, "410 no pause") }
        do { reset([401, 200]); let r = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [fallback], retryDelay: 30); expect(r.servedFallback && ChainProtocol.requests.count == 2 && Date().timeIntervalSince(started) < 5, "401 reaches fallback immediately") }
        catch { fail("401 threw") }

        // Cancellation during retry pause stops before fallback
        reset([500, 200, 200])
        let cancelTask = Task { try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [fallback], retryDelay: 30) }
        await waitUntil { ChainProtocol.requests.count == 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        cancelTask.cancel()
        do { _ = try await cancelTask.value; fail("cancelled succeeded") }
        catch { expect(error is CancellationError && ChainProtocol.requests.count == 1, "cancelled stops chain") }

        // Hedged fallback wins while primary is held and cancels primary
        ChainProtocol.holdHosts = ["primary.example"]; ChainProtocol.held = []; ChainProtocol.stopped = 0; reset([200])
        do {
            let hedged = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [fallback], retryDelay: 0, hedgedFallback: true, hedgeDelay: 0.15)
            expect(hedged.usedFallbackMirror && hedged.sourceURL == fallback, "hedged fallback wins")
            await waitUntil { ChainProtocol.stopped == 1 }
            ChainProtocol.holdHosts = []
        } catch { fail("hedged threw \(error)") }

        // Delta updates & FilterPatchCache sharing/cancellation
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-chain-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let filter = FilterList(name: "Missing", url: primary, category: .custom, isCustom: true)
        let source = dir.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: filter))
        let baselineURL = FilterListFetchChain.diffBaselineURL(for: filter, containerURL: dir)
        func datedPatch(daysFromNow: Double) -> String {
            let comps = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: Date().addingTimeInterval(daysFromNow * 86_400))
            return "\(comps.year!).\(comps.month!).\(comps.day!).\((comps.hour ?? 0) * 60 + (comps.minute ?? 0))"
        }
        do {
            try Data("! Diff-Path: ../patches/\(datedPatch(daysFromNow: 2)).patch#a\n||a.com^\n".utf8).write(to: baselineURL)
            for empty in [false, true] {
                if empty { try Data().write(to: source) }
                reset([200], [installed])
                let restored = try await FilterListFetchChain.fetchList(
                    session: session, filter: filter, containerURL: dir, etag: "old", lastModified: "old",
                    timeout: 5, patches: FilterPatchCache())
                expect(restored.data == installed && ChainProtocol.requests.count == 1 &&
                    ChainProtocol.requests.first?.value(forHTTPHeaderField: "If-None-Match") == nil &&
                    ChainProtocol.requests.first?.value(forHTTPHeaderField: "If-Modified-Since") == nil, "recover missing or empty source")
            }
            expect(FilterUpdateResponseClassifier.contentDiffers(remoteData: Data(remoteInc.utf8), localData: Data(),
                localNormalizedDigest: incDigest), "stale digest cannot mask empty file")
            try installed.write(to: source)
            reset([])
            let kept = try await FilterListFetchChain.fetchList(session: session, filter: filter, containerURL: dir,
                etag: "old", lastModified: nil, timeout: 5, patches: FilterPatchCache())
            expect(kept.response.statusCode == 304 && ChainProtocol.requests.isEmpty, "intact source keeps delta optimization")
        } catch { fail("source recovery: \(error)") }
        reset([304, 200], [nil, installed])
        do {
            let r = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [fallback])
            expect(r.servedFallback && r.data == installed, "unconditional 304 needs a usable mirror")
        } catch { fail("unconditional 304: \(error)") }
        func baseline(_ patch: String) -> URL {
            let u = dir.appendingPathComponent(UUID().uuidString)
            try? Data("! Diff-Path: ../patches/\(patch).patch#a\n||a.com^\n".utf8).write(to: u); return u
        }
        func patchBody(_ name: String) -> (Data, String) {
            let patched = "! Diff-Path: ../patches/\(name).patch#a\n||a.com^\n||b.com^\n"
            let sha = Insecure.SHA1.hash(data: Data(patched.utf8)).map { String(format: "%02x", $0) }.joined()
            return (Data("diff name:a lines:2 checksum:\(sha.prefix(10))\na2 1\n||b.com^\n".utf8), patched)
        }
        func deltaFetch(_ list: String, _ baseURL: URL, _ cache: FilterPatchCache) async throws -> FilterListFetchResult {
            try await FilterListFetchChain.fetch(session: session, primaryURL: URL(string: "https://cdn.example/filters/\(list)")!, fallbackURLs: [], etag: "old", retryDelay: 0, diffBaselineURL: baseURL, patches: cache)
        }
        let patches = FilterPatchCache(), oldBase = baseline("1.1.1.0")
        do {
            let (patch, patched) = patchBody("1.1.1.0")
            reset([200], [patch])
            let f1 = try await deltaFetch("one.txt", oldBase, patches), f2 = try await deltaFetch("two.txt", oldBase, patches)
            expect(f1.response.statusCode == 200 && String(decoding: f1.data, as: UTF8.self) == patched && f1.response.value(forHTTPHeaderField: "ETag") == nil
                   && f2.data == f1.data && ChainProtocol.requests.map { $0.url!.absoluteString } == ["https://cdn.example/patches/1.1.1.0.patch"], "shared patch fetch")
            reset([]); let def = try await deltaFetch("one.txt", baseline(datedPatch(daysFromNow: 2)), patches)
            expect(def.response.statusCode == 304 && ChainProtocol.requests.isEmpty, "future patch deferred")
            reset([200], [Data("||fresh.com^\n".utf8)])
            let farFuture = try await deltaFetch("far.txt", baseline("2999.1.1.0"), FilterPatchCache())
            expect(farFuture.response.statusCode == 200 && ChainProtocol.requests.count == 1, "far-future patch falls back to full fetch")
            let longWindowBase = dir.appendingPathComponent(UUID().uuidString)
            try? Data("! Diff-Path: ../patches/\(datedPatch(daysFromNow: -15)).patch#a\n! Diff-Expires: 365 days\n||a.com^\n".utf8).write(to: longWindowBase)
            reset([404, 200], [Data(), Data("||fresh.com^\n".utf8)])
            let lapsed404 = try await deltaFetch("lapsed.txt", longWindowBase, FilterPatchCache())
            expect(lapsed404.response.statusCode == 200 && ChainProtocol.requests.count == 2, "404 deferral capped at 14 days")
            reset([404, 304])
            let miss = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [], etag: "old", retryDelay: 0, diffBaselineURL: baseline("1.1.2.0"), patches: FilterPatchCache())
            expect(miss.response.statusCode == 304 && ChainProtocol.requests.count == 2 && ChainProtocol.requests.last?.value(forHTTPHeaderField: "If-None-Match") == "old", "missing patch falls back to conditional GET")

            let comps = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: Date().addingTimeInterval(-3600))
            let recentPatch = "\(comps.year!).\(comps.month!).\(comps.day!).\((comps.hour ?? 0) * 60 + (comps.minute ?? 0))"
            let recentBase = dir.appendingPathComponent(UUID().uuidString)
            try? Data("! Diff-Path: ../patches/\(recentPatch).patch#a\n! Diff-Expires: 30 minutes\n||a.com^\n".utf8).write(to: recentBase)
            reset([404]); expect((try await deltaFetch("r404.txt", recentBase, FilterPatchCache())).response.statusCode == 304 && ChainProtocol.requests.count == 1, "404 inside window -> 304")
            for code in [429, 503] {
                reset([code, 200], [Data(), Data("||fresh.com^\n".utf8)])
                let res = try await deltaFetch("r\(code).txt", recentBase, FilterPatchCache())
                expect(res.response.statusCode == 200 && String(decoding: res.data, as: UTF8.self) == "||fresh.com^\n" && ChainProtocol.requests.count == 2, "\(code) falls back to full fetch")
            }

            let (cuPatch, cuText) = patchBody("1.1.9.0")
            reset([200, 200], [Data("! Diff-Path: ../patches/1.1.9.0.patch#a\n||a.com^\n".utf8), cuPatch])
            let cu = try await FilterListFetchChain.fetch(session: session, primaryURL: URL(string: "https://cdn.example/thirdparties/easylist.txt")!, fallbackURLs: [], retryDelay: 0, patches: FilterPatchCache())
            expect(cu.response.statusCode == 200 && String(decoding: cu.data, as: UTF8.self) == cuText && cu.response.value(forHTTPHeaderField: "ETag") == nil && ChainProtocol.requests.count == 2, "stale full fetch catches up")
        } catch { fail("delta threw \(error)") }

        // Reference-counted shared patch cancellation
        ChainProtocol.holdHosts = ["cdn.example"]; ChainProtocol.held = []; ChainProtocol.requests = []; ChainProtocol.stopped = 0
        let (body5, patched5) = patchBody("1.1.5.0"), sharedCache = FilterPatchCache()
        let t1 = Task { try await deltaFetch("one.txt", baseline("1.1.5.0"), sharedCache) }
        await waitUntil { !ChainProtocol.requests.isEmpty }
        let t2 = Task { try await deltaFetch("two.txt", baseline("1.1.5.0"), sharedCache) }
        try? await Task.sleep(nanoseconds: 150_000_000)
        t1.cancel(); try? await Task.sleep(nanoseconds: 100_000_000)
        expect(ChainProtocol.stopped == 0, "one cancelled waiter keeps shared patch alive")
        ChainProtocol.releaseHeld(body5)
        do { expect(String(decoding: (try await t2.value).data, as: UTF8.self) == patched5 && ChainProtocol.requests.count == 1, "remaining waiter gets patch") } catch { fail("t2 threw \(error)") }
        do { _ = try await t1.value; fail("cancelled t1 succeeded") } catch { expect(error is CancellationError, "t1 cancelled") }

        ChainProtocol.requests = []; ChainProtocol.stopped = 0
        let solitary = FilterPatchCache()
        let t3 = Task { try await deltaFetch("three.txt", baseline("1.1.6.0"), solitary) }
        let t4 = Task { try await deltaFetch("four.txt", baseline("1.1.6.0"), solitary) }
        await waitUntil { ChainProtocol.requests.count == 1 }
        try? await Task.sleep(nanoseconds: 150_000_000)
        t3.cancel(); try? await Task.sleep(nanoseconds: 100_000_000); expect(ChainProtocol.stopped == 0, "still one waiter")
        t4.cancel(); await waitUntil { ChainProtocol.stopped == 1 }
        _ = try? await t3.value; _ = try? await t4.value; ChainProtocol.holdHosts = []

        // Expires header parsing
        for (hdr, expected) in [
            ("! Expires: 4 days\n", 4 * 86_400.0), ("! Expires: 1 day (note)\n", 86_400.0), ("! Expires: 12 hours\r\n", 12 * 3_600.0),
            ("!Expires: 6h\n", 6 * 3_600.0), ("! Title: x\n! expires: 4d\n", 4 * 86_400.0),
            ("! Expires: 30 minutes\n", 3_600.0), ("! Expires: 60 days\n", 14 * 86_400.0),
            ("! Diff-Expires: 2 days\n", nil), ("! Expires: soon\n", nil), ("! Title: x\n", nil),
        ] as [(String, TimeInterval?)] {
            expectEqual(FilterListFetchChain.parseExpiresInterval(from: hdr), expected, "Expires \(hdr.debugDescription)")
        }

        // Bounded streaming & oversized hedgedFallback
        reset([200], [Data(repeating: UInt8(ascii: "a"), count: 128)])
        do { _ = try await FilterListFetchChain.loadBounded(URLRequest(url: primary), session: session, maxBytes: 64); fail("loadBounded oversized") }
        catch is FilterListTooLargeError {} catch { fail("unexpected loadBounded error \(error)") }

        let oversized = Data(repeating: UInt8(ascii: "a"), count: FilterListTooLargeError.maxBytes + 1)
        let third = URL(string: "https://third.example/list.txt")!
        reset([200, 200, 200], [oversized, oversized, Data("||ok.com^".utf8)])
        do { _ = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [fallback, third], retryDelay: 0, hedgedFallback: true, hedgeDelay: 0); fail("hedged oversized") }
        catch is FilterListTooLargeError { expect(!ChainProtocol.requests.contains { $0.url == third }, "hedged stops on oversized") }
        catch { fail("unexpected hedged error \(error)") }

        // SSRF redirect and absolute Diff-Path defenses (GHSA-x5xq-c63g-3m4g)
        let loopbackTarget = URL(string: "http://127.0.0.1:18081/internal/admin/delete")!
        reset([302], [Data()], [loopbackTarget])
        do {
            _ = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [], retryDelay: 0)
            fail("loopback redirect succeeded")
        } catch {
            expect(ChainProtocol.requests.count == 1 && !ChainProtocol.requests.contains { $0.url?.host == "127.0.0.1" }, "loopback redirect blocked without contacting 127.0.0.1")
        }

        let publicRedirect = URL(string: "https://cdn.example/list.txt")!
        reset([302, 200], [Data(), Data("||redirected.example^\n".utf8)], [publicRedirect, nil])
        do {
            let r = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [], retryDelay: 0)
            expect(r.response.statusCode == 200 && r.sourceURL == publicRedirect && ChainProtocol.requests.count == 2, "public HTTPS redirect allowed")
        } catch { fail("public HTTPS redirect threw \(error)") }

        let badDiffBody = Data("! Title: PoC\n! Diff-Path: http://127.0.0.1:18081/patch#poc\n||example.com^\n".utf8)
        reset([200], [badDiffBody])
        do {
            let r = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [], retryDelay: 0, patches: FilterPatchCache())
            expect(r.response.statusCode == 200 && ChainProtocol.requests.count == 1 && !ChainProtocol.requests.contains { $0.url?.host == "127.0.0.1" }, "loopback Diff-Path ignored without contacting 127.0.0.1")
        } catch { fail("bad Diff-Path threw \(error)") }

        let patchRedirectBody = Data("! Title: PoC\n! Diff-Path: https://cdn.example/patches/1.1.9.0.patch#a\n||a.com^\n".utf8)
        reset([200, 302], [patchRedirectBody, Data()], [nil, loopbackTarget])
        do {
            let r = try await FilterListFetchChain.fetch(session: session, primaryURL: primary, fallbackURLs: [], retryDelay: 0, patches: FilterPatchCache())
            expect(r.response.statusCode == 200 && ChainProtocol.requests.count == 2 && !ChainProtocol.requests.contains { $0.url?.host == "127.0.0.1" }, "patch redirect to loopback blocked without contacting 127.0.0.1")
        } catch { fail("patch loopback redirect threw \(error)") }

        // Direct BoundedDownloadDelegate checks: cross-origin header stripping + hop limit
        let delegate = FilterListFetchChain.BoundedDownloadDelegate(requestedURL: primary, maxBytes: 1024)
        let redirResp = HTTPURLResponse(url: primary, statusCode: 302, httpVersion: nil, headerFields: nil)!
        let rTask = session.dataTask(with: primary)
        var authed = URLRequest(url: publicRedirect)
        authed.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        authed.setValue("sid=secret", forHTTPHeaderField: "Cookie")
        delegate.urlSession(session, task: rTask, willPerformHTTPRedirection: redirResp, newRequest: authed) { req in
            expect(req?.url == publicRedirect && req?.value(forHTTPHeaderField: "Authorization") == nil && req?.value(forHTTPHeaderField: "Cookie") == nil, "cross-origin redirect strips auth/cookie")
        }
        for bad in ["http://127.0.0.1:18081/x", "https://[::1]/x", "https://169.254.169.254/latest/meta-data/", "http://primary.example/downgrade", "https://user:pass@cdn.example/x"] {
            let badURL = URL(string: bad)!
            delegate.urlSession(session, task: rTask, willPerformHTTPRedirection: redirResp, newRequest: URLRequest(url: badURL)) { req in
                expect(req == nil, "BoundedDownloadDelegate rejects \(bad)")
            }
        }
        let loopDelegate = FilterListFetchChain.BoundedDownloadDelegate(requestedURL: primary, maxBytes: 1024)
        for hop in 1...11 {
            loopDelegate.urlSession(session, task: rTask, willPerformHTTPRedirection: redirResp, newRequest: URLRequest(url: publicRedirect)) { req in
                expectEqual(req != nil, hop <= 10, "redirect hop cap \(hop)")
            }
        }
        rTask.cancel()
    }

    // MARK: - 5. FilterListValidation & Subscription Links

    private static func testValidationAndSubscriptions() {
        for ok in ["https://example.com/filter.txt", "https://example.com/subscriptions/filter"] { expect(FilterListURLSupport.validatedRemoteURL(from: ok) != nil, "valid \(ok)") }
        for bad in ["https://example.com/script.user.js", "https://testcases.agrd.dev/Userscripts/GMapiV4Tester/GMapi_v4-tester.user.js",
                    "https://example.com/script.js", "ftp://example.com/filter.txt", "https://subscribe.adblockplus.org/"] {
            expect(FilterListURLSupport.validatedRemoteURL(from: bad) == nil, "invalid \(bad)")
        }
        func checkParsed(_ input: String, urls: [String], invalid: [Int]) {
            let r = FilterListURLSupport.parseRemoteURLs(from: input)
            expect(r.urls.map(\.absoluteString) == urls && r.invalidLineNumbers == invalid, "parseRemoteURLs")
        }
        checkParsed("https://example.com/one.txt\nhttps://example.com/two.list", urls: ["https://example.com/one.txt", "https://example.com/two.list"], invalid: [])
        checkParsed("\r\n<https://example.com/filter.txt?parts=one,two;three>\r\n\r\nhttps://example.com/filter.txt?parts=one,two;three", urls: ["https://example.com/filter.txt?parts=one,two;three"], invalid: [])
        checkParsed("https://example.com/Filter.txt\nhttps://example.com/filter.txt\nnot-a-url\nhttps://example.com/script.user.js", urls: ["https://example.com/Filter.txt", "https://example.com/filter.txt"], invalid: [3, 4])
        checkParsed("abp:subscribe?location=https%3A%2F%2Fexample.com%2Fone.txt&title=One\nhttps://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Ftwo.txt&title=Two\nhttps://subscribe.adblockplus.org/",
                    urls: ["https://example.com/one.txt", "https://example.com/two.txt"], invalid: [3])

        for (from, to, expected) in [
            ("", "\n\nhttps://example.com/filter.txt\n\n\n", "https://example.com/filter.txt"),
            ("", "https://raw.githubusercontent.com/easylist/easylist/master/easylist/\neasylist_general_block.txt", "https://raw.githubusercontent.com/easylist/easylist/master/easylist/easylist_general_block.txt"),
            ("", "https://example.com/one.txt\n\nhttps://example.com/two.list", "https://example.com/one.txt\nhttps://example.com/two.list"),
            ("https://example.com/one.txt", "https://example.com/one.txt\n", "https://example.com/one.txt\n"),
            ("https://example.com/one.txt\n", "https://example.com/one.txt\nww", "https://example.com/one.txt\nww"),
            ("https://example.com/one.txt\nwww.example.com/two.txt", "https://example.com/one.txt\nhttps://www.example.com/two.txt", "https://example.com/one.txt\nhttps://www.example.com/two.txt"),
            ("https://example.com/one.txt\nwww.example.com/two.txt\nbad line", "https://example.com/one.tx\nwww.example.com/two.txt\nbad line", "https://example.com/one.tx\nwww.example.com/two.txt\nbad line"),
            ("https://example.com/one.txt\nwww.example.com/two.txt", "https://example.com/one.txt\nwww.example.com/two.txt\nhttps://example.com/three.txt", "https://example.com/one.txt\nwww.example.com/two.txt\nhttps://example.com/three.txt"),
            ("https://example.com/one.txt\n", "https://example.com/one.txt\nhttps://raw.githubusercontent.com/easylist/easylist/master/easylist/\neasylist_general_block.txt", "https://example.com/one.txt\nhttps://raw.githubusercontent.com/easylist/easylist/master/easylist/easylist_general_block.txt"),
            ("", "https://example.com/one.txt\nwww.example.com/two.txt", "https://example.com/one.txt\nwww.example.com/two.txt"),
        ] {
            expectEqual(FilterListURLSupport.normalizeURLInput(from: from, to: to), expected, "normalizeURLInput (#772)")
        }
        expectEqual(FilterListURLSupport.normalizeSingleURLInput(from: "", to: "https://example.com/one.txt\nhttps://example.com/two.list"), "https://example.com/one.txt", "single URL mode")
        expect(!FilterListURLSupport.looksLikePaste(from: "https://example.com/one.txt", to: "https://example.com/one.txt\n")
               && FilterListURLSupport.looksLikePaste(from: "", to: "https://example.com/filter.txt\n\n"), "looksLikePaste")

        for valid in [
            "! Title: Test\n||example.com^", "import.example.com\nclass.example.com\nreturn.example.com",
            "# Title: Hosts\n127.0.0.1 localhost\n0.0.0.0 ads.example.com # tracker", "[Adblock Plus]\n@@||example.com^",
            "! window.alert() console.log()\n||example.com^", "||window.example^$script,domain=document.example\ndocument.example##.paywall\nwindow.example#@#.allowed",
            "! comment\n!#include /filters/ads.txt\n||ads.example^",
            "example.com#%#(()=>{window.advertising = false;})();\nexample.com#$#.sponsor { display: none !important; }\nexample.com#$?#div:has(> .p) { remove: true; }\nexample.com#@%#//scriptlet('set-constant', 'a', 'false')",
            "! Title: YouTube\nwww.youtube.com##yt-tab-shape:has-text(/^(Shorts|ショート)$/i)",
        ] { expect(FilterListContentValidator.appearsToBeFilterList(valid), "valid filter content") }

        for bad in [
            "// ==UserScript==\n// @name T\n// ==/UserScript==\nconsole.log(1);",
            "<html><body>challenge</body></html>", "[{\"trigger\":{\"url-filter\":\"example\"},\"action\":{\"type\":\"block\"}}]",
            "console.log('js');", "! comment\nwindow.alert('js');", "const rule = '||example.com^';", "(() => { document.example = true; })();",
        ] { expect(!FilterListContentValidator.appearsToBeFilterList(bad), "invalid filter content") }

        expectEqual(FilterListContentValidator.firstInvalidRuleLine(in: "a\r\n\r\n||valid^\u{2028}bad\u{a0}rule"), 4, "Unicode whitespace and CRLF line numbers")
        expectEqual(FilterListContentValidator.firstInvalidRuleLine(in: "||ads.example^\nnot a rule\nexample.com##.ad"), 2, "prose line fails")
        expectEqual(FilterListContentValidator.firstInvalidRuleLine(in: "! c\n# h\n[Adblock Plus 2.0]\n0.0.0.0 ads.example\n127.0.0.1\ttracker.example\nexample.com##div[title=\"a b\"]\nexample.com#$#body { color: red !important; }\nexample.com##+js(set, a b)\n/ad banner/$script\n||a.com^$domain=x.com|y.com\n"), nil, "valid rule forms")

        expectEqual(FilterListContentProcessing.normalizedContent(from: "0.0.0.0 localhost\n127.0.0.1 a.example b.example"), "||a.example^\n||b.example^", "hosts to domains")
        var stripped: [String] = []
        expectEqual(FilterListContentProcessing.normalizedContent(from: "0.0.0.0 K.example\r\nfe80::1%en0 _sub.Example.com bad_tld.com_\u{2028}!#unsupported arg\n") { stripped.append($0) }, "||k.example^\n||_sub.example.com^\n", "mixed hosts")
        expectEqual(stripped, ["!#unsupported arg"], "stripped directives")
        expect(FilterListContentProcessing.normalizedContent(from: "! Title: D\nAds.example\n\nb.example") == "! Title: D\n||ads.example^\n\n||b.example^"
               && FilterListContentProcessing.normalizedContent(from: "||a.example^\n_werbung.php\nexample.com##.ad") == "||a.example^\n_werbung.php\nexample.com##.ad"
               && FilterListContentProcessing.normalizedContent(from: "||a.example^\n||b.example^\nC.example") == "||a.example^\n||b.example^\n||c.example^", "domain list normalization")
        for pasted in ["a.example\r\nb.example\n", "  ||a.example^\n##.ad  \n\n", "0.0.0.0 a.example b.example", "!#if adguard\n||a.example^\n!#endif\nc.example"] {
            let saved = FilterListContentProcessing.userListContent(from: pasted)
            expectEqual(FilterListContentProcessing.userListContent(from: saved + "\n"), saved, "userListContent idempotent")
        }
        expectEqual(FilterListMetadataParser.parse(from: "# Note: prose\n# Title: Hosts").title, "Hosts", "# Title header")

        for f in ["rules.txt", "rules.list"] { expect(FilterListContentValidator.isSupportedLocalFile(URL(fileURLWithPath: f)), "supported \(f)") }
        for f in ["rules.json", "script.js", "rules.user.js"] { expect(!FilterListContentValidator.isSupportedLocalFile(URL(fileURLWithPath: f)), "unsupported \(f)") }

        for (raw, loc, title) in [
            ("abp:subscribe?location=https%3A%2F%2Fexample.com%2Flist.txt&title=My%20Filter", "https://example.com/list.txt", "My Filter"),
            ("abp://subscribe/?location=https%3A%2F%2Fexample.com%2Flist.txt&title=My+Filter+%2B+Rules", "https://example.com/list.txt", "My Filter + Rules"),
            ("ubo:subscribe?location=https%3A%2F%2Fexample.com%2Fubo.txt&amp;title=FilterLists%20Fix", "https://example.com/ubo.txt", "FilterLists Fix"),
            ("adguard:subscribe?location=https%3A%2F%2Fexample.com%2Fag.txt&title=AdGuard%20List", "https://example.com/ag.txt", "AdGuard List"),
            ("https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Flist.txt%3Fa%3D1%26b%3D2&title=Query%20List", "https://example.com/list.txt?a=1&b=2", "Query List"),
            ("wblockapp://subscribe?url=https%3A%2F%2Fexample.com%2Fwb.txt", "https://example.com/wb.txt", nil),
        ] as [(String, String, String?)] {
            let parsed = FilterListSubscriptionLink.parse(raw)
            expect(parsed?.location.absoluteString == loc && parsed?.title == title, "subscription \(raw)")
        }
        let rtLoc = URL(string: "https://example.com/list.txt?a=1&b=2")!
        let rt = FilterListSubscriptionLink.appURL(location: rtLoc, title: "Test + List").flatMap(FilterListSubscriptionLink.parse)
        expect(rt?.location == rtLoc && rt?.title == "Test + List", "appURL round-trip")
        for badSub in [
            "abp:other?location=https%3A%2F%2Fexample.com%2Flist.txt", "adguard://activate?location=https%3A%2F%2Fexample.com%2Flist.txt",
            "wblockapp://open?location=https%3A%2F%2Fexample.com%2Flist.txt", "abp:subscribe?location=javascript%3Aalert(1)&title=XSS",
            "abp:subscribe?location=file%3A%2F%2F%2Fetc%2Fpasswd&title=File", "abp:subscribe?location=https%3A%2F%2Fexample.com%2Fevil.user.js&title=Script",
            "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fsubscribe.adblockplus.org%2F%3Flocation%3Dhttps%3A%2F%2Fexample.com%2Fa.txt",
        ] { expect(FilterListSubscriptionLink.parse(badSub) == nil, "invalid subscription \(badSub)") }
    }

    // MARK: - 6. Remote Metadata Policy

    private static func testRemoteMetadataPolicy() throws {
        let url = URL(string: "https://example.com/filter.txt")!
        expect(ImportMetadataReview.userProvided(" Remote Description ", automatic: "Remote Description") == nil, "unchanged prefill automatic")
        let clearedDesc = ImportMetadataReview.userProvided("", automatic: "Remote Description")
        expectEqual(clearedDesc, "", "cleared prefill explicit empty")
        let cleared = FilterList(name: "My List", url: url, category: .custom, isCustom: true, description: clearedDesc ?? "Remote Description", hasUserProvidedDescription: clearedDesc != nil)
        let restored = try JSONDecoder().decode(FilterList.self, from: JSONEncoder().encode(cleared))
        let refreshed = FilterListRemoteMetadataPolicy.applying(title: nil, description: "New Remote", version: nil, to: restored)
        expect(refreshed.description == "" && refreshed.hasUserProvidedDescription, "cleared description stays empty")

        let manual = FilterList(name: "My List", url: url, category: .custom, isCustom: true, description: "My Desc", hasUserProvidedName: true, hasUserProvidedDescription: true)
        let dec = try JSONDecoder().decode(FilterList.self, from: JSONEncoder().encode(manual))
        expect(dec.hasUserProvidedName && dec.hasUserProvidedDescription, "Codable flags")

        let legacy = try JSONDecoder().decode(FilterList.self, from: Data("{\"id\":\"\(UUID())\",\"name\":\"L\",\"url\":\"https://example.com/l.txt\",\"category\":\"Custom\",\"isCustom\":true,\"isSelected\":true,\"description\":\"D\"}".utf8))
        expect(!legacy.hasUserProvidedDescription, "legacy defaults false")
    }

    // MARK: - 7. Remote Metadata Loader

    private static func testRemoteMetadataLoader() async {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [MetadataProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let s = RemoteFilterListMetadataLoader.userscriptMetadata(from: "// ==UserScript==\n// @name Example Script\n// @description Example description\n// ==/UserScript==\n// @name Spoof")
        expect(s.title == "Example Script" && s.description == "Example description", "userscript header")
        let st = RemoteFilterListMetadataLoader.userscriptMetadata(from: "/* ==UserStyle==\n * @name Example Style\n * @description Style description\n ==/UserStyle== */")
        expect(st.title == "Example Style" && RemoteFilterListMetadataLoader.userscriptMetadata(from: "// @name Outside").title == nil, "userstyle & outside")
        let padded = RemoteFilterListMetadataLoader.userscriptMetadata(from: "// ==UserScript==\n// @name\t   Padded  Script\t\n// @description    A  description\t\n// ==/UserScript==")
        expect(padded.title == "Padded  Script" && padded.description == "A  description", "padding whitespace")

        MetadataProtocol.reset(mode: .partial)
        let m1 = try! await RemoteFilterListMetadataLoader.fetch(from: URL(string: "https://example.com/filter.txt")!, session: session, maxBytes: 128, maxLines: 5)
        expect(m1.title == "Remote Test List" && m1.description == "Metadata from the first lines" && MetadataProtocol.requestedRange == "bytes=0-127", "partial range fetch")

        MetadataProtocol.reset(mode: .ignoredRange)
        let m2 = try! await RemoteFilterListMetadataLoader.fetch(from: URL(string: "https://example.com/ignores-range.txt")!, session: session, maxBytes: 96, maxLines: 3)
        expect(m2.title == "Remote Test List" && m2.description == "Metadata from the first lines", "ignored range metadata")
        await waitUntil("ignored range cancelled") { MetadataProtocol.stoppedLoading }
        expect(MetadataProtocol.bytesSent < MetadataProtocol.bigBody.utf8.count, "stopped early")

        MetadataProtocol.reset(mode: .notFound)
        let m3 = try! await RemoteFilterListMetadataLoader.fetch(from: URL(string: "https://example.com/404.txt")!, session: session, maxBytes: 128, maxLines: 5)
        expect(m3.title == nil && m3.description == nil, "404 returns nil metadata")

        MetadataProtocol.reset(mode: .neverFinishes)
        let task = Task { try await RemoteFilterListMetadataLoader.fetch(from: URL(string: "https://example.com/hangs.txt")!, session: session, maxBytes: 128, maxLines: 5) }
        await waitUntil("hangs started") { MetadataProtocol.requestedRange != nil }
        task.cancel()
        do { _ = try await task.value; fail("cancelled should throw") }
        catch {
            expect(error is CancellationError || (error as? URLError)?.code == .cancelled, "cancellation error")
            await waitUntil("cancel stops loading") { MetadataProtocol.stoppedLoading }
        }
    }

    // MARK: - 8. FilterListURLMirror

    private static func testURLMirrors() {
        let safari = URL(string: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/2_optimized.txt")!
        let safariMirrors = FilterListURLMirror.fallbackURLs(for: safari).map(\.absoluteString)
        expect(safariMirrors.contains("https://filters.adtidy.org/extension/safari/filters/2_optimized.txt")
               && safariMirrors.contains("https://cdn.jsdelivr.net/gh/AdguardTeam/FiltersRegistry@master/platforms/extension/safari/filters/2_optimized.txt")
               && !safariMirrors.contains { $0.contains("ios/filters") }, "safari mirrors")

        let mobile = URL(string: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/ios/filters/11_optimized.txt")!
        expectEqual(FilterListURLMirror.fallbackURLs(for: mobile).map(\.absoluteString), [
            "https://filters.adtidy.org/ios/filters/11_optimized.txt",
            "https://cdn.jsdelivr.net/gh/AdguardTeam/FiltersRegistry@master/platforms/ios/filters/11_optimized.txt",
        ], "ios mirrors")

        for id in [17, 251] {
            let primary = URL(string: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/mac_v3/filters/\(id)_optimized.txt")!
            let cdn = URL(string: "https://filters.adtidy.org/mac_v3/filters/\(id)_optimized.txt")!
            let js = URL(string: "https://cdn.jsdelivr.net/gh/AdguardTeam/FiltersRegistry@master/platforms/mac_v3/filters/\(id)_optimized.txt")!
            expect(FilterListURLMirror.fallbackURLs(for: primary) == [cdn, js] && FilterListURLMirror.fallbackURLs(for: cdn) == [primary, js]
                   && FilterListURLMirror.allowsFallback(primary: primary, fallback: cdn)
                   && !FilterListURLMirror.allowsFallback(primary: primary, fallback: URL(string: "https://filters.adtidy.org/extension/safari/filters/\(id)_optimized.txt")!), "mac_v3 mirrors")
        }

        let nordic = URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/NorwegianExperimentalList%20alternate%20versions/NorwegianExperimentalList.txt")!
        expect(FilterListURLMirror.fallbackURLs(for: nordic).contains { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath.contains("NorwegianExperimentalList%20alternate%20versions") == true }, "Nordic encoding")
        expect(FilterListURLMirror.fallbackURLs(for: URL(string: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/filters/filter_17_TrackParam/filter.txt")!).allSatisfy { $0.host == "cdn.jsdelivr.net" }, "filter 17")
        expect(FilterListURLMirror.fallbackURLs(for: URL(string: "https://cdn.jsdelivr.net/gh/a/b@main/x.txt")!).isEmpty, "no dup jsdelivr")

        for fn in ["2.txt", "2_optimized.txt"] {
            let cdn = URL(string: "https://filters.adtidy.org/extension/safari/filters/\(fn)")!
            let reg = URL(string: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/\(fn)")!
            let js = URL(string: "https://cdn.jsdelivr.net/gh/AdguardTeam/FiltersRegistry@master/platforms/extension/safari/filters/\(fn)")!
            expectEqual(FilterListURLMirror.fallbackURLs(for: cdn), [reg, js], "CDN primary \(fn)")
        }
        let mobileCDN = URL(string: "https://filters.adtidy.org/ios/filters/11_optimized.txt")!
        expect(FilterListURLMirror.fallbackURLs(for: mobileCDN).first == mobile
               && FilterListURLMirror.allowsFallback(primary: mobile, fallback: mobileCDN)
               && !FilterListURLMirror.allowsFallback(primary: safari, fallback: mobileCDN)
               && !FilterListURLMirror.allowsFallback(primary: safari, fallback: URL(string: "https://cdn.jsdelivr.net/gh/AdguardTeam/FiltersRegistry@master/platforms/extension/safari/filters/3_optimized.txt")!)
               && FilterListURLMirror.fallbackURLs(for: URL(string: "https://filters.adtidy.org/unknown.txt")!).isEmpty, "platform & list identity")

        expectEqual(FilterListURLMirror.fallbackURLs(for: URL(string: "https://filters.adtidy.org/extension/ublock/filters/6.txt")!).map(\.absoluteString), [
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/ublock/filters/6.txt",
            "https://cdn.jsdelivr.net/gh/AdguardTeam/FiltersRegistry@master/platforms/extension/ublock/filters/6.txt",
        ], "AdGuard uBO mirrors")
        let chrom = URL(string: "https://filters.adtidy.org/extension/chromium/filters/18.txt")!
        expect(FilterListURLMirror.fallbackURLs(for: chrom).map(\.absoluteString) == [
            "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/chromium/filters/18.txt",
            "https://cdn.jsdelivr.net/gh/AdguardTeam/FiltersRegistry@master/platforms/extension/chromium/filters/18.txt",
        ] && FilterListURLMirror.adGuardFilterID(for: chrom) == 18, "AdGuard Chromium mirrors")

        expectEqual(FilterListURLMirror.fallbackURLs(for: URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist.txt")!).map(\.absoluteString), [
            "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/thirdparties/easylist/easylist.txt",
            "https://ublockorigin.github.io/uAssets/thirdparties/easylist.txt",
            "https://raw.githubusercontent.com/uBlockOrigin/uAssetsCDN/main/thirdparties/easylist.txt",
            "https://ublockorigin.pages.dev/thirdparties/easylist.txt",
            "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssets@master/thirdparties/easylist/easylist.txt",
            "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easylist.txt",
        ], "uAssets mirrors (#1087)")
        expectEqual(Array(FilterListURLMirror.fallbackURLs(for: URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt")!).prefix(2).map(\.absoluteString)), [
            "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt",
            "https://ublockorigin.github.io/uAssets/filters/filters.txt",
        ], "uAssets .min -> .txt")
        expectEqual(FilterListURLMirror.fallbackURLs(for: URL(string: "https://ubo-et.lepik.io/list.txt")!).map(\.absoluteString), [
            "https://raw.githubusercontent.com/sander85/uBO-et/main/list.txt",
            "https://cdn.jsdelivr.net/gh/sander85/uBO-et@main/list.txt",
        ], "Estonian mirrors")
        expectEqual(FilterListURLMirror.fallbackURLs(for: URL(string: "https://cdn.jsdelivr.net/gh/dimisa-RUAdList/RUAdListCDN@main/lists/ruadlist.ubo.min.txt")!).first?.absoluteString,
                    "https://raw.githubusercontent.com/easylist/ruadlist/master/RuAdList-uBO.txt", "RU AdList source first")
        expectEqual(FilterListURLMirror.fallbackURLs(for: URL(string: "https://filters.adtidy.org/mac_v3/filters/Mixed_Case.txt")!).first?.absoluteString,
                    "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/mac_v3/filters/Mixed_Case.txt", "preserves case")
        expect(FilterListURLMirror.fallbackURLs(for: URL(string: "https://ublockorigin.github.io/uAssetsCDN/thirdparties/Some%20List.txt")!).map(\.absoluteString).contains("https://ublockorigin.github.io/uAssets/thirdparties/Some%20List.txt"), "preserves encoding")
    }

    // MARK: - 9. User List Conditionals

    private static func testUserListConditionals() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-cond-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("rules.txt")
        try "example.com##.always\n!#if ext_ublock\nexample.com##.wblock\n!#else\nexample.com#%#//scriptlet('trusted-set-attr', 'path', 'd', 'M0 0')\n!#endif".write(to: file, atomically: true, encoding: .utf8)

        let pasted = FilterList(id: UUID(), name: "Mine", url: URL(string: "wblock://userlist/\(UUID())")!, category: .custom, isCustom: true)
        let resolved = pasted.engineInputURL(at: file)
        expect(try resolved != file && String(contentsOf: resolved, encoding: .utf8).components(separatedBy: "\n") == ["example.com##.always", "example.com##.wblock"], "pasted !#if resolved")
        expect((try String(contentsOf: file, encoding: .utf8)).contains("!#else"), "typed rules unchanged")
        let downloaded = FilterList(id: UUID(), name: "List", url: URL(string: "https://example.com/list.txt")!, category: .custom, isCustom: true)
        let plain = dir.appendingPathComponent("plain.txt"); try "example.com##.ad".write(to: plain, atomically: true, encoding: .utf8)
        expect(downloaded.engineInputURL(at: file) == file && pasted.engineInputURL(at: plain) == plain, "bypass when not needed")
    }

    // MARK: - 10. IncludeResolver & FilterPreprocessor

    private static func testIncludeResolver() async {
        let base = URL(string: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/")!
        let target = "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/uBO%20list%20extensions/LegitimateURLShortener%20%E2%80%94%20AdGuardOnlyEntries.txt"
        for path in [
            "uBO%20list%20extensions/LegitimateURLShortener%20—%20AdGuardOnlyEntries.txt",
            "uBO list extensions/LegitimateURLShortener — AdGuardOnlyEntries.txt",
            "uBO%20list%20extensions/LegitimateURLShortener%20%E2%80%94%20AdGuardOnlyEntries.txt",
        ] {
            let resolved = IncludeResolver.resolveSublistURL(path: path, relativeTo: base)
            expectEqual(resolved?.absoluteString, target, "encoding \(path)")
            expect(resolved?.absoluteString.contains("%2520") == false, "no double-encoding")
        }
        expectEqual(IncludeResolver.resolveSublistURL(path: "subdir/file.txt", relativeTo: base)?.absoluteString, base.absoluteString + "subdir/file.txt", "plain relative")
        expectEqual(IncludeResolver.resolveSublistURL(path: "https://raw.githubusercontent.com/DandelionSprout/adfilt/master/other.txt", relativeTo: base)?.absoluteString, base.absoluteString + "other.txt", "absolute")
        for p in ["sub%23part.txt", "sub%3Fpart.txt", "sub%2Fpart.txt", "sub%2520part.txt"] {
            expectEqual(IncludeResolver.resolveSublistURL(path: p, relativeTo: base)?.absoluteString, base.absoluteString + p, "encoded delimiter \(p)")
        }
        expect(IncludeResolver.resolveSublistURL(path: "   ", relativeTo: base) == nil && IncludeResolver.resolveSublistURL(path: "", relativeTo: base) == nil, "empty rejected")

        for (line, expected) in [
            ("!#include subdir/file.txt", "subdir/file.txt"), ("!#include  ../other.txt ", "../other.txt"),
            ("%include advblock/popup.txt%", "advblock/popup.txt"), ("%include https://example.com/a/b.txt%", "https://example.com/a/b.txt"),
            ("%include easylist:easylist/easylist_general_block.txt%", nil), ("%include advblock/popup.txt", nil),
            ("! %include comment%", nil), ("||example.com^", nil),
        ] as [(String, String?)] {
            expectEqual(IncludeResolver.includePath(from: line), expected, "includePath \(line)")
        }

        let raw = URL(string: "https://raw.githubusercontent.com/easylist/ruadlist/master/advblock/popup.txt")!
        let jsd = URL(string: "https://cdn.jsdelivr.net/gh/easylist/ruadlist@master/advblock.txt")!
        let https = URL(string: "https://example.com/list.txt")!, https443 = URL(string: "https://example.com:443/sub.txt")!
        let http = URL(string: "http://example.com/list.txt")!, http80 = URL(string: "http://example.com:80/sub.txt")!
        for (a, b, same) in [
            (raw, jsd, true), (jsd, raw, true), (URL(string: "https://example.com/p.txt")!, raw, false),
            (URL(string: "http://cdn.jsdelivr.net/gh/a/b@c/d.txt")!, raw, false),
            (URL(string: "https://cdn.jsdelivr.net/npm/unrelated/file.txt")!, raw, false),
            (URL(string: "https://cdn.jsdelivr.net/gh/attacker/ruadlist@master/file.txt")!, raw, false),
            (URL(string: "https://cdn.jsdelivr.net/gh/easylist/other@master/file.txt")!, raw, false),
            (URL(string: "https://cdn.jsdelivr.net/gh/easylist/ruadlist@dev/file.txt")!, raw, false),
            (URL(string: "https://cdn.jsdelivr.net:444/gh/easylist/ruadlist@master/file.txt")!, raw, false),
            (https443, https, true), (https, https443, true), (http80, http, true), (http, http80, true),
            (URL(string: "https://example.com:444/sub.txt")!, https, false), (URL(string: "http://example.com:81/sub.txt")!, http, false),
        ] { expectEqual(IncludeResolver.isSameOrigin(a, as: b), same, "sameOrigin \(a) vs \(b)") }

        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [IncludeFailureProtocol.self]
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        let fetched = FetchedIncludes()
        let prep = FilterPreprocessor(urlSession: session, onFetchError: { url, _ in await fetched.record(url) })
        let listURL = URL(string: "https://example.com/filters/Foo.txt")!
        for text in ["", "# hosts\r\n0.0.0.0 one.example two.example\r\n127.0.0.1 localhost",
                     "one.example\u{2028}two.example", "!#unsupported x\n##.ad\n# comment\n[header]\n||host^",
                     "||one^\r||two^\u{85}||three^\u{2029}", "||one^\n||two^\n"] {
            let (body, count) = FilterListContentProcessing.normalize(from: text, onStrip: nil)
            expectEqual(count, FilterList.countRules(in: body), "normalized count \(text.debugDescription)")
        }
        let nested = Array(repeating: "!#if true", count: 4096) + ["keep"] + Array(repeating: "!#endif", count: 4096)
        expectEqual(ConditionalEvaluator.evaluate(lines: nested), ["keep"], "deep conditionals")
        let plain = "! Title: Test\n!#safari_cb_affinity(general)\n||a.example^\n!#if_not_directive\n"
        for (src, exp) in [
            ("a\n\n!#if true\nb\n!#if false\nx\n!#else\nc\n!#endif\n!#endif\n\nd\n", "a\n\nb\nc\n\nd\n"),
            ("!#if false\n!#include skipped.txt\n!#endif\nkept", "kept"),
            ("!#if true\n\n!#endif", ""),
            ("a\n!#if false\nb\n!#else\nc", "a\nb\nc"),
            ("例子.example\n!#if false\nskip\n!#endif\n💡", "例子.example\n💡"),
            ("\u{2002}!#if true\r\na\r\n!#endif", "\na\n"),
            (plain, plain), ("||a.example^\r\n||b.example^", "||a.example^\n\n||b.example^"),
            ("||a.example^\n!#if\u{00a0}", "||a.example^"), ("\u{00a0}!#if false\n||drop.example^\n!#endif\n||keep.example^", "||keep.example^"),
        ] {
            let out = await prep.preprocess(content: src, listURL: listURL)
            expect(out.utf8.elementsEqual(exp.utf8), "preprocess \(src.debugDescription)")
        }
        _ = await prep.preprocess(content: "!#include foo.txt\n!#include Foo.txt", listURL: listURL)
        expectEqual(await fetched.urls, ["https://example.com/filters/foo.txt"], "case-sensitive fetch & skip self")

        for (urlString, expected) in [
            ("https://ublockorigin.github.io/uAssetsCDN/filters/filters.min.txt", true), ("https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/privacy.txt", true),
            ("https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/filters/annoyances.min.txt", true), ("https://raw.githubusercontent.com/AdguardTeam/AdguardFilters/master/BaseFilter/sections/adservers.txt", true),
            ("https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist.txt", false), ("https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/thirdparties/easylist/easylist.txt", false),
            ("https://raw.githubusercontent.com/uBlockOrigin/uAssets/0123456789abcdef/filters/filters.txt", false), ("https://raw.githubusercontent.com/uBlockOrigin/uAssets/refs/pull/1/head/filters/filters.txt", false),
            ("https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssets@0123456789abcdef/filters/filters.txt", false),
        ] { expectEqual(FilterList(name: "T", url: URL(string: urlString)!, category: .custom).isTrustedSource, expected, "isTrustedSource \(urlString)") }

        let parsedMeta = FilterListMetadataParser.parse(from: "! Title: " + String(repeating: "A", count: 4000) + "\n! Version: " + String(repeating: "1", count: 2000) + "\n")
        expect((parsedMeta.title?.unicodeScalars.count ?? 0) <= FilterListMetadataParser.maxLineScalars && (parsedMeta.version?.unicodeScalars.count ?? 0) <= FilterListMetadataParser.maxLineScalars, "metadata line length capped")
        expectEqual(FilterListContentProcessing.normalizedContent(from: "0.0.0.0 a.example\tb.example # c.example"), "||a.example^\n||b.example^", "streaming hosts")
        expect(IncludeResolver.allowsRedirect(to: https, from: http) && !IncludeResolver.allowsRedirect(to: http, from: https) && !IncludeResolver.allowsRedirect(to: URL(string: "https://evil.example/a.txt")!, from: https), "include redirect policy")
        let deepExpr = String(repeating: "(", count: 200) + "true" + String(repeating: ")", count: 200)
        expectEqual(ConditionalEvaluator.evaluate(lines: ["!#if \(deepExpr)", "drop", "!#endif", "keep"]), ["keep"], "deep !#if expression fails closed")
    }
}
