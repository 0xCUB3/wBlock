import Foundation
#if canImport(WebKit)
import WebKit
#endif
@testable import wBlockCoreService

// Consolidated DNR rule suite: $removeparam generation/cleaning/paging/cache,
// blocked-count DNR rules, DNR generation state & flock/suspension behavior,
// and $redirect / $uritransform / RegexRedirectPreference + WebKit regex verification.

private func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }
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
            ("||example.com^$removeparam", url, "https://example.com/"), ("$removeparam=|", url, "https://example.com/"),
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

        expectEqual(G.generateRules(from: "$removeparam=x\n@@/subscribe?$doc,removeparam=x").rules.first { $0.action.type == "allow" }?.condition.urlFilter, "/subscribe?", "DNR exception urlFilter")
        expectEqual(G.parseRule("a$b$removeparam=x$y")?.pattern, "a$b", "removeparam options start at first valid $")
        expect(G.parseRule("removeparam" + String(repeating: "$", count: 100_000)) == nil, "linear removeparam $ scan")
        // Grouped literal page selectors, >16KB URL cap, and ReDoS bounds (NYLJF7YQ, U1T9G3S0)
        clean("$removeparam=x\n||example.com^$removeparam=x\n$removeparam=y", "https://example.com/?x=1&y=2&z=3&x", "https://example.com/?z=3")
        clean("$removeparam=~keep\n$removeparam=~id", "https://example.com/?keep=1&id=2#x", "https://example.com/#x")
        let overlongURL = "https://example.com/?" + String(repeating: "a=1&", count: 5_000) + "utm_source=x"
        clean("$removeparam=utm_source", overlongURL, overlongURL)
        let run = String(repeating: "a", count: 28)
        let slowPage = "https://example.com/\(run)?x=1", slowQuery = "https://example.com/?\(run)!=1&x=1"
        clean("/\\/(a+)+\\?$/$removeparam=y\n$removeparam=x", slowPage, slowPage)
        clean("$removeparam=x\n@@/\\/(a+)+\\?$/$removeparam", slowPage, slowPage)
        clean("$removeparam=/^(a+)+$/\n$removeparam=x", slowQuery, slowQuery)
        clean("$removeparam=~/^(a+)+$/", slowQuery, slowQuery)
        let ways = String(repeating: "(a|a)", count: 26), repName = String(repeating: "a", count: 26)
        let slowName = G.generateRules(from: "$removeparam=/^\(ways)b/\n$removeparam=\(repName)b\n$removeparam=\(repName)c")
        expect(slowName.rules.count == 2 && slowName.summary.skippedRules == 1, "bounded NameVocabulary regex")
        // Value-specific & entity-only $removeparam exceptions (HE91265D, U5NQULIZ)
        expectEqual(G.generateRules(from: "$removeparam=x\n@@$removeparam=zzz").rules.map(\.action.type), ["redirect"], "unused value exception emits no allow")
        let subEx = G.generateRules(from: "$removeparam=x\n@@||example.com^$removeparam=x\n$removeparam=y").rules
        expect(subEx.count == 2 && subEx.allSatisfy { $0.action.type == "redirect" }
               && subEx.first { $0.condition.urlFilter == "^x=" }?.condition.excludedRequestDomains == ["example.com"]
               && subEx.first { $0.condition.urlFilter == "^y=" }?.condition.excludedRequestDomains == nil, "host value exception narrows only its param")
        for line in ["@@$removeparam,to=shop.*", "@@$removeparam,domain=shop.*", "@@$removeparam,domain=bank.example|shop.*",
                     "@@$removeparam,domain=/shop\\..*/", "@@|https://$removeparam,domain=shop.*"] {
            let r = G.generateRules(from: "$removeparam=utm_source\n" + line).rules
            expect(!r.contains { $0.action.type == "allow" && $0.condition.urlFilter == nil && $0.condition.domains == nil && $0.condition.initiatorDomains == nil && $0.condition.requestDomains == nil },
                   "no global allow for \(line)")
        }
        // Unicode domain punycoding in page evaluator & DNR (SO2F93CE)
        let idnURL = "https://xn--bcher-kva.example/order?ref=1234"
        for rule in ["$removeparam=ref,domain=~bücher.example", "$removeparam=ref,to=~bücher.example",
                     "$removeparam=ref,domain=example,denyallow=bücher.example",
                     "$removeparam=ref\n@@$removeparam=ref,domain=bücher.example",
                     "$removeparam=ref\n@@||bücher.example^$removeparam=ref"] {
            clean(rule, idnURL, idnURL)
        }
        expectEqual(G.generateRules(from: "$removeparam=ref,domain=bücher.example").rules.first?.condition.domains, ["xn--bcher-kva.example"], "punycode DNR removeparam domain")
        expectEqual(G.generateRules(from: "||snappfood.ir^$xhr,1p,method=get,removeparam=deviceType").rules.first?.condition.requestMethods, ["get"], "method condition")
        expect(!G.generateRules(from: "||hktvmall.com/yuicombo?$script,removeparam=/_ui/shared/common/js/analytics/with-intersection-track.js").rules.isEmpty, "slash-prefixed literal")
        let entityEx = G.generateRules(from: "$removeparam=x\n@@/search-redirection$doc,removeparam,domain=audible.*")
        expect(entityEx.rules.count == 2 && entityEx.rules[0].action.type == "redirect" && entityEx.rules[1].condition.urlFilter == "/search-redirection", "entity exception")

        let dnr = G.generateRules(from: "$removeparam=x\n||example.org^$removeparam\n||api.example^$xhr,3p,removeparam=y\n$removeparam=z,~doc")
        expect(dnr.summary.skippedRules == 0 && dnr.rules.count == 4 && dnr.rules[1].action.redirect?.transform?.query == ""
               && dnr.rules[2].condition.domainType == "thirdParty" && dnr.rules[2].condition.resourceTypes == ["xmlhttprequest"]
               && dnr.rules[3].condition.resourceTypes?.contains("main_frame") == false, "DNR types/scopes")
        expect(G.generateRules(from: "$removeparam=x\n$removeparam=x,badfilter").rules.isEmpty, "badfilter")
        let regexPair = "@@/subscribe?$removeparam=/^utm_/\r\n$removeparam=/^utm_/"
        let paired = G.generateRules(from: regexPair)
        expect(paired.rules.first?.action.type == "allow" && paired.rules.count > 1, "exception before regex transform")
        let disabled = G.generateRules(from: regexPair + "\n$badfilter,removeparam=/^utm_/")
        expect(disabled.rules.isEmpty && disabled.summary.skippedRules == 0, "disabled regex leaves no orphan allow")
        let rx = G.generateRules(from: "$doc,removeparam=/^utm_.*$/i")
        expect(rx.rules.count == 19 && rx.rules.allSatisfy { $0.condition.urlFilter?.hasPrefix("^utm_") == true }, "utm regex expansion")
        expect(G.generateRules(from: "$removeparam=/^amp=true$/").rules.isEmpty && G.generateRules(from: "$removeparam=x,domain=~transfernow.*").rules.isEmpty, "page-only rules omitted from DNR")
        let pat = G.generateRules(from: "/example\\.com/$removeparam=x").rules.first
        expect(pat?.condition.regexFilter == "example\\.com" && pat?.condition.urlFilter == nil, "URL regex preserved")
        expect(G.generateRules(from: "/\(String(repeating: "a", count: 5_000))/$removeparam=x").rules.isEmpty, "overlong removeparam regex rejected")
        let scoped = G.generateRules(from: "$removeparam=x,domain=page.example|~except.example,to=target.example|~except-target.example").rules.first
        expect(scoped?.condition.domains == ["page.example"] && scoped?.condition.excludedRequestDomains == ["except-target.example"], "dual domain scope")

        // Budget pressure & priority ordering
        let cap = G.maxGeneratedRules
        let bulk = (0..<cap + 1).map { "||site\($0).example^$removeparam=p\($0)" }.joined(separator: "\n")
        let trunc = G.generateRules(
            from: bulk + "\n@@||site0.example^$removeparam",
            redirectSources: ["/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform\n"],
            disabledSites: ["disabled.example"]
        )
        expect(trunc.rules.count == cap && trunc.summary.truncatedRules > 0
               && trunc.rules.contains { $0.action.type == "allow" && $0.priority == 10_000 }
               && trunc.rules.contains { $0.action.type == "allow" && $0.priority == 12_000 }
               && trunc.rules.contains { $0.action.redirect?.regexSubstitution == "https://kittygr.am/\\1" }
               && trunc.rules.map(\.id) == Array(G.ruleIDBase..<G.ruleIDBase + cap), "bounded DNR generation")
        _ = try JSONEncoder().encode(trunc.rules)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-rp-dnr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let generated = G.generateRules(from: "$removeparam=utm_source\n||example.com^$removeparam=fbclid").rules
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
        try FilterArtifactStorage.write(enc.encode(generated), to: root.appendingPathComponent(G.rulesFilename))
        func loadRP(_ dir: URL = root, offset: Int = 0, limit: Int = 250, known: String? = nil) -> [String: Any] {
            G.loadRulesPayload(containerURL: dir, offset: offset, limit: limit, knownVersion: known)
        }
        let p0 = loadRP(), ver = p0["version"] as? String ?? ""
        expect((p0["ok"] as? Bool) == true && !ver.isEmpty && (p0["rules"] as? [[String: Any]])?.count == generated.count && p0["unchanged"] == nil, "initial load")
        let unch = loadRP(known: ver)
        expect((unch["unchanged"] as? Bool) == true && (unch["rules"] as? [[String: Any]])?.isEmpty == true && (unch["count"] as? Int) == generated.count, "knownVersion unchanged")
        expect((loadRP(known: "stale")["rules"] as? [[String: Any]])?.count == generated.count && loadRP(known: "stale")["unchanged"] == nil, "stale returns full")
        let off = loadRP(offset: 1, known: ver)
        expect((off["rules"] as? [[String: Any]])?.count == generated.count - 1 && off["unchanged"] == nil && !G.hasCachedParsedRules, "offset>0 slices & releases RAM")

        let coldDir = root.appendingPathComponent("cold", isDirectory: true)
        try FileManager.default.createDirectory(at: coldDir, withIntermediateDirectories: true)
        try FilterArtifactStorage.write(enc.encode(generated), to: coldDir.appendingPathComponent(G.rulesFilename))
        expect((loadRP(coldDir, known: ver)["unchanged"] as? Bool) == true && !G.hasCachedParsedRules && G.savedRulesCount(containerURL: coldDir) == generated.count && !G.hasCachedParsedRules, "cold hit skips parse")
        expect((loadRP(coldDir, limit: 1)["rules"] as? [[String: Any]])?.count == 1 && G.hasCachedParsedRules, "non-final retains cache")
        expect((loadRP(coldDir, offset: 1, limit: generated.count)["rules"] as? [[String: Any]])?.count == generated.count - 1 && !G.hasCachedParsedRules, "final page clears cache")

        let corruptDir = root.appendingPathComponent("corrupt", isDirectory: true); try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let badData = Data("{not-json".utf8); try FilterArtifactStorage.write(badData, to: corruptDir.appendingPathComponent(G.rulesFilename))
        expect((loadRP(corruptDir, known: DigestSupport.sha256Hex(badData))["ok"] as? Bool) == false && !G.hasCachedParsedRules, "corrupt JSON fails")
        let emptyVer = G.emptyRulesPayload(offset: 0, limit: 250)["version"] as? String ?? ""
        expect((G.emptyRulesPayload(offset: 0, limit: 250, knownVersion: emptyVer)["unchanged"] as? Bool) == true, "empty knownVersion")

        let raceFile = root.appendingPathComponent("race.json")
        let rData1 = try enc.encode(G.generateRules(from: "$removeparam=utm_source").rules)
        let rV2 = G.generateRules(from: "$removeparam=utm_source\n||example.com^$removeparam=fbclid").rules, rData2 = try enc.encode(rV2)
        try FilterArtifactStorage.write(rData1, to: raceFile)
        let cache = G.SavedRuleFileCache()
        expect(cache.loadHeader(at: raceFile) != nil, "initial header")
        let cachedHdr = cache.loadHeader(at: raceFile)!; expect(cachedHdr.rawData == nil, "cached header omits rawData")
        try FilterArtifactStorage.write(rData2, to: raceFile)
        let reparsed = cache.ruleIndex(at: raceFile, header: cachedHdr.header, rawData: nil)
        expect(reparsed?.header.version == DigestSupport.sha256Hex(rData2) && reparsed?.ranges.count == rV2.count, "detects concurrent rewrite")

        let sidecarDir = root.appendingPathComponent("sidecar", isDirectory: true)
        try FileManager.default.createDirectory(at: sidecarDir, withIntermediateDirectories: true)
        let noSidecarURL = sidecarDir.appendingPathComponent("no-sidecar.json")
        try FilterArtifactStorage.write(rData2, to: noSidecarURL)
        expect(G.SavedRuleFileCache().loadHeader(at: noSidecarURL)?.header.count == rV2.count
               && !FileManager.default.fileExists(atPath: noSidecarURL.appendingPathExtension("meta").path),
               "cold loadHeader without sidecar stays read-only")

        let sidecarDir2 = sidecarDir.appendingPathComponent("with-meta", isDirectory: true)
        try FileManager.default.createDirectory(at: sidecarDir2, withIntermediateDirectories: true)
        let rpURL = sidecarDir2.appendingPathComponent(G.rulesFilename)
        try G.writeRuleFile(rData2, count: rV2.count, to: rpURL)
        let freshCache = G.SavedRuleFileCache()
        let sidecarHdr = freshCache.loadHeader(at: rpURL)
        expect(sidecarHdr?.header.count == rV2.count && sidecarHdr?.rawData == nil, "cold loadHeader reads sidecar without full-file mmap")
    }

    private static func testBlockedCountRules() throws {
        let list = "||tracker.example^\n||third.example^$third-party\n||scripted.example^$script\n||plugin.example^$object\n||sited.example^$domain=a.example\n||path.example/pixel.gif\n||parent.example^\n||sub.parent.example^\n||global-ex.example^\n@@||global-ex.example/allowed.js\n||scoped-ex.example^\n@@||scoped-ex.example/x.js$domain=shop.example|store.example\n||bad.example^\n||bad.example^$badfilter\n||cosmetic-ex.example^\n@@||cosmetic-ex.example^$elemhide\n@@||pagewide.example^$document\n@@*$script,third-party,domain=filemoon.*|good.example\n@@|http$script,domain=mylink.*\n||popup-ex.example^\n@@||popup-ex.example^$popup\n||transform-ex.example^\n@@||transform-ex.example^$doc,uritransform\n@@/^https:\\/\\/transform-ex\\.example\\/specific/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n@@/js/ads.js|$script,domain=~x.example"
        let rules = G.generateBlockedCountRules(from: G.extractBlockedCountLines(from: list), disabledSites: ["Disabled.example"])
        let blocks = rules.filter { $0.action.type == "block" }, allows = rules.filter { $0.action.type == "allow" }
        let hosts = Set(blocks.flatMap { $0.condition.requestDomains ?? [] }), filters = Set(blocks.compactMap(\.condition.urlFilter))
        func hasAllow(_ f: String?, on d: [String]?) -> Bool { allows.contains { $0.condition.urlFilter == f && $0.condition.domains == d } }

        expect(hosts.isSuperset(of: ["tracker.example", "parent.example", "global-ex.example", "cosmetic-ex.example", "popup-ex.example", "transform-ex.example"])
               && !hosts.contains("sub.parent.example") && !hosts.contains("sited.example") && !filters.contains { $0.contains("sited") } && !hosts.contains("bad.example")
               && filters.contains("||path.example/pixel.gif") && blocks.contains { $0.condition.urlFilter == "||scripted.example^" && $0.condition.resourceTypes == ["script"] }
               && blocks.contains { $0.condition.requestDomains?.contains("third.example") == true && $0.condition.domainType == "thirdParty" }
               && !blocks.contains { $0.condition.urlFilter == "||plugin.example^" || $0.condition.requestDomains?.contains("plugin.example") == true }
               && G.generateRules(from: "||plugin.example^$removeparam=x,object", disabledSites: []).rules.isEmpty, "blocked-count & object rules")
        expect(hasAllow("||global-ex.example/allowed.js", on: nil) && hasAllow("||scoped-ex.example/x.js", on: ["shop.example", "store.example"]) && hasAllow("/js/ads.js|", on: nil)
               && !allows.contains { $0.condition.urlFilter?.contains("cosmetic-ex") == true || $0.condition.urlFilter?.contains("popup-ex") == true || $0.condition.urlFilter?.contains("transform-ex") == true }
               && !allows.contains { ["*", "|http"].contains($0.condition.urlFilter ?? "") && $0.condition.domains == nil }, "allow scoping & filtering")
        let mixed = G.extractBlockedCountLines(from: "@@*$document,domain=news.example|~sub.news.example\n@@*$to=cdn.example\n||malformed..example^")
        expect(mixed.contains("S\tnews.example") && mixed.contains("E\tcdn.example") && !mixed.contains("malformed"), "mixed domain and destination exceptions")
        let docForms = G.generateBlockedCountRules(from: G.extractBlockedCountLines(from: "||cdn.example^$important\n@@|https://shop.test/$document\n@@/^https:\\/\\/shop2\\.test\\//$document\n@@||bücher.test^$document"))
        expect(Set(docForms.filter { $0.action.type == "allow" }.flatMap { $0.condition.domains ?? [] }).isSuperset(of: ["shop.test", "shop2.test", "xn--bcher-kva.test"]), "URL/regex/Unicode $document exceptions keep allow")
        let escStart = Date()
        expect(G.extractBlockedCountLines(from: "@@/" + String(repeating: "\\/$", count: 200_000) + "\n").isEmpty && Date().timeIntervalSince(escStart) < 2.0, "linear escaped /$ scan")
        expect(G.generateRules(from: "||plugin.example^$removeparam=x,~object", disabledSites: []).rules.count == 1, "negative object type")
        expectEqual(Set(allows.filter { $0.condition.urlFilter == nil && $0.condition.requestDomains == nil }.flatMap { $0.condition.domains ?? [] }), ["disabled.example", "pagewide.example", "good.example"], "page-wide allows")
        expect(rules.allSatisfy { $0.priority == G.blockedCountPriority && $0.condition.excludedDomains == nil }
               && rules.prefix(allows.count).allSatisfy { $0.action.type == "allow" }
               && rules.enumerated().allSatisfy { $0.element.id == G.blockedCountRuleIDBase + $0.offset }, "priority, order, IDs")
        let rp = G.generateRules(from: "$removeparam=utm_source\n@@||a.example^$removeparam=utm_source\n||b.example^$removeparam=fbclid,important", disabledSites: ["off.example"]).rules
        expect(!rp.isEmpty && rp.allSatisfy { $0.priority > G.blockedCountPriority }, "removeparam outranks counting")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-bc-dnr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try G.saveBlockedCountRules(rules, containerURL: root)
        func loadBC(_ dir: URL? = root, enabled: Bool = true, offset: Int = 0, limit: Int = 1_000, known: String? = nil) -> [String: Any] {
            G.loadBlockedCountRulesPayload(containerURL: dir, enabled: enabled, offset: offset, limit: limit, knownVersion: known)
        }
        let full = loadBC(), ver = full["version"] as? String ?? ""
        expect(!ver.isEmpty && (full["rules"] as? [[String: Any]])?.count == rules.count && full["unchanged"] == nil, "full blocked-count")
        let unch = loadBC(known: "true:\(ver)")
        expect((unch["unchanged"] as? Bool) == true && (unch["rules"] as? [[String: Any]])?.isEmpty == true && (unch["count"] as? Int) == rules.count, "enabled unchanged")
        expect((loadBC(known: "false:")["rules"] as? [[String: Any]])?.count == rules.count && loadBC(known: "false:")["unchanged"] == nil, "toggled on")
        let disUnch = loadBC(enabled: false, known: "false:")
        expect((disUnch["unchanged"] as? Bool) == true && (disUnch["count"] as? Int) == 0, "disabled unchanged")
        expect(loadBC(enabled: false, known: "true:\(ver)")["unchanged"] == nil && !G.hasCachedParsedBlockedCountRules, "disabled changed & cache clear")

        let coldDir = root.appendingPathComponent("cold", isDirectory: true)
        try FileManager.default.createDirectory(at: coldDir, withIntermediateDirectories: true); try G.saveBlockedCountRules(rules, containerURL: coldDir)
        expect((loadBC(coldDir, known: "true:\(ver)")["unchanged"] as? Bool) == true && !G.hasCachedParsedBlockedCountRules, "cold hit skips parse")
        expect((loadBC(coldDir, limit: 1)["rules"] as? [[String: Any]])?.count == 1 && G.hasCachedParsedBlockedCountRules, "page 0 caches")
        expect((loadBC(coldDir, offset: 1, limit: rules.count)["rules"] as? [[String: Any]])?.count == rules.count - 1 && !G.hasCachedParsedBlockedCountRules, "final page clears")
        let budgetDir = root.appendingPathComponent("budget", isDirectory: true)
        try FileManager.default.createDirectory(at: budgetDir, withIntermediateDirectories: true)
        let budgetRules: [Rule] = (0..<25).map { i in
            var cond = G.RuleCondition()
            cond.requestDomains = (0..<1_000).map { "d\(i)-\($0).example" }
            return Rule(id: G.blockedCountRuleIDBase + i, priority: G.blockedCountPriority, action: G.RuleAction(type: "block", redirect: nil), condition: cond)
        }
        try G.saveBlockedCountRules(budgetRules, containerURL: budgetDir)
        let budgetP0 = loadBC(budgetDir, limit: 1_000)
        expect((budgetP0["rules"] as? [[String: Any]])?.count == 20 && (budgetP0["count"] as? Int) == 25 && G.hasCachedParsedBlockedCountRules, "multi-batch domainBudget caps page at 20,000 domains")
        let budgetP1 = loadBC(budgetDir, offset: 20, limit: 1_000)
        expect((budgetP1["rules"] as? [[String: Any]])?.count == 5 && !G.hasCachedParsedBlockedCountRules, "remaining domainBudget page clears cache")
        try FilterArtifactStorage.write(Data("{not-json".utf8), to: coldDir.appendingPathComponent(G.blockedCountRulesFilename))
        expect(loadBC(coldDir)["ok"] as? Bool == false && loadBC(nil)["ok"] as? Bool == false, "corrupt/unavailable counters fail closed")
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
               && decodedDS[0].condition.requestDomains == ["a.example"] && decodedDS[0].condition.resourceTypes == ["main_frame"]
               && decodedDS[2].condition.requestDomains == ["b.example"] && decodedDS[2].condition.resourceTypes == ["main_frame"], "disabled site rules deterministic & main_frame only")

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
        let list = "||ads.example/tag.js$script,redirect=noopjs,domain=site.example|other.*\n||cdn.example/a.js$redirect=noop.js:5\n||api.example/x$xhr,redirect=nooptext,important\n||gone.example/x.js$script,redirect=noopjs\n||gone.example/x.js$script,redirect=noopjs,badfilter\n||excepted.example/y.js$script,redirect=noopjs\n@@||excepted.example^$redirect\n||unknown.example/z$redirect=does-not-exist\n$script,redirect=noopjs\n/regex\\.js/$script,redirect=noopjs\n||weird.example/w$script,popup,redirect=noopjs\n||blocked.example/sdk.js$script,redirect-rule=noopjs\n||blocked.example^\n||loose.example/sdk.js$script,redirect-rule=noopjs\n||holed.example/sdk.js$script,redirect-rule=noopjs\n||holed.example^\n@@||holed.example/sdk.js$domain=x.example\n||gpt.example/gpt.js$script,redirect=noopjs\n@@||gpt.example/gpt.js$script,redirect=noopjs,domain=news.example\n||scoped.example/s.js$script,redirect=noopjs,domain=a.example|b.example\n@@||scoped.example^$redirect,domain=a.example\n@@*$redirect-rule,domain=elsewhere.example"
        let lines = G.extractRedirectLines(from: list + "\n||unrelated.example^\n")
        expect(!lines.contains("unrelated.example") && lines.contains("||blocked.example^"), "redirect extraction")
        let gen = G.generateRules(from: "", redirectSources: [lines], disabledSites: ["off.example"])
        for types in ["script,object", "~object", "script,object-subrequest"] {
            expect(G.generateRules(from: "", redirectSources: [G.extractRedirectLines(from: "||cdn.example/a.js$script,redirect=noopjs\n@@||cdn.example^$\(types)")], disabledSites: []).rules.isEmpty, "object exception retains scripts")
        }
        let byFilter = Dictionary(gen.rules.filter { $0.action.redirect?.extensionPath != nil }.map { ($0.condition.urlFilter ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        expectEqual(Set(byFilter.keys), ["||ads.example/tag.js", "||cdn.example/a.js", "||api.example/x", "||blocked.example/sdk.js", "||gpt.example/gpt.js", "||scoped.example/s.js"], "supported redirects")
        expectEqual(gen.summary.resourceRedirectRules, 6, "redirect count")
        let gpt = byFilter["||gpt.example/gpt.js"]!, ads = byFilter["||ads.example/tag.js"]!
        expect(gpt.condition.excludedDomains == ["elsewhere.example", "news.example"] && G.carveOutLine(for: gpt) == "@@||gpt.example/gpt.js$script,domain=~elsewhere.example|~news.example,important"
               && byFilter["||scoped.example/s.js"]!.condition.domains == ["b.example"] && byFilter["||scoped.example/s.js"]!.condition.excludedDomains == nil, "exception subtraction")
        expect(ads.action.redirect?.extensionPath == "/redirects/noopjs.js" && ads.condition.domains == ["site.example"] && ads.condition.resourceTypes == ["script"] && ads.priority == 15_000
               && byFilter["||cdn.example/a.js"]!.condition.resourceTypes == ["script", "xmlhttprequest"] && byFilter["||api.example/x"]!.action.redirect?.extensionPath == "/redirects/nooptext.txt"
               && byFilter["||api.example/x"]!.priority == 15_100 && G.carveOutLine(for: ads) == "@@||ads.example/tag.js$script,domain=site.example,important"
               && gen.rules.contains { $0.priority == 20_000 && $0.condition.domains == ["off.example"] && $0.condition.resourceTypes == nil }, "redirect fields & carve-outs")

        let now = Date(), good = G.RedirectStatus(installedRedirects: 4, hostAccess: true, privateAccess: true, reportedAt: now, version: "current")
        var noHost = good; noHost.hostAccess = false; var noPriv = good; noPriv.privateAccess = nil; var fewer = good; fewer.installedRedirects = 3
        expect(G.carveOutsAllowed(status: good, version: "current", redirectCount: 4, now: now)
               && !G.carveOutsAllowed(status: good, version: "different", redirectCount: 4, now: now)
               && !G.carveOutsAllowed(status: noHost, version: "current", redirectCount: 4, now: now)
               && !G.carveOutsAllowed(status: noPriv, version: "current", redirectCount: 4, now: now)
               && !G.carveOutsAllowed(status: fewer, version: "current", redirectCount: 4, now: now)
               && !G.carveOutsAllowed(status: good, version: "current", redirectCount: 4, now: now.addingTimeInterval(4 * 86_400))
               && !G.carveOutsAllowed(status: nil, version: "current", redirectCount: 4, now: now), "carveOutsAllowed gating")

        let directives = "||cdn.example/lib.js$script,redirect=noopjs\n||media.example/audio/$media,redirect=noop-1s.mp4,domain=player.example\n||media.example/audio/$script,redirect=noopjs,domain=player.example\n||media.example/mp3/$media,redirect=noop-1s.mp4,domain=player.example\n||ads.media.example^$media,redirect=noop-1s.mp4,domain=player.example\n||tags.example/gpt.js$script,redirect=noopjs\n||typeless.example/a.js$redirect=noopjs\n||party.example/t.js$script,redirect=noopjs\n||adhost.example/tag.js$script,redirect=noopjs\n||static.site.example/app.js$script,redirect=noopjs\n||firm.example/x.js$script,redirect=noopjs,important\n||firmer.example/x.js$script,redirect=noopjs,important\n||revived.example/x.js$script,redirect=noopjs\n||cosmetic.example/x.js$script,redirect=noopjs\n||wide.example^$script,redirect=noopjs\n||wild.example/v2/sdk.js$script,redirect=noopjs\n||wild.example/v2/other.js$script,redirect=noopjs\n||hit.metrics.example/g.js$script,redirect=noopjs"
        let exceptions = "@@||cdn.example^\n@@||media.example/audio/$media,domain=player.example\n@@||tags.example/gpt.js$script,domain=news.example\n@@||typeless.example/a.js$script\n@@||party.example/t.js$third-party\n@@*$script,1p,domain=site.example\n@@*$script,domain=entity.*\n@@||firm.example^$script\n@@||firmer.example^$script,important\n@@||revived.example^$script\n@@||cosmetic.example^$elemhide\n@@||cosmetic.example^$document\n@@||cosmetic.example^$csp=script-src 'self'\n@@||wide.example/keep.js$script\n@@||wild.example/*/sdk.js$script\n@@||metrics.example/g.js"
        let keptEx = G.extractRedirectLines(from: exceptions)
        expect(keptEx.contains("@@||cdn.example^\n") && !keptEx.contains("elemhide") && !keptEx.contains("csp"), "exception extraction")
        let exRules = redirects(directives, exceptions, "@@||revived.example^$script,badfilter")
        expectEqual(Set(exRules.keys), ["||media.example/audio/", "||media.example/mp3/", "||ads.media.example^", "||tags.example/gpt.js", "||typeless.example/a.js", "||party.example/t.js", "||adhost.example/tag.js", "||static.site.example/app.js", "||firm.example/x.js", "||revived.example/x.js", "||cosmetic.example/x.js", "||wide.example^", "||wild.example/v2/other.js"], "plain exception filtering")
        expect(exRules["||media.example/audio/"]!.condition.resourceTypes == ["script"] && exRules["||tags.example/gpt.js"]!.condition.excludedDomains == ["news.example"]
               && exRules["||typeless.example/a.js"]!.condition.resourceTypes == ["xmlhttprequest"] && exRules["||party.example/t.js"]!.condition.domainType == "firstParty"
               && exRules["||adhost.example/tag.js"]!.condition.excludedDomains == nil && exRules["||static.site.example/app.js"]!.condition.excludedDomains == ["site.example"]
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

        let broad = "*$media,redirect=noopmp3-0.1s,domain=imdb.com\n" + (0..<150).map { "@@||video\($0).example^$media" }.joined(separator: "\n")
        expect(G.generateRules(from: "", redirectSources: [G.extractRedirectLines(from: broad)]).rules.isEmpty, "an oversized redirect and its exceptions are skipped together")
        let imdbList = "*$media,redirect=noopmp3-0.1s,domain=imdb.com,3p\n@@||media-imdb.com^$media,domain=imdb.com\n@@||video.example^$media\n/widget.js$script,redirect=noopjs,domain=~excluded.example\n@@||cdn.example/widget.js$script\n@@||d28julafmv4ekl.cloudfront.net/*.mp3?$media,domain=imdb.com\n||wide.example^$script,redirect=noopjs\n@@||wide.example/keep.js$script\n@@||sub.wide.example^$script\n||firm-wide.example^$script,redirect=noopjs,important\n@@||firm-wide.example/ignored.js$script\n@@||firm-wide.example/allowed.js$script,important"
        let imdbGen = G.generateRules(from: "", redirectSources: [G.extractRedirectLines(from: imdbList)])
        let imdbAllows = Dictionary(imdbGen.rules.filter { $0.action.type == "allow" }.map { ($0.condition.urlFilter ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        let imdbAllow = imdbAllows["||media-imdb.com^"]
        expect(imdbAllows["||video.example^"]?.condition.domains == ["imdb.com"] && imdbAllows["||cdn.example/widget.js"]?.condition.excludedDomains == ["excluded.example"]
               && imdbAllow?.priority == 15_050 && imdbAllow?.condition.domains == ["imdb.com"] && imdbAllow?.condition.resourceTypes == ["media"]
               && imdbAllow?.condition.domainType == "thirdParty" && imdbAllows["||d28julafmv4ekl.cloudfront.net/*.mp3?"] != nil
               && imdbAllows["||wide.example/keep.js"]?.priority == 15_050 && imdbAllows["||sub.wide.example^"]?.priority == 15_050
               && imdbAllows["||firm-wide.example/ignored.js"] == nil && imdbAllows["||firm-wide.example/allowed.js"]?.priority == 15_150, "narrower allow rules")
        let imdbCarveOuts = G.redirectCarveOutLines(for: imdbGen.rules)
        expect(imdbCarveOuts.contains("@@*$media,domain=imdb.com,third-party") && imdbCarveOuts.contains("@@||wide.example^$script") && imdbCarveOuts.contains("@@||firm-wide.example^$script,important"), "narrowed carve-outs drop $important")
        let idnRedir = G.generateRules(from: "", redirectSources: [G.extractRedirectLines(from: "||googletagmanager.com^$script,redirect=googletagmanager_gtm.js\n@@||googletagmanager.com/gtm.js$script,domain=bücher.example")]).rules
        expect(idnRedir.contains { $0.action.type == "allow" && $0.condition.domains == ["xn--bcher-kva.example"] }, "punycode redirect allow")
        let dollars = String(repeating: "$", count: 100_000), longPath = String(repeating: "a", count: 20_000), pcStart = Date()
        expectEqual(G.extractRedirectLines(from: "uritransform\(dollars)\n\(dollars)xuritransform\n"), "", "linear uritransform $ scan")
        _ = redirects("||cdn.example/\(longPath)\(longPath)$script,redirect=noopjs", "@@||cdn.example/*\(longPath)b$script")
        expect(Date().timeIntervalSince(pcStart) < 2.0, "bounded pathCovers backtracking")
        expect(redirects("||\(String(repeating: "a.", count: 20_000) + "example")^$script,redirect=noopjs\n||ok.example/a.js$script,redirect=noopjs").keys.contains("||ok.example/a.js"), "overlong host does not blow up")

        let uriList = "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform\n/^https:\\/\\/multi\\.example\\/([^\\/]+)\\/(.*)/$doc,match-case,important,uritransform=\"//https:\\/\\/dst.example\\/a,b\\/$2\\/$1/\"\n@@/^https:\\/\\/multi\\.example\\/keep/$doc,uritransform=//https:\\/\\/dst.example\\/$1/,domain=caller.example\n/^https:\\/\\/gone\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/other\\.example\\/$1/\n/^https:\\/\\/gone\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/other\\.example\\/$1/,badfilter\n||instagram.com^$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/nonempty\\.example\\/(.*)/$doc,uritransform=/nonempty\\.example/kittygr.am/\n/^https:\\/\\/unescaped\\.example\\/(.*)/$doc,uritransform=//https://kittygr.am/$1/\n/^https:\\/\\/popup\\.example\\/(.*)/$popup,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/ehide\\.example\\/(.*)/$ehide,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/ping\\.example\\/(.*)/$ping,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/object\\.example\\/(.*)/$object,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/mixed\\.example\\/(.*)/$doc,domain=a.example|~b.example,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/unknown\\.example\\/(.*)/$doc,bogusopt,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/missingval\\.example\\/(.*)/$doc,uritransform\n@@/^https:\\/\\/nonempty-ex\\.example\\/(.*)/$doc,uritransform=/a/b/"
        let uriExt = G.extractRedirectLines(from: uriList + "\n||unrelated.example^\n")
        let uriGen = G.generateRules(from: "$removeparam=utm_source\n@@||instagram.com^$removeparam", redirectSources: [uriExt + "\n||ads.example/tag.js$script,redirect=noopjs\n"], disabledSites: ["off.example"])
        let transforms = uriGen.rules.filter { $0.action.redirect?.regexSubstitution != nil }
        let ig = transforms.first { $0.condition.regexFilter == "^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)" }!, multi = transforms.first { $0.condition.regexFilter == "^https:\\/\\/multi\\.example\\/([^\\/]+)\\/(.*)" }!
        let igAllow = uriGen.rules.first { $0.action.type == "allow" && $0.condition.regexFilter == "^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath" }!
        let multiAllow = uriGen.rules.first { $0.action.type == "allow" && $0.condition.regexFilter == "^https:\\/\\/multi\\.example\\/keep" }!
        let standIn = uriGen.rules.first { $0.action.redirect?.extensionPath != nil }!, rpRule = uriGen.rules.first { $0.action.redirect?.transform != nil }!
        let rpAllow = uriGen.rules.first { $0.action.type == "allow" && $0.condition.urlFilter == "||instagram.com^" }!, disAllow = uriGen.rules.first { $0.priority == 20_000 }!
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
               && RegexRedirectPreference.validationError(pattern: #"^https://example\.com/(?:a|b)+/(.*)$"#, replacement: "https://example.com/$1") != nil
               && RegexRedirectPreference.validationError(pattern: "^https://example\\.com/" + String(repeating: "a", count: 4_100), replacement: "https://example.com/") != nil
               && RegexRedirectPreference.validationError(pattern: "(?:(?:(?:(?:(?:a{16}){16}){16}){16}){16})", replacement: "https://example.com/") != nil
               && RegexRedirectPreference.validationError(pattern: String(repeating: "(?:", count: 32) + "a" + String(repeating: ")", count: 32), replacement: "https://example.com/") == nil
               && RegexRedirectPreference.validationError(pattern: String(repeating: "(?:", count: 33) + "a" + String(repeating: ")", count: 33), replacement: "https://example.com/") != nil
               && RegexRedirectPreference.validationError(pattern: #"^https://example\.com/\Q"# + String(repeating: "(", count: 50) + #"\E"#, replacement: "https://example.com/") != nil, "validation bounds")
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

        // Per-rule priority for DNR regex redirects & Safari address-bar search redirects (#1270)
        expect(RegexRedirectPreference.priorityValidationError("") == nil
               && RegexRedirectPreference.priorityValidationError("1") == nil
               && RegexRedirectPreference.priorityValidationError("999") == nil
               && RegexRedirectPreference.priorityValidationError("0") != nil
               && RegexRedirectPreference.priorityValidationError("-1") != nil
               && RegexRedirectPreference.priorityValidationError("1000") != nil
               && RegexRedirectPreference.priorityValidationError("abc") != nil
               && RegexRedirectPreference.parsedPriority("") == nil
               && RegexRedirectPreference.parsedPriority("", fallback: 10) == 10
               && RegexRedirectPreference.parsedPriority("1") == nil
               && RegexRedirectPreference.parsedPriority("1", fallback: 10) == 1
               && RegexRedirectPreference.parsedPriority("25") == 25, "priority parsing and validation")
        expect(legacyRule[0].priority == nil && legacyRule[0].effectivePriority == 1, "legacy rule defaults to priority 1")
        let lowPrio = RegexRedirectPreference.Rule(pattern: #"^https://prio\.example/(.*)$"#, replacement: "https://low.example/$1", excludePattern: #"^https://prio\.example/keep"#, priority: 1)
        let highPrio = RegexRedirectPreference.Rule(pattern: #"^https://prio\.example/special/(.*)$"#, replacement: "https://high.example/$1", priority: 10)
        let maxPrio = RegexRedirectPreference.Rule(pattern: #"^https://max\.example/(.*)$"#, replacement: "https://dst.example/$1", excludePattern: #"^https://max\.example/skip"#, priority: 999)
        var sameAsLow = lowPrio; sameAsLow.id = UUID(); sameAsLow.priority = nil
        var diffPrio = lowPrio; diffPrio.id = UUID(); diffPrio.priority = 5
        expect(lowPrio.matchesDefinition(of: sameAsLow) && !lowPrio.matchesDefinition(of: diffPrio), "matchesDefinition compares effectivePriority")
        let prioGen = G.generateRules(from: "", redirectSources: ["||ads.example/tag.js$script,redirect=noopjs"], regexRedirects: [lowPrio, highPrio, maxPrio], disabledSites: ["off.example"])
        let lowRedir = prioGen.rules.first { $0.action.redirect?.regexSubstitution == #"https://low.example/\1"# }!
        let lowAllow = prioGen.rules.first { $0.action.type == "allow" && $0.condition.regexFilter == #"^https://prio\.example/keep"# }!
        let highRedir = prioGen.rules.first { $0.action.redirect?.regexSubstitution == #"https://high.example/\1"# }!
        let maxRedir = prioGen.rules.first { $0.action.redirect?.regexSubstitution == #"https://dst.example/\1"# }!
        let maxAllow = prioGen.rules.first { $0.action.type == "allow" && $0.condition.regexFilter == #"^https://max\.example/skip"# }!
        let standInPrio = prioGen.rules.first { $0.action.redirect?.extensionPath != nil }!
        let disPrio = prioGen.rules.first { $0.priority == 20_000 }!
        expect(lowRedir.priority < lowAllow.priority && lowAllow.priority < highRedir.priority
               && highRedir.priority < maxRedir.priority && maxRedir.priority < maxAllow.priority
               && maxAllow.priority < standInPrio.priority && standInPrio.priority < disPrio.priority, "DNR per-rule priority ladder")

        // Keyword search templates and generator (#1270)
        expect(RegexRedirectPreference.keywordSearchValidationError(engine: .google, keyword: "", position: .prefix, destinationTemplate: "https://en.wikipedia.org/wiki/Special:Search?search=%s") != nil
               && RegexRedirectPreference.keywordSearchValidationError(engine: .google, keyword: "two words", position: .prefix, destinationTemplate: "https://en.wikipedia.org/wiki/Special:Search?search=%s") != nil
               && RegexRedirectPreference.keywordSearchValidationError(engine: .google, keyword: String(repeating: "a", count: 65), position: .prefix, destinationTemplate: "https://en.wikipedia.org/wiki/Special:Search?search=%s") != nil
               && RegexRedirectPreference.keywordSearchValidationError(engine: .google, keyword: "wiki", position: .prefix, destinationTemplate: "https://www.google.com/search?client=safari&q=%s") != nil
               && RegexRedirectPreference.keywordSearchValidationError(engine: .google, keyword: "g", position: .prefix, destinationTemplate: "https://www.google.com/search?q=%s") == nil, "keyword search validation")
        for t in RegexRedirectPreference.keywordSearchTemplates {
            for engine in RegexRedirectPreference.SafariSearchEngine.allCases {
                for pos in RegexRedirectPreference.KeywordPosition.allCases {
                    expect(RegexRedirectPreference.makeKeywordSearchRule(engine: engine, keyword: t.keyword, position: pos, destinationTemplate: t.urlTemplate) != nil, "keyword template \(t.id) \(engine.rawValue) \(pos.rawValue)")
                }
            }
        }
        let generalGoogle = RegexRedirectPreference.makeSearchEngineRule(engine: .google, destinationTemplate: "https://kagi.com/search?q=%s")!
        let wikiBoth = RegexRedirectPreference.makeKeywordSearchRule(engine: .google, keyword: "wiki", position: .both, destinationTemplate: "https://en.wikipedia.org/wiki/Special:Search?search=%s")!
        expect(wikiBoth.effectivePriority == RegexRedirectPreference.keywordSearchDefaultPriority
               && wikiBoth.effectivePriority > generalGoogle.effectivePriority
               && wikiBoth.isSafariAddressBarSearchRedirect
               && G.generateRules(from: "", regexRedirects: [generalGoogle, wikiBoth]).rules.isEmpty, "keyword rule priority & DNR bypass")
        expect(!RegexRedirectPreference.hasMatchConflict([wikiBoth], existing: [generalGoogle]), "keyword rule does not conflict with general search redirect")
        let orderedSearch = RegexRedirectPreference.safariAddressBarRedirectEntries(from: [generalGoogle, wikiBoth])
        expect(orderedSearch.count == 2
               && (orderedSearch[0]["priority"] as? Int) == 10
               && (orderedSearch[0]["replacement"] as? String) == "https://en.wikipedia.org/wiki/Special:Search?search=$1"
               && (orderedSearch[1]["priority"] as? Int) == 1
               && (orderedSearch[1]["replacement"] as? String) == "https://kagi.com/search?q=$1", "search redirects sorted by priority descending")
        let wikiPatterns = orderedSearch[0]["patterns"] as? [String] ?? []
        func applySearch(_ patterns: [String], replacement: String, url: String) -> String? {
            for p in patterns {
                let rx = try! NSRegularExpression(pattern: p, options: [.caseInsensitive])
                if rxMatch(rx, url) {
                    return rx.stringByReplacingMatches(in: url, range: NSRange(url.startIndex..., in: url), withTemplate: replacement)
                }
            }
            return nil
        }
        expectEqual(applySearch(wikiPatterns, replacement: wikiBoth.replacement, url: "https://www.google.com/search?client=safari&rls=en&q=wiki+Entry+Name&ie=UTF-8"), "https://en.wikipedia.org/wiki/Special:Search?search=Entry+Name", "keyword prefix match")
        expectEqual(applySearch(wikiPatterns, replacement: wikiBoth.replacement, url: "https://www.google.com/search?q=Entry+Name+wiki&client=safari"), "https://en.wikipedia.org/wiki/Special:Search?search=Entry+Name", "keyword suffix match")
        expectEqual(applySearch(wikiPatterns, replacement: wikiBoth.replacement, url: "https://www.google.com/search?client=safari&q=WIKI%20Entry%20Name"), "https://en.wikipedia.org/wiki/Special:Search?search=Entry%20Name", "keyword case-insensitive %20 match")
        expect(applySearch(wikiPatterns, replacement: wikiBoth.replacement, url: "https://www.google.com/search?client=safari&q=wiki") == nil
               && applySearch(wikiPatterns, replacement: wikiBoth.replacement, url: "https://www.google.com/search?client=safari&q=wikipedia+Entry") == nil
               && applySearch(wikiPatterns, replacement: wikiBoth.replacement, url: "https://www.google.com/search?client=safari&q=Entry+wiki+Name") == nil
               && applySearch(wikiPatterns, replacement: wikiBoth.replacement, url: "https://www.google.com/search?q=wiki+Entry+Name") == nil, "keyword non-matches")
        let bangRule = RegexRedirectPreference.makeKeywordSearchRule(engine: .yahoo, keyword: "!w", position: .both, destinationTemplate: "https://en.wikipedia.org/wiki/Special:Search?search=%s")!
        let bangPatterns = RegexRedirectPreference.safariAddressBarRedirectEntries(from: [bangRule])[0]["patterns"] as? [String] ?? []
        expectEqual(applySearch(bangPatterns, replacement: bangRule.replacement, url: "https://search.yahoo.com/search?p=%21w+Swift&fr=aaplw"), "https://en.wikipedia.org/wiki/Special:Search?search=Swift", "Yahoo percent-encoded bang prefix")
        expectEqual(applySearch(bangPatterns, replacement: bangRule.replacement, url: "https://search.yahoo.co.jp/search?fr=iphone&p=Swift+!w"), "https://en.wikipedia.org/wiki/Special:Search?search=Swift", "Yahoo literal bang suffix")
        let unicodeRule = RegexRedirectPreference.makeKeywordSearchRule(engine: .duckduckgo, keyword: "维基", position: .prefix, destinationTemplate: "https://zh.wikipedia.org/wiki/Special:Search?search=%s")!
        let unicodePatterns = RegexRedirectPreference.safariAddressBarRedirectEntries(from: [unicodeRule])[0]["patterns"] as? [String] ?? []
        expectEqual(applySearch(unicodePatterns, replacement: unicodeRule.replacement, url: "https://duckduckgo.com/?q=%E7%BB%B4%E5%9F%BA+Safari&t=osx"), "https://zh.wikipedia.org/wiki/Special:Search?search=Safari", "non-ASCII keyword match")
        // `${decode:1}` redirects skip DNR, which can only copy a capture (#1299)
        let decodeRule = RegexRedirectPreference.Rule(pattern: #"^https://forward\.example/\?(?:.*&)?url=([^&#]+).*$"#, replacement: "${decode:1}", excludePattern: #"^https://forward\.example/\?keep"#)
        var plainRule = decodeRule; plainRule.replacement = "$1"
        let decodeEntries = RegexRedirectPreference.safariAddressBarRedirectEntries(from: [decodeRule, plainRule])
        expect(G.generateRules(from: "", regexRedirects: [decodeRule]).rules.isEmpty
               && !G.generateRules(from: "", regexRedirects: [plainRule]).rules.isEmpty
               && decodeEntries.count == 1
               && (decodeEntries[0]["replacement"] as? String) == "${decode:1}"
               && (decodeEntries[0]["excludePatterns"] as? [String])?.count == 1, "decoded capture runs in the background instead of DNR")
        func decodeError(_ replacement: String, pagesOnly: Bool = true) -> String? {
            RegexRedirectPreference.validationError(pattern: decodeRule.pattern, replacement: replacement, isDocumentOnly: pagesOnly)
        }
        expect(decodeError("${decode:1}") == nil && decodeError("https://a.example/${decode:1}?x=$1") == nil
               && decodeError("${decode:0}") != nil && decodeError("${decode:x}") != nil && decodeError("${decode:1") != nil
               && decodeError("${decode:1}", pagesOnly: false) != nil && decodeError("$1", pagesOnly: false) == nil, "decoded capture validation")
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
        try "||scdn.co/audio/$media,redirect=noop-1s.mp4:10,domain=open.spotify.com\n||scdn.co/mp3-ad/$media,redirect=noop-1s.mp4:10,domain=open.spotify.com\n||adstudio-assets.scdn.co^$media,redirect=noop-1s.mp4:10,domain=open.spotify.com\n||cdn.example/lib.js$script,redirect=noopjs\n@@||cdn.example^\n".write(to: testFile, atomically: true, encoding: .utf8)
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
        try "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/cdn\\.example\\/app\\.js$/$uritransform=//https:\\/\\/attacker.example\\/evil.js/\n||ads.example/tag.js$script,redirect=noopjs\n".write(to: testFile, atomically: true, encoding: .utf8)
        let untrustedSaved = try savedRules()
        expect(untrustedSaved.allSatisfy { $0.action.redirect?.regexSubstitution == nil }
               && untrustedSaved.contains { $0.condition.urlFilter == "||ads.example/tag.js" && $0.action.redirect?.extensionPath != nil }, "untrusted list blocks uritransform, keeps static redirect")
        expect(try savedRules(filters: [trustedBuiltIn]).contains { $0.action.redirect?.regexSubstitution == "https://kittygr.am/\\1" }, "trusted built-in list emits $uritransform")
        try "/^https:\\/\\/(?:www\\.)?inline\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/clean.example\\/$1/\n".write(to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: trustedInline)), atomically: true, encoding: .utf8)
        expect(try savedRules(filters: [trustedInline]).contains { $0.action.redirect?.regexSubstitution == "https://clean.example/\\1" }, "trusted inline user list emits $uritransform")
        try "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/,badfilter\n@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform\n".write(to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: untrustedCustom)), atomically: true, encoding: .utf8)
        let combined = try savedRules(filters: [trustedBuiltIn, untrustedCustom])
        expect(combined.contains { $0.action.redirect?.regexSubstitution == "https://kittygr.am/\\1" }
               && !combined.contains { $0.action.type == "allow" && $0.condition.regexFilter?.contains("instagram") == true }, "untrusted list cannot badfilter or exempt trusted $uritransform")

        try "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n".write(to: testFile, atomically: true, encoding: .utf8)
        _ = try savedRules(filters: [trustedBuiltIn])
        var c2 = try JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as! [String: [String: Any]]
        c2["Test.txt"]!["redirectLines"] = ""; c2["Test.txt"]!["redirectFormat"] = 2
        try JSONSerialization.data(withJSONObject: c2).write(to: cacheURL)
        try? FileManager.default.removeItem(at: container.appendingPathComponent("dnr-generation-state.json"))
        expectEqual(try savedRules(filters: [trustedBuiltIn]).first?.action.redirect?.regexSubstitution, "https://kittygr.am/\\1", "format 2 rescanned for uritransform")

        try "@@||cdn.example^$script\n||scoped-redir.example/a.js$script,redirect=noopjs\n@@||cdn.example^$redirect\n@@||shop.example^$removeparam\n".write(to: container.appendingPathComponent("Scoped.txt"), atomically: true, encoding: .utf8)
        var scoped = FilterList(name: "Scoped", url: URL(string: "https://example.com/Scoped.txt")!, category: .ads, isSelected: true)
        scoped.onlySelectedSites = true; scoped.selectedSites = ["site.example"]
        try "||cdn.example/lib.js$script,redirect=noopjs\n$removeparam=utm_source\n".write(to: testFile, atomically: true, encoding: .utf8)
        let scopedSaved = try savedRules(filters: [filter, scoped])
        expect(scopedSaved.contains { $0.condition.urlFilter == "||cdn.example/lib.js" && $0.action.redirect?.extensionPath != nil }
               && !scopedSaved.contains { $0.condition.urlFilter == "||scoped-redir.example/a.js" }
               && scopedSaved.contains { $0.condition.urlFilter == "^utm_source=" }
               && scopedSaved.contains { $0.action.type == "allow" && $0.condition.urlFilter == "||shop.example^" && $0.condition.domains == ["site.example"] }, "scoped list redirects/exceptions respect site scope")
        scoped.selectedSites = []
        let scopedOffSaved = try savedRules(filters: [filter, scoped])
        expect(scopedOffSaved.contains { $0.condition.urlFilter == "^utm_source=" } && !scopedOffSaved.contains { $0.condition.urlFilter == "||shop.example^" }, "off scoped list contributes no removeparam rules/allows")

        try "||googletagmanager.com/gtag/js$script,xhr,redirect=googletagmanager_gtm.js:5\n||doubleclick.net^$xhr,redirect=noop.txt\n||pagead2.googlesyndication.com^$xhr,redirect=noop.js\n".write(to: testFile, atomically: true, encoding: .utf8)
        let compat = try savedRules()
        let gs = compat.first { $0.condition.urlFilter == "||pagead2.googlesyndication.com^" }!
        expect(compat.first { $0.condition.urlFilter == "||googletagmanager.com/gtag/js" }?.condition.excludedDomains == ["adblock-tester.com", "checkadblock.ru"]
               && compat.first { $0.condition.urlFilter == "||doubleclick.net^" }?.condition.excludedDomains == ["adblock.turtlecute.org"]
               && gs.condition.excludedDomains == ["adblock-tester.com", "adblock.turtlecute.org", "checkadblock.ru"]
               && G.carveOutLine(for: gs) == "@@||pagead2.googlesyndication.com^$xmlhttprequest,domain=~adblock-tester.com|~adblock.turtlecute.org|~checkadblock.ru,important", "compat exclusions & carve-out")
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
