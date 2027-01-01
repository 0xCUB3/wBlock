#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import Foundation
import ObjectiveC
import SafariServices
import wBlockCoreService

// Consolidated catalog, setup, migrations, presentation, duplicates, basic mode,
// apply baseline/progress, Safari setup query isolation, and AdGuard syntax highlighter suite.

private func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
private func expect(_ condition: Bool, _ message: String) { if !condition { fail(message) } }
private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected { fail("\(message)\nactual: \(actual)\nexpected: \(expected)") }
}
private final class TestCatalogLoader: FilterListLoader {
    let container: URL; init(container: URL) { self.container = container }
    override func getSharedContainerURL() -> URL? { container }
}
private final class SafariQueryProbe: @unchecked Sendable {
    private let lock = NSLock(); private var calls = 0, offMainCalls = 0
    func record() { lock.withLock { calls += 1; if !Thread.isMainThread { offMainCalls += 1 } } }
    func verify(expected: Int) -> Bool { lock.withLock { calls == expected && offMainCalls == 0 } }
}

@main
@MainActor
struct CatalogAndAppPresentationSuite {
    static func main() async throws {
        try testFilterListSetup()
        testForeignFilterGroups()
        try await testFilterListPresentation()
        testFilterListDuplicates()
        try testFilterCatalogMigrations()
        testApplyBaselineAcknowledgement()
        testApplyProgressPresentation()
        testHomeScreenActions()
        await testSafariSetupQueryIsolation()
        testBasicModeAndSafariHealth()
        testAdGuardSyntaxHighlighter()
        print("PASS: catalog & app presentation suite (11 sections)")
    }

    private static func testHomeScreenActions() {
        let actions = HomeScreenActions()
        for paused in [true, false] {
            let intent = HomeScreenActions.Action.protection(paused: paused)
            expectEqual(intent, paused ? .resume : .pause, "shortcut title follows protection state")
            for action in [intent, .checkUpdates, .updateFilters] {
                actions.pending = action
                expect(actions.take(ready: false, onboarded: true, paused: paused) == nil, "wait until ready")
                expectEqual(actions.take(ready: true, onboarded: true, paused: paused), action, "deliver pending request")
                expect(actions.take(ready: true, onboarded: true, paused: paused) == nil, "consume only once")
            }
            actions.pending = intent
            expect(actions.take(ready: true, onboarded: true, paused: !paused) == nil, "ignore stale protection intent")
            expect(actions.pending == nil, "discard stale shortcut")
            actions.pending = intent
            expect(actions.take(ready: true, onboarded: false, paused: paused) == nil, "skip during onboarding")
            expect(actions.pending == nil, "do not replay after onboarding")
        }
        let ids = SafariExtensionSetupSupport.extensionIdentifiers
        expect(Set(ids).count == 6 && ids.count == 6, "show all six Safari extensions")
        expect(ids.contains(SafariExtensionSetupSupport.scriptsExtensionIdentifier), "include Scripts")
        expect(ContentBlockerTargetManager.shared.allTargets(forPlatform: SafariExtensionSetupSupport.currentPlatform)
            .allSatisfy { ids.contains($0.bundleIdentifier) }, "include all five blockers")
    }

    // MARK: - 1. FilterListSetup

    private static func testFilterListSetup() throws {
        let url = URL(string: "https://example.com/list.txt")!
        let catalog = FilterList(name: "Catalog title", url: url, category: .ads, description: "Catalog description")
        var builtin = catalog; builtin.category = .security; builtin.name = "Old catalog title"
        let custom = FilterList(name: "My title", url: url, category: .privacy, isCustom: true, isSelected: true, description: "My desc", hasUserProvidedName: true)
        let inline = FilterList(name: "Local rules", url: URL(string: "wblock://userlist/\(UUID())")!, category: .annoyances, isCustom: true)
        let dup = FilterList(name: "Duplicate", url: url, category: .ads, isSelected: true)

        for input in [[builtin, custom, inline, dup], [custom, builtin, inline, dup]] {
            let decoded = try JSONDecoder().decode([FilterList].self, from: JSONEncoder().encode(input))
            let hydrated = FilterListSetup.hydrate(decoded, defaults: [catalog])
            let loaded = hydrated.first { $0.url == url }!
            expect(hydrated.count == 2 && hydrated.first { $0.id == inline.id } == inline
                   && !loaded.isCustom && loaded.isSelected && loaded.name == catalog.name && loaded.description == catalog.description
                   && FilterListSetup.hydrate(hydrated, defaults: [catalog]) == hydrated, "fold & idempotence")
        }
        expectEqual(FilterListSetup.hydrate([builtin], defaults: [catalog])[0].category, catalog.category, "follows catalog category")
        let folded = FilterListSetup.hydrate([custom], defaults: [catalog])[0]
        expect(folded.id == custom.id && !folded.isCustom && folded.isSelected && folded.category == catalog.category
               && folded.name == catalog.name && folded.description == catalog.description && !folded.hasUserProvidedName, "custom copy folds")

        let f1 = FilterList(name: "First", url: URL(string: "https://example.com/1")!, category: .annoyances)
        let f2 = FilterList(name: "Restored", url: URL(string: "https://example.com/2")!, category: .annoyances)
        let f3 = FilterList(name: "Last", url: URL(string: "https://example.com/3")!, category: .annoyances)
        let defaults = [f1, f2, f3]
        let upgraded = FilterListSetup.hydrate([f1, f3, f2, custom, inline], defaults: defaults)
        expect(upgraded.map(\.id) == [f1.id, f2.id, f3.id, custom.id, inline.id] && FilterListSetup.hydrate(upgraded, defaults: defaults) == upgraded, "catalog order")

        let locked = FilterList(name: "🔒 Privacy Essentials", url: URL(string: "https://example.com/pe.txt")!, category: .custom, isCustom: true)
        let named = FilterList(name: "🔒 Mine", url: URL(string: "https://example.com/mine.txt")!, category: .custom, isCustom: true, hasUserProvidedName: true)
        expectEqual(FilterListSetup.hydrate([locked, named], defaults: defaults).map(\.name), ["Privacy Essentials", "🔒 Mine"], "emoji strip policy")
        expectEqual(FilterListContentProcessing.parseMetadata(from: "! Title: 🔒 Privacy Essentials 2\n").title, "Privacy Essentials 2", "metadata emoji strip")
        for hidden in [FilterListCategory.all, .scripts, .scriptOther] {
            var bad = inline; bad.category = hidden
            expectEqual(FilterListSetup.hydrate([bad], defaults: defaults).map(\.category), [.custom], "hidden custom category normalizes to Custom")
        }
    }

    // MARK: - 2. ForeignFilterGroups & Regional Fallbacks

    private static func testForeignFilterGroups() {
        func list(_ name: String, _ langs: [String], trust: String = "high") -> FilterList {
            FilterList(name: name, url: URL(string: "https://example.com/\(name).txt")!, category: .foreign, languages: langs, trustLevel: trust)
        }
        let nordic = list("Nordic", ["nb", "nn", "da", "is", "fo", "kl"]), icelandic = list("Icelandic", ["is"])
        let optional = list("Optional", ["is"], trust: "low"), german = list("German", ["de"], trust: "full")
        let buckets = ForeignFilterOrganizer.recommendationBuckets(from: [nordic, icelandic, optional, german])
        expect(Set(buckets.recommended.map(\.id)) == [nordic.id, icelandic.id, german.id] && buckets.optional.map(\.id) == [optional.id], "recommendation buckets")

        let catalog = FilterListLoader().getDefaultFilterLists().filter { $0.category == .foreign }
        expectEqual(ForeignFilterOrganizer.sortedFilters(catalog.reversed()).map(\.url), catalog.map(\.url), "catalog order")
        let subset = catalog.enumerated().filter { $0.offset.isMultiple(of: 3) }.map(\.element)
        expectEqual(ForeignFilterOrganizer.sortedFilters(subset.reversed()).map(\.url), subset.map(\.url), "subset order")
        expect(RegionalLanguageOption.fromForeignFilters(catalog).contains { $0.code == "gsw" }, "Swiss German option")

        let covered = Set(catalog.flatMap(\.languages)), selections = catalog.map(\.isSelected)
        for (lang, targets) in RegionalLanguageOption.regionalFallbacks {
            expect(!covered.contains(lang) && !targets.isEmpty && targets.isSubset(of: covered)
                   && targets.isDisjoint(with: ["tr", "th"]) && RegionalLanguageOption.expanding([lang]) == targets.union([lang]), "fallback \(lang)")
        }
        func matching(_ langs: Set<String>) -> Set<String> {
            let exp = RegionalLanguageOption.expanding(langs)
            return Set(catalog.filter { !Set($0.languages).isDisjoint(with: exp) }.map(\.name))
        }
        expect(matching(["lb"]) == ["AdGuard German filter", "AdGuard French filter"] && matching(["gsw"]) == matching(["de"])
               && matching(["jv"]) == matching(["id"]) && matching(["yue"]) == matching(["zh"]) && RegionalLanguageOption.expanding([]).isEmpty, "fallback targets")
        let exp = RegionalLanguageOption.expanding(["GSW", "lb", "en"])
        expect(RegionalLanguageOption.expanding(exp) == exp && exp.contains("en")
               && RegionalLanguageOption.fromForeignFilters([german]).contains { $0.code == "gsw" }
               && !RegionalLanguageOption.fromForeignFilters([icelandic]).contains { $0.code == "gsw" }
               && german.nativeLanguageNames(among: RegionalLanguageOption.expanding(["gsw"])) == german.nativeLanguageNames()
               && catalog.map(\.isSelected) == selections, "fallback invariants")
    }

    // MARK: - 3. FilterListPresentation

