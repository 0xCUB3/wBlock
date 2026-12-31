import Foundation
@testable import wBlockCoreService

@main
struct ZapperTests {
    static func main() async throws {
        testNativeRuleGenerator()
        try await testRuleEditingAndReconciliation()
        try testPlanSharingAndIncrementalRebuilds()
        print("PASS: zapper suite")
    }

    private static func check(_ condition: Bool, _ message: String) { guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) } }
    private static func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true); return dir
    }
    @MainActor private static func withTempDir<T>(_ name: String, _ body: @MainActor (URL) async throws -> T) async throws -> T {
        let dir = try makeTempDir(name); defer { try? FileManager.default.removeItem(at: dir) }; return try await body(dir)
    }
    private static func withTempDirSync<T>(_ name: String, _ body: (URL) throws -> T) throws -> T {
        let dir = try makeTempDir(name); defer { try? FileManager.default.removeItem(at: dir) }; return try body(dir)
    }

    private static func testNativeRuleGenerator() {
        let generated = ZapperContentBlockerRuleGenerator.generatedRules(from: ["www.clubic.com": ["div.sc-1mdokif-0.fwJpDj", "form.sc-179azgf-0.boJzlO", "div.sc-1mdokif-0.fwJpDj", "   "], "": [".ignored"]])
        check(generated == ["clubic.com##div.sc-1mdokif-0.fwJpDj", "clubic.com##form.sc-179azgf-0.boJzlO"]
              && ZapperContentBlockerRuleGenerator.generatedRules(from: ["www.example.com": []]).isEmpty, "generated rules: \(generated)")
        let injected = ZapperContentBlockerRuleGenerator.generatedRules(from: [
            "game.example": [".banner", "div:has(> .ad):not(.keep)", ".banner\n#%#alert(1)", "+js(set-constant, a, b)", "iframe:remove()",
                             "body:has-text(/secret/)", "body:style(color: red)", "body{remove:true}", "." + String(repeating: "a", count: ZapperContentBlockerRuleGenerator.maxSelectorLength)],
            "a.example,b.example": [".x"], "~a.example": [".x"], "a.*": [".x"], "*": [".x"],
        ])
        check(injected == ["game.example##.banner", "game.example##div:has(> .ad):not(.keep)"], "only plain CSS hides on plain hostnames: \(injected)")
        check(ZapperContentBlockerRuleGenerator.generatedRules(from: ["example.com": ["#fee-notice"]], excludingDisabledHosts: ["shop.example.com", "unrelated.example"]) == ["example.com,~shop.example.com###fee-notice"], "disabled subdomain excluded")

        // Shadow DOM (`>>>`) rules: normalization, non-compilation, persistence, SiteFix, and ContentBlocker compilation
        let shadowNormalized = ZapperContentBlockerRuleGenerator.normalizeSelectorInput("  shreddit-app>>>shreddit-post >>> .banner { display: none !important; } ")
        check(shadowNormalized == "shreddit-app >>> shreddit-post >>> .banner", "shadow input normalization: \(shadowNormalized)")
        check(ZapperContentBlockerRuleGenerator.normalizeSelectorInput(#"div[data-x="a>>>b"]"#) == #"div[data-x="a>>>b"]"#, "quoted >>> stays plain selector")
        check(ZapperContentBlockerRuleGenerator.splitShadowSelector(#"div[data-x="a>>>b"]"#) == [#"div[data-x="a>>>b"]"#], "quoted >>> stays single segment")
        check(ZapperContentBlockerRuleGenerator.splitShadowSelector("shreddit-app >>> .banner") == ["shreddit-app", ".banner"], ">>> splits into shadow segments")
        check(ZapperContentBlockerRuleGenerator.normalizeSelectorInput("a{color:red}") == "a", "CSS rule wrapper strips declaration block")
        for badShadow in [">>> .a", "a >>>", "a >>>> b", "a >>> >>> b", "div\\", #"a[x="unclosed] >>> b"#, "a(b >>> c", "a{color:red", "a}b", "a { display: none; } >>> b", "a/*c*/", "." + String(repeating: "s", count: ZapperContentBlockerRuleGenerator.maxSelectorLength), "a>>>" + String(repeating: "b", count: ZapperContentBlockerRuleGenerator.maxSelectorLength - 4)] {
            check(ZapperContentBlockerRuleGenerator.normalizeSelectorInput(badShadow).isEmpty, "invalid shadow selector rejected: \(badShadow)")
        }

        let mixedGenerated = ZapperContentBlockerRuleGenerator.generatedRules(from: [
            "reddit.com": [".plain-ad", "shreddit-app >>> shreddit-post >>> .banner", "a >>>> b", "a >>> >>> b", #"div[data-x="a>>>b"]"#],
            "shadow-only.example": ["ytd-app >>> ytd-promo"],
        ])
        check(mixedGenerated == [#"reddit.com##.plain-ad"#, #"reddit.com##div[data-x="a>>>b"]"#],
              "native content blocker excludes >>> shadow rules while compiling plain and quoted rules: \(mixedGenerated)")
    }

    @MainActor
    private static func testRuleEditingAndReconciliation() async throws {
        try await withTempDir("zapper-edit") { directory in
            @MainActor func manager() -> ProtobufDataManager { ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: directory) }
            let app = manager()
            let host = "example.com"
            await app.setZapperRules(forHost: host, rules: [".first", ".old", ".last"])
            await app.setZapperRulesDisabled(true, forHost: host)
            await app.setZapperRules(forHost: "other.example", rules: [".unrelated"])
            let browser = manager()
            _ = await browser.refreshFromDiskIfModified(forceRead: true)

            let expected = [".first", "main > .ad:not(.allowed)", ".last"]
            check(await app.replaceZapperRule(".old", with: "  main > .ad:not(.allowed)\n", forHost: host), "replace must succeed")
            check(app.getZapperRules(forHost: host) == expected && app.isZapperDisabled(forHost: host), "edit must preserve order and disabled state")
            check(app.getZapperRules(forHost: "other.example") == [".unrelated"], "other host unaffected")
            let diskReader = manager()
            _ = await diskReader.refreshFromDiskIfModified(forceRead: true)
            check(diskReader.getZapperRules(forHost: host) == expected && diskReader.isZapperDisabled(forHost: host), "edit must persist to disk")

            for bad in ["", " \n ", ".first", expected[1]] {
                check(!(await app.replaceZapperRule(expected[1], with: bad, forHost: host)), "blank/dup/unchanged edit must not save")
                check(app.getZapperRules(forHost: host) == expected, "rejected edit must leave rules intact")
            }
            check(!(await app.replaceZapperRule(".missing", with: expected[1], forHost: host)), "missing original must not save")
            check(!(await browser.replaceZapperRule(".old", with: ".stale", forHost: host)), "stale original must not save")
            let synced = await browser.synchronizeZapperRules(forHost: host, rules: [".first", ".old", ".last", ".new-browser-rule"])
            check(synced == expected + [".new-browser-rule"] && browser.isZapperDisabled(forHost: host),
                  "stale sync must keep edit and suppress old selector")

            _ = await app.refreshFromDiskIfModified(forceRead: true)
            await browser.setZapperRules(forHost: host, rules: browser.getZapperRules(forHost: host) + [".concurrent"])
            check(await app.replaceZapperRule(expected[1], with: ".edited-again", forHost: host), "concurrent edit must succeed")
            check(app.getZapperRules(forHost: host).contains(".concurrent"), "concurrent addition must survive edit")
            check(await app.replaceZapperRule(".edited-again", with: expected[1], forHost: host), "edit back must succeed")
            let restoredSync = await browser.synchronizeZapperRules(forHost: host, rules: [".edited-again"])
            check(restoredSync?.contains(expected[1]) == true && restoredSync?.contains(".edited-again") == false,
                  "editing back must clear replacement tombstone")

            await app.deleteZapperRule(expected[1], forHost: host)
            check(!(await browser.replaceZapperRule(expected[1], with: ".resurrected", forHost: host)), "editing deleted rule must not resurrect")
            _ = await browser.synchronizeZapperRules(forHost: host, rules: [])
            check(await browser.synchronizeZapperRules(forHost: host, rules: []) == [], "browser clear after ack")

            let reloaded = manager()
            _ = await reloaded.refreshFromDiskIfModified(forceRead: true)
            check(reloaded.getZapperRules(forHost: host).isEmpty && reloaded.getZapperRules(forHost: "other.example") == [".unrelated"],
                  "cleared host persisted without affecting other hosts")

            let blockedPath = directory.appendingPathComponent("not-a-directory")
            try Data("blocked".utf8).write(to: blockedPath)
            let failing = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: blockedPath)
            check(!(await failing.replaceZapperRule(".old", with: ".new", forHost: host)), "disk failure must fail edit")
            check(await failing.synchronizeZapperRules(forHost: host, rules: [".new"]) == nil, "disk failure must fail sync")

            // Kill switches on hosts without rules are listed, batch-supported, and dropped when re-enabled.
            let switched = manager()
            await switched.setZapperRulesDisabled(true, forHost: "switch-only.example")
            check(switched.getDisabledZapperDomains().contains("switch-only.example")
                  && switched.getZapperDomains().contains("switch-only.example"), "ruleless disabled host must be listed")
            await switched.applyZapperRulesBatch(rulesByHost: [:], disabledByHost: ["batch-only.example": true])
            check(switched.isZapperDisabled(forHost: "batch-only.example"), "batch kill switch creates ruleless entry")
            await switched.setZapperRulesDisabled(false, forHost: "switch-only.example")
            check(!switched.getZapperDomains().contains("switch-only.example"), "re-enabling ruleless host drops entry")
            await switched.applyZapperRulesBatch(rulesByHost: [:], disabledByHost: ["batch-only.example": false])
            check(!switched.getDisabledZapperDomains().contains("batch-only.example")
                  && !switched.getZapperDomains().contains("batch-only.example"), "batch enable clears and drops ruleless host")

            // Browser deltas track pending deletions and cancel them on re-add.
            let deltaHost = "delta.example"
            await app.setZapperRules(forHost: deltaHost, rules: [".a", ".b"])
            check(await app.applyZapperRuleDelta(forHost: deltaHost, added: [".c", "  "], removed: [".a"]) == [".b", ".c"], "delta add/remove")
            check(await browser.synchronizeZapperRules(forHost: deltaHost, rules: [".a", ".b", ".c"]) == [".b", ".c"], "delta deletion survives stale sync")
            check(await app.applyZapperRuleDelta(forHost: deltaHost, added: [".a"], removed: []) == [".b", ".c", ".a"], "re-add cancels pending deletion")
            check(await app.applyZapperRuleDelta(forHost: deltaHost, added: [], removed: [".b", ".c", ".a"]) == [], "delta empties host")
            _ = await browser.synchronizeZapperRules(forHost: deltaHost, rules: [])
            check(!browser.getZapperDomains().contains(deltaHost), "empty host with no pending deletions is dropped")

            // Delta with repeats preserves order, deduplicates, and caps length/count.
            let repeatHost = "delta-repeat.example"
            await app.setZapperRules(forHost: repeatHost, rules: [".a", ".b", ".c"])
            check(await app.applyZapperRuleDelta(forHost: repeatHost, added: [".d", ".b", ".d", ".c", "." + String(repeating: "x", count: 600)], removed: [".c", ".a", ".c"]) == [".b", ".d", ".c"],
                  "delta repeat dedup, order, and length cap")
            let overCap = (0..<(ZapperContentBlockerRuleGenerator.maxSelectorsPerHost + 25)).map { "#s-\($0)" }
            let capped = await app.applyZapperRuleDelta(forHost: "cap.example", added: overCap, removed: [])
            check(capped?.count == ZapperContentBlockerRuleGenerator.maxSelectorsPerHost, "zapper delta must enforce per-host cap")

            // www.youtube.com and youtube.com unify to one canonical Zapper domain.
            await app.setZapperRules(forHost: "www.youtube.com", rules: [".yt-banner"])
            check(app.getZapperRules(forHost: "youtube.com") == [".yt-banner"]
                  && app.getZapperRules(forHost: "www.youtube.com") == [".yt-banner"]
                  && app.getZapperDomains().filter { $0.contains("youtube.com") } == ["youtube.com"],
                  "www and apex zapper domains must unify")
            await app.setZapperRulesDisabled(true, forHost: "www.youtube.com")
            check(app.isZapperDisabled(forHost: "youtube.com"), "www disable applies to apex")
            await app.deleteAllZapperRules(forHost: "youtube.com")
            await app.setZapperRulesDisabled(false, forHost: "youtube.com")
            check(!app.isZapperDisabled(forHost: "www.youtube.com"), "apex re-enable applies to www")

            // Shadow DOM (`>>>`) rules persist, sync, edit, inherit, and reflect in SiteFix.
            let shadowHost = "reddit.com"
            let shadowRule = "shreddit-app >>> shreddit-post >>> .promoted"
            let editedShadowRule = "shreddit-app >>> .banner"
            let shadowSynced = await app.applyZapperRuleDelta(forHost: shadowHost, added: [shadowRule], removed: [])
            check(shadowSynced == [shadowRule] && app.getActiveZapperRulesByHost()[shadowHost] == [shadowRule], "shadow rule delta saved")
            check(app.getInheritedZapperRules(forHost: "old.reddit.com") == [shadowRule], "shadow rule inherits to subdomains")
            check(SiteFix.hasZapperRules(for: shadowHost, in: app.appData) && !SiteFix.hasCompiledZapperRules(for: shadowHost, in: app.appData),
                  "shadow-only host has zapper rules without needing content blocker recompile")
            await app.setZapperRules(forHost: "malformed.example", rules: ["a >>>> b"])
            check(!SiteFix.hasCompiledZapperRules(for: "malformed.example", in: app.appData),
                  "malformed >>> rule does not count as compiled zapper rule")
            check(await app.replaceZapperRule(shadowRule, with: editedShadowRule, forHost: shadowHost), "replace shadow -> shadow succeeds")
            check(await app.replaceZapperRule(editedShadowRule, with: ".plain-fallback", forHost: shadowHost), "replace shadow -> plain succeeds")
            check(SiteFix.hasCompiledZapperRules(for: shadowHost, in: app.appData), "plain rule requires compiled zapper tracking")
            let newShadowRule = "shreddit-app >>> .new-shadow"
            let syncedMixed = await browser.synchronizeZapperRules(forHost: shadowHost, rules: [shadowRule, ".plain-fallback", newShadowRule])
            check(syncedMixed == [".plain-fallback", newShadowRule], "stale sync suppresses replaced shadow rule and adds new shadow rule")
        }
    }

    private static func testPlanSharingAndIncrementalRebuilds() throws {
        try withTempDirSync("zapper-plan") { container in
            let group = "group.wblock.test.zapper-plan.\(UUID().uuidString.prefix(8))"
            let targets = ContentBlockerTargetManager.shared.allTargets(forPlatform: .iOS)
            guard let zapperIndex = targets.firstIndex(where: { $0.slot == 5 }) else {
                check(false, "expected a fifth blocker for zapper rules"); return
            }
            let zapperTarget = targets[zapperIndex]
            let zapperRules = ZapperContentBlockerRuleGenerator.generatedRules(forHost: "zapped.example", selectors: [".zapped-banner"]).joined(separator: "\n")
            func ownRules(_ target: ContentBlockerTargetInfo, zapper: String? = zapperRules) -> String? { target.slot == 5 ? zapper : nil }

            func list(_ name: String, _ text: String) throws -> FilterList {
                var filter = FilterList(name: name, url: URL(string: "https://example.com/\(name).txt")!, category: .ads, isSelected: true)
                filter.sourceRuleCount = FilterList.countRules(in: text)
                try text.write(to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: filter)), atomically: true, encoding: .utf8)
                return filter
            }
            let selection = ContentBlockerMappingService.orderedForCompilation([
                try list("ads", "||ads.example^\nexample.com##.ad\n"),
                try list("privacy", "||tracker.example^\n@@||tracker.example/ok.js\n"),
            ])
            let distribution = ContentBlockerMappingService.plan(selectedFilters: selection, across: targets)
            func assigned(_ target: ContentBlockerTargetInfo) -> [FilterList] {
                ContentBlockerIncrementalCache.canonicalFilterOrder(distribution.filtersByTarget[target] ?? [])
            }

            let cosmeticSites = CosmeticFilteringPreference.effectiveSites(groupIdentifier: group)
            func planInputs(_ target: ContentBlockerTargetInfo, zapper: String? = zapperRules) throws -> ContentBlockerService.EnginePlanInputs {
                try ContentBlockerService.enginePlanInputs(
                    filters: assigned(target), orderedSelectedFilters: selection, targetInfo: target, allTargets: targets,
                    disabledSites: [], extraRulesText: ownRules(target, zapper: zapper), cosmeticSites: cosmeticSites, containerURL: container)
            }
            func compile(_ target: ContentBlockerTargetInfo, zapper: String? = zapperRules) throws -> (output: String, outcome: ContentBlockerService.ContentBlockerTargetOutcome) {
                let outcome = try ContentBlockerService.compileTargetRules(
                    filters: assigned(target), orderedSelectedFilters: selection, targetInfo: target, allTargets: targets,
                    disabledSites: [], extraRulesText: ownRules(target, zapper: zapper), groupIdentifier: group, containerURL: container)
                let safariRules = try String(contentsOf: container.appendingPathComponent(target.rulesFilename), encoding: .utf8)
                return (safariRules + (outcome.advancedRulesText ?? ""), outcome)
            }
            func scan(zapper: String? = zapperRules) throws -> ContentBlockerService.TargetRebuildScan {
                try CompilationScope.$current.withValue(CompilationScope()) {
                    try ContentBlockerService.targetRebuildScan(
                        orderedSelectedFilters: selection, allTargets: targets, disabledSites: [],
                        extraRulesText: { ownRules($0, zapper: zapper) }, groupIdentifier: group, containerURL: container)
                }
            }

            // Every target shares one memoized WBEngine.Plan and requestJSON regardless of slot-5 zapper rules.
            let inputs = try CompilationScope.$current.withValue(CompilationScope()) { try targets.map { try planInputs($0) } }
            check(Set(inputs.map(\.requestJSON)).count == 1, "zapper rules must not change plan request")
            check(inputs[0].requestJSON.contains("\"cache_key\""), "plan inputs must pre-populate cache_key")
            check(Set(inputs.map { ObjectIdentifier($0.plan) }).count == 1, "all targets must share one memoized WBEngine.Plan")
            check(inputs.allSatisfy { $0.fingerprints == inputs[0].fingerprints }, "blockers must read same lists")
            for (target, input) in zip(targets, inputs) {
                let isZapper = target.slot == 5
                check(input.extrasJSON.contains(".zapped-banner") == isZapper && (input.planExtrasJSON != nil) == isZapper
                      && !input.requestJSON.contains(".zapped-banner"), "zapper rules belong only to slot-5 extras")
            }

            // Interleaved sequential compiles keep one plan entry and distinct packFingerprint only on slot 5.
            let compileScope = CompilationScope()
            var planIDs: [ObjectIdentifier] = [], requests: [String] = [], outputs: [String] = []
            try CompilationScope.$current.withValue(compileScope) {
                for target in targets {
                    let input = try planInputs(target)
                    planIDs.append(ObjectIdentifier(input.plan))
                    requests.append(input.requestJSON)
                    outputs.append(try compile(target).output)
                }
            }
            check(compileScope.entryCount == 1 && Set(planIDs).count == 1 && Set(requests).count == 1,
                  "mid-apply disk writes must keep one shared plan")
            for (target, output) in zip(targets, outputs) {
                check(output.contains(".zapped-banner") == (target.slot == 5), "zapper output only in slot 5")
                let saved = ContentBlockerService.savedTargetBase(rulesFilename: target.rulesFilename, containerURL: container)
                check(saved != nil && (saved!.packFingerprint != saved!.fingerprint) == (target.slot == 5),
                      "pack fingerprint differs only for slot 5")
            }

            // Incremental rebuild after modifying one list shares one plan and reuses clean slots.
            let adsFilter = selection.first(where: { $0.name == "ads" })!
            try "||ads.example^\n||ads-updated.example^\nexample.com##.ad\n".write(
                to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: adsFilter)), atomically: true, encoding: .utf8)
            let dirtySet = Set(try scan().dirtyIndices)
            check(!dirtySet.isEmpty && dirtySet.count < targets.count, "expected partial incremental rebuild")
            let incScope = CompilationScope()
            var incPlanIDs: [ObjectIdentifier] = [], incOutcomes: [ContentBlockerService.ContentBlockerTargetOutcome] = []
            try CompilationScope.$current.withValue(incScope) {
                for target in targets {
                    incPlanIDs.append(ObjectIdentifier(try planInputs(target).plan))
                    incOutcomes.append(try compile(target).outcome)
                }
            }
            check(incScope.entryCount == 1 && Set(incPlanIDs).count == 1, "incremental rebuild shares one plan")
            for (i, outcome) in incOutcomes.enumerated() {
                check(outcome.reusedCachedBase == !dirtySet.contains(i), "reusedCachedBase mismatch at slot \(i)")
            }

            // Clean scan has no dirty slots; editing zapper dirties and recompiles only slot 5.
            let clean = try scan()
            check(clean.dirtyIndices.isEmpty && clean.fitsLimits, "clean scan with zapper must mark nothing dirty")
            let updatedZapper = ZapperContentBlockerRuleGenerator.generatedRules(
                forHost: "zapped.example", selectors: [".zapped-banner", ".zapped-modal"]).joined(separator: "\n")
            check(try scan(zapper: updatedZapper).dirtyIndices == [zapperIndex], "zapper edit must dirty only slot 5")
            let editOutcomes = try CompilationScope.$current.withValue(CompilationScope()) {
                try targets.map { try compile($0, zapper: updatedZapper).outcome }
            }
            for (target, outcome) in zip(targets, editOutcomes) {
                check(outcome.reusedCachedBase == (target.slot != 5), "zapper edit must reuse non-zapper slots")
            }

            // Fingerprint reuse backfills a missing pack fingerprint; clearing zapper drops it.
            let packFPURL = container.appendingPathComponent(ContentBlockerService.packFingerprintFilename(for: zapperTarget.rulesFilename))
            try FileManager.default.removeItem(at: packFPURL)
            ContentBlockerIncrementalCache.saveInputSignature(
                "force-fingerprint-reuse", targetRulesFilename: zapperTarget.rulesFilename, groupIdentifier: group, containerURL: container)
            let reused = try compile(zapperTarget, zapper: updatedZapper).outcome
            let backfilled = ContentBlockerService.savedTargetBase(rulesFilename: zapperTarget.rulesFilename, containerURL: container)
            check(reused.reusedCachedBase && backfilled != nil && backfilled!.packFingerprint != backfilled!.fingerprint,
                  "fingerprint reuse must backfill pack fingerprint")

            check(!(try compile(zapperTarget, zapper: nil).output.contains(".zapped-banner")), "cleared zapper must not compile")
            let cleared = ContentBlockerService.savedTargetBase(rulesFilename: zapperTarget.rulesFilename, containerURL: container)
            check(cleared != nil && cleared!.packFingerprint == cleared!.fingerprint
                  && !FileManager.default.fileExists(atPath: packFPURL.path), "clearing zapper drops pack fingerprint")

            // Inflated zapper saved count must not poison known_targets when zapper rules are removed and limits tighten.
            _ = try ContentBlockerService.compileTargetRules(
                filters: [adsFilter], orderedSelectedFilters: [adsFilter], targetInfo: zapperTarget, allTargets: [zapperTarget],
                disabledSites: [], extraRulesText: updatedZapper, groupIdentifier: group, containerURL: container)
            let zapperBase = ContentBlockerIncrementalCache.baseRulesFilename(for: zapperTarget.rulesFilename)
            try "\(ContentBlockerService.safariContentBlockerRuleLimit)".write(
                to: container.appendingPathComponent("\(zapperBase).count"), atomically: true, encoding: .utf8)
            let tightened = try ContentBlockerService.compileTargetRules(
                filters: [adsFilter], orderedSelectedFilters: [adsFilter], targetInfo: zapperTarget, allTargets: [zapperTarget],
                disabledSites: ["tightened-a.example", "tightened-b.example"], extraRulesText: nil, groupIdentifier: group, containerURL: container)
            check(tightened.truncatedRuleCount == 0, "zapper-inflated count must not fail or truncate a fitting plan")

            // Replacing a list mid-CompilationScope keeps one shared plan across blockers.
            let replacedScope = CompilationScope()
            try CompilationScope.$current.withValue(replacedScope) {
                let early = try planInputs(targets[0])
                try "||ads.example^\n||ads-replaced.example^\nexample.com##.ad\n".write(
                    to: container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: adsFilter)),
                    atomically: true, encoding: .utf8)
                let late = try planInputs(targets[1])
                check(ObjectIdentifier(early.plan) == ObjectIdentifier(late.plan)
                      && early.requestJSON == late.requestJSON && early.fingerprints == late.fingerprints,
                      "list replaced mid-apply must stay on one shared plan")
            }
            check(replacedScope.entryCount == 1, "replaced list must keep one CompilationScope entry")

            // Scoped extraRulesBySlot packs slot 5 directly, supports scan/incremental edits, and measureBlockers matches compiled output.
            for t in targets {
                ContentBlockerIncrementalCache.saveInputSignature("force-rebuild", targetRulesFilename: t.rulesFilename, groupIdentifier: group, containerURL: container)
                try? FileManager.default.removeItem(at: container.appendingPathComponent(ContentBlockerService.packFingerprintFilename(for: t.rulesFilename)))
                try? FileManager.default.removeItem(at: container.appendingPathComponent(ContentBlockerService.planFingerprintFilename(for: t.rulesFilename)))
            }
            let scoped = CompilationScope(interactive: true, extraRulesBySlot: [5: zapperRules])
            let scopedIDs = try CompilationScope.$current.withValue(scoped) {
                try targets.map { t -> ObjectIdentifier in
                    let input = try planInputs(t)
                    check(try (t.slot != 5 || input.planExtrasJSON == nil) && !compile(t).outcome.reusedCachedBase, "scoped compile packs slot 5 fresh")
                    return ObjectIdentifier(input.plan)
                }
            }
            let scopedSaved = ContentBlockerService.savedTargetBase(rulesFilename: zapperTarget.rulesFilename, containerURL: container)
            check(scoped.entryCount == 1 && Set(scopedIDs).count == 1 && scopedSaved?.packFingerprint == scopedSaved?.fingerprint
                  && scopedSaved?.includesOwnRules == false && !FileManager.default.fileExists(atPath: packFPURL.path), "scoped compile shares one plan")
            check(try CompilationScope.$current.withValue(CompilationScope(extraRulesBySlot: [5: zapperRules])) { try scan() }.dirtyIndices.isEmpty
                  && (try CompilationScope.$current.withValue(CompilationScope(extraRulesBySlot: [5: updatedZapper])) { try scan(zapper: updatedZapper) }.dirtyIndices == [zapperIndex]),
                  "scoped scan tracks slot 5 edits")
            let scopedEdits = try CompilationScope.$current.withValue(CompilationScope(interactive: true, extraRulesBySlot: [5: updatedZapper])) {
                try targets.map { try compile($0, zapper: updatedZapper).outcome }
            }
            check(zip(targets, scopedEdits).allSatisfy { $1.reusedCachedBase == ($0.slot != 5) }, "scoped zapper edit reuses non-zapper slots")
            for sites in [[], ["allowed.example", "wildcard.*"]] {
                let measured = try CompilationScope.$current.withValue(CompilationScope()) {
                    try ContentBlockerService.measureBlockers(selectedFilters: selection, targets: targets, disabledSites: sites,
                        extraRulesText: { ownRules($0) }, groupIdentifier: group, containerURL: container, isCancelled: { false })
                }
                let inert = ContentBlockerService.finalizeContentBlockerJSON(
                    baseJSON: Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8), disabledSites: sites,
                    knownBaseCount: ContentBlockerService.inertContentBlockerRuleCount, ruleLimit: .max)
                var nonEmpty = 0
                try CompilationScope.$current.withValue(CompilationScope(extraRulesBySlot: [5: zapperRules])) {
                    for (i, t) in targets.enumerated() {
                        let out = try ContentBlockerService.compileTargetRules(filters: assigned(t), orderedSelectedFilters: selection, targetInfo: t, allTargets: targets,
                            disabledSites: sites, extraRulesText: ownRules(t), groupIdentifier: group, containerURL: container)
                        let bytes = try Data(contentsOf: container.appendingPathComponent(t.rulesFilename)).count
                        if out.safariRulesCount > 0 { nonEmpty += 1 }
                        check(measured[i] == (out.safariRulesCount > 0 ? (bytes, out.safariRulesCount) : (inert.json.count, inert.ruleCount)), "measured mismatch slot \(t.slot)")
                    }
                }
                check(nonEmpty >= 2, "expected multiple non-empty slots")
            }

            // ContentBlockerService compiles cleanly when zapper rules include shadow-only or mixed >>> rules.
            let shadowOnlyText = ZapperContentBlockerRuleGenerator.generatedRulesText(
                from: ["shadow-only.example": ["ytd-app >>> ytd-promo"]]
            )
            check(shadowOnlyText == nil, "shadow-only zapper host yields nil compiled rules text")
            let mixedText = ZapperContentBlockerRuleGenerator.generatedRulesText(
                from: ["mixed.example": [".plain-hide", "shreddit-app >>> .shadow-hide"]]
            )
            check(mixedText == "mixed.example##.plain-hide", "mixed zapper host compiles only plain rules")
            let compiledMixed = try CompilationScope.$current.withValue(CompilationScope()) {
                try compile(zapperTarget, zapper: mixedText)
            }
            check(compiledMixed.output.contains(".plain-hide") && !compiledMixed.output.contains(">>>"),
                  "compiled slot-5 output keeps plain rules and excludes >>>")
        }
    }
}
