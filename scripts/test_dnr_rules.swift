import Foundation
#if canImport(WebKit)
import WebKit
#endif
@testable import wBlockCoreService

// Consolidated DNR rule suite: $removeparam generation/cleaning/paging/cache,
// blocked-count DNR rules, DNR generation state & flock/suspension behavior,
// and $redirect / $uritransform / RegexRedirectPreference + WebKit regex verification.

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

private func expect(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected { fail("\(message)\nactual: \(actual)\nexpected: \(expected)") }
}

@main
struct DNRRulesSuite {
    typealias G = RemoveParamDNRRuleGenerator
    typealias Rule = RemoveParamDNRRuleGenerator.DeclarativeRule

    static func main() throws {
        try testRemoveParamAndPayloadCache()
        try testBlockedCountRules()
        try testGenerationStateAndLocking()
        try testRedirectAndURITransformRules()
        print("PASS: DNR rules suite (4 sections)")
    }

    // MARK: - 1. $removeparam Generation, Page Cleaning, Capacity & Payload Paging

    private static func testRemoveParamAndPayloadCache() throws {
        func clean(_ rules: String, _ url: String, _ expected: String) {
            expectEqual(G.cleanPageURL(url, rules: G.generatePageRules(from: rules)), expected, "\(rules) on \(url)")
        }
        let url = "https://example.com/?utm_source=x&utm_medium=y&fbclid=z&keep=1"
        let trackers = "$doc,removeparam=/^\\??utm_.*$/i,domain=~transfernow.*\n$removeparam=fbclid"
        clean(trackers, url, "https://example.com/?keep=1")
        for host in ["transfernow.net", "www.transfernow.net", "transfernow.co.uk"] {
            clean(trackers, "https://\(host)/?utm_source=x&fbclid=z&keep=1", "https://\(host)/?utm_source=x&keep=1")
        }
        for (rules, input, expected) in [
            (trackers, "https://transfernow.evil.com/?utm_unknown=x", "https://transfernow.evil.com/"),
            ("$removeparam=/^utm_/i", "https://example.com/?UTM_NEW=x&keep=%2f+%20#hash", "https://example.com/?keep=%2f+%20#hash"),
            ("$removeparam=/^amp=true$/", "https://example.com/?amp=true&amp=false&keep=1", "https://example.com/?amp=false&keep=1"),
            ("$removeparam=/^x=a,b$/", "https://example.com/?x=a%2Cb&x=c", "https://example.com/?x=c"),
            ("$removeparam=/^x=a\\,b$/", "https://example.com/?x=a%2Cb", "https://example.com/"),
            ("$removeparam=/^x=a{2,3}$/", "https://example.com/?x=aaa&x=a", "https://example.com/?x=a"),
            ("$removeparam=~keep", "https://example.com/?novel=x&keep=%2B&bare#x", "https://example.com/?keep=%2B#x"),
            ("$removeparam=~/^(keep|id)=/", "https://example.com/?novel=x&keep=1&id=2", "https://example.com/?keep=1&id=2"),
            ("$removeparam=/^(?!keep=)/", "https://example.com/?novel=x&keep=1", "https://example.com/?keep=1"),
            ("||example.com^$removeparam", url, "https://example.com/"),
            ("$removeparam=|", url, "https://example.com/"),
            ("$removeparam=x", "https://example.com/?x&x=2&X=3&%78=4", "https://example.com/?X=3&%78=4"),
            ("$removeparam=%78", "https://example.com/?x&%78=4", "https://example.com/?x"),
            ("$removeparam=x", "https://example.com/#?x=2", "https://example.com/#?x=2"),
            ("fragment$removeparam=x", "https://example.com/?x=1#fragment", "https://example.com/?x=1#fragment"),
            ("$removeparam=x\n@@$removeparam=|", "https://example.com/?x=1", "https://example.com/"),
            ("$removeparam=x\n@@/subscribe?$doc,removeparam=x\n$removeparam=y", "https://example.com/subscribe?x=1&y=2", "https://example.com/subscribe?x=1"),
            ("$removeparam=x\n@@||example.com^$removeparam=x\n$removeparam=y", "https://example.com/?x=1&y=2", "https://example.com/?x=1"),
            ("$removeparam=x\n@@||example.com^$removeparam", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("$removeparam=x,important\n@@||example.com^$removeparam", "https://example.com/?x=1", "https://example.com/"),
            ("$removeparam=/^x=/\n@@$removeparam=x", "https://example.com/?x=1", "https://example.com/"),
            ("$removeparam=/^x=/\n@@$removeparam=/^x=/", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("$doc,removeparam=x\n$removeparam=x,badfilter,doc", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("$removeparam=x\n@@$removeparam=x\n@@$removeparam=x,badfilter", "https://example.com/?x=1", "https://example.com/"),
            ("$removeparam=x,domain=example.*|~www.example.com", "https://example.co.uk/?x=1", "https://example.co.uk/"),
            ("$removeparam=x,domain=example.*|~www.example.com", "https://www.example.com/?x=1", "https://www.example.com/?x=1"),
            ("$removeparam=x,to=example.*", "https://example.com/?x=1", "https://example.com/"),
            ("$removeparam=x,denyallow=example.com", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("$removeparam=x,from=example.com,1p", "https://example.com/?x=1", "https://example.com/"),
            ("$removeparam=x,3p", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("$removeparam=x,xhr", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("$removeparam=x,~doc", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("$removeparam=x,~xhr", "https://example.com/?x=1", "https://example.com/"),
            ("/example\\.com/.*\\?/$removeparam=x", "https://example.com/?x=1", "https://example.com/"),
            ("/example\\.org/.*\\?/$removeparam=x", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("|https://example.com/?x=1|$removeparam=x", "https://example.com/?x=12", "https://example.com/?x=12"),
            ("$removeparam=x,unknown", "https://example.com/?x=1", "https://example.com/?x=1"),
            ("/^http.*[^?]\\?$/$doc,removeparam=/^=$/", "https://example.com/?", "https://example.com/"),
            ("$removeparam=x\n@@/search-redirection$doc,removeparam,domain=audible.*", "https://example.com/search-redirection?x=1", "https://example.com/search-redirection"),
            ("$removeparam=x\n@@/search-redirection$doc,removeparam,domain=audible.*", "https://audible.co.uk/search-redirection?x=1", "https://audible.co.uk/search-redirection?x=1"),
        ] { clean(rules, input, expected) }

        expectEqual(G.generateRules(from: "@@/subscribe?$doc,removeparam=x").rules.first?.condition.urlFilter, "/subscribe?", "DNR exception urlFilter")
        expectEqual(G.generateRules(from: "||snappfood.ir^$xhr,1p,method=get,removeparam=deviceType").rules.first?.condition.requestMethods, ["get"], "method condition")
        expect(!G.generateRules(from: "||hktvmall.com/yuicombo?$script,removeparam=/_ui/shared/common/js/analytics/with-intersection-track.js").rules.isEmpty, "slash-prefixed literal")
        let entityEx = G.generateRules(from: "$removeparam=x\n@@/search-redirection$doc,removeparam,domain=audible.*")
        expect(entityEx.rules.count == 2 && entityEx.rules[0].action.type == "redirect" && entityEx.rules[1].condition.urlFilter == "/search-redirection", "entity exception")

        let dnr = G.generateRules(from: "$removeparam=x\n||example.org^$removeparam\n||api.example^$xhr,3p,removeparam=y\n$removeparam=z,~doc")
        expect(dnr.summary.skippedRules == 0 && dnr.rules.count == 4 && dnr.rules[1].action.redirect?.transform?.query == ""
               && dnr.rules[2].condition.domainType == "thirdParty" && dnr.rules[2].condition.resourceTypes == ["xmlhttprequest"]
               && dnr.rules[3].condition.resourceTypes?.contains("main_frame") == false, "DNR types/scopes")
        expect(G.generateRules(from: "$removeparam=x\n$removeparam=x,badfilter").rules.isEmpty, "badfilter")
        let regexPair = "@@$removeparam=/^utm_/\r\n$removeparam=/^utm_/"
        let paired = G.generateRules(from: regexPair)
        expect(paired.rules.first?.action.type == "allow" && paired.rules.count > 1, "exception before regex transform")
        let disabled = G.generateRules(from: regexPair + "\n$badfilter,removeparam=/^utm_/")
        expect(disabled.rules.isEmpty && disabled.summary.skippedRules == 0, "disabled regex leaves no orphan allow")
        let rx = G.generateRules(from: "$doc,removeparam=/^utm_.*$/i")
        expect(rx.rules.count == 19 && rx.rules.allSatisfy { $0.condition.urlFilter?.hasPrefix("^utm_") == true }, "utm regex expansion")
        expect(G.generateRules(from: "$removeparam=/^amp=true$/").rules.isEmpty && G.generateRules(from: "$removeparam=x,domain=~transfernow.*").rules.isEmpty, "page-only rules omitted from DNR")
        let pat = G.generateRules(from: "/example\\.com/$removeparam=x").rules.first
        expect(pat?.condition.regexFilter == "example\\.com" && pat?.condition.urlFilter == nil, "URL regex preserved")
        let scoped = G.generateRules(from: "$removeparam=x,domain=page.example|~except.example,to=target.example|~except-target.example").rules.first
        expect(scoped?.condition.domains == ["page.example"] && scoped?.condition.excludedRequestDomains == ["except-target.example"], "dual domain scope")

        // Budget pressure & priority ordering
        let cap = G.maxGeneratedRules
        let bulk = (0..<cap + 1).map { "||site\($0).example^$removeparam=p\($0)" }.joined(separator: "\n")
        let trunc = G.generateRules(
            from: bulk + "\n@@||site0.example^$removeparam=p0",
            redirectSources: ["/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform\n"],
            disabledSites: ["disabled.example"]
        )
        expect(trunc.rules.count == cap && trunc.summary.truncatedRules > 0
               && trunc.rules.contains { $0.action.type == "allow" && $0.priority == 10_000 }
               && trunc.rules.contains { $0.action.type == "allow" && $0.priority == 12_000 }
               && trunc.rules.contains { $0.action.redirect?.regexSubstitution == "https://kittygr.am/\\1" }
               && trunc.rules.map(\.id) == Array(G.ruleIDBase..<G.ruleIDBase + cap), "bounded DNR generation")
        _ = try JSONEncoder().encode(trunc.rules)

        // Payload paging, knownVersion caching, corrupt JSON, and concurrent rewrite detection
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-rp-dnr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let generated = G.generateRules(from: "$removeparam=utm_source\n||example.com^$removeparam=fbclid").rules
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        try FilterArtifactStorage.write(enc.encode(generated), to: root.appendingPathComponent(G.rulesFilename))

        let p0 = G.loadRulesPayload(containerURL: root, offset: 0, limit: 250, knownVersion: nil)
        let ver = p0["version"] as? String ?? ""
        expect((p0["ok"] as? Bool) == true && !ver.isEmpty && (p0["rules"] as? [[String: Any]])?.count == generated.count && p0["unchanged"] == nil, "initial load")
        let unch = G.loadRulesPayload(containerURL: root, offset: 0, limit: 250, knownVersion: ver)
        expect((unch["unchanged"] as? Bool) == true && (unch["rules"] as? [[String: Any]])?.isEmpty == true && (unch["count"] as? Int) == generated.count, "knownVersion unchanged")
        let stale = G.loadRulesPayload(containerURL: root, offset: 0, limit: 250, knownVersion: "stale")
        expect((stale["rules"] as? [[String: Any]])?.count == generated.count && stale["unchanged"] == nil, "stale returns full")
        let off = G.loadRulesPayload(containerURL: root, offset: 1, limit: 250, knownVersion: ver)
        expect((off["rules"] as? [[String: Any]])?.count == generated.count - 1 && off["unchanged"] == nil && !G.hasCachedParsedRules, "offset>0 slices & releases RAM")

        let coldDir = root.appendingPathComponent("cold", isDirectory: true)
        try FileManager.default.createDirectory(at: coldDir, withIntermediateDirectories: true)
        try FilterArtifactStorage.write(enc.encode(generated), to: coldDir.appendingPathComponent(G.rulesFilename))
        let coldHit = G.loadRulesPayload(containerURL: coldDir, offset: 0, limit: 250, knownVersion: ver)
        expect((coldHit["unchanged"] as? Bool) == true && !G.hasCachedParsedRules && G.savedRulesCount(containerURL: coldDir) == generated.count && !G.hasCachedParsedRules, "cold hit skips parse")
        let pg0 = G.loadRulesPayload(containerURL: coldDir, offset: 0, limit: 1, knownVersion: nil)
        expect((pg0["rules"] as? [[String: Any]])?.count == 1 && G.hasCachedParsedRules, "non-final retains cache")
        let pg1 = G.loadRulesPayload(containerURL: coldDir, offset: 1, limit: generated.count, knownVersion: nil)
        expect((pg1["rules"] as? [[String: Any]])?.count == generated.count - 1 && !G.hasCachedParsedRules, "final page clears cache")

        let corruptDir = root.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let badData = Data("{not-json".utf8)
        try FilterArtifactStorage.write(badData, to: corruptDir.appendingPathComponent(G.rulesFilename))
        let badPayload = G.loadRulesPayload(containerURL: corruptDir, offset: 0, limit: 250, knownVersion: DigestSupport.sha256Hex(badData))
        expect((badPayload["ok"] as? Bool) == false && !G.hasCachedParsedRules, "corrupt JSON fails")

        let emptyVer = G.emptyRulesPayload(offset: 0, limit: 250)["version"] as? String ?? ""
        expect((G.emptyRulesPayload(offset: 0, limit: 250, knownVersion: emptyVer)["unchanged"] as? Bool) == true, "empty knownVersion")

        let raceFile = root.appendingPathComponent("race.json")
        let rData1 = try enc.encode(G.generateRules(from: "$removeparam=utm_source").rules)
        let rV2 = G.generateRules(from: "$removeparam=utm_source\n||example.com^$removeparam=fbclid").rules
        let rData2 = try enc.encode(rV2)
        try FilterArtifactStorage.write(rData1, to: raceFile)
        let cache = G.SavedRuleFileCache()
        expect(cache.loadHeader(at: raceFile) != nil, "initial header")
        let cachedHdr = cache.loadHeader(at: raceFile)!
        expect(cachedHdr.rawData == nil, "cached header omits rawData")
        try FilterArtifactStorage.write(rData2, to: raceFile)
        let reparsed = cache.parsedRules(at: raceFile, header: cachedHdr.header, rawData: nil)
        expect(reparsed?.header.version == DigestSupport.sha256Hex(rData2) && reparsed?.rules.count == rV2.count, "detects concurrent rewrite")
    }

    // MARK: - 2. Blocked-Count DNR Rules

    private static func testBlockedCountRules() throws {
        let list = """
        ||tracker.example^
        ||third.example^$third-party
        ||scripted.example^$script
        ||plugin.example^$object
        ||sited.example^$domain=a.example
        ||path.example/pixel.gif
        ||parent.example^
        ||sub.parent.example^
        ||global-ex.example^
        @@||global-ex.example/allowed.js
        ||scoped-ex.example^
        @@||scoped-ex.example/x.js$domain=shop.example|store.example
        ||bad.example^
        ||bad.example^$badfilter
        ||cosmetic-ex.example^
        @@||cosmetic-ex.example^$elemhide
        @@||pagewide.example^$document
        @@*$script,third-party,domain=filemoon.*|good.example
        @@|http$script,domain=mylink.*
        ||popup-ex.example^
        @@||popup-ex.example^$popup
        ||transform-ex.example^
        @@||transform-ex.example^$doc,uritransform
        @@/^https:\\/\\/transform-ex\\.example\\/specific/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        @@/js/ads.js|$script,domain=~x.example
        """
        let rules = G.generateBlockedCountRules(from: G.extractBlockedCountLines(from: list), disabledSites: ["Disabled.example"])
        let blocks = rules.filter { $0.action.type == "block" }, allows = rules.filter { $0.action.type == "allow" }
        let hosts = Set(blocks.flatMap { $0.condition.requestDomains ?? [] })
        let filters = Set(blocks.compactMap(\.condition.urlFilter))
        func hasAllow(_ f: String?, on d: [String]?) -> Bool { allows.contains { $0.condition.urlFilter == f && $0.condition.domains == d } }

        expect(hosts.isSuperset(of: ["tracker.example", "parent.example", "global-ex.example", "cosmetic-ex.example", "popup-ex.example", "transform-ex.example"]), "whole-host blocks")
        expect(!hosts.contains("sub.parent.example") && !hosts.contains("sited.example") && !filters.contains { $0.contains("sited") } && !hosts.contains("bad.example"), "folding, sited & badfilter")
        expect(filters.contains("||path.example/pixel.gif")
               && blocks.contains { $0.condition.urlFilter == "||scripted.example^" && $0.condition.resourceTypes == ["script"] }
               && blocks.contains { $0.condition.requestDomains?.contains("third.example") == true && $0.condition.domainType == "thirdParty" }, "path/type/party blocks")
        expect(!blocks.contains { $0.condition.urlFilter == "||plugin.example^" || $0.condition.requestDomains?.contains("plugin.example") == true },
               "Safari rejects object resources, and dropping the type would widen the block")
        expect(G.generateRules(from: "||plugin.example^$removeparam=x,object", disabledSites: []).rules.isEmpty,
               "object-only parameter rules must not become unrestricted")
        expect(hasAllow("||global-ex.example/allowed.js", on: nil) && hasAllow("||scoped-ex.example/x.js", on: ["shop.example", "store.example"]) && hasAllow("/js/ads.js|", on: nil), "allow scoping")
        expect(!allows.contains { $0.condition.urlFilter?.contains("cosmetic-ex") == true || $0.condition.urlFilter?.contains("popup-ex") == true || $0.condition.urlFilter?.contains("transform-ex") == true }
               && !allows.contains { ["*", "|http"].contains($0.condition.urlFilter ?? "") && $0.condition.domains == nil }, "non-blocking & catch-all ignored")
        let mixed = G.extractBlockedCountLines(from: "@@*$document,domain=news.example|~sub.news.example\n@@*$to=cdn.example\n||malformed..example^")
        expect(mixed.contains("S\tnews.example") && mixed.contains("E\tcdn.example") && !mixed.contains("malformed"), "mixed domain and destination exceptions")
        expect(G.generateRules(from: "||plugin.example^$removeparam=x,~object", disabledSites: []).rules.count == 1, "negative object type")
        let pageWide = Set(allows.filter { $0.condition.urlFilter == nil && $0.condition.requestDomains == nil }.flatMap { $0.condition.domains ?? [] })
        expectEqual(pageWide, ["disabled.example", "pagewide.example", "good.example"], "page-wide allows")
        expect(rules.allSatisfy { $0.priority == G.blockedCountPriority && $0.condition.excludedDomains == nil }
               && rules.prefix(allows.count).allSatisfy { $0.action.type == "allow" }
               && rules.enumerated().allSatisfy { $0.element.id == G.blockedCountRuleIDBase + $0.offset }, "priority, order, IDs")

        let rp = G.generateRules(from: "$removeparam=utm_source\n@@||a.example^$removeparam=utm_source\n||b.example^$removeparam=fbclid,important", disabledSites: ["off.example"]).rules
        expect(!rp.isEmpty && rp.allSatisfy { $0.priority > G.blockedCountPriority }, "removeparam outranks counting")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-bc-dnr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try G.saveBlockedCountRules(rules, containerURL: root)

        let full = G.loadBlockedCountRulesPayload(containerURL: root, enabled: true, offset: 0, limit: 1_000, knownVersion: nil)
        let ver = full["version"] as? String ?? ""
        expect(!ver.isEmpty && (full["rules"] as? [[String: Any]])?.count == rules.count && full["unchanged"] == nil, "full blocked-count")
        let unch = G.loadBlockedCountRulesPayload(containerURL: root, enabled: true, offset: 0, limit: 1_000, knownVersion: "true:\(ver)")
        expect((unch["unchanged"] as? Bool) == true && (unch["rules"] as? [[String: Any]])?.isEmpty == true && (unch["count"] as? Int) == rules.count, "enabled unchanged")
        let onFromOff = G.loadBlockedCountRulesPayload(containerURL: root, enabled: true, offset: 0, limit: 1_000, knownVersion: "false:")
        expect((onFromOff["rules"] as? [[String: Any]])?.count == rules.count && onFromOff["unchanged"] == nil, "toggled on")
        let disUnch = G.loadBlockedCountRulesPayload(containerURL: root, enabled: false, offset: 0, limit: 1_000, knownVersion: "false:")
        expect((disUnch["unchanged"] as? Bool) == true && (disUnch["count"] as? Int) == 0, "disabled unchanged")
        let disChg = G.loadBlockedCountRulesPayload(containerURL: root, enabled: false, offset: 0, limit: 1_000, knownVersion: "true:\(ver)")
        expect(disChg["unchanged"] == nil && !G.hasCachedParsedBlockedCountRules, "disabled changed & cache clear")

        let coldDir = root.appendingPathComponent("cold", isDirectory: true)
        try FileManager.default.createDirectory(at: coldDir, withIntermediateDirectories: true)
        try G.saveBlockedCountRules(rules, containerURL: coldDir)
        let coldHit = G.loadBlockedCountRulesPayload(containerURL: coldDir, enabled: true, offset: 0, limit: 1_000, knownVersion: "true:\(ver)")
        expect((coldHit["unchanged"] as? Bool) == true && !G.hasCachedParsedBlockedCountRules, "cold hit skips parse")
        let pg0 = G.loadBlockedCountRulesPayload(containerURL: coldDir, enabled: true, offset: 0, limit: 1, knownVersion: nil)
        expect((pg0["rules"] as? [[String: Any]])?.count == 1 && G.hasCachedParsedBlockedCountRules, "page 0 caches")
        let pg1 = G.loadBlockedCountRulesPayload(containerURL: coldDir, enabled: true, offset: 1, limit: rules.count, knownVersion: nil)
        expect((pg1["rules"] as? [[String: Any]])?.count == rules.count - 1 && !G.hasCachedParsedBlockedCountRules, "final page clears")
        try FilterArtifactStorage.write(Data("{not-json".utf8), to: coldDir.appendingPathComponent(G.blockedCountRulesFilename))
        let corrupt = G.loadBlockedCountRulesPayload(containerURL: coldDir, enabled: true, offset: 0, limit: 1_000)
        expect(corrupt["ok"] as? Bool == false, "corrupt counters must not clear the installed rules")
        let unavailable = G.loadBlockedCountRulesPayload(containerURL: nil, enabled: true, offset: 0, limit: 1_000)
        expect(unavailable["ok"] as? Bool == false, "unavailable counters must not look disabled")

    }

    // MARK: - 3. DNR Generation State & Suspension-Safe Commit

    private static func testGenerationStateAndLocking() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-dnr-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("Test.txt"), rulesURL = dir.appendingPathComponent(G.rulesFilename)
        try "||example.com^$removeparam=utm_source\n".write(to: src, atomically: true, encoding: .utf8)
        var filter = FilterList(name: "Test", url: URL(string: "https://example.com/Test.txt")!, category: .ads, isSelected: true)
        func save(_ disabled: [String] = []) throws -> G.Summary {
            try G.saveRules(for: [filter], disabledSites: disabled, blockedCount: false, groupIdentifier: "unused", containerURL: dir)
        }
        func text() throws -> String { try String(contentsOf: rulesURL, encoding: .utf8) }

        let first = try save(); let saved1 = try text()
        expect(try first.removeParamRules == 1 && saved1.contains("utm_source") && save() == first && text() == saved1, "idempotent save")
        try "||example.com^$removeparam=utm_source\n||other.example^$removeparam=fbclid\n".write(to: src, atomically: true, encoding: .utf8)
        let baseAfterSource = try save()
        expect(try baseAfterSource.removeParamRules == 2 && text().contains("fbclid"), "source change regenerates")
        func fileIdentity(_ url: URL) -> String? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            let mod = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(attrs[.systemFileNumber] ?? 0)|\(attrs[.size] ?? 0)|\(Int64(mod * 1_000_000))"
        }
        let disabledFile = dir.appendingPathComponent(G.disabledSiteRulesFilename)
        let blockedFile = dir.appendingPathComponent(G.blockedCountRulesFilename)
        let pageFile = dir.appendingPathComponent(G.pageRulesFilename)
        let rulesIDBefore = fileIdentity(rulesURL), blockedIDBefore = fileIdentity(blockedFile), pageIDBefore = fileIdentity(pageFile)
        let withSite = try save(["example.org"])
        expect(try withSite.disabledSiteAllowRules == 2
               && withSite.version == baseAfterSource.version
               && fileIdentity(rulesURL) == rulesIDBefore
               && fileIdentity(blockedFile) == blockedIDBefore
               && fileIdentity(pageFile) == pageIDBefore
               && !text().contains("example.org")
               && String(contentsOf: disabledFile, encoding: .utf8).contains("example.org"),
               "disabled sites isolate without rewriting base files")
        try FileManager.default.removeItem(at: rulesURL); _ = try save(["example.org"]); expect(FileManager.default.fileExists(atPath: rulesURL.path), "missing file rewritten")
        _ = try G.clearSavedRules(containerURL: dir)
        expectEqual(try text(), "[]", "clear empties")
        expectEqual(try String(contentsOf: disabledFile, encoding: .utf8), "[]", "clear empties disabled sites")
        expect(try save(["example.org"]) == withSite && text().contains("fbclid"), "apply after clear restores")

        // Fast-path saveDisabledSiteRules, migration detection, and loadDisabledSiteRulesPayload
        let saveDS = { (sites: [String], at: URL) in try G.saveDisabledSiteRules(sites, groupIdentifier: "unused", containerURL: at, suspension: nil) }
        let baseIDs = [fileIdentity(rulesURL), fileIdentity(blockedFile), fileIdentity(pageFile)]
        let fastAdd = try saveDS(["b.example", "a.example", " A.EXAMPLE "], dir)
        expect(fastAdd.ruleCount == 4 && !fastAdd.needsBaseMigration
               && [fileIdentity(rulesURL), fileIdentity(blockedFile), fileIdentity(pageFile)] == baseIDs, "fast disabled-site save leaves base files untouched")
        let decodedDS = try JSONDecoder().decode([Rule].self, from: Data(contentsOf: disabledFile))
        expect(decodedDS.map(\.id) == Array(G.disabledSiteRuleIDBase..<G.disabledSiteRuleIDBase + 4)
               && decodedDS.allSatisfy { $0.priority == 20_000 && $0.action.type == "allow" }
               && decodedDS[0].condition.requestDomains == ["a.example"] && decodedDS[2].condition.requestDomains == ["b.example"], "disabled site rules deterministic")

        let ds0 = G.loadDisabledSiteRulesPayload(containerURL: dir, offset: 0, limit: 250, knownVersion: nil)
        let dsVer = ds0["version"] as? String ?? ""
        expect((ds0["ok"] as? Bool) == true && (ds0["count"] as? Int) == 4 && (ds0["ruleIdBase"] as? Int) == G.disabledSiteRuleIDBase
               && (ds0["ruleIdLimit"] as? Int) == G.disabledSiteRuleIDLimit && (ds0["rules"] as? [[String: Any]])?.count == 4, "initial disabled site payload")
        expect((G.loadDisabledSiteRulesPayload(containerURL: dir, offset: 0, limit: 250, knownVersion: dsVer)["unchanged"] as? Bool) == true
               && !G.hasCachedParsedDisabledSiteRules, "disabled site knownVersion skips parse")
        expect((G.loadDisabledSiteRulesPayload(containerURL: dir, offset: 0, limit: 2, knownVersion: nil)["rules"] as? [[String: Any]])?.count == 2
               && G.hasCachedParsedDisabledSiteRules, "disabled site non-final page caches")
        expect((G.loadDisabledSiteRulesPayload(containerURL: dir, offset: 2, limit: 250, knownVersion: nil)["rules"] as? [[String: Any]])?.count == 2
               && !G.hasCachedParsedDisabledSiteRules, "disabled site final page clears")

        // Old schema or missing state with non-empty base triggers one-time migration flag
        let stateFile = dir.appendingPathComponent("dnr-generation-state.json")
        var oldState = try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as! [String: Any]; oldState["schema"] = 14
        try JSONSerialization.data(withJSONObject: oldState).write(to: stateFile)
        expect(try saveDS(["a.example"], dir).needsBaseMigration, "old generation schema requests one-time base migration")
        _ = try save(["a.example"])
        expect(!(try saveDS(["a.example"], dir)).needsBaseMigration, "schema 15 clears migration flag")

        let corruptDSDir = dir.appendingPathComponent("corrupt-ds", isDirectory: true), freshDSDir = dir.appendingPathComponent("fresh-ds", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: freshDSDir, withIntermediateDirectories: true)
        try FilterArtifactStorage.write(Data("{not-json".utf8), to: corruptDSDir.appendingPathComponent(G.disabledSiteRulesFilename))
        expect((G.loadDisabledSiteRulesPayload(containerURL: corruptDSDir, offset: 0, limit: 250)["ok"] as? Bool) == false,
               "corrupt disabled-site JSON returns error")
        expect((G.loadDisabledSiteRulesPayload(containerURL: nil, offset: 0, limit: 250)["ok"] as? Bool) == false,
               "unavailable container must not clear disabled-site protection")
        expect((G.loadDisabledSiteRulesPayload(containerURL: freshDSDir, offset: 0, limit: 250)["ok"] as? Bool) == true,
               "fresh container without disabled-site file returns empty")
        expect(try !saveDS(["fresh.example"], freshDSDir).needsBaseMigration,
               "fresh container does not request base migration")

        let pageURL = "https://example.com/?utm_source=x&keep=1"
        expectEqual(G.cleanSavedPageURL(pageURL, containerURL: dir), "https://example.com/?keep=1", "page clean")
        filter.excludedSites = ["example.com"]; _ = try save(); expectEqual(G.cleanSavedPageURL(pageURL, containerURL: dir), pageURL, "excluded site")
        try "||scoped.example^\n||example.com^$removeparam=utm_source\n".write(to: src, atomically: true, encoding: .utf8)
        _ = try G.saveRules(for: [filter], disabledSites: [], blockedCount: true, groupIdentifier: "unused", containerURL: dir)
        let counters = try String(contentsOf: dir.appendingPathComponent(G.blockedCountRulesFilename), encoding: .utf8)
        expect(!counters.contains("scoped.example"), "scoped blocks cannot become global counters")
        filter.excludedSites = []; filter.onlySelectedSites = true; filter.selectedSites = ["other.example"]; _ = try save()
        expectEqual(G.cleanSavedPageURL(pageURL, containerURL: dir), pageURL, "onlySelectedSites")
        filter.onlySelectedSites = false; filter.isSelected = false
        expect(try save().removeParamRules == 0 && G.cleanSavedPageURL(pageURL, containerURL: dir) == pageURL, "deselection clears")
        filter.isSelected = true; _ = try save()

        try FileManager.default.removeItem(at: pageFile); _ = try save(); expect(FileManager.default.fileExists(atPath: pageFile.path), "missing page selectors regenerated")
        var state = try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as! [String: Any]; state["schema"] = -1
        try JSONSerialization.data(withJSONObject: state).write(to: stateFile); try "[]".write(to: pageFile, atomically: true, encoding: .utf8)
        _ = try save(); expectEqual(G.cleanSavedPageURL(pageURL, containerURL: dir), "https://example.com/?keep=1", "schema invalidation")

        // Extraction/generation runs outside app-group flock; imminent suspension refuses commit cleanly
        try "||example.com^$removeparam=utm_source\n||unlocked.example^$removeparam=gclid\n".write(to: src, atomically: true, encoding: .utf8)
        let lockURL = dir.appendingPathComponent(G.saveLockFilename)
        var lockFree = false
        _ = try G.saveRules(for: [filter], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: dir, suspension: nil) {
            let p = FileLock(filePath: lockURL.path, suspension: nil)!; lockFree = p.tryLock(); p.unlock()
        }
        expect(try lockFree && text().contains("gclid"), "generation runs outside flock")

        try "||example.com^$removeparam=utm_source\n||never.example^$removeparam=ref\n".write(to: src, atomically: true, encoding: .utf8)
        let expiring = SuspensionGuard { body in Thread.detachNewThread { body(true) } }
        var caught = false
        do { _ = try G.saveRules(for: [filter], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: dir, suspension: expiring) }
        catch let e as FileLockError { caught = (e == .suspensionImminent(filename: G.saveLockFilename)) }
        expect(try caught && text().contains("gclid"), "imminent suspension preserves saved rules")
    }

    // MARK: - 4. $redirect, $uritransform, RegexRedirectPreference & WebKit Compilation

    private static func redirects(_ lists: String...) -> [String: Rule] {
        let rules = G.generateRules(from: "", redirectSources: lists.map { G.extractRedirectLines(from: $0) }).rules
        return Dictionary(rules.filter { $0.action.redirect?.extensionPath != nil }.map { ($0.condition.urlFilter ?? "", $0) }, uniquingKeysWith: { a, _ in a })
    }

    private static func testRedirectAndURITransformRules() throws {
        // Basic $redirect directives, carve-outs & RedirectStatus gating
        let list = """
        ||ads.example/tag.js$script,redirect=noopjs,domain=site.example|other.*
        ||cdn.example/a.js$redirect=noop.js:5
        ||api.example/x$xhr,redirect=nooptext,important
        ||gone.example/x.js$script,redirect=noopjs
        ||gone.example/x.js$script,redirect=noopjs,badfilter
        ||excepted.example/y.js$script,redirect=noopjs
        @@||excepted.example^$redirect
        ||unknown.example/z$redirect=does-not-exist
        $script,redirect=noopjs
        /regex\\.js/$script,redirect=noopjs
        ||weird.example/w$script,popup,redirect=noopjs
        ||blocked.example/sdk.js$script,redirect-rule=noopjs
        ||blocked.example^
        ||loose.example/sdk.js$script,redirect-rule=noopjs
        ||holed.example/sdk.js$script,redirect-rule=noopjs
        ||holed.example^
        @@||holed.example/sdk.js$domain=x.example
        ||gpt.example/gpt.js$script,redirect=noopjs
        @@||gpt.example/gpt.js$script,redirect=noopjs,domain=news.example
        ||scoped.example/s.js$script,redirect=noopjs,domain=a.example|b.example
        @@||scoped.example^$redirect,domain=a.example
        @@*$redirect-rule,domain=elsewhere.example
        """
        let lines = G.extractRedirectLines(from: list + "\n||unrelated.example^\n")
        expect(!lines.contains("unrelated.example") && lines.contains("||blocked.example^"), "redirect extraction")
        let gen = G.generateRules(from: "", redirectSources: [lines], disabledSites: ["off.example"])
        for types in ["script,object", "~object", "script,object-subrequest"] {
            let source = G.extractRedirectLines(from: "||cdn.example/a.js$script,redirect=noopjs\n@@||cdn.example^$\(types)")
            expect(G.generateRules(from: "", redirectSources: [source], disabledSites: []).rules.isEmpty, "object exception retains scripts")
        }
        let byFilter = Dictionary(gen.rules.filter { $0.action.redirect?.extensionPath != nil }.map { ($0.condition.urlFilter ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        expectEqual(Set(byFilter.keys), ["||ads.example/tag.js", "||cdn.example/a.js", "||api.example/x", "||blocked.example/sdk.js", "||gpt.example/gpt.js", "||scoped.example/s.js"], "supported redirects")
        expectEqual(gen.summary.resourceRedirectRules, 6, "redirect count")
        let gpt = byFilter["||gpt.example/gpt.js"]!, ads = byFilter["||ads.example/tag.js"]!
        expect(gpt.condition.excludedDomains == ["elsewhere.example", "news.example"]
               && G.carveOutLine(for: gpt) == "@@||gpt.example/gpt.js$script,domain=~elsewhere.example|~news.example,important"
               && byFilter["||scoped.example/s.js"]!.condition.domains == ["b.example"]
               && byFilter["||scoped.example/s.js"]!.condition.excludedDomains == nil, "exception subtraction")
        expect(ads.action.redirect?.extensionPath == "/redirects/noopjs.js" && ads.condition.domains == ["site.example"]
               && ads.condition.resourceTypes == ["script"] && ads.priority == 15_000
               && byFilter["||cdn.example/a.js"]!.condition.resourceTypes == ["script", "xmlhttprequest"]
               && byFilter["||api.example/x"]!.action.redirect?.extensionPath == "/redirects/nooptext.txt"
               && byFilter["||api.example/x"]!.priority == 15_100
               && G.carveOutLine(for: ads) == "@@||ads.example/tag.js$script,domain=site.example,important"
               && gen.rules.contains { $0.priority == 20_000 && $0.condition.domains == ["off.example"] && $0.condition.resourceTypes == nil }, "redirect fields & carve-outs")

        let now = Date()
        let good = G.RedirectStatus(installedRedirects: 4, hostAccess: true, privateAccess: true, reportedAt: now, version: "current")
        expect(G.carveOutsAllowed(status: good, version: "current", redirectCount: 4, now: now), "healthy status")
        expect(!G.carveOutsAllowed(status: good, version: "different", redirectCount: 4, now: now), "same count, wrong version")
        var bad = good; bad.hostAccess = false; expect(!G.carveOutsAllowed(status: bad, version: "current", redirectCount: 4, now: now), "no hostAccess")
        bad = good; bad.privateAccess = nil; expect(!G.carveOutsAllowed(status: bad, version: "current", redirectCount: 4, now: now), "unknown privateAccess")
        bad = good; bad.installedRedirects = 3; expect(!G.carveOutsAllowed(status: bad, version: "current", redirectCount: 4, now: now), "fewer installed")
        expect(!G.carveOutsAllowed(status: good, version: "current", redirectCount: 4, now: now.addingTimeInterval(4 * 86_400))
               && !G.carveOutsAllowed(status: nil, version: "current", redirectCount: 4, now: now), "stale/nil status")

        // Plain exceptions & narrower DNR allow rules
        let directives = """
        ||cdn.example/lib.js$script,redirect=noopjs
        ||media.example/audio/$media,redirect=noop-1s.mp4,domain=player.example
        ||media.example/audio/$script,redirect=noopjs,domain=player.example
        ||media.example/mp3/$media,redirect=noop-1s.mp4,domain=player.example
        ||ads.media.example^$media,redirect=noop-1s.mp4,domain=player.example
        ||tags.example/gpt.js$script,redirect=noopjs
        ||typeless.example/a.js$redirect=noopjs
        ||party.example/t.js$script,redirect=noopjs
        ||adhost.example/tag.js$script,redirect=noopjs
        ||static.site.example/app.js$script,redirect=noopjs
        ||firm.example/x.js$script,redirect=noopjs,important
        ||firmer.example/x.js$script,redirect=noopjs,important
        ||revived.example/x.js$script,redirect=noopjs
        ||cosmetic.example/x.js$script,redirect=noopjs
        ||wide.example^$script,redirect=noopjs
        ||wild.example/v2/sdk.js$script,redirect=noopjs
        ||wild.example/v2/other.js$script,redirect=noopjs
        ||hit.metrics.example/g.js$script,redirect=noopjs
        """
        let exceptions = """
        @@||cdn.example^
        @@||media.example/audio/$media,domain=player.example
        @@||tags.example/gpt.js$script,domain=news.example
        @@||typeless.example/a.js$script
        @@||party.example/t.js$third-party
        @@*$script,1p,domain=site.example
        @@*$script,domain=entity.*
        @@||firm.example^$script
        @@||firmer.example^$script,important
        @@||revived.example^$script
        @@||cosmetic.example^$elemhide
        @@||cosmetic.example^$document
        @@||cosmetic.example^$csp=script-src 'self'
        @@||wide.example/keep.js$script
        @@||wild.example/*/sdk.js$script
        @@||metrics.example/g.js
        """
        let keptEx = G.extractRedirectLines(from: exceptions)
        expect(keptEx.contains("@@||cdn.example^\n") && !keptEx.contains("elemhide") && !keptEx.contains("csp"), "exception extraction")
        let exRules = redirects(directives, exceptions, "@@||revived.example^$script,badfilter")
        expectEqual(Set(exRules.keys), [
            "||media.example/audio/", "||media.example/mp3/", "||ads.media.example^", "||tags.example/gpt.js",
            "||typeless.example/a.js", "||party.example/t.js", "||adhost.example/tag.js", "||static.site.example/app.js",
            "||firm.example/x.js", "||revived.example/x.js", "||cosmetic.example/x.js", "||wide.example^", "||wild.example/v2/other.js",
        ], "plain exception filtering")
        expect(exRules["||media.example/audio/"]!.condition.resourceTypes == ["script"]
               && exRules["||tags.example/gpt.js"]!.condition.excludedDomains == ["news.example"]
               && exRules["||typeless.example/a.js"]!.condition.resourceTypes == ["xmlhttprequest"]
               && exRules["||party.example/t.js"]!.condition.domainType == "firstParty"
               && exRules["||adhost.example/tag.js"]!.condition.excludedDomains == nil
               && exRules["||static.site.example/app.js"]!.condition.excludedDomains == ["site.example"]
               && exRules["||firm.example/x.js"]!.priority == 15_100, "plain exception adjustments")

        let js = "||cdn.example/a.js$redirect=noopjs"
        for (dir, ex) in [
            (js, "@@||cdn.example^$domain=~keep.example"), (js, "@@||cdn.example^$domain=site.example|~keep.site.example"),
            (js, "@@||cdn.example^$script,domain=site.example"), ("foo$redirect=noopjs", "@@*$1p,domain=site.example"),
            (js, "@@||cdn.example^$script,1p"), ("||cdn.example/audio$media,redirect=noop-1s.mp4", "@@||cdn.example/audio^$media"),
            ("||cdn.example^x$script,redirect=noopjs", "@@||cdn.example/x$script"),
            ("||cdn.example/audio/$media,redirect=noop-1s.mp4", "@@||cdn.example/Audio/$media,match-case"),
            ("||cdn.example/a.js$script,redirect=noopjs,domain=example.com", "@@||cdn.example^$script,domain=sub.example.com"),
        ] { expectEqual(redirects(dir, ex), redirects(dir), "non-covering exception \(ex)") }

        let many = (0..<150).map { "@@||video\($0).example^$media" }.joined(separator: "\n")
        let broad = "*$media,redirect=noopmp3-0.1s,domain=imdb.com\n" + many
        expect(G.generateRules(from: "", redirectSources: [G.extractRedirectLines(from: broad)]).rules.isEmpty,
               "an oversized redirect and its exceptions are skipped together")
        let imdbList = """
        *$media,redirect=noopmp3-0.1s,domain=imdb.com,3p
        @@||media-imdb.com^$media,domain=imdb.com
        @@||video.example^$media
        /widget.js$script,redirect=noopjs,domain=~excluded.example
        @@||cdn.example/widget.js$script
        @@||d28julafmv4ekl.cloudfront.net/*.mp3?$media,domain=imdb.com
        ||wide.example^$script,redirect=noopjs
        @@||wide.example/keep.js$script
        @@||sub.wide.example^$script
        ||firm-wide.example^$script,redirect=noopjs,important
        @@||firm-wide.example/ignored.js$script
        @@||firm-wide.example/allowed.js$script,important
        """
        let imdbAllows = Dictionary(G.generateRules(from: "", redirectSources: [G.extractRedirectLines(from: imdbList)]).rules
            .filter { $0.action.type == "allow" }.map { ($0.condition.urlFilter ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        expect(imdbAllows["||video.example^"]?.condition.domains == ["imdb.com"]
               && imdbAllows["||cdn.example/widget.js"]?.condition.excludedDomains == ["excluded.example"],
               "hostless redirects intersect unscoped exceptions and retain exclusions")
        let imdbAllow = imdbAllows["||media-imdb.com^"]
        expect(imdbAllow?.priority == 15_050 && imdbAllow?.condition.domains == ["imdb.com"] && imdbAllow?.condition.resourceTypes == ["media"]
               && imdbAllow?.condition.domainType == "thirdParty" && imdbAllows["||d28julafmv4ekl.cloudfront.net/*.mp3?"] != nil
               && imdbAllows["||wide.example/keep.js"]?.priority == 15_050 && imdbAllows["||sub.wide.example^"]?.priority == 15_050
               && imdbAllows["||firm-wide.example/ignored.js"] == nil && imdbAllows["||firm-wide.example/allowed.js"]?.priority == 15_150, "narrower allow rules")

        // $uritransform, RegexRedirectPreference, presets, custom search engines & WebKit check
        let uriList = """
        /^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        @@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform
        /^https:\\/\\/multi\\.example\\/([^\\/]+)\\/(.*)/$doc,match-case,important,uritransform="//https:\\/\\/dst.example\\/a,b\\/$2\\/$1/"
        @@/^https:\\/\\/multi\\.example\\/keep/$doc,uritransform=//https:\\/\\/dst.example\\/$1/,domain=caller.example
        /^https:\\/\\/gone\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/other\\.example\\/$1/
        /^https:\\/\\/gone\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/other\\.example\\/$1/,badfilter
        ||instagram.com^$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/nonempty\\.example\\/(.*)/$doc,uritransform=/nonempty\\.example/kittygr.am/
        /^https:\\/\\/unescaped\\.example\\/(.*)/$doc,uritransform=//https://kittygr.am/$1/
        /^https:\\/\\/popup\\.example\\/(.*)/$popup,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/ehide\\.example\\/(.*)/$ehide,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/ping\\.example\\/(.*)/$ping,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/object\\.example\\/(.*)/$object,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/mixed\\.example\\/(.*)/$doc,domain=a.example|~b.example,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/unknown\\.example\\/(.*)/$doc,bogusopt,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/missingval\\.example\\/(.*)/$doc,uritransform
        @@/^https:\\/\\/nonempty-ex\\.example\\/(.*)/$doc,uritransform=/a/b/
        """
        let uriExt = G.extractRedirectLines(from: uriList + "\n||unrelated.example^\n")
        let uriGen = G.generateRules(from: "$removeparam=utm_source\n@@||instagram.com^$removeparam=utm_source", redirectSources: [uriExt + "\n||ads.example/tag.js$script,redirect=noopjs\n"], disabledSites: ["off.example"])
        let transforms = uriGen.rules.filter { $0.action.redirect?.regexSubstitution != nil }
        let ig = transforms.first { $0.condition.regexFilter == "^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)" }!
        let multi = transforms.first { $0.condition.regexFilter == "^https:\\/\\/multi\\.example\\/([^\\/]+)\\/(.*)" }!
        let igAllow = uriGen.rules.first { $0.action.type == "allow" && $0.condition.regexFilter == "^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath" }!
        let multiAllow = uriGen.rules.first { $0.action.type == "allow" && $0.condition.regexFilter == "^https:\\/\\/multi\\.example\\/keep" }!
        let standIn = uriGen.rules.first { $0.action.redirect?.extensionPath != nil }!
        let rpRule = uriGen.rules.first { $0.action.redirect?.transform != nil }!
        let rpAllow = uriGen.rules.first { $0.action.type == "allow" && $0.condition.urlFilter == "||instagram.com^" }!
        let disAllow = uriGen.rules.first { $0.priority == 20_000 }!
        expect(transforms.count == 2 && ig.action.redirect?.regexSubstitution == "https://kittygr.am/\\1" && ig.condition.resourceTypes == ["main_frame"]
               && G.carveOutLine(for: ig) == nil && multi.action.redirect?.regexSubstitution == "https://dst.example/a,b/\\2/\\1"
               && multi.condition.isUrlFilterCaseSensitive == true && igAllow.condition.resourceTypes == ["main_frame"] && multiAllow.condition.domains == ["caller.example"]
               && rpRule.priority < rpAllow.priority && rpAllow.priority < ig.priority && ig.priority < igAllow.priority
               && igAllow.priority < multi.priority && multi.priority < standIn.priority && standIn.priority < disAllow.priority
               && uriGen.summary.resourceRedirectRules == 3 && uriGen.summary.skippedRules == 11, "uritransform priorities & semantics")

        // User-defined RegexRedirectPreference rules (#1176, #1187)
        let medRule = RegexRedirectPreference.Rule(pattern: #"/^https?:\/\/(?:www\.)?(?:[a-z0-9]+\.)?medium\.com\/(.*)$/"#, replacement: "https://scribe.rawbit.ninja/$1", isEnabled: true, isDocumentOnly: true)
        let rawRule = RegexRedirectPreference.Rule(pattern: #"^https?://old\.example/([^/]+)/(.*)$"#, replacement: #"https://new.example/\2/$1"#, isEnabled: true, isDocumentOnly: false)
        let offRule = RegexRedirectPreference.Rule(pattern: #"^https?://disabled\.example/(.*)$"#, replacement: "https://other.example/$1", isEnabled: false)
        let badRule = RegexRedirectPreference.Rule(pattern: #"/[unterminated/"#, replacement: "https://other.example/$1", isEnabled: true)
        expect(RegexRedirectPreference.validationError(pattern: medRule.pattern, replacement: medRule.replacement) == nil
               && RegexRedirectPreference.validationError(pattern: badRule.pattern, replacement: badRule.replacement) != nil, "regex validation")
        let custGen = G.generateRules(from: "", regexRedirects: [medRule, medRule, rawRule, offRule, badRule])
        expect(custGen.rules.count == 2 && Set(custGen.rules).count == 2
               && custGen.rules.contains { $0.action.redirect?.regexSubstitution == #"https://scribe.rawbit.ninja/\1"# && $0.condition.regexFilter == #"^https?://(?:www\.)?(?:[a-z0-9]+\.)?medium\.com/(.*)$"# && $0.condition.resourceTypes == ["main_frame"] && $0.condition.isUrlFilterCaseSensitive == true }
               && custGen.rules.contains { $0.action.redirect?.regexSubstitution == #"https://new.example/\2/\1"# && $0.condition.resourceTypes == nil }, "custom regex redirects")

        // Lookaround validation, bad excludePattern, legacy JSON decoding
        expect(RegexRedirectPreference.validationError(pattern: #"^https://www\.google\.com/search\?(?!.*udm=)(.*)$"#, replacement: "https://www.google.com/search?$1&udm=14") != nil
               && RegexRedirectPreference.validationError(pattern: #"^https://example\.com/(.*)$"#, replacement: "https://other.example/$1", excludePattern: #"(?<=foo)bar"#) != nil
               && RegexRedirectPreference.validationError(pattern: #"^https://example\.com/[(?!]+/(.*)$"#, replacement: "https://other.example/$1") == nil
               && RegexRedirectPreference.validationError(pattern: #"^https://example\.com/[]a](?!foo)/(.*)$"#, replacement: "https://other.example/$1") != nil
               && RegexRedirectPreference.validationError(pattern: #"^https://example\.com/\bfoo/(.*)$"#, replacement: "https://example.com/$1") != nil
               && RegexRedirectPreference.validationError(pattern: #"^https://example\.com/(?:a|b)+/(.*)$"#, replacement: "https://example.com/$1") != nil, "validation bounds")
        expectEqual(G.generateRules(from: "", regexRedirects: [.init(pattern: #"^(https://loop\.example/.*)$"#, replacement: "$1&ok=1", excludePattern: "[invalid")]).rules.count, 0, "bad excludePattern drops redirect")
        let legacyRule = try JSONDecoder().decode([RegexRedirectPreference.Rule].self, from: Data(#"[{"id":"00000000-0000-0000-0000-000000000001","pattern":"^https://a\\.example/(.*)$","replacement":"https://b.example/$1","isEnabled":true,"isDocumentOnly":true}]"#.utf8))
        expect(legacyRule.count == 1 && legacyRule[0].excludePattern == nil, "legacy JSON decode")

        // Built-in presets & migrations (#1218, #1223)
        func rxMatch(_ rx: NSRegularExpression, _ s: String) -> Bool { rx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        var webkitRules: [Rule] = []
        expect(RegexRedirectPreference.presets.count >= 4, "multiple presets")
        for preset in RegexRedirectPreference.presets {
            expect(RegexRedirectPreference.validationError(pattern: preset.rule.pattern, replacement: preset.rule.replacement, excludePattern: preset.rule.excludePattern) == nil, "preset \(preset.id)")
            let pg = G.generateRules(from: "", regexRedirects: [preset.rule])
            expect(pg.summary.resourceRedirectRules >= 1 && (preset.rule.normalizedExcludePattern != nil ? pg.summary.exceptionRules >= 1 : pg.summary.exceptionRules == 0), "preset \(preset.id) emit")
            webkitRules.append(contentsOf: pg.rules)
        }

        let udm14 = RegexRedirectPreference.presets.first { $0.id == "google-web-udm14" }!
        var pCopy = udm14.rule; pCopy.id = UUID(); pCopy.isEnabled = false
        expect(pCopy.matchesDefinition(of: udm14.rule), "matchesDefinition")
        let udm14Gen = G.generateRules(from: "", regexRedirects: [udm14.rule])
        let udm14Rx = try NSRegularExpression(pattern: udm14Gen.rules.first { $0.action.type == "redirect" }!.condition.regexFilter!, options: [.caseInsensitive])
        let udm14Allows = try udm14Gen.rules.filter { $0.action.type == "allow" }.map { try NSRegularExpression(pattern: $0.condition.regexFilter!, options: [.caseInsensitive]) }
        let safariSearch = "https://www.google.com/search?client=safari&rls=en&q=hello+world&ie=UTF-8"
        expect(udm14Allows.count == 3 && rxMatch(udm14Rx, safariSearch) && !udm14Allows.contains { rxMatch($0, safariSearch) }
               && udm14Allows.contains { rxMatch($0, safariSearch + "&udm=14") } && udm14Allows.contains { rxMatch($0, "https://www.google.com/search?q=cats&udm=2") }
               && udm14Allows.contains { rxMatch($0, "https://www.google.com/search?q=cats&tbm=isch") } && udm14Allows.contains { rxMatch($0, "https://www.google.com/search?q=test&source=lnms") }
               && rxMatch(udm14Rx, "https://www.google.co.uk/search?q=cats") && !udm14Allows.contains { rxMatch($0, "https://www.google.com/search?q=cats&source=hp") }
               && !rxMatch(udm14Rx, "https://google.evil.com/search?q=cats") && !rxMatch(udm14Rx, "https://www.google.com/search?oq=cats"), "udm=14 preset")
        let legacyUdm14 = RegexRedirectPreference.Rule(pattern: udm14.rule.pattern, replacement: "$1&udm=14", excludePattern: #"^https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?(?:udm|tbm)="#, isEnabled: true, isDocumentOnly: true)
        expect(RegexRedirectPreference.migratedRule(legacyUdm14).matchesDefinition(of: udm14.rule), "udm14 migration (#1218)")

        expectEqual(RegexRedirectPreference.presets.first { $0.id == "google-ai-mode-udm50" }?.rule.replacement, "$1&udm=50", "AI mode preset")
        let forums = RegexRedirectPreference.presets.first { $0.id == "google-forums-udm18" }!
        expect(forums.rule.replacement == "$1&udm=18" && forums.rule.excludePattern == udm14.rule.excludePattern, "forums preset")
        let conflicts = RegexRedirectPreference.hasMatchConflict
        expect(conflicts([forums.rule], [udm14.rule]), "different Google presets share a Match pattern")
        expect(conflicts([forums.rule, udm14.rule], []), "batch preset selection warns once")
        var disabled = forums.rule
        disabled.isEnabled = false
        expect(!conflicts([disabled], [udm14.rule]) && !conflicts([udm14.rule], [disabled]), "disabled rules do not conflict")
        expect(conflicts([forums.rule], [disabled, udm14.rule]), "enabling a second match warns")
        var edit = rawRule
        edit.pattern = " " + forums.rule.pattern + " "
        expect(conflicts([edit], [rawRule, forums.rule]), "editing the pattern checks other active rules")
        expect(!conflicts([edit], [rawRule]), "a rule never conflicts with itself")
        expect(!conflicts([rawRule], [forums.rule, udm14.rule]), "existing conflicts do not block unrelated changes")
        let engines = try ["https://kagi.com/search?q=%s", "https://search.brave.com/search?q=%s"].map { url in
            guard let rule = RegexRedirectPreference.makeSearchEngineRule(engine: .google, destinationTemplate: url) else {
                throw NSError(domain: "Search engine fixture", code: 1)
            }
            return rule
        }
        expect(conflicts([engines[1]], [engines[0]]), "two destinations for Safari Google searches")
        let verbatim = RegexRedirectPreference.presets.first { $0.id == "google-verbatim-tbs" }!
        let verbGen = G.generateRules(from: "", regexRedirects: [verbatim.rule])
        let verbAllows = try verbGen.rules.filter { $0.action.type == "allow" }.map { try NSRegularExpression(pattern: $0.condition.regexFilter!, options: [.caseInsensitive]) }
        expect(verbatim.rule.replacement == "$1&tbs=li:1" && verbAllows.count == 4
               && verbAllows.contains { rxMatch($0, safariSearch + "&tbs=li:1") } && verbAllows.contains { rxMatch($0, "https://www.google.com/search?q=cats&tbs=qdr:w") }, "verbatim preset")

        // Old Reddit + legacy \b + YouTube Shorts + shorthand classes
        let reddit = RegexRedirectPreference.presets.first { $0.id == "old-reddit" }!
        let rGen = G.generateRules(from: "", regexRedirects: [reddit.rule])
        let rRx = try NSRegularExpression(pattern: rGen.rules.first { $0.action.type == "redirect" }!.condition.regexFilter!, options: [.caseInsensitive])
        let rAllows = try rGen.rules.filter { $0.action.type == "allow" }.map { try NSRegularExpression(pattern: $0.condition.regexFilter!, options: [.caseInsensitive]) }
        expect(rAllows.count == 9 && rxMatch(rRx, "https://www.reddit.com/r/apple/comments/abc/t/") && !rxMatch(rRx, "https://old.reddit.com/r/apple/")
               && rAllows.contains { rxMatch($0, "https://www.reddit.com/media?url=x") } && rAllows.contains { rxMatch($0, "https://www.reddit.com/login") }
               && !rAllows.contains { rxMatch($0, "https://www.reddit.com/r/media/") }, "old-reddit preset")
        let legReddit = G.generateRules(from: "", regexRedirects: [.init(pattern: #"^https?://(?:www\.)?reddit\.com/(.*)$"#, replacement: "https://old.reddit.com/$1", excludePattern: #"^https?://(?:www\.)?reddit\.com/(?:media|poll|gallery|accounts|login|register|verification|api|rpan)\b"#)])
        expect(legReddit.summary.resourceRedirectRules == 1 && legReddit.summary.exceptionRules == 9, "legacy old-reddit \\b")
        webkitRules.append(contentsOf: legReddit.rules)

        let ytGen = G.generateRules(from: "", regexRedirects: [RegexRedirectPreference.presets.first { $0.id == "youtube-shorts-to-watch" }!.rule])
        expectEqual(ytGen.rules.count, 3, "YouTube Shorts 3 branches")
        for sample in ["https://youtube.com/shorts/dQw4w9WgXcQ", "https://www.youtube.com/shorts/dQw4w9WgXcQ?feature=share", "https://m.youtube.com/shorts/dQw4w9WgXcQ"] {
            let match = ytGen.rules.first { rxMatch(try! NSRegularExpression(pattern: $0.condition.regexFilter!, options: [.caseInsensitive]), sample) }!
            let rx = try NSRegularExpression(pattern: match.condition.regexFilter!, options: [.caseInsensitive])
            expectEqual(rx.stringByReplacingMatches(in: sample, range: NSRange(sample.startIndex..., in: sample), withTemplate: "https://www.youtube.com/watch?v=$1"), "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "YT Shorts rewrite")
        }
        let shGen = G.generateRules(from: "", regexRedirects: [.init(pattern: #"^https://example\.com/item/(\d{2,4})/(\w+)$"#, replacement: "https://example.com/p/$1-$2")])
        expectEqual(shGen.rules.count, 1, "shorthand lowering")
        webkitRules.append(contentsOf: shGen.rules)

        // Custom Search Engine builder
        expect(RegexRedirectPreference.searchEngineValidationError(engine: .google, destinationTemplate: "https://searx.example/search?q=") != nil
               && RegexRedirectPreference.searchEngineValidationError(engine: .google, destinationTemplate: "ftp://searx.example/search?q=%s") != nil
               && RegexRedirectPreference.searchEngineValidationError(engine: .google, destinationTemplate: "https://www.google.com/search?client=safari&q=%s") != nil
               && RegexRedirectPreference.searchEngineValidationError(engine: .google, destinationTemplate: "https://searx.example/search?q={searchTerms}") == nil, "search engine validation")
        for t in RegexRedirectPreference.searchEngineTemplates {
            expect(RegexRedirectPreference.searchEngineValidationError(engine: .google, destinationTemplate: t.urlTemplate) == nil, "template \(t.id)")
        }
        let engineCases: [(RegexRedirectPreference.SafariSearchEngine, [String], [String])] = [
            (.google, ["https://www.google.com/search?client=safari&rls=en&q=hello+world&ie=UTF-8", "https://www.google.com/search?q=hello+world&client=safari", "https://www.google.com.hk/search?client=safari&q=hello+world"],
             ["https://www.google.com/", "https://www.google.com/search?q=hello+world&source=hp", "https://www.google.com/search?q=client=safari", "https://www.google.com/search?q=hello+world&client=safari-custom"]),
            (.duckduckgo, ["https://duckduckgo.com/?q=hello+world&t=osx", "https://duckduckgo.com/?t=iphone&q=hello+world&ia=web", "https://duckduckgo.com/?q=hello+world&t=ipad"], ["https://duckduckgo.com/", "https://duckduckgo.com/?q=hello+world&t=h_&ia=web"]),
            (.bing, ["https://www.bing.com/search?q=hello+world&form=APMCS1&PC=APPL", "https://www.bing.com/search?form=APIPH1&q=hello+world", "https://www.bing.com/search?q=hello+world&form=APIPA1"], ["https://www.bing.com/", "https://www.bing.com/search?q=hello+world&form=QBLH"]),
            (.yahoo, ["https://search.yahoo.com/search?p=hello+world&fr=aaplw", "https://fr.search.yahoo.com/search?fr=iphone&p=hello+world", "https://search.yahoo.co.jp/search?p=hello+world&fr=applep1"], ["https://www.yahoo.com/", "https://search.yahoo.com/search?p=hello+world&fr=yfp-t"]),
            (.ecosia, ["https://www.ecosia.org/search?method=index&q=hello+world&tts=st_asaf_macos", "https://www.ecosia.org/search?tts=st_asaf_iphone&q=hello+world"], ["https://www.ecosia.org/", "https://www.ecosia.org/search?q=hello+world"]),
        ]
        for (engine, shouldMatch, shouldSkip) in engineCases {
            let rule = RegexRedirectPreference.makeSearchEngineRule(engine: engine, destinationTemplate: "https://searx.example/search?q=%s")!
            let eg = G.generateRules(from: "", regexRedirects: [rule])
            // Safari address-bar search redirects bypass DNR (Safari breaks the address bar after the first search with DNR redirects)
            // and run via background tabs.update using safariAddressBarRedirectEntries instead.
            expect(rule.isDocumentOnly && rule.isSafariAddressBarSearchRedirect && rule.replacement == "https://searx.example/search?q=$1" && eg.rules.isEmpty, "\(engine.rawValue) bypasses DNR")
            let entries = RegexRedirectPreference.safariAddressBarRedirectEntries(from: [rule])
            expect(entries.count == 1, "\(engine.rawValue) entry count")
            let patterns = entries[0]["patterns"] as? [String] ?? []
            expect(patterns.count >= 2, "\(engine.rawValue) patterns")
            for u in shouldMatch {
                let m = patterns.first { rxMatch(try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]), u) }!
                let rx = try NSRegularExpression(pattern: m, options: [.caseInsensitive])
                expectEqual(rx.stringByReplacingMatches(in: u, range: NSRange(u.startIndex..., in: u), withTemplate: rule.replacement), "https://searx.example/search?q=hello+world", "\(engine.rawValue) match")
            }
            for u in shouldSkip {
                expect(!patterns.contains { rxMatch(try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]), u) }, "\(engine.rawValue) skip \(u)")
            }
        }
        verifyWebKitCompilesRegexFilters(webkitRules)

        // No bare TLD collision blowup on host-less $redirect
        let doms = (["imdb.com"] + (1...30).map { "stream-\($0).com" }).joined(separator: "|")
        var tldLines = ["*$media,redirect=noopmp3-0.1s,domain=\(doms),3p", "@@||media-imdb.com^$media,domain=imdb.com", "@@||sub-media.example^$media,domain=m.imdb.com"]
        for i in 0..<1500 { tldLines.append("@@||cdn-\(i).example.com^$media,domain=unrelated-\(i).com|other-\(i).com") }
        let t0 = Date()
        let tldGen = G.generateRules(from: "", redirectSources: [tldLines.joined(separator: "\n")])
        expect(tldGen.rules.filter { $0.action.type == "allow" }.count == 2 && Date().timeIntervalSince(t0) < 2.0, "no bare-TLD blowup")

        // Saved rules: compatibility exceptions, extraction cache format bumps, scoped lists
        let container = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-redirect-dnr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let testFile = container.appendingPathComponent("Test.txt")
        let filter = FilterList(name: "Test", url: URL(string: "https://example.com/Test.txt")!, category: .ads, isSelected: true)
        func savedRules(filters: [FilterList] = [filter], disabled: [String] = []) throws -> [Rule] {
            _ = try G.saveRules(for: filters, disabledSites: disabled, blockedCount: false, groupIdentifier: "unused", containerURL: container)
            return try JSONDecoder().decode([Rule].self, from: Data(contentsOf: container.appendingPathComponent(G.rulesFilename)))
        }
        try """
        ||scdn.co/audio/$media,redirect=noop-1s.mp4:10,domain=open.spotify.com
        ||scdn.co/mp3-ad/$media,redirect=noop-1s.mp4:10,domain=open.spotify.com
        ||adstudio-assets.scdn.co^$media,redirect=noop-1s.mp4:10,domain=open.spotify.com
        ||cdn.example/lib.js$script,redirect=noopjs
        @@||cdn.example^
        """.write(to: testFile, atomically: true, encoding: .utf8)
        expect(try savedRules().filter { $0.action.redirect?.extensionPath != nil }.isEmpty, "Spotify compatibility exceptions")

        let cacheURL = container.appendingPathComponent("dnr-extraction-cache.json")
        var cache = try JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as! [String: [String: Any]]
        cache["Test.txt"]!["redirectLines"] = (cache["Test.txt"]!["redirectLines"] as! String).replacingOccurrences(of: "@@||cdn.example^\n", with: "")
        cache["Test.txt"]!["redirectFormat"] = nil
        try JSONSerialization.data(withJSONObject: cache).write(to: cacheURL)
        expect(try savedRules(disabled: ["off.example"]).filter { $0.action.redirect?.extensionPath != nil }.isEmpty, "older extraction cache rescanned")

        let trustedBuiltIn = FilterList(name: "Test", url: URL(string: "https://ublockorigin.github.io/uAssets/filters/filters.txt")!, category: .ads, isSelected: true)
        let trustedInline = FilterList(name: "Inline", url: URL(string: "wblock://userlist/test")!, category: .custom, isCustom: true, isSelected: true)
        let untrustedCustom = FilterList(name: "UntrustedCustom", url: URL(string: "https://example.com/UntrustedCustom.txt")!, category: .custom, isCustom: true, isSelected: true)
        try """
        /^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/cdn\\.example\\/app\\.js$/$uritransform=//https:\\/\\/attacker.example\\/evil.js/
        ||ads.example/tag.js$script,redirect=noopjs
        """.write(to: testFile, atomically: true, encoding: .utf8)
        let untrustedSaved = try savedRules()
        expect(untrustedSaved.allSatisfy { $0.action.redirect?.regexSubstitution == nil },
               "untrusted list must not emit $uritransform redirects")
        expect(untrustedSaved.contains { $0.condition.urlFilter == "||ads.example/tag.js" && $0.action.redirect?.extensionPath != nil },
               "untrusted list keeps bundled static $redirect rules")

        let trustedSaved = try savedRules(filters: [trustedBuiltIn])
        expect(trustedSaved.contains { $0.action.redirect?.regexSubstitution == "https://kittygr.am/\\1" },
               "trusted built-in list emits $uritransform redirects (and invalidates cache on trust change)")

        try "/^https:\\/\\/(?:www\\.)?inline\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/clean.example\\/$1/\n".write(
            to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: trustedInline)),
            atomically: true, encoding: .utf8
        )
        expect(try savedRules(filters: [trustedInline]).contains { $0.action.redirect?.regexSubstitution == "https://clean.example/\\1" },
               "trusted inline user list emits $uritransform redirects")

        // Untrusted lists must not badfilter or add exceptions to a trusted list's $uritransform.
        try """
        /^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/,badfilter
        @@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform
        """.write(
            to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: untrustedCustom)),
            atomically: true, encoding: .utf8
        )
        let combinedTrustedAndUntrusted = try savedRules(filters: [trustedBuiltIn, untrustedCustom])
        expect(combinedTrustedAndUntrusted.contains { $0.action.redirect?.regexSubstitution == "https://kittygr.am/\\1" }
               && !combinedTrustedAndUntrusted.contains { $0.action.type == "allow" && $0.condition.regexFilter?.contains("instagram") == true },
               "untrusted list cannot badfilter or exempt trusted $uritransform rules")

        try "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n".write(to: testFile, atomically: true, encoding: .utf8)
        _ = try savedRules(filters: [trustedBuiltIn])
        var c2 = try JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as! [String: [String: Any]]
        c2["Test.txt"]!["redirectLines"] = ""; c2["Test.txt"]!["redirectFormat"] = 2
        try JSONSerialization.data(withJSONObject: c2).write(to: cacheURL)
        try? FileManager.default.removeItem(at: container.appendingPathComponent("dnr-generation-state.json"))
        expectEqual(try savedRules(filters: [trustedBuiltIn]).first?.action.redirect?.regexSubstitution, "https://kittygr.am/\\1", "format 2 rescanned for uritransform")

        try "@@||cdn.example^$script\n".write(to: container.appendingPathComponent("Scoped.txt"), atomically: true, encoding: .utf8)
        var scoped = FilterList(name: "Scoped", url: URL(string: "https://example.com/Scoped.txt")!, category: .ads, isSelected: true)
        scoped.onlySelectedSites = true; scoped.selectedSites = ["site.example"]
        try "||cdn.example/lib.js$script,redirect=noopjs\n".write(to: testFile, atomically: true, encoding: .utf8)
        expect(try savedRules(filters: [filter, scoped]).contains { $0.condition.urlFilter == "||cdn.example/lib.js" && $0.action.redirect?.extensionPath != nil }, "scoped list exception not global")

        // Compatibility redirect-rule exceptions for adblock-tester.com, checkadblock.ru, adblock.turtlecute.org
        try "||googletagmanager.com/gtag/js$script,xhr,redirect=googletagmanager_gtm.js:5\n||doubleclick.net^$xhr,redirect=noop.txt\n||pagead2.googlesyndication.com^$xhr,redirect=noop.js\n".write(to: testFile, atomically: true, encoding: .utf8)
        let compat = try savedRules()
        let gtm = compat.first { $0.condition.urlFilter == "||googletagmanager.com/gtag/js" }!
        let dc = compat.first { $0.condition.urlFilter == "||doubleclick.net^" }!
        let gs = compat.first { $0.condition.urlFilter == "||pagead2.googlesyndication.com^" }!
        expectEqual(gtm.condition.excludedDomains, ["adblock-tester.com", "checkadblock.ru"], "gtm exclusions")
        expectEqual(dc.condition.excludedDomains, ["adblock.turtlecute.org"], "doubleclick exclusions")
        expectEqual(gs.condition.excludedDomains, ["adblock-tester.com", "adblock.turtlecute.org", "checkadblock.ru"], "googlesyndication exclusions")
        expectEqual(G.carveOutLine(for: gs), "@@||pagead2.googlesyndication.com^$xmlhttprequest,domain=~adblock-tester.com|~adblock.turtlecute.org|~checkadblock.ru,important", "compat carve-out")
    }

    private static func verifyWebKitCompilesRegexFilters(_ rules: [Rule]) {
        #if canImport(WebKit)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-wk-dnr-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let store = WKContentRuleListStore(url: dir) else { fail("WKContentRuleListStore init") }
        let items: [[String: Any]] = rules.compactMap { rule in
            guard let rx = rule.condition.regexFilter else { return nil }
            var trigger: [String: Any] = ["url-filter": rx]
            if rule.condition.isUrlFilterCaseSensitive == true { trigger["url-filter-is-case-sensitive"] = true }
            let action: [String: Any] = rule.action.redirect?.regexSubstitution.map { ["type": "redirect", "redirect": ["regex-substitution": $0]] } ?? ["type": "ignore-previous-rules"]
            return ["trigger": trigger, "action": action]
        }
        let json = String(data: try! JSONSerialization.data(withJSONObject: items), encoding: .utf8)!
        var compileError: Error?; var done = false
        DispatchQueue.main.async {
            store.compileContentRuleList(forIdentifier: "dnr-batch", encodedContentRuleList: json) { _, err in compileError = err; done = true }
        }
        while !done { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
        if let compileError { fail("WebKit rejected regexFilter batch: \(compileError.localizedDescription)") }
        #endif
    }
}