    private static func testFilterListPresentation() async throws {
        let a = FilterList(name: "Alpha", url: URL(string: "https://example.com/a")!, category: .ads, isSelected: true, description: "Unique description")
        let b = FilterList(name: "Bravo", url: URL(string: "https://example.com/b")!, category: .ads)
        let privacy = FilterList(name: "Privacy", url: URL(string: "https://example.com/privacy")!, category: .privacy)
        let regional = FilterList(name: "Regional", url: URL(string: "https://example.com/regional")!, category: .foreign, isSelected: true, languages: ["fr", "de"], trustLevel: "high")
        let superseded = FilterList(name: "Old regional", url: URL(string: "https://example.com/old")!, category: .foreign, description: "Already included in Regional", languages: ["fr"], trustLevel: "full")
        expect(ForeignFilterOrganizer.isRecommended(regional) && !ForeignFilterOrganizer.isRecommended(superseded)
               && regional.nativeLanguageNames() == ["Deutsch", "français"] && regional.nativeLanguageNames(among: ["fr"]) == ["français"], "regional metadata")

        let filters = [a, privacy, b, superseded, regional]
        let order = try JSONEncoder().encode([b.id, a.id])
        func inp(_ fs: [FilterList], query: String = "", enabled: Bool = false) -> FilterListPresentation.Input {
            .init(filters: fs, order: order, searchText: query, enabledOnly: enabled, localeIdentifier: "en")
        }
        func ids(_ p: FilterListPresentation) -> [UUID] { p.sections.flatMap(\.filters).map(\.id) }

        let all = try await FilterListPresentation.prepare(inp(filters))
        expect(all.sections.first { $0.category == .ads }!.filters.map(\.id) == [b.id, a.id]
               && all.sections.first { $0.category == .foreign }!.filters.map(\.id) == [regional.id, superseded.id]
               && ids(all).count == Set(ids(all)).count && all.rowText[regional.id]!.languages == "Deutsch, français" && all.rowText[a.id]!.languages.isEmpty, "initial presentation")

        let reord = FilterListPresentation.Input(filters: filters, order: ListDisplayOrder.saving([superseded, regional], in: [a, privacy, b, regional, superseded]), searchText: "", enabledOnly: false, localeIdentifier: "en")
        let reordP = try await FilterListPresentation.prepare(reord)
        expectEqual(reordP.sections.first { $0.category == .foreign }!.filters.map(\.id), [superseded.id, regional.id], "regional saved order")

        let exported = ListDisplayOrder.exportedKeys(FilterListPresentation.ordered(filters, order: ListDisplayOrder.cleared), order: reord.order, key: { $0.url.absoluteString })!
        let otherDev = filters.map { FilterList(name: $0.name, url: $0.url, category: $0.category, languages: $0.languages) }
        let imported = ListDisplayOrder.applying(exported, to: FilterListPresentation.ordered(otherDev, order: ListDisplayOrder.cleared), current: Data(), baseline: Data(), key: { $0.url.absoluteString })!
        let synced = try await FilterListPresentation.prepare(.init(filters: otherDev, order: imported, searchText: "", enabledOnly: false, localeIdentifier: "en"))
        expectEqual(synced.sections.first { $0.category == .foreign }!.filters.map(\.url), [superseded.url, regional.url], "regional sync order")

        expectEqual(Set(ids(try await FilterListPresentation.prepare(inp(filters, enabled: true)))), [a.id, regional.id], "enabled filter")
        expectEqual(ids(try await FilterListPresentation.prepare(inp(filters, query: "  UNIQUE DESCRIPTION \n"))), [a.id], "description search")
        expect(ids(try await FilterListPresentation.prepare(inp(filters, query: "EXAMPLE.COM/B"))).isEmpty, "catalog ignores URL search")
        var customB = b; customB.isCustom = true
        expectEqual(ids(try await FilterListPresentation.prepare(inp(filters.map { $0.id == b.id ? customB : $0 }, query: "EXAMPLE.COM/B"))), [b.id], "custom matches URL")
        expect(try await FilterListPresentation.prepare(inp(filters, query: "no match")).sections.isEmpty, "empty search")
        expectEqual(ids(try await FilterListPresentation.prepare(inp(filters, query: "German"))), [regional.id], "English language search")
        expectEqual(ids(try await FilterListPresentation.prepare(inp(filters, query: "Deutsch"))), [regional.id], "native language search")

        let disReg = try await FilterListPresentation.prepare(inp([superseded])), disRegMatch = try await FilterListPresentation.prepare(inp([superseded], query: "Old regional"))
        expect(!disReg.isSearching && disRegMatch.isSearching && ids(disRegMatch) == ids(disReg) && !disRegMatch.showsSameRows(as: disReg), "search overrides collapse")
        let enRegAll = try await FilterListPresentation.prepare(inp([regional])), enRegOnly = try await FilterListPresentation.prepare(inp([regional], enabled: true))
        expect(!enRegAll.enabledOnly && enRegOnly.enabledOnly && ids(enRegOnly) == ids(enRegAll) && !enRegOnly.showsSameRows(as: enRegAll), "enabledOnly overrides collapse")

        var changed = a; changed.category = .privacy; changed.sourceRuleCount = 123; changed.isSelected = false
        let refreshed = try await FilterListPresentation.prepare(inp([changed, b]))
        expect(refreshed.sections.first { $0.category == .privacy }!.filters == [changed] && refreshed.sections.allSatisfy { $0.category != .foreign } && refreshed.rowText[changed.id]!.metadata.isEmpty, "refreshed")
        var dlIn = inp([changed, b]); dlIn.downloadedIDs = [changed.id]
        let dlText = try await FilterListPresentation.prepare(dlIn).rowText[changed.id]!
        expect(dlText.name == "Alpha" && dlText.metadata.contains("123"), "downloaded row text")

        var verbose = a; verbose.isSelected = true; verbose.rawSourceRuleCount = 24_118; verbose.sourceRuleCount = 23_668; verbose.uniqueRuleCount = 23_481; verbose.version = "Mon, 30 Nov 2026 06:12:11 +0000"
        var vIn = inp([verbose]); vIn.downloadedIDs = [verbose.id]
        let vMeta = try await FilterListPresentation.prepare(vIn).rowText[verbose.id]!.metadata
        var verboseOff = verbose; verboseOff.isSelected = false
        var vOffIn = inp([verboseOff]); vOffIn.downloadedIDs = [verboseOff.id]
        let vOffMeta = try await FilterListPresentation.prepare(vOffIn).rowText[verboseOff.id]!.metadata
        expect(vMeta.contains("23,668") && vMeta == vOffMeta && !vMeta.contains("expanded") && !vMeta.contains("Mon, 30 Nov"), "compact metadata stable across toggle")
        expect(ids(try await FilterListPresentation.prepare(inp([changed, b], enabled: true))).isEmpty, "all disabled")

        let cancelled = Task { try await FilterListPresentation.prepare(inp(filters)) }; cancelled.cancel()
        do { _ = try await cancelled.value; fail("cancelled prepare succeeded") } catch is CancellationError {}
    }

    // MARK: - 4. FilterListDuplicates

    private static func testFilterListDuplicates() {
        func list(_ name: String, _ url: String, custom: Bool = false, count: Int? = nil) -> FilterList {
            var l = FilterList(name: name, url: URL(string: url)!, category: custom ? .custom : .security, isCustom: custom)
            l.sourceRuleCount = count; return l
        }
        let rules = (0..<1000).map { "||badware\($0).example^" }
        let minified = rules.joined(separator: "\n")
        let full = (["[Adblock Plus 2.0]", "! Title: Badware", ""] + rules.dropLast(20) + ["||mine.example^"]).joined(separator: "\n")
        let builtIn = list("uBlock filters – Badware risks", "https://ublockorigin.github.io/uAssetsCDN/filters/badware.min.txt")
        let copy = list("uBlock filters – Badware risks", "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/badware.txt", custom: true)
        let other = list("Other", "https://example.org/other.txt", custom: true)
        let twin = list("Twin", "https://example.org/twin.txt")
        let texts: [UUID: String] = [builtIn.id: minified, copy.id: full, other.id: (0..<1000).map { "||other\($0).example^" }.joined(separator: "\n"), twin.id: minified]
        let read: (FilterList) -> Set<String>? = { texts[$0.id].map(FilterRuleAnalysis.literalRules(in:)) }

        let expected = FilterListDuplicates.Pair(original: builtIn, copy: copy)
        expect(FilterRuleAnalysis.literalRules(in: "# comment\r\n#\n  ##.ad  \n! text\n[a]\n##.ad") == ["##.ad"], "ignore hosts comments, keep cosmetics")
        for size in 1...40 {
            let a = Set(rules.prefix(size))
            for offset in 0...size {
                let b = Set(rules.dropFirst(offset).prefix(size))
                let match = FilterListDuplicates.firstPair(in: [builtIn, copy], dismissed: []) { $0.id == builtIn.id ? a : b }
                expect((match != nil) == (Double(a.intersection(b).count) >= 0.9 * Double(a.union(b).count)), "overlap \(size) offset \(offset)")
            }
        }
        let found = FilterListDuplicates.firstPair(in: [builtIn, other, copy, twin], dismissed: []) {
            expect($0.id != twin.id, "skip later lists after first match")
            return read($0)
        }
        expect(found == expected
               && FilterListDuplicates.firstPair(in: [copy, builtIn], dismissed: [], rules: read) == .init(original: builtIn, copy: copy)
               && FilterListDuplicates.firstPair(in: [builtIn, copy], dismissed: [expected.key], rules: read) == nil
               && FilterListDuplicates.firstPair(in: [builtIn, twin], dismissed: [], rules: read) == nil
               && FilterListDuplicates.firstPair(in: [builtIn, copy], dismissed: [], rules: { _ in nil }) == nil, "duplicate pair rules")
        let subset = list("Subset", "https://example.org/subset.txt", custom: true)
        let subText = rules.prefix(500).joined(separator: "\n")
        expect(FilterListDuplicates.firstPair(in: [builtIn, subset], dismissed: [], rules: { $0.id == subset.id ? FilterRuleAnalysis.literalRules(in: subText) : read($0) }) == nil, "subset != duplicate")
        var reads = 0
        expect(FilterListDuplicates.firstPair(in: [list("Big", "https://example.org/big", count: 100_000), list("Small", "https://example.org/small", custom: true, count: 1_000)], dismissed: [], rules: { _ in reads += 1; return nil }) == nil && reads == 0, "size mismatch skips read")
    }

    // MARK: - 5. FilterCatalogMigrations

