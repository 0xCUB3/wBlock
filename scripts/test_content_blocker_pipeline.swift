import Foundation
internal import SwiftProtobuf
@testable import wBlockCoreService

@main
struct ContentBlockerPipelineTests {
    static func main() async throws {
        if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--headless-gate-child" {
            let dir = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let now = TimeInterval(CommandLine.arguments[3])!
            let startAt = TimeInterval(CommandLine.arguments[4])!
            while Date().timeIntervalSince1970 < startAt { usleep(1_000) }
            print(HeadlessLaunch.consumeAutoRebuildLaunchSlot(now: now, gateDirectory: dir) ? "1" : "0")
            return
        }

        try testRuleAnalysisAndAppliedRuleCounts()
        testURLIdentityAndSiteExclusionMetadata()
        testCompileOrderAndDistribution()
        try testSingleListUpdateDirtyScan()
        try testAffinityReorderCacheAndDisplayOrder()
        try testDedupBehavior()
        try testCrossTargetExceptions()
        try testSiteExclusionIgnoreSegment()
        try testDomainCaseNormalization()
        try testSpotifyAdFallback()
        try testSiteCompatibilityRules()
        try testCookieNoticesSgCookieOptinCompatibility()
        try testSlotOverflowAndBudgetRejection()
        try testCompilationProvenanceAndMigration()
        try testSafariRuleLimitCapAndFinalization()
        try await testWbeUpgradeAndRepair()
        await testTargetCompilationAndReloadPassTiming()
        try testHeadlessRebuildGate()
        print("PASS: content blocker pipeline suite")
    }

    private static func check(_ condition: Bool, _ message: String) { guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) } }
    private static func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
        guard actual == expected else { fputs("FAIL: \(message)\nactual: \(actual)\nexpected: \(expected)\n", stderr); exit(1) }
    }
    private static func makeTempDir(_ name: String) throws -> (URL, String) {
        let group = "group.wblock.test.\(name).\(UUID().uuidString.prefix(8))"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, group)
    }
    private static func withTempContainer<T>(_ name: String, _ body: (URL, String) throws -> T) throws -> T {
        let (dir, group) = try makeTempDir(name)
        defer { try? FileManager.default.removeItem(at: dir); UserDefaults().removePersistentDomain(forName: group) }
        return try body(dir, group)
    }
    private static func withTempContainerAsync<T>(_ name: String, _ body: (URL, String) async throws -> T) async throws -> T {
        let (dir, group) = try makeTempDir(name)
        defer { try? FileManager.default.removeItem(at: dir); UserDefaults().removePersistentDomain(forName: group) }
        return try await body(dir, group)
    }
    private static func mkFilter(_ name: String, url: String? = nil, cat: FilterListCategory = .ads, custom: Bool = false, selected: Bool = true, rules: Int? = nil, updated: TimeInterval? = nil) -> FilterList {
        FilterList(name: name, url: URL(string: url ?? "https://example.com/\(name).txt")!, category: cat, isCustom: custom, isSelected: selected,
                   sourceRuleCount: rules, lastUpdated: updated.map { Date(timeIntervalSince1970: $0) })
    }
    private static func writeFilter(_ filter: FilterList, _ text: String, in container: URL, bumpMtime: Bool = false) throws {
        let url = container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: filter))
        try text.write(to: url, atomically: true, encoding: .utf8)
        if bumpMtime {
            let next = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()).addingTimeInterval(2)
            try FileManager.default.setAttributes([.modificationDate: next], ofItemAtPath: url.path)
        }
    }
    private static func readRules(_ filename: String, in container: URL) throws -> [[String: Any]] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: container.appendingPathComponent(filename))) as? [[String: Any]] ?? []
    }
    private static func compileTarget(_ filters: [FilterList], ordered: [FilterList]? = nil, target: ContentBlockerTargetInfo, all: [ContentBlockerTargetInfo]? = nil,
                                      disabled: [String] = [], extra: String? = nil, group: String, container: URL) throws -> ContentBlockerService.ContentBlockerTargetOutcome {
        try ContentBlockerService.compileTargetRules(
            filters: filters, orderedSelectedFilters: ordered ?? ContentBlockerMappingService.orderedForCompilation(filters),
            targetInfo: target, allTargets: all ?? [target], disabledSites: disabled, extraRulesText: extra, groupIdentifier: group, containerURL: container)
    }

    private static func testRuleAnalysisAndAppliedRuleCounts() throws {
        let content = "! Title: Sample\n[Adblock Plus 2.0]\n||ads.example.com^\nexample.com##.banner\nexample.com#?#.card:has(> .ad)\nexample.com#%#//scriptlet('set-constant', 'adsEnabled', 'false')\n||ads.example.com^\n||\n# hosts-style comment\nexample.com#$#body { overflow: auto !important; }\n@@||example.com^$jsinject"
        let analysis = FilterRuleAnalysis.analyze(content: content, seenInEarlierLists: ["example.com##.banner"])
        checkEqual(analysis.lines.map(\.kind), [.comment, .comment, .network, .duplicate, .elementHiding, .advanced, .duplicate, .unsupported, .comment, .advanced, .network], "line kinds")
        check(analysis.count(of: .duplicate) == 2 && analysis.count(of: .unsupported) == 1 && analysis.lines.map(\.text) == content.components(separatedBy: "\n"), "counts and line text preserved")
        checkEqual(FilterRuleAnalysis.ruleSet(from: "! c\n  ||a.com^  \n\n||b.com^"), ["||a.com^", "||b.com^"], "ruleSet trims and drops comments")

        let cleaning = FilterRuleAnalysis.analyze(content: "$removeparam=gclid\n$removeparam=utm_source\n@@||example.com^$removeparam\n$removeparam=/^utm_/\n$removeparam=~keep\n$removeparam=x,unsupported-option\n/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n@@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform\n||instagram.com^$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n/^https:\\/\\/example\\.com\\/(.*)/$doc,uritransform=/a/b/")
        checkEqual(cleaning.lines.map(\.kind), [.removeParam, .removeParam, .removeParam, .removeParam, .removeParam, .unsupported, .removeParam, .removeParam, .unsupported, .unsupported], "removeparam/uritransform kinds")
        checkEqual(cleaning.count(of: .removeParam), 7, "removeParam count")

        let identities = FilterRuleAnalysis.analyze(content: "||EXAMPLE.com^\n||example.com^\nEXAMPLE.com##.Ad\nexample.com##.Ad\nexample.com##.ad\n||example.com/Ad$match-case\n||example.com/ad$match-case\n/\\D/\n/\\d/\n$removeparam=Name\n$removeparam=name")
        checkEqual(identities.count(of: .duplicate), 2, "fold domains only")
        checkEqual(FilterRuleAnalysis.analyze(content: "||example.com^", seenInEarlierLists: ["||EXAMPLE.COM^"]).count(of: .duplicate), 1, "normalize earlier-list identities")
        check(FilterRuleAnalysis.analyze(content: content, isCancelled: { true }).lines.isEmpty, "cancellation yields empty analysis")

        let scriptlets = FilterRuleAnalysis.analyze(content: "duckduckgo.com##+js(set-cookie, bg, -1)\nduckduckgo.com#%#//scriptlet('set-cookie', 'bg', '-1')\nduckduckgo.com##+js(set-cookie-reload, bg, -1)\nduckduckgo.com##+js(set-cookie, bg, -32767, /)\nduckduckgo.com##+js(set-cookie, bg, invalid)\nduckduckgo.com#%#//scriptlet('set-cookie', 'bg', 'invalid')\nduckduckgo.com##+js(set-cookie, bg, -32768)\nduckduckgo.com##+js(set-cookie, bg, -1, /badpath)\nduckduckgo.com#@#+js(set-cookie, bg)\nduckduckgo.com##+js(trusted-set-cookie, bg, custom, 1day, /)\nduckduckgo.com##+js(trusted-set-cookie, bg, custom, bad-expiry)\nduckduckgo.com##+js(set-local-storage-item, k, -1)\nduckduckgo.com##+js(set-local-storage-item, k, invalid)\nduckduckgo.com##+js(set-attr, div, data-x, true)\nduckduckgo.com##+js(set-attr, div, data-x, -1)")
        checkEqual(scriptlets.lines.map(\.kind), [.advanced, .advanced, .advanced, .advanced, .unsupported, .unsupported, .unsupported, .unsupported, .advanced, .advanced, .unsupported, .advanced, .unsupported, .advanced, .unsupported], "scriptlet parameter classification")

        check(FilterRuleAnalysis.analyze(content: "").lines.isEmpty, "empty content")
        let trailing = FilterRuleAnalysis.analyze(content: "! header\n\n||example.com^\n")
        check(trailing.lines.map(\.kind) == [.comment, .comment, .network] && trailing.lines.map(\.text) == ["! header", "", "||example.com^"], "trailing newline")
        let crlf = FilterRuleAnalysis.analyze(content: "! Title: CRLF\r\n||one.example^\r\n\r\nexample.com##.ad\r\n||one.example^")
        check(crlf.lines.map(\.kind) == [.comment, .network, .comment, .elementHiding, .duplicate] && crlf.lines.map(\.text) == ["! Title: CRLF", "||one.example^", "", "example.com##.ad", "||one.example^"], "CRLF preservation")
        checkEqual(FilterRuleAnalysis.analyze(content: "||café.example^\nexample.com##.ad😀\n||café.example^").lines.map(\.kind), [.network, .elementHiding, .duplicate], "UTF-8 indices")

        try withTempContainer("applied-counts") { dir, _ in
            let targets = Array(ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS).prefix(2))
            let p0 = Data(#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".ad"}}]"#.utf8)
            let p1 = Data(#"[{"trigger":{"url-filter":"ads"},"action":{"type":"block"}}]"#.utf8)
            try p0.write(to: dir.appendingPathComponent(targets[0].rulesFilename)); try p1.write(to: dir.appendingPathComponent(targets[1].rulesFilename))
            let loaded = AppliedRuleCounts.load(targets: targets, groupIdentifier: "test.group", containerURL: dir)
            check(loaded.jsonBytesByTarget[targets[0].bundleIdentifier] == p0.count && loaded.jsonBytesByTarget[targets[1].bundleIdentifier] == p1.count
                  && loaded.elementHidingByTarget[targets[0].bundleIdentifier] == 1 && loaded.elementHidingByTarget[targets[1].bundleIdentifier] == 0, "AppliedRuleCounts bytes & hiding counts")
        }
    }

    // MARK: - URL Identity (#681) & FilterList Site Exclusion Metadata

    private static func testURLIdentityAndSiteExclusionMetadata() {
        let a = URL(string: "http://wblock.goat/list.txt")!
        let b = URL(string: "https://wblock.goat/list.txt")!
        let c = URL(string: "https://WBLOCK.goat:443/list.txt/")!
        let d = URL(string: "https://wblock.goat/other.txt")!
        let e = URL(string: "https://wblock.goat/%2E%2E/x/%2E%2E/y/.././%6Cist.txt?format=%68osts#copy")!
        check(FilterListURLSupport.isSameList(a, b) && FilterListURLSupport.isSameList(b, c) && !FilterListURLSupport.isSameList(a, d), "URL identity basics")
        check(FilterListURLSupport.isSameList(e, URL(string: "https://wblock.goat/list.txt?format=hosts")!)
              && !FilterListURLSupport.isSameList(URL(string: "https://wblock.goat/a%2Fb")!, URL(string: "https://wblock.goat/a/b")!),
              "percent-encoding and encoded slash distinction")

        for only in [false, true] {
            for selected in [[], ["news.example.com"]] {
                let filter = FilterList(name: "Scoped", url: URL(string: "https://example.com/list")!, category: .ads,
                                        excludedSites: ["excluded.example.com"], selectedSites: selected, onlySelectedSites: only)
                let restored = try! JSONDecoder().decode(FilterList.self, from: JSONEncoder().encode(filter))
                check(restored == filter && filter.appliedSelectedSites == (only ? selected : nil)
                      && filter.appliedExcludedSites == (only ? [] : filter.excludedSites), "site exclusion Codable & applied sites")
                var stale = filter
                stale.selectedSites = []; stale.onlySelectedSites = !only
                check(FilterSelectionRebaser.rebaseSelection(snapshot: [stale], latestPersisted: [filter])[0] == filter, "rebase preserves site scope")
            }
        }
        var legacy = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(
            FilterList(name: "Old", url: URL(string: "https://example.com/list")!, category: .ads))) as! [String: Any]
        legacy["onlySelectedSites"] = nil
        check(try! JSONDecoder().decode(FilterList.self, from: JSONSerialization.data(withJSONObject: legacy)).onlySelectedSites,
              "legacy JSON without onlySelectedSites defaults to true")
        checkEqual(FilterListSiteExclusion.normalizedDomains(from: [" Amazon.* ", "*.amazon.*", "*", ".*", "amazon.com"]),
                   ["amazon.*", "amazon.com"], "site exclusion wildcard normalization")
    }

    // MARK: - Compile Order & Distribution (#645)

    private static func testCompileOrderAndDistribution() {
        func list(_ name: String, rules: Int, updated: TimeInterval?, url: URL? = nil) -> FilterList {
            FilterList(id: UUID(), name: name, url: url ?? URL(string: "https://example.com/\(name).txt")!,
                       category: .ads, isSelected: true, description: "", sourceRuleCount: rules,
                       lastUpdated: updated.map { Date(timeIntervalSince1970: $0) })
        }
        let big = list("big-old", rules: 100_000, updated: 1_000)
        var small = list("small-new", rules: 1_000, updated: 5_000)
        let never = list("never-checked", rules: 50_000, updated: nil)
        let mid = list("mid", rules: 20_000, updated: 3_000)
        checkEqual(ContentBlockerMappingService.orderedForDistribution([small, never, mid, big]).map(\.name),
                   ["big-old", "never-checked", "mid", "small-new"], "distribution packs largest first")
        let idSorted = [small, never, mid, big].sorted { $0.id.uuidString < $1.id.uuidString }.map(\.id)
        checkEqual(ContentBlockerMappingService.orderedForCompilation([small, never, mid, big]).map(\.id),
                   idSorted, "compile order is deterministic by ID")
        small.lastUpdated = Date(timeIntervalSince1970: 500)
        small.sourceRuleCount = 900_000
        checkEqual(ContentBlockerMappingService.orderedForCompilation([small, never, mid, big]).map(\.id),
                   idSorted, "compile order stays stable across date and size updates")

        let dup = list("duplicate-id", rules: 1, updated: 8_000)
        let dupCopy = FilterList(id: dup.id, name: "duplicate-id-copy", url: URL(string: "https://example.com/dup.txt")!,
                                 category: .ads, isSelected: true, sourceRuleCount: 2, lastUpdated: Date(timeIntervalSince1970: 9_000))
        check(ContentBlockerMappingService.orderedForCompilation([dup, dupCopy]).map(\.id) == [dup.id]
              && ContentBlockerMappingService.orderedForDistribution([dup, dupCopy]).map(\.id) == [dup.id], "duplicate IDs deduplicated")

        let counts = [100_000, 90_000, 80_000, 70_000, 60_000, 50_000]
        let stale = counts.indices.map { i in
            FilterList(id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i + 1))!,
                       name: "stale-\(i)", url: URL(string: "https://example.com/stale-\(i).txt")!, category: .ads, isSelected: true)
        }
        var latest = stale
        for i in latest.indices { latest[i].sourceRuleCount = counts[i]; latest[i].lastUpdated = Date(timeIntervalSince1970: TimeInterval(10_000 + i)) }
        let refreshed = ContentBlockerMappingService.refreshingCompilationMetadata(snapshot: stale, latest: latest)
        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)
        let mapping = ContentBlockerMappingService.distribute(selectedFilters: refreshed, across: targets)
        let loads = targets.map { (mapping[$0] ?? []).reduce(0) { $0 + ($1.sourceRuleCount ?? 0) } }
        checkEqual(loads, [100_000, 90_000, 80_000, 70_000, 110_000], "metadata refresh balances counts")
        checkEqual(refreshed.map(\.isSelected), stale.map(\.isSelected), "metadata refresh preserves selection")
    }

    private static func testSingleListUpdateDirtyScan() throws {
        try withTempContainer("single-list-dirty-scan") { container, group in
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .iOS)
            let ads = mkFilter("ads", cat: .ads, rules: 20, updated: 1_000)
            let priv = mkFilter("privacy", cat: .privacy, rules: 10, updated: 2_000)
            var aff = mkFilter("affinity", cat: .security, rules: 5, updated: 3_000)
            try writeFilter(ads, (0..<20).map { "||ad\($0).example^" }.joined(separator: "\n") + "\n##.ad-box\n", in: container)
            try writeFilter(priv, "||priv.example^\n@@||priv.example^\n", in: container)
            try writeFilter(aff, "!#safari_cb_affinity(security)\n||sec0.example^\n@@||sec-ok.example^\n!#safari_cb_affinity\n", in: container)

            func recompiled(_ selection: [FilterList]) throws -> Int {
                let ordered = ContentBlockerMappingService.orderedForCompilation(selection)
                let mapping = ContentBlockerMappingService.distribute(selectedFilters: selection, across: targets)
                return try targets.filter { try !compileTarget(mapping[$0] ?? [], ordered: ordered, target: $0, all: targets, group: group, container: container).reusedCachedBase }.count
            }
            _ = try recompiled([ads, priv, aff])

            aff.lastUpdated = Date(timeIntervalSince1970: 9_000)
            try writeFilter(aff, "!#safari_cb_affinity(security)\n||sec1.example^\n||sec0.example^\n@@||sec-ok.example^\n!#safari_cb_affinity\n", in: container, bumpMtime: true)
            let scan = try ContentBlockerService.targetRebuildScan(
                orderedSelectedFilters: [ads, priv, aff], allTargets: targets, disabledSites: [],
                extraRulesText: { _ in nil }, groupIdentifier: group, containerURL: container
            )
            check(scan.fitsLimits && scan.dirtyIndices.count == 1, "1-list affinity update should dirty 1 blocker, got \(scan.dirtyIndices)")
            checkEqual(try recompiled([ads, priv, aff]), 1, "only 1 blocker recompiles on 1-list update")
        }
    }

    // MARK: - Affinity Cache, Reorder Cache & ListDisplayOrder (#679, #683)

    private static func testAffinityReorderCacheAndDisplayOrder() throws {
        try withTempContainer("affinity-reorder") { container, group in
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)
            let target = targets[0]
            let a = FilterList(name: "A", url: URL(string: "https://example.com/a.txt")!, category: .ads, isSelected: true)
            var b = FilterList(name: "B", url: URL(string: "https://example.com/b.txt")!, category: .ads, isSelected: true)
            let c = FilterList(name: "C", url: URL(string: "https://example.com/c.txt")!, category: .privacy, isSelected: true)
            let d = FilterList(name: "D", url: URL(string: "https://example.com/d.txt")!, category: .privacy, isSelected: true)

            // ListDisplayOrder invariants.
            let items = [a, b, c, d]
            let displayOrder = ListDisplayOrder.saving([d, a], in: items)
            checkEqual(ListDisplayOrder.sorted(items, order: displayOrder).map(\.id), [d.id, b.id, c.id, a.id], "hidden slots stay in place")
            checkEqual(ListDisplayOrder.sorted(items, order: Data()).map(\.id), items.map(\.id), "empty order preserves input")
            checkEqual(ListDisplayOrder.sorted(items, order: try JSONEncoder().encode([c.id, c.id, a.id])).map(\.id), [c.id, a.id, b.id, d.id], "duplicate ids")
            let stale = FilterList(name: "Deleted", url: URL(string: "https://example.com/deleted")!, category: .ads)
            checkEqual(ListDisplayOrder.sorted(items, order: ListDisplayOrder.saving([stale, d, a], in: items)).map(\.id), [d.id, b.id, c.id, a.id], "deleted rows ignored")
            let key: (FilterList) -> String? = { $0.url.absoluteString }
            check(ListDisplayOrder.exportedKeys(items, order: Data(), key: key) == nil, "empty order exports nil")
            let exported = ListDisplayOrder.exportedKeys(items, order: displayOrder, key: key)!
            checkEqual(exported, [d, b, c, a].map { $0.url.absoluteString }, "exported keys match order")
            let otherDev = items.map { FilterList(name: $0.name, url: $0.url, category: $0.category) }
                + [FilterList(name: "Only here", url: URL(string: "https://example.com/e.txt")!, category: .ads)]
            let merged = ListDisplayOrder.merging(exported + [exported[0]], into: otherDev, key: key)
            checkEqual(ListDisplayOrder.sorted(otherDev, order: merged).compactMap(key),
                       ["d", "b", "c", "a", "e"].map { "https://example.com/\($0).txt" }, "cross-device merge")

            try writeFilter(a, "||ads-a.example^\nexample.com##.ad-a\n", in: container)
            try writeFilter(b, "||ads-b.example^\nexample.com##.ad-b\n", in: container)
            try writeFilter(c, "||privacy.example^\n!#safari_cb_affinity(all)\n@@||allow-c.example^\n!#safari_cb_affinity\n", in: container)
            try writeFilter(d, "!#safari_cb_affinity(all)\n@@||allow-d.example^\n!#safari_cb_affinity\n", in: container)

            func compile(_ assigned: [FilterList], _ ordered: [FilterList], extra: String? = nil) throws -> ContentBlockerService.ContentBlockerTargetOutcome {
                try ContentBlockerService.compileTargetRules(
                    filters: assigned, orderedSelectedFilters: ordered, targetInfo: target, allTargets: targets,
                    disabledSites: [], extraRulesText: extra, groupIdentifier: group, containerURL: container)
            }
            func baseData() throws -> Data {
                try Data(contentsOf: container.appendingPathComponent(ContentBlockerIncrementalCache.baseRulesFilename(for: target.rulesFilename)))
            }

            // #679: affinity-only contributor hits cache on repeat, misses on content change, then hits again.
            let af1 = try compile([a], [a, c])
            let af2 = try compile([a], [a, c])
            check(!af1.reusedCachedBase && af2.reusedCachedBase && af1.safariRulesCount == af2.safariRulesCount, "affinity repeat hits cache")
            try writeFilter(c, "||privacy.example^\n!#safari_cb_affinity(all)\n@@||allow-c.example^\n@@||another.example^\n!#safari_cb_affinity\n", in: container, bumpMtime: true)
            let af3 = try compile([a], [a, c])
            let af4 = try compile([a], [a, c])
            check(!af3.reusedCachedBase && af4.reusedCachedBase, "affinity change invalidates then re-caches")

            // #683: reordering assigned & affinity lists hits cache and matches forced fresh rebuild; semantic edits invalidate.
            let first = try compile([a, b], [a, c, b, d])
            let original = try baseData()
            let reordered = try compile([b, a], [d, b, c, a])
            check(!first.reusedCachedBase && reordered.reusedCachedBase && first.safariRulesCount == reordered.safariRulesCount, "reorder hits cache")
            ContentBlockerIncrementalCache.saveInputSignature("force-rebuild", targetRulesFilename: target.rulesFilename, groupIdentifier: group, containerURL: container)
            try FileManager.default.removeItem(at: container.appendingPathComponent("\(ContentBlockerIncrementalCache.baseRulesFilename(for: target.rulesFilename)).plan-fingerprint"))
            let rebuilt = try compile([b, a], [d, b, c, a])
            let rebuiltBase = try baseData()
            check(!rebuilt.reusedCachedBase && original == rebuiltBase && first.advancedRulesText == rebuilt.advancedRulesText,
                  "fresh rebuild after reorder matches cached output")

            b.excludedSites = ["excluded.example"]
            check(!(try compile([a, b], [a, b, c, d])).reusedCachedBase, "excludedSites invalidates cache")
            check(!(try compile([a, b], [a, b, c, d], extra: "||extra.example^")).reusedCachedBase, "extraRulesText invalidates cache")
            try writeFilter(c, "!#safari_cb_affinity(all)\n@@||changed-c.example^\n!#safari_cb_affinity\n", in: container, bumpMtime: true)
            check(!(try compile([a, b], [a, b, c, d], extra: "||extra.example^")).reusedCachedBase, "affinity edit invalidates cache")
            b.selectedSites = ["only.test"]; b.onlySelectedSites = true
            check(!(try compile([a, b], [a, b, c, d], extra: "||extra.example^")).reusedCachedBase, "selectedSites invalidates cache")
            b.selectedSites = []
            let nowhere = try compile([a, b], [a, b, c, d], extra: "||extra.example^")
            let nowhereText = String(decoding: try baseData(), as: UTF8.self)
            check(!nowhere.reusedCachedBase && !nowhereText.contains("ads-b") && nowhereText.contains("ads-a"), "empty selectedSites disables only that list")
            check(!(try compile([a], [a, c, d], extra: "||extra.example^")).reusedCachedBase, "removing list invalidates cache")
        }
    }

    // MARK: - Same-Slot & Cross-Slot Deduplication (#681)

    private static func testDedupBehavior() throws {
        try withTempContainer("dedup") { container, group in
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)
            let content = (1...200).map { "||site\($0).example^" }.joined(separator: "\n") + "\n"
            let original = FilterList(name: "Original", url: URL(string: "https://example.com/a.txt")!, category: .ads, isCustom: true, isSelected: true)
            let fork = FilterList(name: "Fork", url: URL(string: "https://example.com/b.txt")!, category: .ads, isCustom: true, isSelected: true)
            try writeFilter(original, content, in: container)
            try writeFilter(fork, content, in: container)

            func compileSingle(_ filters: [FilterList]) throws -> Int {
                try ContentBlockerService.compileTargetRules(
                    filters: filters, orderedSelectedFilters: filters, targetInfo: targets[0], allTargets: targets,
                    disabledSites: [], extraRulesText: nil, groupIdentifier: group, containerURL: container).safariRulesCount
            }
            let single = try compileSingle([original])
            let both = try compileSingle([original, fork])
            check(single > 0 && both == single, "identical second list keeps same Safari count")

            var left = FilterList(name: "Left", url: URL(string: "https://example.com/left")!, category: .ads, isSelected: true)
            var right = FilterList(name: "Right", url: URL(string: "https://example.com/right")!, category: .privacy, isSelected: true)
            left.sourceRuleCount = 200; right.sourceRuleCount = 200
            try writeFilter(left, content, in: container)
            try writeFilter(right, content.uppercased(), in: container)

            func compileSlots(_ selection: [FilterList], in folder: URL = container) throws -> [ContentBlockerService.ContentBlockerTargetOutcome] {
                let ordered = ContentBlockerMappingService.orderedForCompilation(selection)
                let mapping = ContentBlockerMappingService.distribute(selectedFilters: selection, across: targets)
                return try targets.map { slot in
                    try ContentBlockerService.compileTargetRules(
                        filters: mapping[slot] ?? [], orderedSelectedFilters: ordered, targetInfo: slot, allTargets: targets,
                        disabledSites: [], extraRulesText: nil, groupIdentifier: group, containerURL: folder)
                }
            }
            func expectMatchesFresh(_ selection: [FilterList], _ msg: String) throws {
                let fresh = container.appendingPathComponent("fresh-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
                for f in selection {
                    let name = ContentBlockerIncrementalCache.localFilename(for: f)
                    try FileManager.default.copyItem(at: container.appendingPathComponent(name), to: fresh.appendingPathComponent(name))
                }
                _ = try compileSlots(selection, in: fresh)
                for slot in targets {
                    let actual = try Data(contentsOf: container.appendingPathComponent(slot.rulesFilename))
                    let expected = try Data(contentsOf: fresh.appendingPathComponent(slot.rulesFilename))
                    check(actual == expected, "\(msg): \(slot.displayName) stale")
                }
            }

            let baseline = try compileSlots([left]).reduce(0) { $0 + $1.safariRulesCount }
            check(try compileSlots([left, right]).reduce(0) { $0 + $1.safariRulesCount } == baseline, "cross-slot case variants compile once")
            check(try compileSlots([left, right]).allSatisfy(\.reusedCachedBase), "cross-slot cache reusable")
            let canonical = ContentBlockerIncrementalCache.canonicalFilterOrder([left, right])
            try writeFilter(canonical[0], "! emptied owner\n", in: container, bumpMtime: true)
            let moved = try compileSlots([left, right])
            try expectMatchesFresh([left, right], "emptied owner invalidates dependents")
            check(moved.reduce(0) { $0 + $1.safariRulesCount } == baseline, "later copy takes ownership")

            try writeFilter(canonical[1], content.uppercased() + "||added.example^\n", in: container, bumpMtime: true)
            _ = try compileSlots([left, right])
            try expectMatchesFresh([left, right], "added block reaches holding blocker")

            try writeFilter(left, content + "@@||site1.example^\n", in: container, bumpMtime: true)
            try writeFilter(right, content, in: container, bumpMtime: true)
            let withExc = try compileSlots([left, right])
            try expectMatchesFresh([left, right], "exception reaches holding blocker")
            check(withExc.reduce(0) { $0 + $1.safariRulesCount } > baseline, "slot-local exception keeps separate blocking copy")
        }
    }

    private static func testCrossTargetExceptions() throws {
        try withTempContainer("issue836") { container, group in
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .iOS)
            let blocker = mkFilter("Blocker", cat: .privacy, rules: 500), excepter = mkFilter("Excepter", rules: 5)
            try writeFilter(blocker, (1...500).map { "||site\($0).example^" }.joined(separator: "\n") + "\n||bing.com/fd/ls/GLinkPing.aspx?\n||tracker.example^\n", in: container)
            try writeFilter(excepter, "||ads.example^\n@@||bing.com/fd/ls/GLinkPing.aspx?\n@@||sub.tracker.example/path$script\n@@||unrelated.example^\n@@||ads.example^$domain=news.example", in: container)
            let selection = [blocker, excepter], ordered = ContentBlockerMappingService.orderedForCompilation(selection)
            let mapping = ContentBlockerMappingService.distribute(selectedFilters: selection, across: targets)
            let slotOf = { (f: FilterList) in mapping.first(where: { $0.value.contains(where: { $0.id == f.id }) })?.key }
            check(slotOf(blocker) != nil && slotOf(blocker) != slotOf(excepter), "lists must land in different blockers")
            func compileAll() throws -> (blockers: [[[String: Any]]], reused: [Bool]) {
                var blockers: [[[String: Any]]] = [], reused: [Bool] = []
                for slot in targets {
                    let out = try compileTarget(mapping[slot] ?? [], ordered: ordered, target: slot, all: targets, group: group, container: container)
                    blockers.append(try readRules(slot.rulesFilename, in: container)); reused.append(out.reusedCachedBase)
                }
                return (blockers, reused)
            }
            let glink = "https://www.bing.com/fd/ls/GLinkPing.aspx?IG=1", first = try compileAll()
            func blocks(_ url: String, on host: String = "page.example", type: String = "script") -> Bool { safariBlocks(url, on: host, type: type, in: first.blockers) }
            check(blocks("https://site1.example/x.js") && blocks("https://tracker.example/x.js") && !blocks(glink)
                  && !blocks("https://sub.tracker.example/path/x.js") && blocks("https://sub.tracker.example/path/x.js", type: "image")
                  && blocks("https://cdn.example/js/widget/ads.js") && !blocks("https://unrelated.example/js/widget/ads.js")
                  && blocks("https://ads.example/a.js") && !blocks("https://ads.example/a.js", on: "news.example"), "cross-target & same-list exceptions")
            check(try compileAll().reused.allSatisfy { $0 }, "unchanged cross-target inputs hit cache")
            try writeFilter(excepter, "||ads.example^\n@@||unrelated.example^\n", in: container, bumpMtime: true)
            let rebuilt = try compileAll()
            check(safariBlocks(glink, on: "page.example", in: rebuilt.blockers) && !safariBlocks("https://unrelated.example/js/widget/ads.js", on: "page.example", in: rebuilt.blockers), "removed exception restores block while keeping remaining exception")
        }
    }

    private static func testSiteExclusionIgnoreSegment() throws {
        try withTempContainer("site-excl-seg") { container, group in
            let target = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)[0]
            var excluded = mkFilter("excluded", url: "https://example.com/a.txt", cat: .privacy); excluded.excludedSites = ["example.com", "shop.*"]
            let other = mkFilter("other", url: "https://example.com/b.txt", cat: .privacy)
            try writeFilter(excluded, (0..<2000).map { "||tracker\($0).net^" }.joined(separator: "\n") + "\n||scoped.net^$domain=news.org\n@@||allowed.net^\n", in: container)
            try writeFilter(other, "||other.net^\n", in: container)
            _ = try compileTarget([excluded, other], target: target, group: group, container: container)
            let rules = try readRules(target.rulesFilename, in: container)
            let conditioned = rules.filter { let t = $0["trigger"] as? [String: Any] ?? [:]; return t["unless-domain"] != nil || t["unless-top-url"] != nil }.count
            func blocked(_ url: String, on host: String) -> Bool { safariBlocks(url, on: host, in: [rules]) }
            check(conditioned < 10, "unscoped rules carry no per-rule negation: \(conditioned)")
            check(blocked("https://tracker7.net/x.js", on: "news.org") && !blocked("https://tracker7.net/x.js", on: "www.example.com")
                  && !blocked("https://scoped.net/x.js", on: "example.com") && blocked("https://scoped.net/x.js", on: "news.org")
                  && blocked("https://other.net/x.js", on: "example.com")
                  && !blocked("https://tracker7.net/x.js", on: "www.shop.co.uk") && blocked("https://tracker7.net/x.js", on: "shopping.com"), "site exclusion ignore segment")
        }
    }

    private static func testDomainCaseNormalization() throws {
        try withTempContainer("domain-case") { container, group in
            CosmeticFilteringPreference.setEnabled(true, groupIdentifier: group)
            let target = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)[0]
            let list = mkFilter("mixed case", url: "https://example.com/list.txt", cat: .foreign)
            try writeFilter(list, "~Foo.COM,~bar.com##.ad\n##a[href*=\"Karo.Studio\"]>img\n##.generic-ad\n", in: container)
            _ = try compileTarget([list], target: target, group: group, container: container)
            let rules = try readRules(target.rulesFilename, in: container)
            let domains = rules.flatMap { let t = $0["trigger"] as? [String: Any] ?? [:]; return (t["if-domain"] as? [String] ?? []) + (t["unless-domain"] as? [String] ?? []) }
            let selectors = rules.compactMap { ($0["action"] as? [String: Any])?["selector"] as? String }
            check(Set(["*foo.com", "*bar.com"]).isSubset(of: domains) && domains.allSatisfy { $0 == $0.lowercased() } && selectors.contains { $0.contains("Karo.Studio") }, "domains lowercased while selectors keep case")
        }
    }

    private static func testSpotifyAdFallback() throws {
        let adMedia = [
            "https://adstudio-assets.scdn.co/mp3/c4a0aa2af6fb7edb210cf4e54ef8294f60652b48.mp3", "https://audio.scdn.co/mp3/ad.mp3",
            "https://p.scdn.co/mp3-ad/ad.mp3", "https://track.amillionads.com/a.mp3", "https://ads.2mdn.net/a.mp3",
            "https://ads.adxcel.com/a.mp3", "https://www.spotify.com/ad-logic/a.mp3",
        ]
        try withTempContainer("spotify-fallback") { container, group in
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .iOS)
            let ads = mkFilter("Ads", rules: 9)
            try writeFilter(ads, "||adstudio-assets.scdn.co^\n||scdn.co/mp3/\n||scdn.co/mp3-ad/\n||amillionads.com^\n||2mdn.net^\n||adxcel.com^\n||spotify.com/ad-logic/\n||scdn.co/audio/\n||blocked.example^", in: container)
            let ordered = ContentBlockerMappingService.orderedForCompilation([ads])
            let mapping = ContentBlockerMappingService.distribute(selectedFilters: [ads], across: targets)
            let blockers = try targets.map { slot -> [[String: Any]] in
                _ = try compileTarget(mapping[slot] ?? [], ordered: ordered, target: slot, all: targets, group: group, container: container)
                return try readRules(slot.rulesFilename, in: container)
            }
            for url in adMedia {
                check(!safariBlocks(url, on: "open.spotify.com", type: "media", in: blockers) && safariBlocks(url, on: "page.example", type: "media", in: blockers) && safariBlocks(url, on: "open.spotify.com", type: "script", in: blockers), "Spotify media/script \(url)")
            }
            let song = "https://ap.scdn.co/audio/track.mp3"
            check(!safariBlocks(song, on: "open.spotify.com", type: "media", in: blockers) && safariBlocks(song, on: "page.example", type: "media", in: blockers) && safariBlocks("https://blocked.example/x.mp3", on: "open.spotify.com", type: "media", in: blockers), "Spotify music and unrelated blocks")

            typealias Rule = RemoveParamDNRRuleGenerator.DeclarativeRule
            let spotifyRedirectFilters = ["||scdn.co/mp3-ad/", "||scdn.co/mp3/", "||adstudio-assets.scdn.co^", "||amillionads.com^", "||2mdn.net^", "||adxcel.com^", "||spotify.com/ad-logic/"]
            let spText = spotifyRedirectFilters.map { "\($0)$media,redirect=noop-1s.mp4:10,domain=open.spotify.com" }.joined(separator: "\n") + "\n||2mdn.net^$media,redirect=noop-1s.mp4:10,domain=example.com\n||ads.example/tag.js$script,redirect=noopjs"
            try spText.write(to: container.appendingPathComponent("Spotify.txt"), atomically: true, encoding: .utf8)
            _ = try RemoveParamDNRRuleGenerator.saveRules(for: [mkFilter("Spotify")], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: container)
            let dnr = try JSONDecoder().decode([Rule].self, from: Data(contentsOf: container.appendingPathComponent(RemoveParamDNRRuleGenerator.rulesFilename))).filter { $0.action.redirect?.extensionPath != nil }
            func applies(_ rule: Rule, on host: String, type: String) -> Bool {
                func listed(_ sites: [String]?) -> Bool { sites?.contains { host == $0 || host.hasSuffix("." + $0) } ?? false }
                guard rule.condition.resourceTypes?.contains(type) ?? true else { return false }
                return (rule.condition.domains.map(listed) ?? true) && !listed(rule.condition.excludedDomains)
            }
            for pat in spotifyRedirectFilters { check(!dnr.contains(where: { $0.condition.urlFilter == pat && applies($0, on: "open.spotify.com", type: "media") }), "Spotify DNR redirect skipped: \(pat)") }
            check(dnr.contains(where: { $0.condition.urlFilter == "||2mdn.net^" && applies($0, on: "example.com", type: "media") })
                  && dnr.contains(where: { $0.condition.urlFilter == "||ads.example/tag.js" && applies($0, on: "open.spotify.com", type: "script") }), "other-site and unrelated DNR redirects preserved")
        }
    }

    private static func testSiteCompatibilityRules() throws {
        try withTempContainer("issue-1278-compat") { container, group in
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .iOS)
            let ads = mkFilter("Ads", cat: .ads, rules: 10)
            let privacy = mkFilter("Privacy", cat: .privacy, rules: 10)
            try writeFilter(ads, """
                ||g.doubleclick.net^
                ||ad.doubleclick.net^
                ||imasdk.googleapis.com^
                ||html-load.com^$important,domain=kurashiru.com
                ||ads.adrise.tv^$3p
                .mp4$media,redirect=noopmp3-0.1s,domain=tubitv.com
                """, in: container)
            try writeFilter(privacy, """
                ||adservice.google.
                .doubleclick.net/$image
                ||kameleoon.eu^$third-party
                """, in: container)
            let selected = [ads, privacy]
            let ordered = ContentBlockerMappingService.orderedForCompilation(selected)
            let mapping = ContentBlockerMappingService.distribute(selectedFilters: selected, across: targets)
            let blockers = try targets.map { slot -> [[String: Any]] in
                _ = try compileTarget(mapping[slot] ?? [], ordered: ordered, target: slot, all: targets, group: group, container: container)
                return try readRules(slot.rulesFilename, in: container)
            }

            // 1. wwmt.com Admiral rotated CDN truescuba.com is blocked even without EasyPrivacy.
            check(safariBlocks("https://truescuba.com/assets/g50s21rav/qu4.js", on: "wwmt.com", type: "script", in: blockers), "truescuba.com blocked on wwmt.com")
            check(!safariBlocks("https://truescuba.com/assets/g50s21rav/qu4.js", on: "truescuba.com", type: "script", in: blockers), "truescuba.com 3p scoped")

            // 2. Tubi native HLS fMP4 segments are not blocked or DNR-redirected in Safari.
            check(!safariBlocks("https://nc-aka2.tubi.video/abc/123.mp4?hdntl=1", on: "tubitv.com", type: "media", in: blockers), "Tubi HLS mp4 allowed")
            check(!safariBlocks("https://imasdk.googleapis.com/js/sdkloader/ima3.js", on: "tubitv.com", type: "script", in: blockers), "Tubi ima3.js allowed")
            check(safariBlocks("https://ads.adrise.tv/ad.mp4", on: "tubitv.com", type: "media", in: blockers), "Tubi ads.adrise.tv still blocked")
            for host in ["rainmaker", "rainmaker4"] {
                check(safariBlocks("https://\(host).production-public.tubi.io/v2/rev/vod/WEB?app_id=tubitv&app_mode=DEFAULT_MODE&content_id=1&now_pos=0&pub_id=05e&vpaid_enabled=false&os=Mac%20OS", on: "tubitv.com", type: "raw", in: blockers), "Tubi \(host) ad-break request blocked")
            }
            let advancedRules = try FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasSuffix(".advanced.txt") }.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
            check(safariBlocks("https://html-load.com/sdk.js", on: "www.kurashiru.com", type: "script", in: blockers), "Kurashiru keeps AdGuard Base SDK block")
            check(advancedRules.contains("kurashiru.com#%#window.addEventListener"), "Kurashiru recovery guard emitted")
            check(advancedRules.contains("$.items[?(@.ad_id)]"), "Tubi ad-item scriptlet emitted")

            typealias Rule = RemoveParamDNRRuleGenerator.DeclarativeRule
            _ = try RemoveParamDNRRuleGenerator.saveRules(for: selected, disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: container)
            let dnr = try JSONDecoder().decode([Rule].self, from: Data(contentsOf: container.appendingPathComponent(RemoveParamDNRRuleGenerator.rulesFilename)))
            check(!dnr.contains(where: { $0.action.redirect?.extensionPath != nil && ($0.condition.domains?.contains("tubitv.com") == true) }), "Tubi .mp4 noopmp3 DNR redirect suppressed")

            // 3. Paramount+ Google DAI streams and SDK dependencies punch through both Ads and Privacy blockers.
            check(!safariBlocks("https://imasdk.googleapis.com/js/sdkloader/ima3_dai.js", on: "www.paramountplus.com", type: "script", in: blockers), "Paramount ima3_dai.js allowed")
            check(!safariBlocks("https://pubads.g.doubleclick.net/ondemand/hls/content/123/vid/456/streams/789/master.m3u8", on: "www.paramountplus.com", type: "media", in: blockers), "Paramount DAI HLS stream allowed")
            check(!safariBlocks("https://pubads.g.doubleclick.net/ondemand/dash/content/123/vid/456/streams/789/manifest.mpd", on: "www.paramountplus.com", type: "raw", in: blockers), "Paramount DAI DASH stream allowed")
            check(!safariBlocks("https://ad.doubleclick.net/ddm/ad/pixel.gif", on: "www.paramountplus.com", type: "image", in: blockers), "Paramount doubleclick image allowed")
            check(!safariBlocks("https://adservice.google.com/adsid/integrator.js", on: "www.paramountplus.com", type: "script", in: blockers), "Paramount adservice integrator allowed")
            check(safariBlocks("https://pubads.g.doubleclick.net/ondemand/hls/content/123/vid/456/streams/789/time-events.json", on: "www.paramountplus.com", type: "raw", in: blockers), "Paramount DAI time-events.json still blocked")
            check(safariBlocks("https://pubads.g.doubleclick.net/ondemand/hls/content/123/vid/456/streams/789/master.m3u8", on: "example.com", type: "media", in: blockers), "Unrelated site pubads still blocked")

            // 4. Generation-NT GAM ad wrappers compile to native css-display-none rules for SFSafariViewController (#1281).
            let gntCssSelectors = blockers.flatMap { $0 }.compactMap { rule -> String? in
                guard (rule["action"] as? [String: Any])?["type"] as? String == "css-display-none",
                      let trigger = rule["trigger"] as? [String: Any],
                      let domains = trigger["if-domain"] as? [String],
                      domains.contains(where: { $0 == "*generation-nt.com" || $0 == "generation-nt.com" })
                else { return nil }
                return (rule["action"] as? [String: Any])?["selector"] as? String
            }
            check(gntCssSelectors.contains(where: { $0.contains("div.pub") })
                  && gntCssSelectors.contains(where: { $0.contains("div[id^=\"gam-\"]") }), "Generation-NT native css-display-none rules emitted (#1281)")

            // 5. Heise Kameleoon anti-flicker compatibility keeps Safari Reader working without unblocking tracking (#1284).
            let allAdvanced = targets.compactMap {
                try? String(contentsOf: container.appendingPathComponent($0.rulesFilename + ".advanced.txt"), encoding: .utf8)
            }.joined(separator: "\n")
            let allBaseAdvanced = targets.compactMap {
                let baseName = $0.rulesFilename.replacingOccurrences(of: ".json", with: ".base.json.advanced.txt")
                return try? String(contentsOf: container.appendingPathComponent(baseName), encoding: .utf8)
            }.joined(separator: "\n")
            let combinedAdvanced = allAdvanced + "\n" + allBaseAdvanced
            check(combinedAdvanced.contains("kameleoonDisplayPageTimeOut"), "Heise Kameleoon set-constant scriptlet emitted (#1284)")
            check(combinedAdvanced.contains("kameleoonLoadingStyleSheet"), "Heise Kameleoon style removal emitted (#1284)")
            check(safariBlocks("https://yxsu5ufd2m.kameleoon.eu/engine.js", on: "www.heise.de", type: "script", in: blockers), "Heise Kameleoon tracker remains blocked (#1284)")

            // 6. XVideos / XNXX rotating-domain VAST video ads and PopUnder/interstitial endpoints are blocked natively + via scriptlets.
            for site in ["www.xvideos.com", "www.xnxx.com"] {
                check(safariBlocks("https://s.kghicvk.com/v1/vast.php?ts=123&idz=3761585", on: site, type: "fetch", in: blockers), "\(site) rotating VAST video ad blocked")
                check(safariBlocks("https://\(site)/capping-manager/p/cr", on: site, type: "fetch", in: blockers), "\(site) popunder capping-manager blocked")
                check(safariBlocks("https://s.kghicvk.com/venor.php?cookieconsent=true", on: site, type: "fetch", in: blockers), "\(site) venor popunder check blocked")
                check(safariBlocks("https://a.opoxv.com/popunder1000.js", on: site, type: "script", in: blockers), "\(site) popunder1000.js blocked")
            }
            check(combinedAdvanced.contains("xv.conf.dyn.pps"), "XVideos/XNXX PopUnder disable scriptlet emitted")
            check(combinedAdvanced.contains("xv.sda.pp.bNotCtaClick"), "XVideos/XNXX PopUnder CTA guard scriptlet emitted")
            check(combinedAdvanced.contains("html5player.disableVideoAds"), "XVideos/XNXX HTML5Player disableVideoAds scriptlet emitted")
        }
    }

    // MARK: - Slot Overflow & Budget Rejection

    private static func testSlotOverflowAndBudgetRejection() throws {
        try withTempContainer("overflow") { container, group in
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .iOS)
            let counts = [400_000, 108_487, 86_027, 56_426, 28_178, 23_540, 4_862, 3_564, 3_108, 2_547, 2_408, 1_831, 403, 38, 1]
            let upgrade = counts.enumerated().map { i, count -> FilterList in
                var f = FilterList(name: "upgrade-\(i)", url: URL(string: "https://example.com/\(i)")!, category: .ads, isSelected: true)
                f.sourceRuleCount = count; return f
            }
            let packed = ContentBlockerMappingService.plan(selectedFilters: upgrade, across: targets)
            for t in targets {
                let est = (packed.filtersByTarget[t] ?? []).reduce(0) { total, f in
                    let parts = packed.shardsByTarget[t]?[f.id]?.count ?? 1
                    return total + ((f.sourceRuleCount ?? 0) + parts - 1) / parts
                }
                check(est < ContentBlockerService.safariContentBlockerRuleLimit, "upgrade plan strands capacity: \(est)")
            }

            func makeList(_ name: String, _ count: Int, _ extra: String = "") throws -> FilterList {
                var f = FilterList(name: name, url: URL(string: "https://example.com/\(name).txt")!, category: .ads, isSelected: true)
                let text = (0..<count).map { "||\(name)-\($0).example^" }.joined(separator: "\n") + "\n" + extra
                f.sourceRuleCount = FilterList.countRules(in: text)
                try writeFilter(f, text, in: container)
                return f
            }
            func compile(_ filters: [FilterList], _ selection: [FilterList], _ slot: ContentBlockerTargetInfo, among: [ContentBlockerTargetInfo] = targets) throws -> ContentBlockerService.ContentBlockerTargetOutcome {
                try ContentBlockerService.compileTargetRules(
                    filters: filters, orderedSelectedFilters: ContentBlockerMappingService.orderedForCompilation(selection),
                    targetInfo: slot, allTargets: among, disabledSites: [], extraRulesText: nil, groupIdentifier: group, containerURL: container)
            }

            let big = try makeList("big", 170_000, "@@||big-7.example^")
            let selection = [big, try makeList("small", 1_000)]
            let mapping = ContentBlockerMappingService.distribute(selectedFilters: selection, across: targets)
            checkEqual(targets.filter { mapping[$0]?.contains { $0.id == big.id } == true }.count, 2, "170k list splits across 2 blockers")
            var compiled = 0, blockers: [[[String: Any]]] = []
            for slot in targets {
                let out = try compile(mapping[slot] ?? [], selection, slot)
                check(out.truncatedRuleCount == 0, "\(slot.displayName) overflowed")
                blockers.append(try readRules(slot.rulesFilename, in: container))
                compiled += out.safariRulesCount
            }
            check(compiled >= 170_000, "split list keeps rules: \(compiled)")
            check(["big-0", "big-169999", "small-0"].allSatisfy { safariBlocks("https://\($0).example/x.js", on: "page.example", in: blockers) }
                  && !safariBlocks("https://big-7.example/x.js", on: "page.example", in: blockers), "split list blocks and keeps exceptions")

            // Underestimated 170k list forced into 1 blocker is rejected and preserves prior saved output.
            var hidden = try makeList("hidden", 170_000)
            hidden.sourceRuleCount = 50_000
            let slot = targets[0]
            let saved = try Data(contentsOf: container.appendingPathComponent(slot.rulesFilename))
            for attempt in 1...2 {
                var rejected = false
                do { _ = try compile([hidden], [hidden], slot, among: [slot]) }
                catch { rejected = "\(error)".contains("exceeds content blocker budget") }
                let currentData = try Data(contentsOf: container.appendingPathComponent(slot.rulesFilename))
                check(rejected && currentData == saved, "overflow rejected and prior file preserved on attempt \(attempt)")
            }
        }
    }

    // MARK: - Compilation Provenance & Schema Migration (#742)

    private static func testCompilationProvenanceAndMigration() throws {
        // Protobuf field 13 (uniqueRuleCount) vs field 16 (admittedSourceRuleCount).
        var legacy = Wblock_Data_FilterListData()
        legacy.id = UUID().uuidString; legacy.name = "Legacy"; legacy.url = "https://example.com/legacy.txt"
        legacy.category = .custom; legacy.uniqueRuleCount = 123
        let decLegacy = try Wblock_Data_FilterListData(serializedBytes: legacy.serializedData())
        check(decLegacy.hasUniqueRuleCount && decLegacy.uniqueRuleCount == 123 && !decLegacy.hasAdmittedSourceRuleCount, "legacy protobuf field isolation")

        var current = Wblock_Data_FilterListData()
        current.id = UUID().uuidString; current.name = "Current"; current.url = "https://example.com/current.txt"
        current.category = .privacy; current.admittedSourceRuleCount = 77
        let decCurrent = try Wblock_Data_FilterListData(serializedBytes: current.serializedData())
        check(decCurrent.hasAdmittedSourceRuleCount && decCurrent.admittedSourceRuleCount == 77 && !decCurrent.hasUniqueRuleCount, "admitted field round-trip")

        // FilterList Codable migration.
        let legacyJSON = Data("""
        {"id":"\(UUID().uuidString)","name":"Legacy Codable","url":"https://example.com/f.txt","category":"Privacy","isCustom":false,"isSelected":true,"description":"","version":"","uniqueRuleCount":456}
        """.utf8)
        check((try JSONDecoder().decode(FilterList.self, from: legacyJSON)).uniqueRuleCount == nil, "legacy Codable key ignored")
        let encoded = try JSONEncoder().encode(FilterList(name: "Current", url: URL(string: "https://example.com/f.txt")!, category: .ads, uniqueRuleCount: 91))
        let obj = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        let decodedCurrent = try JSONDecoder().decode(FilterList.self, from: encoded)
        check(obj?["admittedSourceRuleCount"] as? Int == 91 && obj?["uniqueRuleCount"] == nil
              && decodedCurrent.uniqueRuleCount == 91, "admitted Codable key only")

        // Live compile provenance, backup exclusion, scratch cleanup, cache reuse & stale sidecar handling.
        try withTempContainer("provenance") { container, group in
            CosmeticFilteringPreference.setEnabled(false, groupIdentifier: group)
            let target = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)[0]
            var listA = FilterList(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "listA", url: URL(string: "https://example.com/a.txt")!, category: .ads, isSelected: true)
            var listB = FilterList(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "listB", url: URL(string: "https://example.com/b.txt")!, category: .ads, isSelected: true)
            listA.sourceRuleCount = 3; listB.sourceRuleCount = 3
            try writeFilter(listA, "||shared.example^\nfirst.example##.ad\n||first.example^\n", in: container)
            try writeFilter(listB, "||shared.example^\nsecond.example##.ad\n||second.example^\n", in: container)

            func compile() throws -> ContentBlockerService.ContentBlockerTargetOutcome {
                try ContentBlockerService.compileTargetRules(
                    filters: [listB, listA], orderedSelectedFilters: ContentBlockerMappingService.orderedForCompilation([listB, listA]),
                    targetInfo: target, allTargets: [target], disabledSites: [], extraRulesText: nil, groupIdentifier: group, containerURL: container)
            }
            let first = try compile()
            check(!first.reusedCachedBase && first.safariRulesCount > 0, "first provenance build")
            let base = ContentBlockerIncrementalCache.baseRulesFilename(for: target.rulesFilename)
            for file in [target.rulesFilename, base, "\(base).count", "\(target.rulesFilename).published-state.json",
                         ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: target.rulesFilename)] {
                check((try container.appendingPathComponent(file).resourceValues(forKeys: [.isExcludedFromBackupKey])).isExcludedFromBackup == true,
                      "\(file) excluded from backups")
            }
            let scratch = container.appendingPathComponent("Library/Caches/FilterCompilation")
            let scratchEmpty = try !FileManager.default.fileExists(atPath: scratch.path) || FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty
            let savedCount = try readRules(target.rulesFilename, in: container).count
            check(scratchEmpty, "scratch cleaned")
            check(first.admittedSourceRuleCountsByFilterID[listA.id] == 2 && first.admittedSourceRuleCountsByFilterID[listB.id] == 1
                  && savedCount == first.safariRulesCount, "provenance counts & saved JSON match")

            let second = try compile()
            check(second.reusedCachedBase && second.admittedSourceRuleCountsByFilterID == first.admittedSourceRuleCountsByFilterID, "cache preserves provenance")

            let sidecar = container.appendingPathComponent(target.rulesFilename + ".source-rule-provenance.json")
            var stale = try JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as! [String: Any]
            stale["inputSignature"] = "different-input"
            try JSONSerialization.data(withJSONObject: stale).write(to: sidecar)
            let third = try compile()
            check(third.reusedCachedBase && third.admittedSourceRuleCountsByFilterID.isEmpty, "stale sidecar suppressed while keeping cache reuse")
        }
    }

    // MARK: - Safari Rule Limit Cap & Finalization

    private static func testSafariRuleLimitCapAndFinalization() throws {
        checkEqual(ContentBlockerService.safariContentBlockerRuleLimit, 150_000, "Safari rule limit")
        for sites in [[], [" Example.com ", "EXAMPLE.com", "other.example", "not a host"]] {
            let reserved = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: Data("[]".utf8), disabledSites: sites, knownBaseCount: 0, ruleLimit: .max)
            let limits = ContentBlockerService.nativePlanLimits(disabledSites: sites)
            checkEqual(limits.rules + reserved.ruleCount, ContentBlockerService.safariContentBlockerRuleLimit, "reserved site-exception rules")
            if ContentBlockerService.safariContentBlockerJSONSizeLimit > 0 {
                checkEqual(limits.bytes + (reserved.ruleCount == 0 ? 0 : reserved.json.count - 1), ContentBlockerService.safariContentBlockerJSONSizeLimit, "reserved bytes")
            } else {
                checkEqual(limits.bytes, 0, "macOS disables byte cap")
            }
        }

        func blockRule(_ f: String) -> [String: Any] { ["trigger": ["url-filter": f], "action": ["type": "block"]] }
        func compact(_ obj: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), as: UTF8.self) }
        func parse(_ data: Data) -> [[String: Any]] { (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? [] }
        func filterOf(_ r: [String: Any]) -> String? { (r["trigger"] as? [String: Any])?["url-filter"] as? String }
        func isIgnore(_ r: [String: Any], _ domains: [String]) -> Bool {
            let expected = domains.map {
                let host = $0.hasPrefix("*") ? String($0.dropFirst()) : $0
                return #"^[a-z]+://([a-z0-9._-]+\.)?"# + NSRegularExpression.escapedPattern(for: host) + "[/:?#]"
            }
            return (r["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules"
                && filterOf(r) == ".*" && ((r["trigger"] as? [String: Any])?["if-top-url"] as? [String]) == expected
        }

        let three = Data(compact([blockRule("a"), blockRule("b"), blockRule("c")]).utf8)
        let unchanged = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: three, disabledSites: [], knownBaseCount: 3)
        check(unchanged.ruleCount == 3 && unchanged.truncatedRuleCount == 0 && unchanged.json == three, "empty disabled sites unchanged")

        let under = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: three, disabledSites: ["example.com"], knownBaseCount: 3)
        let underR = parse(under.json)
        check(under.ruleCount == 4 && underR.count == 4 && filterOf(underR[0]) == "a" && isIgnore(underR[3], ["*example.com"]), "under-limit appends ignore")
        let ignorePatterns = ((underR[3]["trigger"] as? [String: Any])?["if-top-url"] as? [String]) ?? []
        check(ignorePatterns.contains { "https://www.example.com:8443/a".range(of: $0, options: .regularExpression) != nil }
              && !ignorePatterns.contains { "https://shop.test/?http://example.com/".range(of: $0, options: .regularExpression) != nil },
              "host-anchored ignore rule does not match disabled site in query string")

        let atLimit = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: three, disabledSites: ["example.com"], knownBaseCount: 3, ruleLimit: 3)
        let atR = parse(atLimit.json)
        check(atLimit.ruleCount == 3 && atLimit.truncatedRuleCount == 1 && filterOf(atR[0]) == "a" && filterOf(atR[1]) == "b" && isIgnore(atR[2], ["*example.com"]), "at-limit drops base rule")

        let two = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: three, disabledSites: ["one.example", "two.example"], knownBaseCount: 3, ruleLimit: 3)
        let twoR = parse(two.json)
        check(two.ruleCount == 3 && two.truncatedRuleCount == 1 && isIgnore(twoR[2], ["*one.example", "*two.example"]), "batched ignore rule")

        let empty = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: Data("[]".utf8), disabledSites: ["example.com"], knownBaseCount: 0)
        check(empty.ruleCount == 1 && isIgnore(parse(empty.json)[0], ["*example.com"]), "empty base gets ignore rule")

        let norm = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: three, disabledSites: [" Example.com ", "EXAMPLE.com", "not a host"], knownBaseCount: 3)
        check(norm.ruleCount == 4 && isIgnore(parse(norm.json)[3], ["*example.com"]), "duplicate/invalid sites normalized")

        let padded = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: Data("\n  [ ]  \n".utf8), disabledSites: ["example.com"], knownBaseCount: 0)
        check(padded.ruleCount == 1 && padded.json.first == UInt8(ascii: "[") && padded.json.last == UInt8(ascii: "]")
              && isIgnore(parse(padded.json)[0], ["*example.com"]), "padded empty array cleaned")

        let ignoreOnly = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: three, disabledSites: ["one.example", "two.*"], knownBaseCount: 3, ruleLimit: 1)
        check(ignoreOnly.ruleCount == 1 && ignoreOnly.truncatedRuleCount == 3 && isIgnore(parse(ignoreOnly.json)[0], ["*one.example"]), "ignore-only cap")

        let over = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: three, disabledSites: [], knownBaseCount: 3, ruleLimit: 2)
        check(over.ruleCount == 2 && over.truncatedRuleCount == 1 && parse(over.json).count == 2, "over-limit base truncated")

        try withTempContainer("rule-limit-preserve") { container, _ in
            let filename = "test-rules.json", targetURL = container.appendingPathComponent(filename)
            let prior = compact([blockRule("prior")])
            try prior.write(to: targetURL, atomically: true, encoding: .utf8)
            for (sites, limit) in [([String](), 2), (["example.com"], 3)] {
                let res = try ContentBlockerService.finalizeAndSaveContentBlockerIfWithinLimit(
                    baseJSON: three, disabledSites: sites, knownBaseCount: 3, ruleLimit: limit,
                    groupIdentifier: "unused.test.group", targetRulesFilename: filename, containerURL: container)
                let onDisk = try String(contentsOf: targetURL, encoding: .utf8)
                check(res.truncatedRuleCount == 1 && !res.outputChanged && onDisk == prior,
                      "over-limit publish preserves prior valid target")
            }
        }
    }

    // MARK: - WBE Upgrade, UpgradeStateStore & Rule Repair

    private static func testWbeUpgradeAndRepair() async throws {
        try await withTempContainerAsync("wbe-upgrade") { container, group in
            // UpgradeStateStore gate, migration, corruption recovery & unapplied changes (#1213).
            let gateURL = container.appendingPathComponent("gate.json")
            check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: gateURL) != ContentBlockerService.upgradeSignature, "gate starts unapplied")
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            for stale in ["3.2.3|9", "\(version)|old|\(ContentBlockerService.compilerIdentity)",
                          "\(version)|\(ContentBlockerService.embeddedCompatibilityRulesVersion)|old"] {
                UpgradeStateStore.setLastAppliedUpgradeSignature(stale, storeURL: gateURL)
                check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: gateURL) != ContentBlockerService.upgradeSignature, "rejects stale sig \(stale)")
            }
            UpgradeStateStore.setLastAppliedUpgradeSignature(ContentBlockerService.upgradeSignature, storeURL: gateURL)
            check(UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: gateURL) == ContentBlockerService.upgradeSignature, "accepts current sig")

            let stateURL = container.appendingPathComponent("state.json")
            let legacySuite = "test.wblock.upgrade-legacy.\(UUID().uuidString)"
            let legacyDefaults = UserDefaults(suiteName: legacySuite)!
            defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
            let handoverID = UUID()
            check(!UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL)
                  && UpgradeStateStore.adGuardHandoverPending(legacyKey: "wBlock.adGuardHandoverPending.4", storeURL: stateURL) == nil, "state starts clean")
            legacyDefaults.set(true, forKey: "wBlock.upgradeNotice.4.0")
            legacyDefaults.set("legacy-sig", forKey: SharedAutoUpdateManager.lastAppliedUpgradeSignatureKey)
            legacyDefaults.set(true, forKey: "wBlock.changedDefaults.4.0.2")
            legacyDefaults.set([handoverID.uuidString], forKey: "wBlock.adGuardHandoverPending.4")
            check(UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL, legacyDefaults: legacyDefaults)
                  && UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: stateURL, legacyDefaults: legacyDefaults) == "legacy-sig"
                  && UpgradeStateStore.hasCompletedMigration("wBlock.changedDefaults.4.0.2", storeURL: stateURL, legacyDefaults: legacyDefaults)
                  && UpgradeStateStore.adGuardHandoverPending(legacyKey: "wBlock.adGuardHandoverPending.4", storeURL: stateURL, legacyDefaults: legacyDefaults) == [handoverID],
                  "legacy UserDefaults keys migrate")
            legacyDefaults.removePersistentDomain(forName: legacySuite)
            check(UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL)
                  && UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: stateURL) == "legacy-sig"
                  && UpgradeStateStore.hasCompletedMigration("wBlock.changedDefaults.4.0.2", storeURL: stateURL)
                  && UpgradeStateStore.adGuardHandoverPending(legacyKey: "wBlock.adGuardHandoverPending.4", storeURL: stateURL) == [handoverID],
                  "migrated values persist in file alone")
            UpgradeStateStore.reset(storeURL: stateURL)
            check(!UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL) && UpgradeStateStore.lastAppliedUpgradeSignature(storeURL: stateURL) == nil, "reset clears state")

            legacyDefaults.set("stale-fail", forKey: "wBlock.lastFailedUpgradeSignature")
            check(UpgradeStateStore.lastFailedUpgradeSignature(storeURL: stateURL, legacyDefaults: legacyDefaults) == "stale-fail"
                  && legacyDefaults.string(forKey: "wBlock.lastFailedUpgradeSignature") == nil, "failed sig migrates and clears legacy key")
            UpgradeStateStore.setLastFailedUpgradeSignature(nil, storeURL: stateURL)
            check(UpgradeStateStore.lastFailedUpgradeSignature(storeURL: stateURL, legacyDefaults: legacyDefaults) == nil, "cleared failed sig stays nil")

            try Data("{corrupt".utf8).write(to: stateURL)
            UpgradeStateStore.markUpgradeNoticeSeen(storeURL: stateURL)
            check((try String(contentsOf: stateURL.appendingPathExtension("corrupt"), encoding: .utf8)) == "{corrupt"
                  && UpgradeStateStore.hasSeenUpgradeNotice(storeURL: stateURL), "corrupt store quarantined and healed")
            UpgradeStateStore.reset(storeURL: stateURL)

            check(!UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL), "unapplied starts clean")
            let t1 = UpgradeStateStore.markUnappliedFilterChanges(storeURL: stateURL)
            check(UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL) && UpgradeStateStore.unappliedFilterChangesToken(storeURL: stateURL) == t1, "token persists")
            let t2 = UpgradeStateStore.markUnappliedFilterChanges(storeURL: stateURL)
            UpgradeStateStore.clearUnappliedFilterChanges(ifMatching: t1, storeURL: stateURL)
            check(t2 != t1 && UpgradeStateStore.unappliedFilterChangesToken(storeURL: stateURL) == t2, "stale token never clears newer edit")
            UpgradeStateStore.clearUnappliedFilterChanges(ifMatching: t2, storeURL: stateURL)
            check(!UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL), "matching token clears")
            _ = UpgradeStateStore.markUnappliedFilterChanges(storeURL: stateURL)
            UpgradeStateStore.reset(storeURL: stateURL)
            check(!UpgradeStateStore.hasUnappliedFilterChanges(storeURL: stateURL), "reset clears unapplied")
            check(UpgradeStateStore.startupPendingAction(hasCompletedOnboarding: true, needsRebuild: false, hasPersistedPendingChanges: true, isAdvancedMode: true, isHeadless: false) == .keepPending
                  && UpgradeStateStore.startupPendingAction(hasCompletedOnboarding: true, needsRebuild: false, hasPersistedPendingChanges: true, isAdvancedMode: false, isHeadless: false) == .scheduleBasicAutoApply
                  && UpgradeStateStore.startupPendingAction(hasCompletedOnboarding: false, needsRebuild: true, hasPersistedPendingChanges: true, isAdvancedMode: true, isHeadless: false) == .none,
                  "startupPendingAction matrix")

            for hasEngine in [false, true] {
                check(ContentBlockerService.automaticRebuildDelay(signatureMismatch: true, failedCurrentUpgrade: false, handoverPending: false, hasPublishedEngine: hasEngine) == 0
                      && ContentBlockerService.automaticRebuildDelay(signatureMismatch: true, failedCurrentUpgrade: true, handoverPending: false, hasPublishedEngine: hasEngine) == nil,
                      "automaticRebuildDelay upgrade/failure")
            }
            check(ContentBlockerService.automaticRebuildDelay(signatureMismatch: false, failedCurrentUpgrade: false, handoverPending: false, hasPublishedEngine: true) == 60
                  && ContentBlockerService.automaticRebuildDelay(signatureMismatch: true, failedCurrentUpgrade: true, handoverPending: true, hasPublishedEngine: true) == 0,
                  "automaticRebuildDelay debounce/handover")

            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)
            let list = mkFilter("upgrade", url: "https://example.com/list.txt")
            try writeFilter(list, "||ads.example^\n0.0.0.0 tracker.example\n/banner\\d{2,3}x/$image\n/x{0}/$script,domain=example.org\ngoogle.*##.sponsored\nexample.com##div:has(> .ad)\nexample.com##.promo:has-text(Sponsored)\nexample.com##+js(set-constant, ads, false)\n*$script,3p,denyallow=cdn.example|static.example,domain=site.example\n||bad.example^$badfilter\n||bad.example^\n@@||ads.example/ok^$document", in: container)
            let base = ContentBlockerIncrementalCache.baseRulesFilename(for: targets[0].rulesFilename)
            try #"[{"trigger":{"url-filter":"legacy"},"action":{"type":"block"}}]"#.write(to: container.appendingPathComponent(base), atomically: true, encoding: .utf8)
            try "1".write(to: container.appendingPathComponent("\(base).count"), atomically: true, encoding: .utf8)
            try "example.com#%#//scriptlet('legacy')".write(to: container.appendingPathComponent(ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: targets[0].rulesFilename)), atomically: true, encoding: .utf8)
            check(!ContentBlockerIncrementalCache.hasCoherentBaseRulesCache(targetRulesFilename: targets[0].rulesFilename, groupIdentifier: group, containerURL: container), "legacy cache without engine sidecar rejected")
            let res = try compileTarget([list], target: targets[0], disabled: ["example.*"], group: group, container: container)
            let outData = try Data(contentsOf: container.appendingPathComponent(targets[0].rulesFilename)), outText = String(decoding: outData, as: UTF8.self)
            check(!res.reusedCachedBase && !outText.contains("legacy") && ContentBlockerIncrementalCache.hasCoherentBaseRulesCache(targetRulesFilename: targets[0].rulesFilename, groupIdentifier: group, containerURL: container)
                  && !(res.advancedRulesText ?? "").contains("legacy") && (res.advancedRulesText ?? "").contains("+js(set-constant")
                  && !outText.contains("wbe-trust") && !outText.contains(#""url-filter":"on""#) && !outText.contains(#""url-filter":"off""#), "recompiled output drops legacy rules & trust markers and preserves scriptlets")
            check(await ContentBlockerRuleRepair.repaired(outData) == nil, "WebKit accepts compiled output as is")

            let scriptsOnly = mkFilter("scripts only", url: "https://example.com/s.txt")
            try writeFilter(scriptsOnly, "example.com##+js(set-constant, a, 1)\n! nothing native\n", in: container)
            _ = try compileTarget([scriptsOnly], target: targets[1], group: group, container: container)
            let emptyOut = try Data(contentsOf: container.appendingPathComponent(targets[1].rulesFilename))
            check(await ContentBlockerRuleRepair.repaired(emptyOut) == nil && String(decoding: emptyOut, as: UTF8.self) != "[]", "scripts-only blocker still loads")

            let badRules = #"[{"trigger":{"url-filter":"a"},"action":{"type":"block"}},{"trigger":{"url-filter":""},"action":{"type":"block"}},{"trigger":{"url-filter":"b"},"action":{"type":"block"}}]"#
            let repaired = await ContentBlockerRuleRepair.repaired(Data(badRules.utf8))
            let kept = (try? JSONSerialization.jsonObject(with: repaired?.data ?? Data())) as? [[String: Any]]
            check(repaired?.dropped.count == 1 && kept?.count == 2, "repair drops only the rejected rule")
            check((await ContentBlockerRuleRepair.repaired(Data(#"[{"trigger":{"url-filter":""},"action":{"type":"block"}}]"#.utf8)))?.data == Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8), "repair keeps an inert blocker")
            check(await ContentBlockerRuleRepair.repaired(Data(badRules.replacingOccurrences(of: "block", with: "ignore-previous-rules").utf8)) == nil, "repair never drops a barrier or exception")
        }
    }

    private static func testTargetCompilationAndReloadPassTiming() async {
        let macTargets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)
        func reqs(deadline: Date? = nil, cancelled: Bool) -> [SharedAutoUpdateManager.TargetCompilationRequest] {
            macTargets.map { .init(target: $0, filters: [], allTargets: macTargets, disabledSites: [], orderedFilters: [], extraRulesText: nil, deadline: deadline, minimumTime: 12, isCancelled: { cancelled }) }
        }
        var delivered: [ContentBlockerTargetInfo] = []
        let cancelled = await SharedAutoUpdateManager.compileTargets(reqs(cancelled: true)) { delivered.append($0.target) }
        check(cancelled.count == macTargets.count && Set(delivered) == Set(macTargets) && delivered.count == macTargets.count
              && cancelled.allSatisfy { $0.outcome == nil && $0.failureDescription == nil && $0.budgetExpired == nil }, "cancelled target compilation")
        let expired = await SharedAutoUpdateManager.compileTargets(reqs(deadline: Date().addingTimeInterval(-1), cancelled: false))
        check(expired.count == macTargets.count && expired.allSatisfy { $0.budgetExpired == 0 && $0.outcome == nil }, "expired deadline")
        check((await SharedAutoUpdateManager.compileTargets([]) { _ in check(false, "empty work must not deliver") }).isEmpty, "empty requests")
        let stopped = await Task { withUnsafeCurrentTask { $0?.cancel() }; return await SharedAutoUpdateManager.compileTargets(reqs(cancelled: false)) }.value
        check(stopped.allSatisfy { $0.outcome == nil }, "cancelled parent task")

        let iosTargets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .iOS)
        @Sendable func reloadResult(skipped: Bool) -> ContentBlockerService.ReloadAttemptResult { .init(success: true, skipped: skipped, attempts: skipped ? 0 : 1, durationMs: 0) }
        let verified = await ContentBlockerReloadPolicy.reloadPass(iosTargets, groupIdentifier: "test", reload: { _ in try? await Task.sleep(nanoseconds: 60_000_000); return reloadResult(skipped: true) })
        let minimum = iosTargets.count * 50
        check(verified.results.count == iosTargets.count && verified.durationMs >= minimum, "all-skipped pass measures duration: \(verified.durationMs)ms")
        let slowest = iosTargets.max { $0.slot < $1.slot }!; var order: [String] = []
        let outOfOrder = await ContentBlockerReloadPolicy.reloadPass(iosTargets, groupIdentifier: "test", maxConcurrent: iosTargets.count, reload: { t in
            try? await Task.sleep(nanoseconds: UInt64(t.bundleIdentifier == slowest.bundleIdentifier ? 300 : 20) * 1_000_000)
            return reloadResult(skipped: t.bundleIdentifier != slowest.bundleIdentifier)
        }, onResult: { order.append($0.target.bundleIdentifier) })
        check(order.last == slowest.bundleIdentifier && order.count == iosTargets.count && outOfOrder.durationMs >= 250, "out-of-order pass waits for slowest")
        check((await ContentBlockerReloadPolicy.reloadPass(iosTargets, groupIdentifier: "test", reload: { _ in reloadResult(skipped: true) })).durationMs < minimum, "warm pass adds no fixed delay")

        actor Calls { var log: [String] = []; func add(_ id: String) -> Int { log.append(id); return log.filter { $0 == id }.count } }
        for (recovers, interrupted) in [(true, true), (false, true), (false, false)] {
            let calls = Calls(), failing = iosTargets[0].bundleIdentifier; var reported: [String] = []
            let pass = await ContentBlockerReloadPolicy.reloadPass(iosTargets, groupIdentifier: "test", reload: { t in
                let call = await calls.add(t.bundleIdentifier)
                guard t.bundleIdentifier == failing, !(recovers && call == 2) else { return reloadResult(skipped: false) }
                return .init(success: false, attempts: 5, durationMs: 10, failureReason: "failed", loaderInterrupted: interrupted)
            }, onResult: { reported.append($0.target.bundleIdentifier) })
            let log = await calls.log, result = pass.results.first { $0.target.bundleIdentifier == failing }!.reload
            check(log.count == iosTargets.count + (interrupted ? 1 : 0) && (!interrupted || log.last == failing), "only an interrupted loader is retried, once and last: \(log)")
            check(reported.count == iosTargets.count && pass.results.count == iosTargets.count, "each target is reported once")
            check(result.success == recovers && result.attempts == (recovers ? 6 : interrupted ? 10 : 5), "retry result replaces the first and keeps its attempts: \(result)")
        }
    }

    private static func testCookieNoticesSgCookieOptinCompatibility() throws {
        try withTempContainer("sg-cookie-optin") { container, group in
            let target = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)[0]
            let ads = mkFilter("Basic Ads", cat: .ads)
            let cookies = mkFilter(
                "AdGuard Cookie Notices",
                url: "https://filters.adtidy.org/extension/chromium/filters/18.txt",
                cat: .annoyances
            )
            try writeFilter(ads, "||ads.example^\n", in: container)
            try writeFilter(cookies, "###SgCookieOptin\n", in: container)

            check(!ContentBlockerService.includesCookieNoticesCompatibility(in: [ads]), "ads-only omits sg_cookie_optin compat")
            check(ContentBlockerService.includesCookieNoticesCompatibility(in: [ads, cookies]), "AdGuard Cookie Notices enables sg_cookie_optin compat")

            _ = try ContentBlockerService.compileTargetRules(
                filters: [ads], orderedSelectedFilters: [ads], targetInfo: target, allTargets: [target],
                disabledSites: [], extraRulesText: nil, groupIdentifier: group, containerURL: container
            )
            let jsonWithout = try String(contentsOf: container.appendingPathComponent(target.rulesFilename), encoding: .utf8).lowercased()
            check(!jsonWithout.contains("sg_cookie_optin") && !jsonWithout.contains("cookieoptin"),
                  "sg_cookie_optin script blocks stay absent when AdGuard Cookie Notices is disabled")

            _ = try ContentBlockerService.compileTargetRules(
                filters: [ads, cookies], orderedSelectedFilters: [ads, cookies], targetInfo: target, allTargets: [target],
                disabledSites: [], extraRulesText: nil, groupIdentifier: group, containerURL: container
            )
            let jsonWith = try String(contentsOf: container.appendingPathComponent(target.rulesFilename), encoding: .utf8).lowercased()
            check(jsonWith.contains("sg_cookie_optin") && jsonWith.contains("cookieoptin"),
                  "sg_cookie_optin and cookieOptin.js script blocks compile when AdGuard Cookie Notices is enabled (#1209)")
        }
    }

    private static func testHeadlessRebuildGate() throws {
        try withTempContainer("headless-gate") { root, _ in
            let now: TimeInterval = 10_000, startAt = Date().timeIntervalSince1970 + 0.25
            let children = try (0..<10).map { _ -> (Process, Pipe) in
                let p = Process(), pipe = Pipe()
                p.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); p.arguments = ["--headless-gate-child", root.path, String(now), String(startAt)]
                p.standardOutput = pipe; p.standardError = Pipe(); try p.run(); return (p, pipe)
            }
            let allowed = children.reduce(into: 0) { count, child in
                child.0.waitUntilExit(); check(child.0.terminationStatus == 0, "headless gate child exited cleanly")
                if String(data: child.1.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" { count += 1 }
            }
            checkEqual(allowed, 1, "serialized headless gate allows exactly one concurrent process")
        }
    }
}
