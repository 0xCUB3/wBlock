import Foundation
@testable import wBlockCoreService

@main
@MainActor
struct SiteAndFeaturePreferencesTests {
    static func main() async throws {
        testDarkReaderAppearancePreference()
        testTubeCleanerDeArrowPreference()
        try await testSponsorBlockSettingsTransfer()
        testCosmeticFilteringPreference()
        testDisabledSitesNormalization()
        try await testSiteComponentDisablePolicy()
        try await testPopupStateBatch()
        try await testAdGuardExtraHostManifest()
        try await testSiteFix()
        testSiteReport()
        print("PASS: site and feature preferences suite")
    }

    private static func check(_ condition: Bool, _ message: String) { guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) } }
    private static func withDefaultsSuite(_ name: String, _ body: (String, UserDefaults) -> Void) {
        let suite = "test.wblock.\(name).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { check(false, "missing test defaults"); return }
        defer { defaults.removePersistentDomain(forName: suite) }; body(suite, defaults)
    }
    private static func withTempDir(_ name: String, _ body: @MainActor (URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }; try await body(dir)
    }

    private static func testDarkReaderAppearancePreference() {
        withDefaultsSuite("dark-reader") { suite, _ in
            typealias P = DarkReaderAppearancePreference
            check(P.storageSuiteName == "group.skula.wBlock" && P.matches(scriptURL: URL(string: P.scriptURL))
                  && !P.matches(scriptURL: URL(string: "https://bundled.wblock.invalid/dark-reader.user.js")) && P.followsSystemAppearance(groupIdentifier: suite), "DarkReader defaults & URL")
            P.setFollowsSystemAppearance(false, groupIdentifier: suite)
            let forced = P.configuredExecutableContent("window.__darkReaderProbe = true;", followsSystemAppearance: P.followsSystemAppearance(groupIdentifier: suite))
            check(!P.followsSystemAppearance(groupIdentifier: suite) && forced.hasPrefix("const __wblockDarkReaderFollowsSystemAppearance = false;\n")
                  && forced.hasSuffix("window.__darkReaderProbe = true;") && !forced.contains("__wblockDarkReaderPreviousGlobal"), "forced-dark runtime header")
            P.setFollowsSystemAppearance(true, groupIdentifier: suite)
            check(P.followsSystemAppearance(groupIdentifier: suite) && !P.pureBlack(groupIdentifier: suite), "follow-system restored & pure black opt-in")
            for follows in [false, true] {
                for pureBlack in [false, true] {
                    P.setPureBlack(pureBlack, groupIdentifier: suite)
                    let cfg = P.configuredExecutableContent("window.__darkReaderProbe = true;", followsSystemAppearance: follows, pureBlack: pureBlack)
                    check(P.pureBlack(groupIdentifier: suite) == pureBlack && cfg.hasPrefix("const __wblockDarkReaderFollowsSystemAppearance = \(follows);\n")
                          && cfg.contains("const __wblockDarkReaderPureBlack = \(pureBlack);\n") && cfg.hasSuffix("window.__darkReaderProbe = true;"), "pure-black runtime config")
                }
            }
        }
    }

    private static func testTubeCleanerDeArrowPreference() {
        withDefaultsSuite("tube-cleaner") { suite, defaults in
            typealias P = TubeCleanerDeArrowPreference
            check(P.matches(scriptURL: URL(string: P.scriptURL)) && !P.matches(scriptURL: URL(string: DarkReaderAppearancePreference.scriptURL))
                  && P.storageSuiteName == GroupIdentifier.shared.value && PlayerCleanerPreference.storageSuiteName == GroupIdentifier.shared.value
                  && DarkReaderAppearancePreference.storageSuiteName == GroupIdentifier.shared.value, "cleaner/Dark Reader URL & suites")
            let def = P.settings(groupIdentifier: suite)
            check(!def.enabled && def.replaceTitles && def.replaceThumbnails && def.showOriginalOnHover && !def.randomThumbnails, "DeArrow defaults")
            var settings = def; settings.enabled = true; settings.randomThumbnails = true
            P.setSettings(settings, groupIdentifier: suite)
            check(P.settings(groupIdentifier: suite) == settings, "DeArrow round-trip")
            let configured = P.configuredExecutableContent("window.__probe = true;", settings: settings)
            check(configured.hasPrefix("const __wblockTubeCleanerDeArrow = {\"enabled\":true,\"randomThumbnails\":true,\"replaceThumbnails\":true,\"replaceTitles\":true,\"showOriginalOnHover\":true};\n")
                  && configured.hasSuffix("window.__probe = true;")
                  && configured.contains("\nconst __wblockTubeCleanerFeatures = {\"backgroundPlayback\":true,\"captions\":true,\"chapters\":true,\"disableAmbientMode\":false,\"disableAutoplay\":false,\"disableStableVolume\":false,\"hideShorts\":false,\"pictureInPicture\":true,\"resumePosition\":true,\"sponsorBlock\":true,\"toolbar\":true};\n"),
                  "prepended DeArrow + default features constants")

            var features = P.Features(); features.sponsorBlock = false; features.backgroundPlayback = false
            P.setFeatures(features, groupIdentifier: suite)
            let withFeatures = P.configuredExecutableContent("x", settings: settings, features: features)
            check(P.features(groupIdentifier: suite) == features && features.disabledCount == 2 && !features.allEnabled
                  && withFeatures.contains("\"backgroundPlayback\":false") && withFeatures.contains("\"sponsorBlock\":false"), "features round-trip & disabledCount")

            defaults.set(Data(#"{"chapters":false,"captions":true,"pictureInPicture":true,"backgroundPlayback":true,"sponsorBlock":true,"resumePosition":true,"toolbar":true}"#.utf8), forKey: P.featuresStorageKey)
            let legacy = P.features(groupIdentifier: suite)
            check(!legacy.chapters && !legacy.hideShorts, "legacy features decode without resetting")

            var optIn = P.Features(); optIn.hideShorts = true; optIn.disableAutoplay = true; optIn.disableStableVolume = true; optIn.disableAmbientMode = true
            let optInOut = P.configuredExecutableContent("x", settings: settings, features: optIn)
            check(optIn.allEnabled && optIn.disabledCount == 0 && optInOut.contains("\"hideShorts\":true") && optInOut.contains("\"disableAutoplay\":true")
                  && optInOut.contains("\"disableStableVolume\":true") && optInOut.contains("\"disableAmbientMode\":true"), "opt-in switches")

            let encodedDefault = String(decoding: try! JSONEncoder().encode(P.SyncFeatures(from: .init(), omitDefaultNewKeys: true)), as: UTF8.self)
            check(!encodedDefault.contains("disableAutoplay") && !encodedDefault.contains("disableAmbientMode"), "default-false 4.0 keys omitted")
            let legacySync = try! JSONDecoder().decode(P.SyncFeatures.self, from: Data(#"{"chapters":false,"captions":true,"pictureInPicture":true,"backgroundPlayback":true,"sponsorBlock":true,"resumePosition":true,"toolbar":true,"hideShorts":false}"#.utf8))
            let from323 = legacySync.merged(local: optIn, baseline: nil, isLegacyRemote: true)
            let from40 = P.SyncFeatures(from: .init(), omitDefaultNewKeys: true).merged(local: optIn, baseline: .init(from: optIn, omitDefaultNewKeys: true), isLegacyRemote: false)
            check(!from323.chapters && from323.disableAutoplay && from323.disableStableVolume && from323.disableAmbientMode
                  && !from40.disableAutoplay && !from40.disableStableVolume && !from40.disableAmbientMode, "3.2.3 & 4.0 SyncFeatures merge")
        }
    }

    private static func testSponsorBlockSettingsTransfer() async throws {
        typealias Transfer = SponsorBlockSettingsTransfer
        let source = Data(#"{"userID":"PRIVATE-DO-NOT-COPY","payments":{"licenseKey":"LICENSE-SECRET"},"categorySelections":[{"name":"sponsor","option":2},{"name":"intro","option":1},{"name":"outro","option":0},{"name":"poi_highlight","option":1}],"disableSkipping":false,"dontShowNotice":true,"minDuration":3.5,"whitelistedChannels":["UC-example"]}"#.utf8)
        let settings = try Transfer.parse(source), exported = try Transfer.exportData(settings), text = String(decoding: exported, as: UTF8.self)
        let reparsed = try Transfer.parse(exported)
        check(settings.enabled && !settings.showNotice && settings.minimumDuration == 3.5 && settings.modes["sponsor"] == "auto" && settings.modes["intro"] == "ask"
              && settings.modes["outro"] == "off" && settings.modes["filler"] == "off" && settings.modes["poi_highlight"] == nil && settings.excludedChannels == ["UC-example"]
              && !text.contains("PRIVATE") && !text.contains("LICENSE") && !text.contains("userID") && reparsed == settings, "SponsorBlock parse/export")
        let modern = try Transfer.parse(Data(#"{"categorySelections":[]}"#.utf8), current: settings)
        check(modern.modes.values.allSatisfy { $0 == "off" } && modern.excludedChannels == settings.excludedChannels, "omitted categories")
        for invalid in [#"{"userID":"SECRET"}"#, #"{"debug":{},"config":{"categorySelections":[]}}"#, #"{"categorySelections":[],"minDuration":-1}"#,
                        #"{"categorySelections":[],"minDuration":true}"#, #"{"categorySelections":[],"disableSkipping":1}"#, #"{"categorySelections":[],"whitelistedChannels":[42]}"#,
                        #"{"categorySelections":[{"name":"sponsor","option":9}]}"#, #"{"categorySelections":[{"name":"sponsor","option":2},{"name":"sponsor","option":1}]}"#,
                        #"{"format":"wblock-sponsorblock-settings","version":2,"settings":{}}"#, "[]", "null", "not JSON"] {
            check((try? Transfer.parse(Data(invalid.utf8))) == nil, "invalid SponsorBlock input accepted: \(invalid)")
        }
        check((try? Transfer.parse(Data(repeating: 32, count: Transfer.maximumBytes + 1))) == nil, "oversized SponsorBlock input accepted")
        try await withTempDir("sponsorblock") { directory in
            let storage = UserScriptStorageManager(directoryURL: directory), id = UUID()
            check(try await Transfer.settings(scriptID: id, storage: storage) == nil, "starts empty")
            try await Transfer.persist(settings, scriptID: id, storage: storage)
            let raw = (await storage.snapshot(for: id.uuidString))[Transfer.storageKey]!
            let decodedGM = try JSONDecoder().decode(Transfer.Settings.self, from: Data(raw.utf8))
            check(!raw.contains("PRIVATE") && !raw.contains("LICENSE") && decodedGM == settings, "GM snapshot round-trip")
            let second = UserScriptStorageManager(directoryURL: directory)
            check(try await Transfer.settings(scriptID: id, storage: second) == settings, "second process reads persisted settings")
            var edited = settings; edited.modes["intro"] = "auto"
            check((await second.setSerializedValue(String(decoding: try JSONEncoder().encode(edited), as: UTF8.self), forKey: Transfer.storageKey, scriptID: id.uuidString)).ok, "page edit saved")
            let refreshed = try await Transfer.settings(scriptID: id, storage: storage)!
            check(try Transfer.parse(Transfer.exportData(refreshed)) == edited, "refreshed export matches page edit")
            var invalid = edited; invalid.minimumDuration = -.infinity; var threw = false
            do { try await Transfer.persist(invalid, scriptID: id, storage: storage) } catch { threw = true }
            let afterInvalid = try await Transfer.settings(scriptID: id, storage: storage)
            check(threw && afterInvalid == edited, "failed write preserves settings")
        }
    }

    // MARK: - Cosmetic filtering preference

    private static func testCosmeticFilteringPreference() {
        check(CosmeticFilteringPreference.Sites(includesGeneric: false) != .all, "generic off changes cache identity")
        check((try? JSONDecoder().decode(CosmeticFilteringPreference.Sites.self, from: Data(#"{"excludedSites":[]}"#.utf8))) == .all,
              "older saved scopes decode with generic rules on")

        withDefaultsSuite("cosmetic") { group, _ in
            CosmeticFilteringPreference.setSites(.init(selectedSites: ["a.com"], excludedSites: ["b.com"]), groupIdentifier: group)
            CosmeticFilteringPreference.setEnabled(true, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"]), "selected mode active")

            var saved = CosmeticFilteringPreference.sites(groupIdentifier: group)
            saved.onlySelectedSites = false
            CosmeticFilteringPreference.setSites(saved, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(excludedSites: ["b.com"])
                  && CosmeticFilteringPreference.sites(groupIdentifier: group).selectedSites == ["a.com"]
                  && !CosmeticFilteringPreference.sites(groupIdentifier: group).onlySelectedSites, "all-sites mode preserves selected list")

            saved.onlySelectedSites = true
            CosmeticFilteringPreference.setSites(saved, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"])
                  && CosmeticFilteringPreference.sites(groupIdentifier: group).excludedSites == ["b.com"], "returning to selected mode preserves excluded")

            CosmeticFilteringPreference.setEnabled(false, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"])
                  && CosmeticFilteringPreference.isEnabled(onHost: "a.com", groupIdentifier: group)
                  && !CosmeticFilteringPreference.isEnabled(onHost: "other.com", groupIdentifier: group)
                  && CosmeticFilteringPreference.overrideState(onHost: "a.com", groupIdentifier: group) == .included
                  && CosmeticFilteringPreference.overrideState(onHost: "b.com", groupIdentifier: group) == .dormant, "global off honors per-site includes")

            CosmeticFilteringPreference.setEnabled(true, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"]), "re-enable restores selected")

            var empty = CosmeticFilteringPreference.Sites(selectedSites: [], excludedSites: ["b.com"], includesGeneric: false)
            empty.onlySelectedSites = true
            CosmeticFilteringPreference.setSites(empty, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: [], includesGeneric: false), "empty selected mode")
            empty.onlySelectedSites = false
            CosmeticFilteringPreference.setSites(empty, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(excludedSites: ["b.com"], includesGeneric: false), "mode change keeps generic flag")

            CosmeticFilteringPreference.setEnabled(false, groupIdentifier: group)
            CosmeticFilteringPreference.setSites(.all, groupIdentifier: group)
            check(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: []), "off with no selected sites applies nowhere")
        }

        let cleared = CosmeticFilteringPreference.clearingOverride(sites: .init(selectedSites: ["a.com"], excludedSites: ["b.com"]), onHost: "a.com")
        check((cleared.selectedSites ?? []).isEmpty && cleared.excludedSites == ["b.com"], "clearingOverride removes target only")

        let includedFromAll = CosmeticFilteringPreference.updating(sites: .all, enabled: true, onHost: "youtube.com", globalEnabled: false)
        check(!includedFromAll.onlySelectedSites
              && CosmeticFilteringPreference.isEnabled(onHost: "youtube.com", isEnabled: false, sites: includedFromAll)
              && !CosmeticFilteringPreference.isEnabled(onHost: "other.com", isEnabled: false, sites: includedFromAll)
              && CosmeticFilteringPreference.isEnabled(onHost: "other.com", isEnabled: true, sites: includedFromAll),
              "include from Sites.all while globally off keeps all-sites mode")

        let matchCases: [(String, [String], Bool)] = [
            ("sub.example.com", ["example.com"], true), ("notexample.com", ["example.com"], false), ("amazon.com", ["amazon.*"], true),
            ("www.amazon.co.uk", ["amazon.*"], true), ("a.b.amazon.de", ["amazon.*"], true), ("www.foo.amazon.co.uk", ["foo.amazon.*"], true),
            ("notamazon.com", ["amazon.*"], false), ("amazon", ["amazon.*"], false), ("sub.amazon", ["amazon.*"], false),
            ("https://WWW.Amazon.CO.JP/dp/1", [" AMAZON.* "], true), ("192.168.1.10", ["192.168.1.10"], true),
            ("example.com", ["bad host", ".*"], false), ("example.com", ["www.example.com"], true),
            ("sub.example.com", ["www.example.com"], true), ("www.example.com", ["www.*"], false),
        ]
        for (host, entries, expected) in matchCases { check(CosmeticFilteringPreference.matchesHost(host, entries: entries) == expected, "matchesHost(\(host), \(entries))") }
        check(HostMatcher.matches(host: "sub.example.com", domain: "example.com") && HostMatcher.matches(host: "  WWW.Example.COM ", domain: " example.com ") && !HostMatcher.matches(host: "notexample.com", domain: "example.com"), "HostMatcher.matches")

        var allMode = CosmeticFilteringPreference.Sites(selectedSites: ["keep.com"], excludedSites: ["example.com"], includesGeneric: false); allMode.onlySelectedSites = false
        let reEnabled = CosmeticFilteringPreference.updating(sites: allMode, enabled: true, onHost: "sub.example.com")
        check(reEnabled.excludedSites.isEmpty && reEnabled.selectedSites == ["keep.com"] && !reEnabled.includesGeneric && !reEnabled.onlySelectedSites, "enabling subdomain clears parent exclusion")
        let disabledAgain = CosmeticFilteringPreference.updating(sites: reEnabled, enabled: false, onHost: "sub.example.com")
        check(disabledAgain.excludedSites == ["sub.example.com"] && CosmeticFilteringPreference.fastPathDisabledSites(isEnabled: true, sites: disabledAgain, compiledSites: .all) == ["sub.example.com"]
              && CosmeticFilteringPreference.fastPathDisabledSites(isEnabled: true, sites: disabledAgain, compiledSites: disabledAgain).isEmpty
              && !CosmeticFilteringPreference.requiresFullApply(enablingHost: "sub.example.com", compiledSites: .all)
              && CosmeticFilteringPreference.requiresFullApply(enablingHost: "sub.example.com", compiledSites: disabledAgain), "fast-path & requiresFullApply")

        let mixedBase = Data(#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".ad"}},{"trigger":{"url-filter":"ads\\.js"},"action":{"type":"block"}}]"#.utf8)
        let mixedFinal = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: mixedBase, disabledSites: ["full-off.com"], cosmeticDisabledSites: ["cosmetic-off.com", "full-off.com"])
        let parsedMixed = (try? JSONSerialization.jsonObject(with: mixedFinal.json) as? [[String: Any]]) ?? [], cosmeticTrigger = parsedMixed[1]["trigger"] as? [String: Any]
        check(mixedFinal.ruleCount == 4 && mixedFinal.truncatedRuleCount == 0
              && parsedMixed.compactMap { ($0["action"] as? [String: Any])?["type"] as? String } == ["css-display-none", "ignore-previous-rules", "block", "ignore-previous-rules"]
              && (cosmeticTrigger?["resource-type"] as? [String]) == ["document"]
              && (cosmeticTrigger?["if-top-url"] as? [String]) == [#"^[a-z]+://([a-z0-9._-]+\.)?cosmetic-off\.com[/:?#]"#], "mixed cosmetic ignore placement")

        let entityFinal = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: mixedBase, disabledSites: [], cosmeticDisabledSites: ["amazon.*"])
        let entityPattern = ((((try? JSONSerialization.jsonObject(with: entityFinal.json) as? [[String: Any]]) ?? [])[1]["trigger"] as? [String: Any])?["if-top-url"] as? [String])?.first ?? ""
        check("https://www.amazon.com/dp/1".range(of: entityPattern, options: .regularExpression) != nil && "https://amazon.co.uk/".range(of: entityPattern, options: .regularExpression) != nil
              && "https://amazon.evil.com/".range(of: entityPattern, options: .regularExpression) == nil && "https://notamazon.com/".range(of: entityPattern, options: .regularExpression) == nil, "name.* cosmetic ignore stops at domain ending")

        let tieredBase = Data(#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".g"}},{"trigger":{"url-filter":".*","if-domain":["*ghide.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*site.com"]},"action":{"type":"css-display-none","selector":".s"}},{"trigger":{"url-filter":".*","if-domain":["*ehide.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"ads\\.js"},"action":{"type":"block"}}]"#.utf8)
        let parsedTiered = (try? JSONSerialization.jsonObject(with: ContentBlockerService.finalizeContentBlockerJSON(baseJSON: tieredBase, disabledSites: [], cosmeticDisabledSites: ["site.com"]).json) as? [[String: Any]]) ?? []
        check(parsedTiered.compactMap { ($0["action"] as? [String: Any])?["type"] as? String } == ["css-display-none", "ignore-previous-rules", "css-display-none", "ignore-previous-rules", "ignore-previous-rules", "block"]
              && ((parsedTiered[3]["trigger"] as? [String: Any])?["if-top-url"] as? [String]) == [#"^[a-z]+://([a-z0-9._-]+\.)?site\.com[/:?#]"#], "tiered cosmetic ignore lands after SpecificHide")

        let netOnly = Data(#"[{"trigger":{"url-filter":"ads\\.js"},"action":{"type":"block"}}]"#.utf8)
        let netFinal = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: netOnly, disabledSites: [], cosmeticDisabledSites: ["cosmetic-off.com"])
        check(netFinal.ruleCount == 1 && netFinal.json == netOnly, "network-only blocker untouched by cosmetic ignore")
    }

    // MARK: - Disabled sites normalization

    private static func testDisabledSitesNormalization() {
        check(DisabledSitesNormalizer.normalizedDomains(from: [
            " Example.com ", "www.Example.com", "sub.example.com", "EXAMPLE.com", "", "invalid domain", "example.com"
        ]) == ["example.com", "sub.example.com"], "batch normalization")

        let cases: [(String, String?)] = [
            (" WWW.Clubic.COM ", "clubic.com"), ("not a host/path", nil),
            ("https://link-center.net", "link-center.net"), ("HTTPS://Link-Center.NET/", "link-center.net"),
            ("http://example.com/path?q=1#frag", "example.com"), ("example.com:8080/path", "example.com"),
            ("user:pass@example.com", "example.com"), ("www.youtube.com", "youtube.com"),
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", "youtube.com"), ("m.youtube.com", "m.youtube.com"),
            ("www.bbc.co.uk", "bbc.co.uk"), ("www.com", "www.com"), ("www.co.uk", "www.co.uk"), ("https://", nil),
            ("https://127.0.0.1/", "127.0.0.1"), ("http://192.168.20.2", "192.168.20.2"),
            ("192.168.1.10:8080/admin", "192.168.1.10"), ("localhost", "localhost"), ("NAS.local", "nas.local"),
            ("256.1.1.1", nil), ("1.2.3", nil), ("01.2.3.4", nil), ("-bad.example", nil),
            ("*.Bandcamp.com", "bandcamp.com"), ("https://*.bandcamp.com/", "bandcamp.com"),
            ("*bandcamp.com", nil), ("*", nil), ("*.*.bandcamp.com", nil), ("bandcamp.*", nil), ("artist.*.bandcamp.com", nil),
        ]
        for (input, expected) in cases {
            check(DisabledSitesNormalizer.normalizedDomain(input) == expected, "normalizedDomain(\(input)) != \(expected ?? "nil")")
        }
        // Fully qualified hosts with a trailing DNS root dot must still match disabled sites.
        check(HostMatcher.isHostDisabled(host: "bank.example.", disabledSites: ["bank.example"])
              && HostMatcher.isHostDisabled(host: "www.bank.example.", disabledSites: ["bank.example"])
              && HostMatcher.matches(host: "bank.example.", domain: "bank.example")
              && !HostMatcher.isHostDisabled(host: "notbank.example.", disabledSites: ["bank.example"]),
              "trailing root dot matches disabled site")
    }

    // MARK: - Site component disable policy

    private static func testSiteComponentDisablePolicy() async throws {
        let master = ["example.com"], filterOnly = ["filter-only.test"]
        let effective = DisabledSitesNormalizer.effectiveFilterDisabledDomains(master: master, filterOnly: filterOnly)
        check(HostMatcher.isHostDisabled(host: "www.example.com", disabledSites: master)
              && HostMatcher.isHostDisabled(host: "example.com", disabledSites: effective)
              && effective.contains("filter-only.test")
              && !HostMatcher.isHostDisabled(host: "filter-only.test", disabledSites: master)
              && HostMatcher.isHostDisabled(host: "sub.filter-only.test", disabledSites: effective)
              && HostMatcher.isHostDisabled(host: "  WWW.Example.COM \n", disabledSites: ["", " example.com "])
              && !HostMatcher.isHostDisabled(host: "notexample.com", disabledSites: master)
              && !HostMatcher.isHostDisabled(host: "   ", disabledSites: master)
              && HostMatcher.isHostDisabled(host: "sub.bücher.example", disabledSites: ["BÜCHER.example"])
              && !HostMatcher.isHostDisabled(host: "notbücher.example", disabledSites: ["bücher.example"])
              && HostMatcher.isHostDisabled(host: "sub.cafe\u{0301}.example", disabledSites: ["caf\u{00E9}.example"]),
              "HostMatcher.isHostDisabled semantics")

        let ov = { (h: String) in HostMatcher.override(host: h, allowedSites: ["bandcamp.com", "x.blocked.test"], blockedSites: ["loud.bandcamp.com", "blocked.test"]) }
        check(ov("artist.bandcamp.com") == true && ov("loud.bandcamp.com") == false && ov("x.blocked.test") == true
              && ov("notbandcamp.com") == nil && ov("https://artist.bandcamp.com/") == true
              && HostMatcher.override(host: "a.b.test", allowedSites: ["b.test"], blockedSites: ["b.test"]) == false
              && HostMatcher.override(host: "a.b.test", allowedSites: [" B.TEST "], blockedSites: ["b.test"]) == false,
              "HostMatcher.override specificity and tie-breaking")

        try await withTempDir("site-policy") { directory in
            let manager = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: directory)
            _ = await manager.setNoAutoplayEnabled(true)
            _ = await manager.setAutoplayAllowed(true, onHost: "*.bandcamp.com")
            check(manager.isNoAutoplayEnabled && manager.isAutoplayAllowed(onHost: "artist.bandcamp.com") && !manager.isAutoplayAllowed(onHost: "other.test"),
                  "wildcard autoplay allow")
            _ = await manager.setAutoplayAllowed(false, onHost: "artist.bandcamp.com")
            check(manager.noAutoplayBlockedSites == ["artist.bandcamp.com"] && !manager.isAutoplayAllowed(onHost: "artist.bandcamp.com")
                  && manager.isAutoplayAllowed(onHost: "another.bandcamp.com"), "child overrides parent allow")
            _ = await manager.setAutoplayAllowed(true, onHost: "artist.bandcamp.com")
            check(manager.noAutoplayBlockedSites.isEmpty && manager.noAutoplayAllowedSites == ["bandcamp.com"], "returning to inherited drops child override")

            let reloaded = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: directory)
            _ = await reloaded.refreshFromDiskIfModified(forceRead: true)
            check(reloaded.isNoAutoplayEnabled && reloaded.isAutoplayAllowed(onHost: "artist.bandcamp.com"), "autoplay policy survives reload")

            // Whole-site disable + independence from autoplay (#1175).
            _ = await manager.setNoAutoplayEnabled(false)
            let host = "whole.test"
            await manager.setFilterDisabledDomains([host])
            check(!manager.areAllSiteComponentsDisabled(onHost: host), "filter-only is mixed")
            check(await manager.setAllSiteComponentsDisabled(true, onHost: "https://WHOLE.test/path")
                  && manager.areAllSiteComponentsDisabled(onHost: host) && manager.filterDisabledSites.contains(host)
                  && manager.areUserScriptsDisabled(onHost: host) && manager.isZapperDisabled(forHost: host)
                  && manager.isAutoplayAllowed(onHost: host), "whole-site off")
            _ = await manager.setAutoplayAllowed(false, onHost: host)
            check(manager.areAllSiteComponentsDisabled(onHost: host), "autoplay block preserves wBlock off")
            _ = await manager.setAutoplayAllowed(true, onHost: host)
            check(manager.areAllSiteComponentsDisabled(onHost: host), "autoplay allow preserves wBlock off")
            _ = await manager.synchronizeZapperRules(forHost: host, rules: [])
            check(manager.areAllSiteComponentsDisabled(onHost: host), "empty zapper sync keeps zapper off")
            await manager.setZapperRules(forHost: host, rules: [".ad"])
            check(manager.isZapperDisabled(forHost: host), "adding selector preserves disabled")
            await manager.deleteAllZapperRules(forHost: host)
            _ = await manager.synchronizeZapperRules(forHost: host, rules: [])
            check(manager.isZapperDisabled(forHost: host), "clearing selectors preserves disabled")
            _ = await reloaded.refreshFromDiskIfModified(forceRead: true)
            check(reloaded.areAllSiteComponentsDisabled(onHost: host), "all-off survives reload")

            check(await manager.setAllSiteComponentsDisabled(false, onHost: host)
                  && !manager.filterDisabledSites.contains(host) && !manager.areUserScriptsDisabled(onHost: host)
                  && !manager.isZapperDisabled(forHost: host) && manager.isAutoplayAllowed(onHost: host) && !manager.isNoAutoplayEnabled,
                  "whole-site on restores all components")
            _ = await manager.setNoAutoplayEnabled(true)
            _ = await manager.setAllSiteComponentsDisabled(true, onHost: host)
            check(!manager.isAutoplayAllowed(onHost: host), "wBlock off preserves global autoplay block")
            _ = await manager.setAutoplayAllowed(true, onHost: host)
            check(manager.areAllSiteComponentsDisabled(onHost: host), "enabling autoplay keeps wBlock off")
            _ = await manager.setAllSiteComponentsDisabled(false, onHost: host)
            check(manager.isAutoplayAllowed(onHost: host), "wBlock on preserves per-site autoplay allow")
            _ = await manager.setAutoplayAllowed(false, onHost: host)
            check(!manager.areAllSiteComponentsDisabled(onHost: host), "blocking autoplay keeps wBlock on")
            _ = await manager.setNoAutoplayEnabled(false)

            // Inherited exclusions & userscript parent clearing (#1220).
            _ = await manager.setAllSiteComponentsDisabled(true, onHost: "parent.test")
            _ = await manager.setAllSiteComponentsDisabled(false, onHost: "child.parent.test")
            check(!HostMatcher.isHostDisabled(host: "child.parent.test", disabledSites: manager.filterDisabledSites)
                  && !manager.areUserScriptsDisabled(onHost: "child.parent.test"), "child enable clears inherited exclusions")
            _ = await manager.setUserScriptsDisabled(true, onHost: "www.google.com")
            check(manager.areUserScriptsDisabled(onHost: "classroom.google.com"), "parent userscript disable covers subdomains")
            _ = await manager.setUserScriptsDisabled(false, onHost: "classroom.google.com")
            check(manager.areUserScriptsDisabled(onHost: "classroom.google.com"), "exact removal preserves parent")
            _ = await manager.setUserScriptsDisabled(false, onHost: "classroom.google.com", includingParents: true)
            check(!manager.areUserScriptsDisabled(onHost: "classroom.google.com"), "includingParents clears covering parent")

            // Master whitelist locking & exact unlock.
            await manager.setZapperRules(forHost: host, rules: [".ad"])
            await manager.setZapperRulesDisabled(true, forHost: host)
            await manager.setWhitelistedDomains(["locked.test", "*.legacy.test", host])
            check(!(await manager.setAllSiteComponentsDisabled(false, onHost: host)) && manager.areAllSiteComponentsDisabled(onHost: host), "master whitelist locked")
            check(!(await manager.setAllSiteComponentsDisabled(false, onHost: "child.locked.test", removingExactWhitelistEntry: true)), "cannot unlock inherited whitelist")
            check(manager.disabledSites == [host, "legacy.test", "locked.test"].sorted(), "normalized whitelist")
            check(!(await manager.setAllSiteComponentsDisabled(false, onHost: "child.legacy.test")), "wildcard whitelist locks subdomains")
            check(await manager.setAllSiteComponentsDisabled(false, onHost: host, removingExactWhitelistEntry: true)
                  && !manager.areAllSiteComponentsDisabled(onHost: host)
                  && manager.disabledSites == ["legacy.test", "locked.test"]
                  && manager.getActiveZapperRulesByHost()[host] == [".ad"], "exact whitelist unlock restores zapper")
            check(!(await manager.setAllSiteComponentsDisabled(true, onHost: ""))
                  && manager.isAutoplayAllowed(onHost: "another.bandcamp.com"), "invalid host rejected, unrelated preserved")

            // Unwritable storage leaves in-memory state intact.
            let failingDir = directory.appendingPathComponent("blocked-store")
            let failing = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: failingDir)
            _ = await failing.setNoAutoplayEnabled(true)
            try FileManager.default.removeItem(at: failingDir)
            try Data().write(to: failingDir)
            check(!(await failing.setAllSiteComponentsDisabled(true, onHost: "failure.test"))
                  && failing.filterDisabledSites.isEmpty && !failing.areUserScriptsDisabled(onHost: "failure.test")
                  && !failing.isZapperDisabled(forHost: "failure.test") && !failing.isAutoplayAllowed(onHost: "failure.test"),
                  "failed write must not mutate state")
        }
    }

    // MARK: - Popup state batching

    private static func testPopupStateBatch() async throws {
        func send(_ message: [String: Any]) async -> [String: Any] {
            await withCheckedContinuation { cont in
                WebExtensionRequestHandler.respond(to: message) { cont.resume(returning: $0 as? [String: Any] ?? [:]) }
            }
        }
        try await withTempDir("popup-batch") { root in
            let scripts = root.appendingPathComponent("userscripts", isDirectory: true)
            let data = root.appendingPathComponent("data", isDirectory: true)
            try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
            defer {
                BlockingPauseStore.setPausedComponents([])
                WebExtensionRequestHandler.dataManagerOverrideForTesting = nil
                WebExtensionRequestHandler.userScriptManagerOverrideForTesting = nil
                UserScriptManager.scriptsDirectoryOverrideForTesting = nil
                UserScriptManager.skipsStartupDownloadsForTesting = false
            }
            UserScriptManager.scriptsDirectoryOverrideForTesting = scripts
            UserScriptManager.skipsStartupDownloadsForTesting = true

            let ads = FilterList(name: "Batch Ads", url: URL(string: "https://example.invalid/ads.txt")!, category: .ads, isSelected: true)
            var annoy = FilterList(name: "Batch Annoyances", url: URL(string: "https://example.invalid/annoy.txt")!, category: .annoyances, isSelected: true)
            annoy.excludedSites = ["example.com"]
            let scriptSource = "// ==UserScript==\n// @name Batch Popup Probe\n// @match *://example.com/*\n// ==/UserScript==\nwindow.__batchProbe = true;\n"
            var script = UserScript(name: "Batch Popup Probe", content: scriptSource)
            script.parseMetadata(); script.isLocal = true; script.isEnabled = true

            let appData = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: data)
            await appData.loadData()
            _ = await appData.updateFilterLists([ads, annoy])
            await appData.setFilterDisabledDomains(["filter-disabled.test"])
            await appData.setWhitelistedDomains(["whitelisted.test"])
            await appData.setZapperRules(forHost: "example.com", rules: [".ad-banner", ".promo"])
            await appData.setZapperRulesDisabled(true, forHost: "example.com")
            _ = await appData.setNoAutoplayEnabled(true)
            _ = await appData.setAutoplayAllowed(true, onHost: "example.com")
            _ = await appData.replaceUserScripts([script])
            try scriptSource.write(to: scripts.appendingPathComponent("\(script.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            _ = await appData.saveDataImmediately()

            let extData = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: data)
            await extData.loadData()
            let extScripts = UserScriptManager.makeIsolatedForTesting(dataManager: extData)
            await extScripts.waitUntilReady()
            WebExtensionRequestHandler.dataManagerOverrideForTesting = extData
            WebExtensionRequestHandler.userScriptManagerOverrideForTesting = extScripts

            let host = "example.com", url = "https://example.com/article"
            let batched = await send(["action": "getPopupState", "host": host, "url": url])
            check(batched["ok"] as? Bool == true, "getPopupState ok")

            let state = await send(["action": "getBlockingState", "host": host])
            check(state["engineTimestamp"] is Int64 && state["cosmeticFiltering"] is Bool, "cache validation metadata")
            let indPause = await send(["action": "getBlockingPausedState"])
            let indSite = await send(["action": "getSiteFilterDisabledState", "host": host])
            let indLists = await send(["action": "getSiteFilterLists", "host": host])
            let indZapper = await send(["action": "getZapperRules", "hostname": host])
            let indAutoplay = await send(["action": "getNoAutoplayState", "host": host])
            let indCosmetic = await send(["action": "getSiteCosmeticFilteringState", "host": host])
            let indScripts = await send(["action": "getPageUserScripts", "url": url])

            func matchKeys(_ a: [String: Any], _ b: [String: Any], _ keys: [String]) -> Bool {
                keys.allSatisfy { (a[$0] as? NSObject) == (b[$0] as? NSObject) }
            }
            check(matchKeys(batched["pauseState"] as? [String: Any] ?? [:], indPause,
                            ["paused", "filtersPaused", "userScriptsPaused", "elementZapperPaused", "resumeAvailable"]), "pauseState matches")
            check(matchKeys(batched["siteState"] as? [String: Any] ?? [:], indSite, ["disabled", "whitelisted", "allDisabled"]), "siteState matches")
            let batchSFL = batched["siteFilterLists"] as? [String: Any] ?? [:]
            let bCats = batchSFL["categories"] as? [[String: Any]] ?? [], iCats = indLists["categories"] as? [[String: Any]] ?? []
            check(batchSFL["ok"] as? Bool == true && bCats.count == iCats.count
                  && (batchSFL["lists"] as? [[String: Any]])?.count == (indLists["lists"] as? [[String: Any]])?.count
                  && bCats.map { $0["id"] as? String } == iCats.map { $0["id"] as? String }
                  && bCats.map { $0["overridden"] as? Bool } == iCats.map { $0["overridden"] as? Bool }, "siteFilterLists matches")
            check(matchKeys(batched["zapperState"] as? [String: Any] ?? [:], indZapper, ["ok", "rules", "inheritedRules", "disabled", "paused"]), "zapperState matches")
            check(matchKeys(batched["noAutoplayState"] as? [String: Any] ?? [:], indAutoplay, ["enabled", "siteAllowed", "globalEnabled", "overrideState", "active"]), "noAutoplayState matches")
            check(matchKeys(batched["cosmeticState"] as? [String: Any] ?? [:], indCosmetic, ["ok", "enabled", "globalEnabled", "overrideState"]), "cosmeticState matches")
            let bPS = batched["pageUserScripts"] as? [String: Any] ?? [:]
            let bItems = bPS["userScripts"] as? [[String: Any]] ?? [], iItems = indScripts["userScripts"] as? [[String: Any]] ?? []
            check(bPS["siteDisabled"] as? Bool == indScripts["siteDisabled"] as? Bool
                  && bItems.count == 1 && bItems.map { $0["id"] as? String } == iItems.map { $0["id"] as? String }, "pageUserScripts matches")

            // Disk mutation refreshes in one call and infers host from url; empty args stay safe.
            await appData.setFilterDisabledDomains(["example.com"])
            await appData.setZapperRules(forHost: "example.com", rules: [".ad-banner", ".promo", ".modal"])
            _ = await appData.saveDataImmediately()
            let refreshed = await send(["action": "getPopupState", "url": url])
            check((refreshed["siteState"] as? [String: Any])?["disabled"] as? Bool == true
                  && ((refreshed["zapperState"] as? [String: Any])?["rules"] as? [String])?.count == 3, "refreshes from disk & infers host")
            let emptyReply = await send(["action": "getPopupState"])
            check(emptyReply["ok"] as? Bool == true && (emptyReply["pauseState"] as? [String: Any])?["paused"] is Bool
                  && ((emptyReply["pageUserScripts"] as? [String: Any])?["userScripts"] as? [Any])?.isEmpty == true, "empty host/url safe")

            // Full pause suspends autoplay; filters-only pause leaves autoplay active (#1227).
            _ = await appData.setNoAutoplayEnabled(true)
            _ = await appData.saveDataImmediately()
            BlockingPauseStore.setPausedComponents(.all)
            let pAll = await send(["action": "getNoAutoplayState", "host": "autoplay-check.example"])
            check(pAll["enabled"] as? Bool == false && pAll["siteAllowed"] as? Bool == true
                  && pAll["active"] as? Bool == false && pAll["globalEnabled"] as? Bool == true, "full pause suspends autoplay")
            BlockingPauseStore.setPausedComponents([.filters])
            let pFilt = await send(["action": "getNoAutoplayState", "host": "autoplay-check.example"])
            check(pFilt["enabled"] as? Bool == true && pFilt["siteAllowed"] as? Bool == false && pFilt["active"] as? Bool == true, "filters pause keeps autoplay active")
        }
    }

    // MARK: - Fix This Site (#1289)

    private static func testSiteFix() async throws {
        typealias Sites = CosmeticFilteringPreference.Sites
        let host = "m.shop.test"
        func capture(_ data: Wblock_Data_AppData, _ sites: Sites = .all) -> SiteFix { SiteFix(capturing: host, in: data, cosmeticSites: sites) }

        // Every kind of override, on the host, its parent, a wildcard and unrelated sites.
        var original = Wblock_Data_AppData()
        original.whitelist.disabledSites = ["other.test", "shop.test"]
        original.whitelist.filterDisabledSites = [host, "other.test"]
        original.whitelist.userScriptsDisabledSites = ["shop.test"]
        original.whitelist.noAutoplayAllowedSites = [host]
        original.whitelist.noAutoplayBlockedSites = ["other.test"]
        for id in ["everywhere", "scoped", "untouched"] {
            var list = Wblock_Data_FilterListData(); list.id = id
            if id == "everywhere" { list.excludedSites = ["other.test", "shop.*"] }
            if id == "scoped" { list.onlySelectedSites = true; list.selectedSites.hosts = [host, "other.test"] }
            original.filterLists.append(list)
            var script = Wblock_Data_UserScriptData(); script.id = "script-\(id)"
            original.userScripts.append(script)
        }
        original.userScriptDisabledHosts["script-everywhere"] = .with { $0.hosts = [host] }
        original.userScriptAllowedHosts["script-scoped"] = .with { $0.hosts = [host] }
        original.extensionData.zapperRulesByHost[host] = .with { $0.selectors = [".promo"] }
        let sites = Sites(excludedSites: ["other.test", host])

        let fix = capture(original, sites)
        var fixed = original
        fix.clear(from: &fixed, host: host)
        let fixedSites = CosmeticFilteringPreference.clearingOverride(sites: sites, onHost: host)
        check(capture(fixed, fixedSites).isEmpty, "a fixed site has nothing left to fix")
        check(fixed.whitelist.disabledSites == ["other.test"] && fixed.whitelist.filterDisabledSites == ["other.test"]
              && fixed.whitelist.noAutoplayBlockedSites == ["other.test"] && fixed.filterLists[0].excludedSites == ["other.test"]
              && fixed.filterLists[1].selectedSites.hosts == ["other.test"] && fixed.filterLists[1].onlySelectedSites
              && fixedSites.excludedSites == ["other.test"], "other sites keep their settings")
        check(fixed.extensionData.zapperRulesByHost[host]?.selectors == [".promo"] && fixed.extensionData.zapperRulesByHost[host]?.disabled == true,
              "zapper rules are switched off, not deleted")
        check(fixed.userScriptAllowedHosts["script-scoped"]?.hosts == [], "a script limited to this site stays limited")

        func comparable(_ data: Wblock_Data_AppData) -> Wblock_Data_AppData {
            var data = data; data.whitelist.lastUpdated = 0; data.extensionData.lastUpdated = 0; return data
        }
        var undone = fixed
        fix.restore(to: &undone, host: host)
        check(comparable(undone) == comparable(original) && fix.restoredCosmeticSites(fixedSites) == sites, "undo restores exactly what was there")

        // Undo leaves later changes elsewhere alone, and a deleted script stays deleted.
        var later = fixed
        later.whitelist.filterDisabledSites = ["later.test", "other.test"]
        later.userScripts.removeAll { $0.id == "script-everywhere" }
        later.userScriptAllowedHosts["script-scoped"] = nil
        fix.restore(to: &later, host: host)
        check(later.whitelist.filterDisabledSites == ["later.test", host, "other.test"] && later.userScriptDisabledHosts["script-everywhere"] == nil
              && later.userScriptAllowedHosts["script-scoped"] == nil, "undo keeps later changes")

        // The zapper switch: a leftover "off" with no rules goes back on; parent rules count.
        var zapper = Wblock_Data_AppData()
        zapper.extensionData.zapperRulesByHost[host] = .with { $0.disabled = true }
        check(capture(zapper).zapperWasOff == true, "an off switch without rules is reset")
        zapper.extensionData.zapperRulesByHost = ["shop.test": .with { $0.selectors = [".promo"] }]
        check(capture(zapper).zapperWasOff == false, "rules from a parent site are switched off here")
        check(SiteFix.hasZapperRules(for: "www.\(host)", in: zapper) && !SiteFix.hasZapperRules(for: "other.test", in: zapper), "zapper rules act on subdomains only")
        zapper.extensionData.zapperRulesByHost["shop.test"]?.disabled = true
        check(!SiteFix.hasZapperRules(for: host, in: zapper) && SiteFix.hasZapperRules(for: "shop.test", in: zapper), "a parent's switched-off rules don't act here")
        check(capture(Wblock_Data_AppData()).isEmpty, "a site on defaults has nothing to fix")

        // Undo is always what the site had before the fix, whatever order taps, interruptions,
        // edits and expiry arrive in. Every sequence of six steps runs through the shipping rules.
        enum Step: CaseIterable { case tap, interruptedTap, more, unsavedMore, undo, edit, expire }
        var sequences = 0
        func explore(_ data: Wblock_Data_AppData, _ saved: SiteFix?, _ expected: Wblock_Data_AppData?, _ depth: Int) {
            guard depth > 0 else { sequences += 1; return }
            for step in Step.allCases {
                var data = data, saved = saved, expected = expected
                switch step {
                case .tap, .interruptedTap:
                    // `expected` is kept apart from the rules under test: only undo, an edit or expiry may end it.
                    expected = expected ?? data
                    if var next = SiteFix.starting(for: host, in: data, cosmeticSites: .all, saved: saved, defaultLists: ["default"]) {
                        next.clear(from: &data, host: host)
                        next.finished = step == .tap
                        saved = next
                    }
                case .more, .unsavedMore:
                    if var next = SiteFix.continuing(for: host, in: data, cosmeticSites: .all, saved: saved, defaultLists: ["default"]) {
                        // The record is saved first, so a crash can leave it ahead of the settings.
                        if step == .more { next.clear(from: &data, host: host); next.finished = true }
                        saved = next
                    }
                case .undo:
                    if let active = SiteFix.active(saved, for: host, in: data, cosmeticSites: .all) {
                        active.restore(to: &data, host: host)
                        check(expected.map { comparable($0) == comparable(data) } == true, "undo returned something else")
                        saved = nil; expected = nil
                    }
                case .edit:
                    // Editing after a finished fix ends its undo; an interrupted one still owes what it removed.
                    if !data.whitelist.filterDisabledSites.contains(host) { data.whitelist.filterDisabledSites.append(host) }
                    if saved?.finished == true {
                        expected = nil
                    } else if saved != nil, var owed = expected {
                        owed.whitelist.filterDisabledSites = Set(owed.whitelist.filterDisabledSites).union([host]).sorted()
                        expected = owed
                    }
                case .expire:
                    saved = nil; expected = nil
                }
                explore(data, saved, expected, depth - 1)
            }
        }
        var start = Wblock_Data_AppData()
        start.whitelist.userScriptsDisabledSites = [host]
        for (id, sites) in [("default", []), ("extra", ["other.test"]), ("extra-off", [host])] {
            start.filterLists.append(.with { $0.id = id; $0.isSelected = true; $0.excludedSites = sites })
        }
        explore(start, nil, nil, 6)
        check(sequences == 117649, "explored \(sequences) sequences")

        // Extra lists wait for the second step, unless they are all there is to change.
        let known: Set<String> = ["default"]
        func begin(_ data: Wblock_Data_AppData, _ defaults: Set<String>?) -> SiteFix? {
            SiteFix.starting(for: host, in: data, cosmeticSites: .all, saved: nil, defaultLists: defaults)
        }
        var first = begin(start, known)!
        check(first.listsTurnedOff.isEmpty && !first.scriptsOff.isEmpty, "custom settings go first")
        var stepped = start
        first.clear(from: &stepped, host: host); first.finished = true
        guard let second = SiteFix.continuing(for: host, in: stepped, cosmeticSites: .all, saved: first, defaultLists: known) else {
            check(false, "extra lists are the next step"); return
        }
        second.clear(from: &stepped, host: host)
        check(second.listsTurnedOff == ["extra", "extra-off"] && stepped.filterLists.map(\.excludedSites) == [[], [host, "other.test"], [host]],
              "only extra lists go off, and only here")
        check(SiteFix.active(second, for: host, in: stepped, cosmeticSites: .all) == second
              && SiteFix.continuing(for: host, in: stepped, cosmeticSites: .all, saved: second, defaultLists: known) == nil, "then there is nothing left but a report")
        var plain = Wblock_Data_AppData(); plain.filterLists = [start.filterLists[0], start.filterLists[1]]
        check(begin(plain, known)?.listsTurnedOff == ["extra"] && begin(plain, nil)?.isEmpty == true, "with nothing else to change they go off at once, if the app said which are extra")
        plain.filterLists[1].isSelected = false
        check(begin(plain, known)?.isEmpty == true, "lists that aren't enabled are left alone")
        plain.filterLists[1].isSelected = true; plain.filterLists[1].onlySelectedSites = true
        check(begin(plain, known)?.isEmpty == true, "a list limited to other sites isn't running here")
        withDefaultsSuite("default-lists") { _, defaults in
            let id = UUID()
            check(DefaultFilterLists.published(defaults: defaults) == nil, "unknown before the app publishes")
            DefaultFilterLists.publish([id], defaults: defaults)
            check(DefaultFilterLists.published(defaults: defaults) == [id.uuidString], "published ids match stored ones")
        }

        // Storage: one entry per site, gone after an hour or when the clock moves back.
        withDefaultsSuite("site-fix") { _, defaults in
            let now = Date()
            var stored = fix; stored.startedAt = now
            SiteFix.save(stored, for: host, defaults: defaults, now: now)
            check(SiteFix.saved(for: host, defaults: defaults, now: now.addingTimeInterval(3599))?.lists == fix.lists
                  && SiteFix.saved(for: "other.test", defaults: defaults, now: now) == nil, "saved for its site")
            check(SiteFix.saved(for: host, defaults: defaults, now: now.addingTimeInterval(3600)) == nil
                  && SiteFix.saved(for: host, defaults: defaults, now: now.addingTimeInterval(-60)) == nil, "expires")
            SiteFix.save(nil, for: "other.test", defaults: defaults, now: now.addingTimeInterval(3600))
            check(defaults.data(forKey: "wblock.siteFixes") == nil, "expired fixes are dropped from disk")
        }

        // The atomic write the handler uses survives a reload.
        try await withTempDir("site-fix") { directory in
            let manager = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: directory)
            await manager.loadData()
            _ = await manager.setAllSiteComponentsDisabled(true, onHost: "shop.test")
            let live = SiteFix(capturing: host, in: manager.appData, cosmeticSites: .all)
            check(await manager.updateDataImmediately { live.clear(from: &$0, host: host) }, "fix saved")
            let reloaded = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: directory)
            await reloaded.loadData()
            check(!HostMatcher.isHostDisabled(host: host, disabledSites: reloaded.filterDisabledSites) && !reloaded.areUserScriptsDisabled(onHost: host), "fix persisted")
            check(await reloaded.updateDataImmediately { live.restore(to: &$0, host: host) }
                  && reloaded.filterDisabledSites == ["shop.test"] && reloaded.areUserScriptsDisabled(onHost: host), "undo persisted")
        }
    }

    private static func testSiteReport() {
        let lists = [
            FilterList(name: "Ads + Trackers", url: URL(string: "https://a.test/1.txt")!, category: .ads, isSelected: true),
            FilterList(name: "Off", url: URL(string: "https://a.test/2.txt")!, category: .ads, isSelected: false),
            FilterList(name: "My Secret List", url: URL(string: "https://a.test/3.txt")!, category: .custom, isCustom: true, isSelected: true),
        ]
        func values(_ host: String?) -> (url: String, items: [String: String]) {
            let url = SiteReport.url(host: host, lists: lists, system: "iOS 27.2", version: "4.0.3 (1)")!
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return (url.absoluteString, Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") }))
        }
        let report = values("shop.test")
        check(report.items["template"] == "bug-report.yml" && report.items["title"] == "[BUG] shop.test isn't working"
              && report.items["environment"] == "- OS: iOS 27.2\n- wBlock Version: 4.0.3 (1)", "report fields")
        check(report.items["additional-context"]?.contains("Enabled lists: Ads + Trackers\nLists I added: 1") == true
              && !report.url.contains("Secret") && !report.url.contains("+"), "added lists are counted, never named")
        check(!values(nil).url.contains("shop.test"), "a private window's site is left out")
        let tried = SiteReport.url(host: "shop.test", lists: lists, extraListsOff: true, system: "iOS", version: "4")?.absoluteString.removingPercentEncoding
        check(tried?.contains("Lists beyond the defaults were off on this site.") == true, "the report says the defaults were tried")
    }

    private static func testAdGuardExtraHostManifest() async throws {
        let manifestJSON = #"{"schemaVersion":1,"sourceURL":"https://userscripts.adtidy.org/release/adguard-extra/1.0/adguard-extra.user.js","version":"1.1.41","scriptSha256":"28ed470a8031b04dc058092f05b5c0dd038b23e2240ac17214c1b00dfd9b69e7","hosts":["facebook.com","*.kinopoisk.ru","*.bbc.co.uk","*.sub.example.org","twitch.tv","overlap.example"],"tinyShieldDomains":["1000logos.net","overlap.example"]}"#
        let manifestData = Data(manifestJSON.utf8)
        guard let manifest = AdGuardExtraHostManifest.decode(data: manifestData) else { check(false, "manifest decode failed"); return }
        check(manifest.matchesVersion("1.1.41") && !manifest.matchesVersion("1.1.42"), "manifest version match")
        for (host, expected) in [("facebook.com", true), ("www.facebook.com", true), ("WWW.Facebook.COM.", true), ("sub.facebook.com", false),
                                 ("hd.kinopoisk.ru", true), ("a.b.kinopoisk.ru", true), ("news.bbc.co.uk", true), ("a.b.bbc.co.uk", true),
                                 ("bbc.co.uk", true), ("www.bbc.co.uk", true), ("evilbbc.co.uk", false), ("other.co.uk", false),
                                 ("x.sub.example.org", true), ("sub.example.org", true), ("other.example.org", false), ("example.org", false)] {
            check(manifest.matchesExtraHost(host) == expected, "matchesExtraHost(\(host))")
        }
        check(manifest.matchesTinyShieldHost("1000logos.net") && manifest.matchesTinyShieldHost("sub.1000logos.net") && !manifest.matchesTinyShieldHost("apple.com"), "matchesTinyShieldHost")

        try await withTempDir("ag-extra-manifest") { root in
            let scriptsDir = root.appendingPathComponent("userscripts", isDirectory: true), dataDir = root.appendingPathComponent("data", isDirectory: true), remoteDir = root.appendingPathComponent("remote", isDirectory: true)
            try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true); try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
            defer { UserScriptManager.scriptsDirectoryOverrideForTesting = nil; UserScriptManager.adGuardExtraHostManifestURLOverrideForTesting = nil; UserScriptManager.skipsStartupDownloadsForTesting = false }
            UserScriptManager.scriptsDirectoryOverrideForTesting = scriptsDir; UserScriptManager.skipsStartupDownloadsForTesting = true
            let dataManager = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: dataDir); await dataManager.loadData()
            let manager = UserScriptManager.makeIsolatedForTesting(dataManager: dataManager); await manager.waitUntilReady()
            guard let adGuardExtra = manager.userScripts.first(where: { $0.name == "AdGuard Extra" }),
                  let tinyShield = manager.userScripts.first(where: { $0.name == "tinyShield" }),
                  let vaft = manager.userScripts.first(where: { $0.name == "TwitchAdSolutions (vaft)" }) else { check(false, "missing built-in scripts"); return }
            func writeScript(_ s: UserScript, _ src: String) throws { try src.write(to: scriptsDir.appendingPathComponent("\(s.id.uuidString).user.js"), atomically: true, encoding: .utf8) }
            try writeScript(adGuardExtra, "// ==UserScript==\n// @name AdGuard Extra\n// @version 1.1.41\n// @match *://*/*\n// ==/UserScript==\nvoid 0;\n")
            try writeScript(tinyShield, "// ==UserScript==\n// @name tinyShield\n// @version 4.1.0\n// @match *://1000logos.net/*\n// @match *://*.1000logos.net/*\n// @match *://overlap.example/*\n// @match *://*.overlap.example/*\n// ==/UserScript==\nvoid 0;\n")
            try writeScript(vaft, "// ==UserScript==\n// @name TwitchAdSolutions (vaft)\n// @version 1.0.0\n// @match *://twitch.tv/*\n// @match *://*.twitch.tv/*\n// ==/UserScript==\nvoid 0;\n")
            await manager.setUserScript(tinyShield, isEnabled: false); await manager.setUserScript(tinyShield, isEnabled: true); await manager.setUserScript(adGuardExtra, isEnabled: true); await manager.refreshFromDiskForExecution()
            @MainActor func names(_ url: String) -> Set<String> { Set(manager.getEnabledUserScriptsForURL(url).map(\.name)) }
            @MainActor func pageNames(_ url: String) -> Set<String> { Set(manager.pageUserScripts(for: url).map(\.script.name)) }
            check(names("https://apple.com/").contains("AdGuard Extra"), "missing manifest falls back to *://*/*")
            let revBefore = manager.payloadMutationRevision, remoteFile = remoteDir.appendingPathComponent("adguard-extra-hosts.json")
            try manifestData.write(to: remoteFile, options: .atomic); UserScriptManager.adGuardExtraHostManifestURLOverrideForTesting = remoteFile
            let refreshed1 = await manager.refreshAdGuardExtraHostManifestIfNeeded(), revChanged = manager.payloadMutationRevision != revBefore
            let refreshed2 = await manager.refreshAdGuardExtraHostManifestIfNeeded()
            check(refreshed1 && revChanged && !refreshed2, "manifest refresh & cache hit")
            check(!names("https://apple.com/").contains("AdGuard Extra") && !pageNames("https://apple.com/").contains("AdGuard Extra")
                  && names("https://www.facebook.com/").contains("AdGuard Extra") && names("https://hd.kinopoisk.ru/film/1").contains("AdGuard Extra")
                  && names("https://1000logos.net/") == ["tinyShield"] && names("https://overlap.example/") == ["AdGuard Extra"], "manifest routing & overlap")
            _ = await manager.setUserScript(withId: adGuardExtra.id, disabledOnHost: "overlap.example", disabled: true)
            check(names("https://overlap.example/") == ["tinyShield"], "disabling AdGuard Extra restores tinyShield")
            _ = await manager.setUserScript(withId: adGuardExtra.id, disabledOnHost: "overlap.example", disabled: false)
            await manager.setUserScript(vaft, isEnabled: true); await manager.refreshFromDiskForExecution()
            check(names("https://www.twitch.tv/test") == ["TwitchAdSolutions (vaft)"], "VAFT suppresses AdGuard Extra on Twitch")
            await manager.setUserScript(vaft, isEnabled: false); await manager.refreshFromDiskForExecution()
            check(names("https://www.twitch.tv/test").contains("AdGuard Extra"), "Twitch runs AdGuard Extra when VAFT off")
            await manager.setUserScript(tinyShield, isEnabled: false); await manager.refreshFromDiskForExecution()
            check(names("https://sub.1000logos.net/logo").contains("AdGuard Extra") && names("https://facebook.com/").contains("AdGuard Extra") && !names("https://apple.com/").contains("AdGuard Extra"), "tinyShield off delegates to AdGuard Extra")
            try Data(manifestJSON.replacingOccurrences(of: "\"1.1.41\"", with: "\"1.1.40\"").utf8).write(to: scriptsDir.appendingPathComponent(AdGuardExtraHostManifest.fileName), options: .atomic)
            check(names("https://apple.com/").contains("AdGuard Extra"), "version mismatch falls back to *://*/*")
        }
    }
}