    private static func testFilterCatalogMigrations() throws {
        let fm = FileManager.default
        let container = fm.temporaryDirectory.appendingPathComponent("wblock-cat-mig-\(UUID().uuidString)")
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: container) }
        let loader = TestCatalogLoader(container: container)

        for (url, trusted) in [
            ("https://filters.adtidy.org/extension/chromium/filters/2.txt", true), ("https://filters.adtidy.org/extension/ublock/filters/2_without_easylist.txt", true),
            ("https://filters.adtidy.org/extension/ublock/filters/4.txt", true), ("https://filters.adtidy.org/ios/filters/20.txt", true),
            ("https://filters.adtidy.org/ios/filters/101.txt", false), ("https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/17_optimized.txt", true),
            ("https://raw.githubusercontent.com/AdguardTeam/AdguardFilters/master/BaseFilter/sections/general.txt", true), ("https://filters.adtidy.org/extension/chromium/filters/101.txt", false),
            ("https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/118_optimized.txt", false), ("https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/filters/filters.txt", true),
            ("https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/filters/filters.txt", true), ("http://ublockorigin.github.io/uAssets/filters/filters.txt", false),
            ("https://raw.githubusercontent.com/uBlockOrigin/../other/repo/main/list.txt", false), ("https://raw.githubusercontent.com/uBlockOrigin/%2e%2e/other/repo/main/list.txt", false),
            ("https://cdn.jsdelivr.net/gh/uBlockOrigin/../other/repo/list.txt", false),
        ] { expectEqual(FilterList(name: "t", url: URL(string: url)!, category: .ads).isTrustedSource, trusted, "trust \(url)") }

        let defaults = loader.getDefaultFilterLists()
        let byName = Dictionary(defaults.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let catalogURLs = Set(defaults.map(\.url))
        let registry = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms"

        // Fanboy's Anti-AI -> Stevo's AI replacement + file discard
        let stevo = byName["Stevo's AI Blocklist"]!
        let oldAIURL = "https://raw.githubusercontent.com/easylist/easylist/refs/heads/master/fanboy-addon/fanboy_ai_suggestions.txt"
        for sel in [false, true] {
            var old = FilterList(name: "Fanboy's Anti-AI Suggestions", url: URL(string: oldAIURL)!, category: .foreign, isSelected: sel)
            old.etag = "e"; old.serverLastModified = "d"
            let hyd = FilterListSetup.hydrate(loader.migrateFilterURLs(in: [old]), defaults: defaults)[0]
            expect(hyd.url == stevo.url && hyd.name == stevo.name && hyd.id == old.id && hyd.isSelected == sel && hyd.etag == nil && hyd.serverLastModified == nil && loader.migrateFilterURLs(in: [hyd]) == [hyd], "replacement migration")
            old.isCustom = true; expect(loader.migrateFilterURLs(in: [old]) == [old], "custom untouched")
        }
        let sFn = ContentBlockerIncrementalCache.localFilename(for: stevo), sNew = container.appendingPathComponent(sFn), sBase = container.appendingPathComponent("diff-baseline-\(sFn)")
        for pfx in ["", "diff-baseline-"] { try "! Title: Fanboy's Anti-AI Suggestions\n||o^".write(to: ContentBlockerIncrementalCache.safeLegacyFileURL(name: "Fanboy's Anti-AI Suggestions", containerURL: container, prefix: pfx)!, atomically: true, encoding: .utf8) }
        try "! Title: Fanboy's Anti-AI Suggestions\n||o^".write(to: sNew, atomically: true, encoding: .utf8); try "old".write(to: sBase, atomically: true, encoding: .utf8)
        loader.migrateBuiltInFilterFilesIfNeeded(stevo)
        expect(!fm.fileExists(atPath: sNew.path) && !fm.fileExists(atPath: sBase.path), "old replaced content deleted")
        try "! Title: Stevo's AI Blocklist\n||n^".write(to: sNew, atomically: true, encoding: .utf8); try "new".write(to: sBase, atomically: true, encoding: .utf8)
        loader.migrateBuiltInFilterFilesIfNeeded(stevo); expect(fm.fileExists(atPath: sNew.path) && fm.fileExists(atPath: sBase.path), "new content kept")

        // AdGuard -> uBO handovers & regional consolidations (#1079)
        #if os(iOS)
        let uBOOffered: Set<String> = ["AdGuard Base Filter", "AdGuard Mobile Filter", "AdGuard URL Tracking Protection Filter", "AdGuard Cookie Notices", "AdGuard Popups", "AdGuard Other Annoyances", "AdGuard Mobile App Banners", "AdGuard Widgets"]
        #else
        let uBOOffered: Set<String> = ["AdGuard Base Filter", "AdGuard URL Tracking Protection Filter", "AdGuard Cookie Notices", "AdGuard Popups", "AdGuard Other Annoyances", "AdGuard Mobile App Banners", "AdGuard Widgets"]
        expect(byName["AdGuard Mobile Filter"] == nil, "no Mobile Filter on macOS")
        #endif
        for (ag, reps) in FilterListLoader.listReplacements {
            expect((byName[ag] != nil) == uBOOffered.contains(ag) && byName[ag]?.isSelected != true && Set(reps).isSubset(of: Set(byName.keys)), "handover table \(ag)")
        }
        for (inc, kept) in [("EasyList Germany", "AdGuard German filter"), ("EasyList Italy", "AdGuard Italian filter"), ("Official Polish filters for AdBlock, uBlock Origin & AdGuard", "AdGuard Polish filter"), ("EasyList Spanish", "AdGuard Spanish/Portuguese filter"), ("EasyDutch", "AdGuard Dutch filter"), ("AdGuard Russian filter", "RU AdList"), ("AdGuard Ukrainian filter", "RU AdList")] {
            expect(FilterListLoader.listReplacements[inc] == [kept] && byName[inc] == nil && byName[kept] != nil, "regional handover \(inc)")
        }
        expect(byName["Raajje AdList"]?.languages == ["dv"] && !FilterListLoader.isRetiredBuiltIn(byName["Raajje AdList"]!)
               && byName["Fanboy – Anti-Facebook"] == nil && FilterListLoader.isRetiredBuiltInURL(URL(string: "https://secure.fanboy.co.nz/fanboy-antifacebook.txt")!), "Raajje & Anti-Facebook")
        for list in defaults { var p = list; p.etag = "kept"; expect(loader.migrateFilterURLs(in: [p])[0].etag == "kept", "no self-migration \(list.name)") }

        func agList(_ name: String, sel: Bool, custom: Bool = false) -> FilterList { FilterList(name: name, url: URL(string: "https://example.com/\(UUID())")!, category: .ads, isCustom: custom, isSelected: sel) }
        func catList(_ name: String, sel: Bool) -> FilterList { let c = byName[name]!; return FilterList(name: c.name, url: c.url, category: c.category, isSelected: sel) }
        var base = catList("AdGuard Base Filter", sel: true); base.updatesAutomatically = false; base.excludedSites = ["a.com"]
        var tracking = agList("AdGuard Tracking Protection Filter", sel: true); tracking.excludedSites = ["b.com"]
        let popups = catList("AdGuard Popups", sel: false), russian = agList("AdGuard Russian filter", sel: false), widgets = catList("AdGuard Widgets", sel: true)
        var stored = defaults.filter { !$0.name.hasPrefix("AdGuard ") || !uBOOffered.contains($0.name) }.map { var l = $0; l.isSelected = false; return l } + [base, tracking, popups, russian, widgets, agList("AdGuard Cookie Notices", sel: true, custom: true)]
        let epIdx = stored.firstIndex { $0.name == "EasyPrivacy" }!; stored[epIdx].isSelected = true; stored[epIdx].excludedSites = ["mine.com"]
        let pending: Set<UUID> = [base.id, popups.id]

        let offline = FilterListLoader.handingOverReplacedAdGuardLists(stored, pending: pending, catalogURLs: catalogURLs, hasContent: { _ in false })
        expect(offline.handedOver.isEmpty && offline.removed.map(\.id) == [russian.id] && offline.settled == [popups.id]
               && offline.lists.contains { $0.id == base.id && $0.isSelected } && offline.lists.contains { $0.name == "AdGuard Cookie Notices" && $0.isCustom }, "offline handover")

        var ovR = agList("AdGuard Russian filter", sel: true); ovR.excludedSites = ["b.com"]
        var ovU = agList("AdGuard Ukrainian filter", sel: true); ovU.excludedSites = ["url.example"]
        let ovSeed = defaults.map { var l = $0; l.isSelected = false; return l } + [ovR, ovU]
        let ov1 = FilterListLoader.handingOverReplacedAdGuardLists(ovSeed, pending: [ovR.id, ovU.id], catalogURLs: catalogURLs, hasContent: { _ in false })
        let ov2 = FilterListLoader.handingOverReplacedAdGuardLists(ov1.lists, pending: [ovR.id, ovU.id], catalogURLs: catalogURLs, hasContent: { $0.name == "RU AdList" })
        expect(ov1.handedOver.isEmpty && ov2.lists.first { $0.name == "RU AdList" }!.excludedSites == ["b.com", "url.example"], "overlapping handover merges")

        let rem = pending.subtracting(offline.settled), baseReps = Set(FilterListLoader.listReplacements["AdGuard Base Filter"]!)
        let partial = FilterListLoader.handingOverReplacedAdGuardLists(offline.lists, pending: rem, catalogURLs: catalogURLs, hasContent: { baseReps.contains($0.name) })
        let ads = partial.lists.first { $0.name == "uBlock filters – Ads" }!
        expect(partial.handedOver.map(\.name) == ["AdGuard Base Filter"] && partial.lists.contains { $0.id == base.id && !$0.isSelected }
               && ads.isSelected && !ads.updatesAutomatically && ads.excludedSites == ["a.com"], "partial handover")
        let done = FilterListLoader.handingOverReplacedAdGuardLists(partial.lists, pending: rem.subtracting(partial.settled), catalogURLs: catalogURLs, hasContent: { _ in true })
        expect(done.handedOver.map(\.name) == ["AdGuard Tracking Protection Filter"] && !done.lists.contains { $0.id == tracking.id }
               && Set(done.lists.filter(\.isSelected).map(\.name)) == ["uBlock filters – Ads", "uBlock filters – Badware risks", "uBlock filters – Quick fixes", "uBlock filters – Unbreak", "EasyList", "uBlock filters – Privacy", "EasyPrivacy", "AdGuard Cookie Notices", "AdGuard Widgets"]
               && done.lists.first { $0.name == "uBlock filters – Privacy" }!.excludedSites == ["b.com"]
               && done.lists.first { $0.name == "EasyPrivacy" }!.excludedSites == ["mine.com"], "full handover")
        var reenabled = done.lists; reenabled[reenabled.firstIndex { $0.id == base.id }!].isSelected = true
        expect(FilterListLoader.handingOverReplacedAdGuardLists(reenabled, pending: [], catalogURLs: catalogURLs, hasContent: { _ in true }).lists == reenabled, "re-enabled stays")

        // Changed defaults & annoyance swaps (#1112)
        let beforeDef = defaults.map { var l = $0; l.isSelected = l.name == "EasyList"; return l } + [FilterList(name: "AdGuard URL Tracking Protection Filter", url: URL(string: "https://example.com/mine")!, category: .privacy, isCustom: true, isSelected: false)]
        let afterDef = FilterListLoader.applyingChangedDefaults(beforeDef)
        expect(Set(afterDef.filter { $0.isSelected && !$0.isCustom }.map(\.name)) == ["EasyList", "AdGuard URL Tracking Protection Filter"] && !afterDef.last!.isSelected && FilterListLoader.recommendedFilterNames.isSuperset(of: FilterListLoader.defaultsTurnedOn), "changed defaults")

        var alpha = defaults.map { var l = $0; l.isSelected = ["EasyList – Cookie Notices", "EasyList – Other Annoyances", "AdGuard Other Annoyances"].contains(l.name); if l.name == "EasyList – Cookie Notices" { l.excludedSites = ["a.com"]; l.updatesAutomatically = false }; return l }
        alpha = FilterListLoader.swappingToAdGuardAnnoyances(alpha)
        expect(Set(alpha.filter(\.isSelected).map(\.name)) == ["AdGuard Cookie Notices", "AdGuard Other Annoyances"]
               && alpha.first { $0.name == "AdGuard Cookie Notices" }!.excludedSites == ["a.com"]
               && FilterListLoader.swappingToAdGuardAnnoyances(alpha) == alpha, "annoyance swap")

        var topic = defaults.map { var l = $0; l.isSelected = ["EasyList – Newsletter Notices", "EasyList – Notifications", "EasyList – Social Widgets", "EasyList – Chat Widgets", "AdGuard Social Media Filter"].contains(l.name)
            if l.name == "EasyList – Newsletter Notices" { l.excludedSites = ["a.com"]; l.updatesAutomatically = false }
            if l.name == "EasyList – Notifications" { l.excludedSites = ["b.com"] }
            if l.name == "AdGuard Social Media Filter" { l.excludedSites = ["kept.com"] }
            if l.name == "EasyList – Chat Widgets" { l.excludedSites = ["chat.com"] }
            return l }
        topic = FilterListLoader.swappingToAdGuardTopicAnnoyances(topic)
        let tMap = Dictionary(topic.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        expect(Set(topic.filter(\.isSelected).map(\.name)) == ["AdGuard Popups", "AdGuard Social Media Filter", "AdGuard Widgets"]
               && tMap["AdGuard Popups"]!.excludedSites == ["a.com", "b.com"] && !tMap["AdGuard Popups"]!.updatesAutomatically
               && tMap["AdGuard Social Media Filter"]!.excludedSites == ["kept.com"] && tMap["AdGuard Widgets"]!.excludedSites == ["chat.com"]
               && FilterListLoader.swappingToAdGuardTopicAnnoyances(topic) == topic, "topic swap (#1112)")
        expectEqual(defaults.filter { AnnoyanceTopic.topic(for: $0) == .popups }.map(\.name), ["AdGuard Popups", "AdGuard Mobile App Banners", "EasyList – Newsletter Notices", "EasyList – Notifications"], "popups order")
        expectEqual(defaults.filter { AnnoyanceTopic.topic(for: $0) == .social }.map(\.name), ["AdGuard Social Media Filter", "AdGuard Widgets", "EasyList – Social Widgets", "EasyList – Chat Widgets"], "social order")

        let general = Set(AnnoyanceChoice.general.filterNames)
        expect(Set(AnnoyanceChoice.turningOffGeneral(defaults.map { var l = $0; l.isSelected = general.contains(l.name) || l.name == "AdGuard Cookie Notices"; return l }).filter(\.isSelected).map(\.name)) == ["AdGuard Cookie Notices"], "general off")
        let upg = defaults.map { var l = $0; l.isSelected = l.name == "AdGuard Other Annoyances"; return l }
        expect(AnnoyanceChoice.turningOffGeneral(upg) == upg && defaults.filter { $0.category == .annoyances && AnnoyanceTopic.topic(for: $0) != .other }.count == 14, "topics count & 3.2.3 choice")
        for (_, targets) in FilterListLoader.listReplacements { expect(Set(targets).isDisjoint(with: general), "no handover to general") }
        let catNames = Set(defaults.map(\.name))
        expect(FilterListLoader.recommendedFilterNames.isSubset(of: catNames) && FilterListLoader.essentialFilterNames.isSubset(of: catNames), "default names in catalog")

        // Moved/renamed lists, cache transfer, AdGuard builds (#1226), 3.x sync addresses, retired/purged lists, registry copies
        for (oldURL, oldName, name) in [
            ("\(registry)/extension/safari/filters/118_optimized.txt", "EasyPrivacy", "EasyPrivacy"),
            ("\(registry)/extension/safari/filters/204_optimized.txt", "Peter Lowe's Blocklist", "Peter Lowe's Blocklist"),
            ("\(registry)/extension/safari/filters/112_optimized.txt", "Liste AR", "Liste AR"),
            ("https://adblock.ee/list.txt", "Estonian List", "Estonian List"),
            ("\(registry)/extension/safari/filters/258_optimized.txt", "Block Outsider Intrusion into LAN", "Block Outsider Intrusion into LAN"),
            ("\(registry)/extension/safari/filters/123_optimized.txt", "Fanboy's Social Blocking List", "EasyList – Social Widgets"),
            ("https://easylist.to/easylist/fanboy-social.txt", "Fanboy's Social Blocking List", "EasyList – Social Widgets"),
            ("\(registry)/extension/safari/filters/4_optimized.txt", "AdGuard Social Media Filter", "AdGuard Social Media Filter"),
            ("https://ublockorigin.github.io/uAssetsCDN/thirdparties/easylist-annoyances.txt", "EasyList – Annoyances", "EasyList – Other Annoyances"),
            ("\(registry)/mac_v3/filters/251_optimized.txt", "Actually Legitimate URL Shortener Tool", "Actually Legitimate URL Shortener Tool"),
            ("\(registry)/extension/safari/filters/259_optimized.txt", "Dandelion Sprout's Anti-Malware List", "Dandelion Sprout's Anti-Malware List"),
            ("\(registry)/extension/safari/filters/120_optimized.txt", "AdBlockID", "AdBlockID"),
            ("\(registry)/extension/safari/filters/232_optimized.txt", "KAD - Anti-Scam", "KAD - Anti-Scam"),
            ("\(registry)/extension/safari/filters/235_optimized.txt", "Persian Blocker", "PersianBlockerNG"),
        ] {
            let cur = byName[name]!
            let h = FilterListSetup.hydrate(loader.migrateFilterURLs(in: [FilterList(name: oldName, url: URL(string: oldURL)!, category: .privacy, isSelected: true)]), defaults: defaults)[0]
            expect(h.url == cur.url && h.name == name && h.isSelected, "moved \(name)")
        }

        let annoy = byName["EasyList – Other Annoyances"]!, annoyOld = container.appendingPathComponent("EasyList – Annoyances.txt")
        try "! Title: EasyList – Annoyances\n||o^".write(to: annoyOld, atomically: true, encoding: .utf8); loader.migrateBuiltInFilterFilesIfNeeded(annoy)
        expect(fm.fileExists(atPath: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: annoy)).path) && !fm.fileExists(atPath: annoyOld.path), "renamed keeps cache")
        for (name, oldFile) in [("PersianBlockerNG", "Persian Blocker.txt"), ("EasyList – Social Widgets", "Fanboy's Social Blocking List.txt")] {
            let entry = byName[name]!, old = container.appendingPathComponent(oldFile)
            try "! Title: Old\n||o^".write(to: old, atomically: true, encoding: .utf8); loader.migrateBuiltInFilterFilesIfNeeded(entry)
            expect(!fm.fileExists(atPath: old.path) && !fm.fileExists(atPath: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: entry)).path), "moved drops cache \(name)")
        }
        for name in ["Actually Legitimate URL Shortener Tool", "Dandelion Sprout's Anti-Malware List", "AdBlockID", "KAD - Anti-Scam"] {
            expect(FilterListURLMirror.fallbackURLs(for: byName[name]!.url).contains { $0.host == "cdn.jsdelivr.net" }, "jsDelivr \(name)")
        }

        #if os(iOS)
        let catAgIDs = [2, 4, 5, 6, 7, 8, 9, 11, 13, 16, 17, 18, 19, 20, 21, 22, 26, 27, 224], repAgIDs = [1, 23]
        #else
        let catAgIDs = [2, 4, 5, 6, 7, 8, 9, 13, 16, 17, 18, 19, 20, 21, 22, 26, 27, 224], repAgIDs = [1, 11, 23]
        #endif
        for id in catAgIDs { expect(FilterListLoader.migratedURL(for: "\(registry)/extension/safari/filters/\(id)_optimized.txt").map(catalogURLs.contains) == true, "Ag \(id)") }
        for id in repAgIDs { expect(FilterListLoader.migratedURL(for: "\(registry)/extension/safari/filters/\(id)_optimized.txt")?.path.contains("/extension/chromium/filters/") == true, "repAg \(id)") }
        let trackSaf = "\(registry)/extension/safari/filters/3_optimized.txt"
        expect(FilterListLoader.migratedURL(for: trackSaf) == nil && FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/3.txt")?.absoluteString == trackSaf, "Tracking Safari build")

        let urlTrack = URL(string: "https://ublockorigin.github.io/uAssetsCDN/filters/privacy-removeparam.txt")!
        let cookieURL = URL(string: "https://filters.adtidy.org/extension/chromium/filters/18.txt")!
        let mobBanner = URL(string: "https://filters.adtidy.org/ios/filters/20.txt")!
        for l in defaults where l.name.hasPrefix("AdGuard ") && l.name != "AdGuard URL Tracking Protection Filter" && l.name != "AdGuard Mobile App Banners" {
            expect(l.url.host == "filters.adtidy.org" && l.url.path.contains("/extension/chromium/filters/") && l.isTrustedSource, "Chromium build \(l.name)")
        }
        expect(byName["AdGuard URL Tracking Protection Filter"]?.url == urlTrack && FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/17.txt") == urlTrack
               && byName["AdGuard Cookie Notices"]?.url == cookieURL && FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/18.txt") == cookieURL
               && FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/safari/filters/18.txt") == cookieURL && FilterListLoader.migratedURL(for: cookieURL.absoluteString) == nil
               && byName["AdGuard Mobile App Banners"]?.url == mobBanner && FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/20.txt") == mobBanner
               && FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/safari/filters/20.txt") == mobBanner
               && FilterListLoader.migratedURL(for: "https://filters.adtidy.org/extension/ublock/filters/2_without_easylist.txt")?.absoluteString == "https://filters.adtidy.org/extension/chromium/filters/2.txt", "AdGuard build migrations (#1226)")

        let catAddrs = Set(defaults.map(\.url.absoluteString))
        for (cur, old) in FilterListLoader.threeXAddresses {
            expect(catAddrs.contains(cur) && FilterListLoader.canonicalFilterURLString(old) == cur && FilterListLoader.syncAddress(cur) == old && FilterListLoader.syncAddress(old) == old, "3.x sync \(old)")
        }
        let mobURL = URL(string: "https://filters.adtidy.org/extension/chromium/filters/11.txt")!
        expect(FilterListLoader.migratedURL(for: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/filters/filter_11_Mobile/filter.txt") == mobURL
               && FilterListLoader.migratedURL(for: "\(registry)/extension/safari/filters/%34_optimized.txt/#copy") == byName["AdGuard Social Media Filter"]?.url
               && FilterListLoader.migratedURL(for: "https://raw.githubusercontent.com/./AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/4_optimized.txt") == byName["AdGuard Social Media Filter"]?.url, "URL variants")
        #if !os(iOS)
        let macOff = FilterList(name: "AdGuard Mobile Filter", url: mobURL, category: .ads, isSelected: false)
        let macOn = FilterList(name: "AdGuard Mobile Filter", url: mobURL, category: .ads, isSelected: true)
        expect(FilterListLoader.handingOverReplacedAdGuardLists(defaults + [macOff], pending: [], catalogURLs: catalogURLs, hasContent: { _ in false }).removed.map(\.id) == [macOff.id]
               && FilterListLoader.adGuardHandoverCandidates(defaults + [macOn], pending: [], catalogURLs: catalogURLs).map(\.id) == [macOn.id]
               && FilterListLoader.handingOverReplacedAdGuardLists(defaults + [macOn], pending: [], catalogURLs: catalogURLs, hasContent: { _ in true }).handedOver.map(\.id) == [macOn.id], "macOS drops AdGuard Mobile")
        #endif

        // Retired & purged lists (#1088)
        for (u, n) in [("\(registry)/extension/safari/filters/207_optimized.txt", "Adblock Warning Removal List"), ("https://filters.adtidy.org/extension/ublock/filters/25.txt", "AdGuard Mail Tracking Protection Filter"), ("\(registry)/extension/safari/filters/25_optimized.txt", "AdGuard Mail Tracking Protection Filter")] {
            expect(!defaults.contains { $0.name == n } && FilterListLoader.isRetiredBuiltIn(FilterList(name: n, url: URL(string: u)!, category: .annoyances, isSelected: true)) && !FilterListLoader.isRetiredBuiltIn(FilterList(name: n, url: URL(string: u)!, category: .custom, isCustom: true, isSelected: true)), "retired \(n)")
        }
        for u in ["https://curbengh.github.io/malware-filter/urlhaus-filter-vivaldi-online.txt", "\(registry)/extension/safari/filters/208_optimized.txt", "\(registry)/extension/safari/filters/10_optimized.txt", "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/adblock/whitelist-referral.txt", "https://curbengh.github.io/Malware-Filter/urlhaus-filter-vivaldi-online.txt"] {
            expect(FilterListLoader.isPurgedBuiltIn(FilterList(name: "P", url: URL(string: u)!, category: .security, isCustom: true, isSelected: true)), "purged \(u)")
        }
        expect(!FilterListLoader.isRetiredBuiltIn(FilterList(name: "Pro Mini", url: URL(string: "https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/adblock/pro.mini.txt")!, category: .custom, isCustom: true)), "user HaGeZi kept")

        // New defaults, returning regional lists, registry copies, RU AdList folding, Fanboy exclusion, uAssets mirror folding, LogRetentionPeriod
        for n in ["EasyList – Chat Widgets", "EasyList – Newsletter Notices", "EasyList – Notifications", "uBlock filters – Experimental", "Phishing URL Blocklist", "Dan Pollock's hosts file"] { expect(byName[n]?.isSelected == false, "off by default \(n)") }
        expect(!defaults.contains { $0.name.contains("AI Widgets") } && byName["uBlock filters – Experimental"]?.category == .experimental && byName["Phishing URL Blocklist"]?.category == .security && byName["Dan Pollock's hosts file"]?.category == .multipurpose, "categories")

        for (n, u) in [("Adblock List for Albania", "https://raw.githubusercontent.com/AnXh3L0/blocklist/master/albanian-easylist-addition/Albania.txt"), ("Slovenian List", "https://raw.githubusercontent.com/betterwebleon/slovenian-list/master/filters.txt")] {
            let e = byName[n]!; let rc = FilterList(name: "\(n) (retired)", url: e.url, category: .custom, isCustom: true, isSelected: true, hasUserProvidedName: true)
            let h = FilterListSetup.hydrate([rc, e], defaults: defaults)
            expect(e.url == URL(string: u)! && !FilterListLoader.isRetiredBuiltIn(e) && h.count == 1 && !h[0].isCustom && h[0].isSelected && h[0].name == n, "returning \(n)")
        }
        for (id, n) in [(101, "EasyList"), (255, "Phishing URL Blocklist"), (212, "RU AdList: Counters"), (257, "uBlock filters – Badware risks")] {
            let cat = byName[n]!, addr = URL(string: "\(registry)/extension/safari/filters/\(id)_optimized.txt")!
            let copy = FilterList(name: n, url: addr, category: .security, isCustom: true, isSelected: true, hasUserProvidedName: true)
            let res = FilterListSetup.hydrate(loader.migrateFilterURLs(in: [copy] + defaults.map { var l = $0; l.isSelected = false; return l }), defaults: defaults)
            expect(res.count == defaults.count && res.filter { $0.url == cat.url }.count == 1 && res.first { $0.url == cat.url }!.isSelected, "registry copy \(n)")
        }
        for (oldU, n) in [("https://easylist-downloads.adblockplus.org/advblock.txt", "RU AdList"), ("https://easylist-downloads.adblockplus.org/cntblock.txt", "RU AdList: Counters")] {
            let cat = byName[n]!, stale = FilterList(name: n, url: URL(string: oldU)!, category: .foreign, isCustom: true, isSelected: false, sourceRuleCount: 27_228)
            let cats = defaults.map { var l = $0; l.isSelected = l.url == cat.url; if l.url == cat.url { l.version = "current"; l.sourceRuleCount = 34_436 }; return l }
            let res = FilterListSetup.hydrate(loader.migrateFilterURLs(in: [stale] + cats), defaults: defaults)
            let m = res.first { $0.url == cat.url }!
            expect(res.count == defaults.count && m.isSelected && m.version == "current" && m.sourceRuleCount == 34_436, "RU AdList fold \(n)")
        }

        let fanboy = FilterList(name: "Fanboy's Social Blocking List", url: URL(string: "\(registry)/extension/safari/filters/123_optimized.txt")!, category: .annoyances, isSelected: true)
        let fbMig = FilterListSetup.hydrate(loader.migrateFilterURLs(in: [fanboy] + defaults.map { var l = $0; l.isSelected = false; return l }), defaults: defaults)
        expect(FilterListLoader.swappingToAdGuardTopicAnnoyances(fbMig, excludingIDs: [fanboy.id]).first { $0.name == "EasyList – Social Widgets" }?.isSelected == true, "Fanboy kept")

        let mirrorCopy = FilterList(name: "My EasyList", url: URL(string: "https://raw.githubusercontent.com/uBlockOrigin/uAssets/master/thirdparties/easylist/easylist.txt")!, category: .custom, isCustom: true, isSelected: true, updatesAutomatically: false, excludedSites: ["keep.example"])
        let mHyd = FilterListSetup.hydrate(defaults.map { var l = $0; l.isSelected = false; return l } + [mirrorCopy], defaults: defaults)
        let foldedEL = mHyd.first { $0.name == "EasyList" }!
        expect(!mHyd.contains(where: \.isCustom) && foldedEL.isSelected && !foldedEL.updatesAutomatically && foldedEL.excludedSites == ["keep.example"], "uAssets mirror folds")
        expect(FilterListLoader.withdrawnReplacementNames(forURL: "\(registry)/extension/safari/filters/3_optimized.txt") == ["uBlock filters – Privacy", "EasyPrivacy"]
               && FilterListLoader.withdrawnReplacementNames(forURL: "\(registry)/extension/safari/filters/1_optimized.txt") == ["RU AdList"]
               && LogRetentionPeriod.defaultPeriod == .sevenDays && LogRetentionPeriod.thirtyDays.timeInterval == 30 * 24 * 3600, "withdrawn lookup & log retention (#1211)")
    }

    // MARK: - 6. ApplyBaselineAcknowledgement

    private static func testApplyBaselineAcknowledgement() {
        func f(_ n: String) -> FilterList { FilterList(name: n, url: URL(string: "https://example.com/\(n)")!, category: .ads) }
        let x = f("x"), a = f("a"), b = f("b"), gone = f("gone")
        let base = [ApplyFilterConfiguration(x)], cur = [x, a, b].map(ApplyFilterConfiguration.init)
        var applied = ApplyFilterConfiguration.acknowledging(b.id, in: cur, baseline: base)
        applied = ApplyFilterConfiguration.acknowledging(a.id, in: cur, baseline: applied)
        expect(applied == cur && ApplyFilterConfiguration.acknowledging(a.id, in: cur, baseline: applied) == cur, "reversed & idempotent ack")
        let renamed = FilterList(id: x.id, name: "renamed", url: x.url, category: .ads)
        let res = ApplyFilterConfiguration.acknowledging(a.id, in: [renamed, a].map(ApplyFilterConfiguration.init), baseline: [x, gone].map(ApplyFilterConfiguration.init))
        expect(res.map(\.id) == [x.id, a.id, gone.id] && res[0].name == "x", "unrelated edits stay pending")
        let titled = FilterList(id: a.id, name: "header title", url: a.url, category: .ads)
        expectEqual(ApplyFilterConfiguration.adopting([gone, titled, x], in: [x, a, b]), [x, a].map(ApplyFilterConfiguration.init), "adopted baseline keeps current order and ignores header title")
        let userRenamed = FilterList(id: x.id, name: "mine", url: x.url, category: .ads, hasUserProvidedName: true)
        expect(ApplyFilterConfiguration.adopting([x], in: [userRenamed]) != [ApplyFilterConfiguration(userRenamed)], "user rename stays pending")
    }

    // MARK: - 7. ApplyProgressPresentation

    private static func testApplyProgressPresentation() {
        let phases = ApplyChangesPhase.allCases
        func count(_ key: String, _ n: Int) -> String { String.localizedStringWithFormat(NSLocalizedString(key, comment: "Apply changes detail"), n) }
        let vm = ApplyChangesViewModel()
        vm.beginProgressRun()
        let fresh = ApplyProgressPresentation.make(from: vm.state)
        expect(fresh.progress == 0 && fresh.detail == vm.state.statusMessage && fresh.fractionLabel == nil && !fresh.isFailed
               && fresh.nodes.first?.status == .active && fresh.nodes.dropFirst().allSatisfy { $0.status == .pending }, "fresh state")

        for (i, phase) in phases.enumerated() {
            for status: ApplyChangesPhaseStatus in [.active, .complete, .failed] {
                for total in [-1, 0, 5] {
                    for done in [-3, 0, 2, 7] {
                        for fraction in [-4.0, 0, 0.4, 1.5] {
                            vm.beginProgressRun(); vm.updateProcessedCount(0, total: total); vm.updateConvertingDone(done); vm.updateReloadingDone(done); vm.updatePhaseProgress(fraction)
                            var s = vm.state; s.statusMessage = "status"; s.failureMessage = "failure"; s.currentFilterName = "target"
                            s.phases = phases.enumerated().map { j, p in .init(phase: p, status: j < i ? .complete : j == i ? status : .pending) }
                            let p = ApplyProgressPresentation.make(from: s), node = p.nodes[i]
                            let clamped = min(1, max(0, fraction))
                            let local = phase == .updating ? clamped : (phase == .reading || phase == .saving) ? 0.2 : total > 0 ? min(1, Double(max(0, done)) / Double(total)) : 0
                            let expected = status == .complete ? Double(i + 1) / 5 : (Double(i) + local) / 5
                            let label: String? = status != .active ? nil : phase == .updating ? (clamped > 0 ? ApplyProgressPresentation.percentString(clamped) : nil) : (phase == .converting || phase == .reloading) && total > 0 ? "\(max(0, done))/\(total)" : nil
                            let detail: String? = status == .failed ? "failure" : phase == .updating ? (status == .active ? "target" : String(localized: "No updates available")) : phase == .reading ? (total > 0 ? count("Preparing %d extensions", total) : nil) : (phase == .converting || phase == .reloading) && status == .active ? "target" : nil
                            let spoken = status == .failed ? String(localized: "Failed") : [node.detail, label].compactMap { $0 }.joined(separator: " · ")
                            expect(abs(p.progress - expected) < 1e-9 && p.title == phase.title && p.progressLabel == ApplyProgressPresentation.percentString(expected)
                                   && p.isFailed == (status == .failed) && p.fractionLabel == label && node.accessory == label
                                   && p.detail == detail && node.detail == (status == .failed ? nil : detail) && node.accessibilityValue == spoken, "phase matrix")
                        }
                    }
                }
            }
        }
        for fl in 0...2 { for sc in 0...2 { for fail in 0...1 {
            vm.beginProgressRun(); vm.updateFilterUpdatesFound(fl); vm.updateScriptsUpdateResult(updated: sc, failed: fail); vm.updatePhaseCompletion(scripts: true, reading: false)
            let parts = [("Updated %d filters", fl), ("Updated %d scripts", sc), ("%d script update(s) failed", fail)].filter { $0.1 > 0 }.map { count($0.0, $0.1) }
            expectEqual(ApplyProgressPresentation.make(from: vm.state).nodes[0].detail, parts.isEmpty ? String(localized: "No updates available") : parts.joined(separator: " · "), "update summary")
        }}}

        vm.beginProgressRun(); vm.updateFiltersChecked(12, total: 87)
        expect(ApplyProgressPresentation.make(from: vm.state).fractionLabel == "12/87" && abs(ApplyProgressPresentation.make(from: vm.state).progress - 12.0 / 87 / 5) < 1e-9, "filters checked")
        vm.updateFiltersChecked(90, total: 87); expect(vm.state.filtersCheckedDone == 87, "clamped filters")
        vm.updateFiltersChecked(10, total: 10); vm.updatePhaseCompletion(updating: true, scripts: false); vm.updateCurrentFilter("")
        vm.updateScriptsChecked(3, total: 12); vm.updateCurrentScript("script")
        expect(ApplyProgressPresentation.make(from: vm.state).fractionLabel == "13/22" && ApplyProgressPresentation.make(from: vm.state).detail == "script", "scripts checked")
        vm.updateFiltersChecked(-1, total: -2); vm.updateScriptsChecked(-1, total: -2); vm.updatePhaseProgress(0.25)
        expect(vm.state.filtersCheckedDone == 0 && vm.state.scriptsCheckedDone == 0 && ApplyProgressPresentation.make(from: vm.state).fractionLabel == ApplyProgressPresentation.percentString(0.25), "negative clamped")
        vm.markFinished(); expect(ApplyProgressPresentation.make(from: vm.state).progress == 1 && vm.state.phases.allSatisfy { $0.status == .complete }, "markFinished")
        expect(ApplyProgressPresentation.appliedBannerTitle(filterUpdates: 0, scriptUpdates: 0) == String(localized: "Changes Applied")
               && ApplyProgressPresentation.appliedBannerTitle(filterUpdates: 1, scriptUpdates: 0) == String(localized: "1 Update Applied")
               && ApplyProgressPresentation.appliedBannerTitle(filterUpdates: 2, scriptUpdates: 1) == String.localizedStringWithFormat(String(localized: "%d Updates Applied"), 3), "banner titles")
    }

    // MARK: - 8. SafariSetupQueryIsolation

    private static func testSafariSetupQueryIsolation() async {
        let probe = SafariQueryProbe()
        let bSel = #selector(SFContentBlockerManager.getStateOfContentBlocker(withIdentifier:completionHandler:))
        let sSel = #selector(SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier:completionHandler:))
        let bMethod = class_getClassMethod(SFContentBlockerManager.self, bSel)!
        let sMethod = class_getClassMethod(SFSafariExtensionManager.self, sSel)!

        let bBlock: @convention(block) (AnyObject, NSString, @escaping @convention(block) (SFContentBlockerState?, NSError?) -> Void) -> Void = { _, _, done in
            probe.record(); DispatchQueue.global().async { done(nil, NSError(domain: "TestSafariUnavailable", code: 1)) }
        }
        let sBlock: @convention(block) (AnyObject, NSString, @escaping @convention(block) (SFSafariExtensionState?, NSError?) -> Void) -> Void = { _, _, done in
            probe.record(); DispatchQueue.global().async { done(nil, NSError(domain: "TestSafariUnavailable", code: 1)) }
        }
        let reloadSel = #selector(SFContentBlockerManager.reloadContentBlocker(withIdentifier:completionHandler:))
        let reloadMethod = class_getClassMethod(SFContentBlockerManager.self, reloadSel)!
        let reloadBlock: @convention(block) (AnyObject, NSString, @escaping @convention(block) (NSError?) -> Void) -> Void = { _, _, done in
            probe.record(); DispatchQueue.global().async { done(nil) }
        }
        let reloadIMP = imp_implementationWithBlock(reloadBlock)
        let originalReload = method_setImplementation(reloadMethod, reloadIMP)
        let bIMP = imp_implementationWithBlock(bBlock), sIMP = imp_implementationWithBlock(sBlock)
        let origB = method_setImplementation(bMethod, bIMP), origS = method_setImplementation(sMethod, sIMP)
        defer {
            method_setImplementation(reloadMethod, originalReload)
            imp_removeBlock(reloadIMP)
            method_setImplementation(bMethod, origB); method_setImplementation(sMethod, origS)
            imp_removeBlock(bIMP); imp_removeBlock(sIMP)
        }

        let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS), rounds = 32
        let valid = await Task.detached {
            await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<rounds {
                    group.addTask {
                        let reload = await ContentBlockerService.reloadContentBlocker(withIdentifier: targets[0].bundleIdentifier)
                        guard case .success = reload else { return false }
                        let states = await SafariExtensionSetupSupport.contentBlockerSlotStates(forPlatform: .macOS)
                        let enabled = await SafariExtensionSetupSupport.allContentBlockersEnabled(forPlatform: .macOS)
                        let scripts = await SafariExtensionSetupSupport.scriptsExtensionEnabledState()
                        return states.map(\.bundleIdentifier) == targets.map(\.bundleIdentifier)
                            && states.allSatisfy { $0.rawIsEnabled == nil && !$0.isEnabled }
                            && !SafariExtensionSetupSupport.simulatorLoaderUnavailable(states)
                            && !enabled && scripts == nil
                    }
                }
                var ok = true; for await r in group { ok = ok && r }; return ok
            }
        }.value
        expect(valid && probe.verify(expected: rounds * (2 * targets.count + 2)), "Safari reloads and setup queries run on main thread")
    }

    // MARK: - 9. BasicMode, BasicBundle & SafariHealth

    private static func testBasicModeAndSafariHealth() {
        let suite = "wblock.test.appmode.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        expect(AppMode.seedIfNeeded(hasCompletedOnboarding: false, hasCustomContent: false, defaults: defaults) == .basic, "fresh -> basic")
        defaults.removeObject(forKey: AppMode.storageKey)
        expect(AppMode.seedIfNeeded(hasCompletedOnboarding: true, hasCustomContent: false, defaults: defaults) == .basic, "stock upgrader -> basic")
        defaults.removeObject(forKey: AppMode.storageKey)
        expect(AppMode.seedIfNeeded(hasCompletedOnboarding: true, hasCustomContent: true, defaults: defaults) == .advanced, "custom upgrader -> advanced")
        defaults.set(AppMode.basic.rawValue, forKey: AppMode.storageKey)
        expect(AppMode.seedIfNeeded(hasCompletedOnboarding: true, hasCustomContent: true, defaults: defaults) == .basic, "preserves stored choice")

        let retired207 = FilterList(name: "Adblock Warning Removal List", url: URL(string: "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/207_optimized.txt")!, category: .annoyances, isCustom: true, isSelected: true)
        let userCustom = FilterList(name: "Mine", url: URL(string: "https://example.com/c.txt")!, category: .custom, isCustom: true, isSelected: true)
        expect(!AppMode.detectCustomContent(filterLists: [retired207], isRetiredBuiltInURL: FilterListLoader.isRetiredBuiltInURL)
               && AppMode.detectCustomContent(filterLists: [retired207, userCustom], isRetiredBuiltInURL: FilterListLoader.isRetiredBuiltInURL), "detectCustomContent")
        expect(AnnoyanceChoice.allCases == [.cookies, .popups, .banners, .social, .chat, .general, .ai], "annoyance order")

        var lists = FilterListLoader().getDefaultFilterLists()
        for c in CoreProtectionBundle.allCases { expect(BasicBundle.core(c).state(in: lists) == .on, "core \(c.rawValue) .on") }
        expectEqual(BasicBundle.core(.security).memberFilters(in: lists).map(\.name), ["uBlock filters – Badware risks"], "security member")
        lists[lists.firstIndex { $0.name == "EasyList" }!].isSelected = false; expect(BasicBundle.core(.ads).state(in: lists) == .partlyOn, "subset partlyOn")
        for i in lists.indices where !lists[i].isCustom && lists[i].category == .ads { lists[i].isSelected = false }
        expect(BasicBundle.core(.ads).state(in: lists) == .off, "empty off")
        lists[lists.firstIndex { $0.name == "AdGuard Base Filter" }!].isSelected = true; expect(BasicBundle.core(.ads).state(in: lists) == .partlyOn, "non-rec partlyOn")

        for ch in AnnoyanceChoice.allCases { expect(BasicBundle.annoyance(ch).state(in: lists) == .off, "annoyance off") }
        lists[lists.firstIndex { $0.name == "AdGuard Cookie Notices" }!].isSelected = true; expect(BasicBundle.annoyance(.cookies).state(in: lists) == .partlyOn, "1/2 cookies")
        lists[lists.firstIndex { $0.name == "uBlock filters – Cookie Notices" }!].isSelected = true; expect(BasicBundle.annoyance(.cookies).state(in: lists) == .on, "2/2 cookies")
        expect(BasicBundle.allCases.allSatisfy { !$0.toggleTitle.isEmpty && $0.toggleTitle != "Enabled" }
               && BasicBundle.core(.ads).toggleTitle == "Block Ads" && BasicBundle.annoyance(.cookies).toggleTitle == "Block Cookie Notices", "toggle titles (#1168)")
        expect(BasicBundle.concisePeekNote(for: lists.first { $0.name == "EasyList" }!) == nil
               && BasicBundle.concisePeekNote(for: lists.first { $0.name == "uBlock filters – Ads" }!) != nil
               && (BasicBundle.concisePeekNote(for: lists.first { $0.name == "AdGuard Other Annoyances" }!) ?? "").contains("Google AI Overviews"), "peek notes")

        // FilterCategorySupport + recommended badges + BasicBundleToggleMemory + unowned + regional
        lists = FilterListLoader().getDefaultFilterLists()
        expect(FilterCategorySupport.pickerButtonTitle(for: .annoyances) == "Choose Annoyances"
               && FilterCategorySupport.pickerButtonTitle(for: .foreign) == "Choose Languages"
               && FilterCategorySupport.pickerButtonTitle(for: .ads) == nil, "picker buttons")
        for c in CoreProtectionBundle.allCases {
            expect(FilterCategorySupport.recommendedFilters(for: c.category, in: lists).map(\.id) == BasicBundle.core(c).memberFilters(in: lists).map(\.id)
                   && !FilterCategorySupport.needsResetToRecommended(for: c.category, in: lists)
                   && BasicBundle.core(c).showsRecommendedBadges(in: BasicBundle.core(c).scopedFilters(in: lists)), "core support \(c.rawValue)")
        }
        lists[lists.firstIndex { $0.name == "EasyList" }!].isSelected = false
        expect(FilterCategorySupport.needsResetToRecommended(for: .ads, in: lists) && !FilterCategorySupport.needsResetToRecommended(for: .privacy, in: lists), "needs reset")
        lists[lists.firstIndex { $0.name == "EasyList" }!].isSelected = true
        for single in [AnnoyanceChoice.banners, .ai] { expect(!BasicBundle.annoyance(single).showsRecommendedBadges(in: BasicBundle.annoyance(single).scopedFilters(in: lists)), "single badge") }
        let customAds = FilterList(name: "uBlock filters – Ads", url: URL(string: "https://example.com/ca.txt")!, category: .ads, isCustom: true, isSelected: true)
        expect(!BasicBundle.core(.ads).isRecommendedMember(customAds) && !FilterCategorySupport.isDefaultRecommended(customAds), "custom not recommended")

        // Fix This Site (#1289) leaves the setup defaults and malware lists on, and turns everything else off for the site.
        let catalog = FilterListLoader().getDefaultFilterLists()
        let kept = { (languages: Set<String>) in Set(catalog.filter { FilterCategorySupport.staysOnInSiteFix($0, selectedLanguages: languages) }.map(\.name)) }
        let german = kept(["de"])
        expect(FilterListLoader.recommendedFilterNames.isSubset(of: german) && german.isSuperset(of: ["AdGuard Cookie Notices", "Phishing URL Blocklist", "AdGuard German filter"])
               && german.isDisjoint(with: ["AdGuard Popups", "Stevo's AI Blocklist", "AdGuard Experimental Filter", "Peter Lowe's Blocklist", "AdGuard Base Filter", "AdGuard French filter"])
               && kept([]).contains("AdGuard French filter") && !FilterCategorySupport.staysOnInSiteFix(customAds, selectedLanguages: []), "lists a site fix leaves on")

        func applyChanges(_ changes: [(id: UUID, selected: Bool)], to arr: inout [FilterList]) {
            for c in changes { if let i = arr.firstIndex(where: { $0.id == c.id }) { arr[i].isSelected = c.selected } }
        }
        for i in lists.indices where !lists[i].isCustom && lists[i].category == .ads { lists[i].isSelected = (lists[i].name == "EasyList" || lists[i].name == "AdGuard Base Filter") }
        let origSel = Set(lists.filter(\.isSelected).map(\.id))
        var mem = BasicBundleToggleMemory()
        applyChanges(mem.selectionChanges(for: .core(.ads), turnOn: false, in: lists), to: &lists)
        expect(BasicBundle.core(.ads).state(in: lists) == .off && mem.hasSnapshot(for: .core(.ads)), "partlyOn off snapshot")
        applyChanges(mem.selectionChanges(for: .core(.ads), turnOn: true, in: lists), to: &lists)
        expect(Set(lists.filter(\.isSelected).map(\.id)) == origSel && BasicBundle.core(.ads).state(in: lists) == .partlyOn, "partlyOn round-trip")
        lists.append(customAds); applyChanges(mem.resetToRecommendedChanges(for: .core(.ads), in: lists), to: &lists)
        expect(BasicBundle.core(.ads).state(in: lists) == .on && !mem.hasSnapshot(for: .core(.ads)) && !(lists.first { $0.id == customAds.id }!.isSelected), "reset normalizes & disables custom (#1150)")

        // AdGuard Mobile Ads synced from an iPhone isn't a customization on iPad (#1308), and toggling Ads keeps it.
        lists = FilterListLoader().getDefaultFilterLists().filter { $0.name != FilterListLoader.mobileAdsFilterName }
        let syncedMobile = FilterList(name: FilterListLoader.mobileAdsFilterName, url: URL(string: "https://filters.adtidy.org/extension/chromium/filters/11.txt")!, category: .ads, isSelected: true)
        lists.append(syncedMobile)
        let padNames = FilterListLoader.recommendedFilterNames.subtracting([FilterListLoader.mobileAdsFilterName]), phoneNames = padNames.union([FilterListLoader.mobileAdsFilterName])
        let ads = BasicBundle.core(.ads)
        expect(ads.state(in: lists, recommendedNames: padNames) == .on && ads.state(in: lists, recommendedNames: phoneNames) == .on
               && !FilterCategorySupport.needsResetToRecommended(for: .ads, in: lists, recommendedNames: padNames), "synced Mobile Ads is not custom on iPad")
        let syncedSelection = Set(lists.filter(\.isSelected).map(\.id))
        mem = BasicBundleToggleMemory()
        applyChanges(mem.selectionChanges(for: ads, turnOn: false, in: lists, recommendedNames: padNames), to: &lists)
        expect(ads.state(in: lists, recommendedNames: padNames) == .off, "Ads off with Mobile Ads")
        applyChanges(mem.selectionChanges(for: ads, turnOn: true, in: lists, recommendedNames: padNames), to: &lists)
        expect(Set(lists.filter(\.isSelected).map(\.id)) == syncedSelection, "toggling Ads keeps synced Mobile Ads")
        lists[lists.firstIndex { $0.name == "EasyList" }!].isSelected = false
        expect(ads.state(in: lists, recommendedNames: padNames) == .partlyOn, "missing recommended list is still custom")
        for i in lists.indices where lists[i].category == .ads { lists[i].isSelected = lists[i].id == syncedMobile.id }
        expect(ads.state(in: lists, recommendedNames: padNames) == .partlyOn, "Mobile Ads alone is still custom")
        for i in lists.indices where lists[i].category == .ads { lists[i].isSelected = padNames.contains(lists[i].name) }
        expect(ads.state(in: lists, recommendedNames: phoneNames) == .partlyOn, "Mobile Ads off is still custom on iPhone")

        lists = FilterListLoader().getDefaultFilterLists()
        expect(BasicBundle.unownedActiveFilters(in: lists).isEmpty, "default unowned empty")
        lists[lists.firstIndex { $0.category == .multipurpose }!].isSelected = true
        lists[lists.firstIndex { $0.category == .experimental }!].isSelected = true
        let customOther = FilterList(name: "Mine", url: URL(string: "https://example.com/m.txt")!, category: .custom, isCustom: true, isSelected: true)
        lists.append(contentsOf: [customOther, customAds])
        let unowned = BasicBundle.unownedActiveFilters(in: lists)
        expect(unowned.count == 3 && unowned.contains { $0.id == customOther.id } && !unowned.contains { $0.id == customAds.id }, "unowned active")
        if let bpcIdx = lists.firstIndex(where: BasicBundle.isPairedBypassPaywallsFilter) {
            lists[bpcIdx].isSelected = true
            expect(BasicBundle.unownedActiveFilters(in: lists, isBypassPaywallsCleanEnabled: false).contains { $0.id == lists[bpcIdx].id }
                   && !BasicBundle.unownedActiveFilters(in: lists, isBypassPaywallsCleanEnabled: true).contains { $0.id == lists[bpcIdx].id }, "BPC ownership")
            lists[bpcIdx].isSelected = false
        }
        expect(AnnoyanceChoice.defaultIncludesMobileAppBanners && AnnoyanceChoice.basicPrimaryChoices() == [.cookies, .popups, .banners]
               && AnnoyanceChoice.basicPrimaryChoices(includeMobileAppBanners: false) == [.cookies, .popups]
               && AnnoyanceChoice.basicStricterChoices == [.social, .chat, .general, .ai], "basic choices")
        let baseSel = Set(lists.filter(\.isSelected).map(\.id))
        lists[lists.firstIndex { $0.name == "EasyPrivacy" }!].isSelected = false
        expect(BasicBundle.core(.privacy).isDirty(in: lists, appliedSelectedIDs: baseSel) && !BasicBundle.core(.ads).isDirty(in: lists, appliedSelectedIDs: baseSel), "dirty tracking")

        // Multi-language & fallback regional toggles (#1155)
        let csSk = FilterList(name: "CS/SK", url: URL(string: "https://example.com/cs")!, category: .foreign, isSelected: true, languages: ["cs", "sk"])
        let ja = FilterList(name: "JA", url: URL(string: "https://example.com/ja")!, category: .foreign, isSelected: true, languages: ["ja"])
        let esPt = FilterList(name: "ES/PT", url: URL(string: "https://example.com/es")!, category: .foreign, isSelected: true, languages: ["es", "pt"], trustLevel: "full")
        let sqLow = FilterList(name: "SQ", url: URL(string: "https://example.com/sq")!, category: .foreign, isSelected: false, languages: ["sq"], trustLevel: "low")
        expect(BasicBundle.activeRegionalLanguageCodes(in: [csSk, ja], storedCodes: ["cs", "ja"]) == ["cs", "ja"]
               && BasicBundle.updatedStoredRegionalLanguageCodes(previousVisible: ["cs", "sk", "ja"], newVisible: ["sk", "ja"], storedCodes: [], in: [csSk, ja]) == ["ja"]
               && BasicBundle.activeRegionalLanguageCodes(in: [esPt], storedCodes: ["ca"]) == ["ca"]
               && BasicBundle.recommendedRegionalFilterIDs(for: ["sq"], in: [esPt, sqLow]) == [sqLow.id]
               && BasicBundle.recommendedRegionalFilterIDs(for: ["ca"], in: [esPt, sqLow]) == [esPt.id], "regional language toggles (#1155)")

        // SafariHealth priority order, PauseBlockingCopy & hysteresis
        let now = Date()
        func health(blockers: [Bool] = [true, true, true, true, true], scripts: Bool? = true, welded: Bool = true, paused: BlockingPauseComponents = [], limit: Bool = false, applying: Bool = false, failed: Bool = false) -> SafariHealthStatus {
            SafariHealthResolver.resolve(.init(hasReadExtensions: true, blockerStates: blockers, scriptsEnabled: scripts, isScriptsStateKnowable: true, isWelded: welded, pausedComponents: paused, hasHitRuleLimit: limit, isApplying: applying, hasFailed: failed, failedDuringUpdate: false, lastUpdatedDate: now))
        }
        expect(health(blockers: [false, false, false, false, false], scripts: false, welded: false, paused: .all, limit: true, applying: true, failed: true) == .allBlockersOff
               && health(blockers: [true, false, true, true, true], scripts: false, welded: false, paused: .all) == .someBlockersOff
               && health(scripts: false, welded: false, paused: .all) == .scriptsExtensionOff
               && health(paused: .all, limit: true, applying: true, failed: true) == .paused(components: .all)
               && health(paused: [.filters], limit: true) == .paused(components: [.filters])
               && health(limit: true, applying: true, failed: true) == .ruleLimitHit
               && health(applying: true, failed: true) == .applying
               && health(failed: true) == .failed(isUpdate: false)
               && health() == .protected(lastUpdated: now), "SafariHealth priority")
        expect(PauseBlockingCopy.message(for: .all, appMode: .basic, isMacOS: true) == "All blocking features are paused. Adjust individual components in Settings."
               && PauseBlockingCopy.message(for: [.filters], appMode: .basic, isMacOS: false) == "Content Filtering is paused."
               && PauseBlockingCopy.pausedSummary(for: [.userScripts]) == "Userscripts & Userstyles are paused.", "PauseBlockingCopy")
        expect(ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: true, pausedComponents: .all)
               && ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: true, pausedComponents: [.filters])
               && !ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: true, pausedComponents: [])
               && !ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: false, pausedComponents: [])
               && !ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: false, pausedComponents: [.userScripts])
               && !ApplyRetryPolicy.shouldResumeOnRetry(failedDuringResume: false, pausedComponents: [.filters]), "ApplyRetryPolicy")

        var h = SafariExtensionHysteresis()
        h.record(blockerStates: [true, true, false, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true); expect(!h.isWelded, "degraded no weld")
        h.record(blockerStates: [true, true, true, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true); expect(h.isWelded, "welds")
        h.record(blockerStates: [true, true, true, true, true], rawScriptsEnabled: nil, isScriptsStateKnowable: true); expect(h.isWelded && h.effectiveScriptsEnabled == true, "transient nil")
        h.record(blockerStates: [true, true, false, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true); expect(h.isWelded && h.isAwaitingOffConfirmation, "1st off stays welded")
        h.record(blockerStates: [true, true, false, true, true], rawScriptsEnabled: true, isScriptsStateKnowable: true); expect(!h.isWelded && !h.isAwaitingOffConfirmation, "2nd off unwelds")
        var legH = SafariExtensionHysteresis()
        legH.record(blockerStates: [true, true, true, true, true], rawScriptsEnabled: nil, isScriptsStateKnowable: false); expect(legH.isWelded, "legacy iOS welds")
    }

    // MARK: - 10. AdGuardSyntaxHighlighter

    private static func testAdGuardSyntaxHighlighter() {
        let hl = AdGuardSyntaxHighlighter()
        func check(_ input: String, _ expected: [(AdGuardSyntaxHighlighter.TokenType, String)]) {
            let actual = hl.tokenize(input)
            expect(actual.count == expected.count && zip(actual, expected).allSatisfy { $0.0.token == $0.1.0 && $0.0.str == $0.1.1 }, "tokenize \(input.debugDescription)")
        }
        for (input, expected) in [
            ("@@|https://example.org/unified/someJsFile.js$domain=domain.one.com|domaintwo.com", [(.exception, "@@"), (.plain, "|https://example.org/unified/someJsFile.js"), (.modifier, "$domain=domain.one.com|domaintwo.com")]),
            ("||example.com/assets/Cookie.$stylesheet,script", [(.urlBlocking, "||"), (.plain, "example.com/assets/Cookie."), (.modifier, "$stylesheet,script")]),
            ("@@||example.org^", [(.exception, "@@"), (.plain, "||example.org^")]), ("example.com.it#@##some-sdk", [(.plain, "example.com.it"), (.elementHiding, "#@#"), (.plain, "#some-sdk")]),
            ("example.com#@#.cookie-confirm", [(.plain, "example.com"), (.elementHiding, "#@#"), (.plain, ".cookie-confirm")]), ("/example.org/", [(.regexPattern, "/example.org/")]),
            ("##", [(.elementHiding, "##")]), ("example.com#%#//scriptlet('foo')", [(.scriptlet, "example.com#%#//scriptlet('foo')")]),
            ("example.com#$#body { background: #333; }", [(.plain, "example.com"), (.elementHiding, "#$#"), (.plain, "body { background: #333; }")]),
            ("||example.org^$~script,~image", [(.urlBlocking, "||"), (.plain, "example.org^"), (.modifier, "$~script,~image")]),
            (" !", [(.plain, " !")]), ("#########################", [(.elementHiding, "########################"), (.plain, "#")]), ("$$$$$", [(.htmlFiltering, "$$$$$")]), ("", []),
        ] as [(String, [(AdGuardSyntaxHighlighter.TokenType, String)])] { check(input, expected) }
        for c in ["!comment", "!", "!!", "! comment", "!#comment", "!+comment", "! ####", "#", "# #", "#comment", "# comment", "#+comment", "# ####"] { check(c, [(.comment, c)]) }
        expectEqual(hl.highlight("").length, 0, "empty highlight")

        let crlf = "! comment\r\n[Section]\r\n||ads.example.com^$script\r\nexample.com##.ad\r\n/ads\\/banner/\r\n//\r\n/\r\n"
        check(crlf, [
            (.comment, "! comment\r"), (.plain, "\n"), (.sectionHeader, "[Section]\r"), (.plain, "\n"),
            (.urlBlocking, "||"), (.plain, "ads.example.com^"), (.modifier, "$script"), (.plain, "\r"), (.plain, "\n"),
            (.plain, "example.com"), (.elementHiding, "##"), (.plain, ".ad\r"), (.plain, "\n"),
            (.regexPattern, "/ads\\/banner/"), (.plain, "\r"), (.plain, "\n"), (.regexPattern, "//"), (.plain, "\r"), (.plain, "\n"),
            (.plain, "/\r"), (.plain, "\n"),
        ])

        let multiline = "! Comment 😀\n# hosts\n[Section]\n\n@@||example.com^$script\n||ads.example.com/b.js$image\nexample.com##.ad\nexample.com#?#.c:has(> .a)\nexample.com#%#//scriptlet('set-constant', 'a', '1')\nexample.com$$div[id=\"ad\"]\n/ads\\/banner/\nemoji.example##.😀-ad\nplain.example\n"
        for text in [multiline, "\n", "a\n\nb", crlf] {
            let tokens = hl.tokenize(text), attr = hl.highlight(text)
            expectEqual(attr.string, text, "highlight string")
            var cursor = 0
            for (tok, str) in tokens {
                let len = (str as NSString).length; guard len > 0 else { continue }
                for off in 0..<len {
                    let attrs = attr.attributes(at: cursor + off, effectiveRange: nil)
                    expect(attrs[.foregroundColor] as? AdGuardSyntaxHighlighter.PlatformColor == hl.color(for: tok)
                           && attrs[.font] as? AdGuardSyntaxHighlighter.PlatformFont == (tok == .sectionHeader ? hl.italicFont : hl.baseFont), "attr parity \(tok)")
                }
                cursor += len
            }
            expectEqual(cursor, attr.length, "full coverage")
        }
    }
}
