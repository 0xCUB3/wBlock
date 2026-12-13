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
        try await testBlockingStateEngineTimestampAndCosmeticFiltering()
        print("PASS: site and feature preferences suite")
    }

    private static func check(_ condition: Bool, _ message: String) {
        guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    private static func withDefaultsSuite(_ name: String, _ body: (String, UserDefaults) -> Void) {
        let suite = "test.wblock.\(name).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { check(false, "missing test defaults"); return }
        defer { defaults.removePersistentDomain(forName: suite) }
        body(suite, defaults)
    }

    private static func withTempDir(_ name: String, _ body: @MainActor (URL) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try await body(dir)
    }

    // MARK: - Dark Reader appearance preference

    private static func testDarkReaderAppearancePreference() {
        withDefaultsSuite("dark-reader") { suite, _ in
            check(DarkReaderAppearancePreference.storageSuiteName == "group.skula.wBlock", "shared app-group suite")
            check(DarkReaderAppearancePreference.matches(scriptURL: URL(string: DarkReaderAppearancePreference.scriptURL)), "canonical URL matches")
            check(!DarkReaderAppearancePreference.matches(scriptURL: URL(string: "https://bundled.wblock.invalid/dark-reader.user.js")), "legacy alias must not match")
            check(DarkReaderAppearancePreference.followsSystemAppearance(groupIdentifier: suite), "defaults to system appearance")

            DarkReaderAppearancePreference.setFollowsSystemAppearance(false, groupIdentifier: suite)
            check(!DarkReaderAppearancePreference.followsSystemAppearance(groupIdentifier: suite), "forced-dark persisted")
            let forced = DarkReaderAppearancePreference.configuredExecutableContent(
                "window.__darkReaderProbe = true;",
                followsSystemAppearance: DarkReaderAppearancePreference.followsSystemAppearance(groupIdentifier: suite)
            )
            check(forced.hasPrefix("const __wblockDarkReaderFollowsSystemAppearance = false;\n")
                  && forced.hasSuffix("window.__darkReaderProbe = true;")
                  && !forced.contains("__wblockDarkReaderPreviousGlobal"), "forced-dark runtime header")

            DarkReaderAppearancePreference.setFollowsSystemAppearance(true, groupIdentifier: suite)
            check(DarkReaderAppearancePreference.followsSystemAppearance(groupIdentifier: suite), "follow-system restored")
            check(!DarkReaderAppearancePreference.pureBlack(groupIdentifier: suite), "pure black is opt-in")

            for follows in [false, true] {
                for pureBlack in [false, true] {
                    DarkReaderAppearancePreference.setPureBlack(pureBlack, groupIdentifier: suite)
                    check(DarkReaderAppearancePreference.pureBlack(groupIdentifier: suite) == pureBlack, "pure-black round-trip")
                    let cfg = DarkReaderAppearancePreference.configuredExecutableContent(
                        "window.__darkReaderProbe = true;", followsSystemAppearance: follows, pureBlack: pureBlack
                    )
                    check(cfg.hasPrefix("const __wblockDarkReaderFollowsSystemAppearance = \(follows);\n")
                          && cfg.contains("const __wblockDarkReaderPureBlack = \(pureBlack);\n")
                          && cfg.hasSuffix("window.__darkReaderProbe = true;"), "pure-black runtime config")
                }
            }
        }
    }

    // MARK: - Tube Cleaner & DeArrow preference

    private static func testTubeCleanerDeArrowPreference() {
        withDefaultsSuite("tube-cleaner") { suite, defaults in
            check(TubeCleanerDeArrowPreference.matches(scriptURL: URL(string: TubeCleanerDeArrowPreference.scriptURL)), "Tube Cleaner URL matches")
            check(!TubeCleanerDeArrowPreference.matches(scriptURL: URL(string: DarkReaderAppearancePreference.scriptURL)), "Dark Reader URL must not match")
            check(TubeCleanerDeArrowPreference.storageSuiteName == GroupIdentifier.shared.value
                  && PlayerCleanerPreference.storageSuiteName == GroupIdentifier.shared.value
                  && DarkReaderAppearancePreference.storageSuiteName == GroupIdentifier.shared.value,
                  "cleaner/Dark Reader preferences default to GroupIdentifier.shared.value")

            let def = TubeCleanerDeArrowPreference.settings(groupIdentifier: suite)
            check(!def.enabled && def.replaceTitles && def.replaceThumbnails && def.showOriginalOnHover && !def.randomThumbnails, "DeArrow defaults")
            var settings = def
            settings.enabled = true
            settings.randomThumbnails = true
            TubeCleanerDeArrowPreference.setSettings(settings, groupIdentifier: suite)
            check(TubeCleanerDeArrowPreference.settings(groupIdentifier: suite) == settings, "DeArrow round-trip")

            let configured = TubeCleanerDeArrowPreference.configuredExecutableContent("window.__probe = true;", settings: settings)
            check(configured.hasPrefix("const __wblockTubeCleanerDeArrow = {\"enabled\":true,\"randomThumbnails\":true,\"replaceThumbnails\":true,\"replaceTitles\":true,\"showOriginalOnHover\":true};\n")
                  && configured.hasSuffix("window.__probe = true;")
                  && configured.contains("\nconst __wblockTubeCleanerFeatures = {\"backgroundPlayback\":true,\"captions\":true,\"chapters\":true,\"disableAmbientMode\":false,\"disableAutoplay\":false,\"disableStableVolume\":false,\"hideShorts\":false,\"pictureInPicture\":true,\"resumePosition\":true,\"sponsorBlock\":true,\"toolbar\":true};\n"),
                  "prepended DeArrow + default features constants")

            var features = TubeCleanerDeArrowPreference.Features()
            features.sponsorBlock = false
            features.backgroundPlayback = false
            TubeCleanerDeArrowPreference.setFeatures(features, groupIdentifier: suite)
            check(TubeCleanerDeArrowPreference.features(groupIdentifier: suite) == features
                  && features.disabledCount == 2 && !features.allEnabled, "features round-trip & disabledCount")
            let withFeatures = TubeCleanerDeArrowPreference.configuredExecutableContent("x", settings: settings, features: features)
            check(withFeatures.contains("\"backgroundPlayback\":false") && withFeatures.contains("\"sponsorBlock\":false"), "disabled features emitted")

            // Legacy payload before hideShorts must decode without resetting.
            defaults.set(Data(#"{"chapters":false,"captions":true,"pictureInPicture":true,"backgroundPlayback":true,"sponsorBlock":true,"resumePosition":true,"toolbar":true}"#.utf8),
                         forKey: TubeCleanerDeArrowPreference.featuresStorageKey)
            let legacy = TubeCleanerDeArrowPreference.features(groupIdentifier: suite)
            check(!legacy.chapters && !legacy.hideShorts, "legacy features decode without resetting")

            var optIn = TubeCleanerDeArrowPreference.Features()
            optIn.hideShorts = true; optIn.disableAutoplay = true; optIn.disableStableVolume = true; optIn.disableAmbientMode = true
            check(optIn.allEnabled && optIn.disabledCount == 0, "opt-in switches are not disabled features")
            let optInOut = TubeCleanerDeArrowPreference.configuredExecutableContent("x", settings: settings, features: optIn)
            check(optInOut.contains("\"hideShorts\":true") && optInOut.contains("\"disableAutoplay\":true")
                  && optInOut.contains("\"disableStableVolume\":true") && optInOut.contains("\"disableAmbientMode\":true"), "opt-in switches emitted")

            // 3.2.3 SyncFeatures compatibility & 4.0 peer turn-off propagation.
            let encodedDefault = String(decoding: try! JSONEncoder().encode(TubeCleanerDeArrowPreference.SyncFeatures(from: .init(), omitDefaultNewKeys: true)), as: UTF8.self)
            check(!encodedDefault.contains("disableAutoplay") && !encodedDefault.contains("disableAmbientMode"), "default-false 4.0 keys omitted")
            let legacySync = try! JSONDecoder().decode(
                TubeCleanerDeArrowPreference.SyncFeatures.self,
                from: Data(#"{"chapters":false,"captions":true,"pictureInPicture":true,"backgroundPlayback":true,"sponsorBlock":true,"resumePosition":true,"toolbar":true,"hideShorts":false}"#.utf8)
            )
            let from323 = legacySync.merged(local: optIn, baseline: nil, isLegacyRemote: true)
            check(!from323.chapters && from323.disableAutoplay && from323.disableStableVolume && from323.disableAmbientMode, "3.2.3 peer preserves local 4.0 toggles")
            let from40 = TubeCleanerDeArrowPreference.SyncFeatures(from: .init(), omitDefaultNewKeys: true)
                .merged(local: optIn, baseline: .init(from: optIn, omitDefaultNewKeys: true), isLegacyRemote: false)
            check(!from40.disableAutoplay && !from40.disableStableVolume && !from40.disableAmbientMode, "4.0 peer turn-off propagates")
        }
    }

    // MARK: - SponsorBlock settings transfer

    private static func testSponsorBlockSettingsTransfer() async throws {
        typealias Transfer = SponsorBlockSettingsTransfer
        let source = Data(#"{"userID":"PRIVATE-DO-NOT-COPY","payments":{"licenseKey":"LICENSE-SECRET"},"categorySelections":[{"name":"sponsor","option":2},{"name":"intro","option":1},{"name":"outro","option":0},{"name":"poi_highlight","option":1}],"disableSkipping":false,"dontShowNotice":true,"minDuration":3.5,"whitelistedChannels":["UC-example"]}"#.utf8)
        let settings = try Transfer.parse(source)
        check(settings.enabled && !settings.showNotice && settings.minimumDuration == 3.5
              && settings.modes["sponsor"] == "auto" && settings.modes["intro"] == "ask"
              && settings.modes["outro"] == "off" && settings.modes["filler"] == "off"
              && settings.modes["poi_highlight"] == nil && settings.excludedChannels == ["UC-example"], "upstream mapping")
        let exported = try Transfer.exportData(settings)
        let text = String(decoding: exported, as: UTF8.self)
        check(!text.contains("PRIVATE") && !text.contains("LICENSE") && !text.contains("userID"), "credentials stripped")
        check(try Transfer.parse(exported) == settings, "native round-trip")
        let modern = try Transfer.parse(Data(#"{"categorySelections":[]}"#.utf8), current: settings)
        check(modern.modes.values.allSatisfy { $0 == "off" } && modern.excludedChannels == settings.excludedChannels, "omitted categories")

        for invalid in [
            #"{"userID":"SECRET"}"#, #"{"debug":{},"config":{"categorySelections":[]}}"#,
            #"{"categorySelections":[],"minDuration":-1}"#, #"{"categorySelections":[],"minDuration":true}"#,
            #"{"categorySelections":[],"disableSkipping":1}"#, #"{"categorySelections":[],"whitelistedChannels":[42]}"#,
            #"{"categorySelections":[{"name":"sponsor","option":9}]}"#,
            #"{"categorySelections":[{"name":"sponsor","option":2},{"name":"sponsor","option":1}]}"#,
            #"{"format":"wblock-sponsorblock-settings","version":2,"settings":{}}"#,
            "[]", "null", "not JSON"
        ] {
            check((try? Transfer.parse(Data(invalid.utf8))) == nil, "invalid SponsorBlock input accepted: \(invalid)")
        }
        check((try? Transfer.parse(Data(repeating: 32, count: Transfer.maximumBytes + 1))) == nil, "oversized SponsorBlock input accepted")

        try await withTempDir("sponsorblock") { directory in
            let storage = UserScriptStorageManager(directoryURL: directory)
            let id = UUID()
            check(try await Transfer.settings(scriptID: id, storage: storage) == nil, "starts empty")
            try await Transfer.persist(settings, scriptID: id, storage: storage)
            let raw = (await storage.snapshot(for: id.uuidString))[Transfer.storageKey]!
            let decodedSnapshot = try JSONDecoder().decode(Transfer.Settings.self, from: Data(raw.utf8))
            check(!raw.contains("PRIVATE") && !raw.contains("LICENSE") && decodedSnapshot == settings, "GM snapshot round-trip")
            let second = UserScriptStorageManager(directoryURL: directory)
            check(try await Transfer.settings(scriptID: id, storage: second) == settings, "second process reads persisted settings")
            var edited = settings
            edited.modes["intro"] = "auto"
            let pageJSON = String(decoding: try JSONEncoder().encode(edited), as: UTF8.self)
            check((await second.setSerializedValue(pageJSON, forKey: Transfer.storageKey, scriptID: id.uuidString)).ok, "page edit saved")
            let refreshed = try await Transfer.settings(scriptID: id, storage: storage)!
            check(try Transfer.parse(Transfer.exportData(refreshed)) == edited, "refreshed export matches page edit")
            var invalid = edited
            invalid.minimumDuration = -.infinity
            var threw = false
            do { try await Transfer.persist(invalid, scriptID: id, storage: storage) } catch { threw = true }
            let afterFailure = try await Transfer.settings(scriptID: id, storage: storage)
            check(threw && afterFailure == edited, "failed write preserves settings")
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

        // Host matching (exact, subdomain, TLD wildcard, IPv4, www fallback, HostMatcher).
        let matchCases: [(String, [String], Bool)] = [
            ("sub.example.com", ["example.com"], true),
            ("notexample.com", ["example.com"], false),
            ("amazon.com", ["amazon.*"], true),
            ("www.amazon.co.uk", ["amazon.*"], true),
            ("a.b.amazon.de", ["amazon.*"], true),
            ("www.foo.amazon.co.uk", ["foo.amazon.*"], true),
            ("notamazon.com", ["amazon.*"], false),
            ("amazon", ["amazon.*"], false),
            ("sub.amazon", ["amazon.*"], false),
            ("https://WWW.Amazon.CO.JP/dp/1", [" AMAZON.* "], true),
            ("192.168.1.10", ["192.168.1.10"], true),
            ("example.com", ["bad host", ".*"], false),
            ("example.com", ["www.example.com"], true),
            ("sub.example.com", ["www.example.com"], true),
            ("www.example.com", ["www.*"], false),
        ]
        for (host, entries, expected) in matchCases {
            check(CosmeticFilteringPreference.matchesHost(host, entries: entries) == expected, "matchesHost(\(host), \(entries))")
        }
        check(HostMatcher.matches(host: "sub.example.com", domain: "example.com")
              && HostMatcher.matches(host: "  WWW.Example.COM ", domain: " example.com ")
              && !HostMatcher.matches(host: "notexample.com", domain: "example.com"), "HostMatcher.matches")

        var allMode = CosmeticFilteringPreference.Sites(selectedSites: ["keep.com"], excludedSites: ["example.com"], includesGeneric: false)
        allMode.onlySelectedSites = false
        let reEnabled = CosmeticFilteringPreference.updating(sites: allMode, enabled: true, onHost: "sub.example.com")
        check(reEnabled.excludedSites.isEmpty && reEnabled.selectedSites == ["keep.com"] && !reEnabled.includesGeneric && !reEnabled.onlySelectedSites,
              "enabling subdomain clears parent exclusion and preserves settings")
        let disabledAgain = CosmeticFilteringPreference.updating(sites: reEnabled, enabled: false, onHost: "sub.example.com")
        check(disabledAgain.excludedSites == ["sub.example.com"], "disabling records normalized host")
        check(CosmeticFilteringPreference.fastPathDisabledSites(isEnabled: true, sites: disabledAgain, compiledSites: .all) == ["sub.example.com"]
              && CosmeticFilteringPreference.fastPathDisabledSites(isEnabled: true, sites: disabledAgain, compiledSites: disabledAgain).isEmpty
              && !CosmeticFilteringPreference.requiresFullApply(enablingHost: "sub.example.com", compiledSites: .all)
              && CosmeticFilteringPreference.requiresFullApply(enablingHost: "sub.example.com", compiledSites: disabledAgain),
              "fast-path & requiresFullApply semantics")

        // ContentBlockerService injects cosmetic ignore rules after css-display-none and before network rules.
        let mixedBase = Data(#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".ad"}},{"trigger":{"url-filter":"ads\\.js"},"action":{"type":"block"}}]"#.utf8)
        let mixedFinal = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: mixedBase, disabledSites: ["full-off.com"], cosmeticDisabledSites: ["cosmetic-off.com", "full-off.com"]
        )
        let parsedMixed = (try? JSONSerialization.jsonObject(with: mixedFinal.json) as? [[String: Any]]) ?? []
        let mixedTypes = parsedMixed.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }
        let cosmeticTrigger = parsedMixed[1]["trigger"] as? [String: Any]
        check(mixedFinal.ruleCount == 4 && mixedFinal.truncatedRuleCount == 0
              && mixedTypes == ["css-display-none", "ignore-previous-rules", "block", "ignore-previous-rules"]
              && (cosmeticTrigger?["resource-type"] as? [String]) == ["document"]
              && (cosmeticTrigger?["if-domain"] as? [String]) == ["*cosmetic-off.com"], "mixed cosmetic ignore placement")

        let tieredBase = Data(#"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".g"}},{"trigger":{"url-filter":".*","if-domain":["*ghide.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*site.com"]},"action":{"type":"css-display-none","selector":".s"}},{"trigger":{"url-filter":".*","if-domain":["*ehide.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"ads\\.js"},"action":{"type":"block"}}]"#.utf8)
        let tieredFinal = ContentBlockerService.finalizeContentBlockerJSON(baseJSON: tieredBase, disabledSites: [], cosmeticDisabledSites: ["site.com"])
        let parsedTiered = (try? JSONSerialization.jsonObject(with: tieredFinal.json) as? [[String: Any]]) ?? []
        let tieredTypes = parsedTiered.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }
        check(tieredTypes == ["css-display-none", "ignore-previous-rules", "css-display-none", "ignore-previous-rules", "ignore-previous-rules", "block"]
              && ((parsedTiered[3]["trigger"] as? [String: Any])?["if-domain"] as? [String]) == ["*site.com"],
              "tiered cosmetic ignore lands after SpecificHide")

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

    // MARK: - AdGuard Extra host manifest

    private static func testAdGuardExtraHostManifest() async throws {
        let manifestJSON = """
        {
          "schemaVersion": 1,
          "sourceURL": "https://userscripts.adtidy.org/release/adguard-extra/1.0/adguard-extra.user.js",
          "version": "1.1.41",
          "scriptSha256": "28ed470a8031b04dc058092f05b5c0dd038b23e2240ac17214c1b00dfd9b69e7",
          "hosts": ["facebook.com", "*.kinopoisk.ru", "*.bbc.co.uk", "*.sub.example.org", "twitch.tv", "overlap.example"],
          "tinyShieldDomains": ["1000logos.net", "overlap.example"]
        }
        """
        let manifestData = Data(manifestJSON.utf8)
        guard let manifest = AdGuardExtraHostManifest.decode(data: manifestData) else { check(false, "manifest decode failed"); return }
        check(manifest.matchesVersion("1.1.41") && !manifest.matchesVersion("1.1.42"), "manifest version match")

        let extraCases: [(String, Bool)] = [
            ("facebook.com", true), ("www.facebook.com", true), ("WWW.Facebook.COM.", true), ("sub.facebook.com", false),
            ("hd.kinopoisk.ru", true), ("a.b.kinopoisk.ru", true), ("news.bbc.co.uk", true), ("a.b.bbc.co.uk", true),
            ("bbc.co.uk", true), ("www.bbc.co.uk", true), ("evilbbc.co.uk", false), ("other.co.uk", false),
            ("x.sub.example.org", true), ("sub.example.org", true), ("other.example.org", false), ("example.org", false),
        ]
        for (host, expected) in extraCases { check(manifest.matchesExtraHost(host) == expected, "matchesExtraHost(\(host))") }
        check(manifest.matchesTinyShieldHost("1000logos.net") && manifest.matchesTinyShieldHost("sub.1000logos.net")
              && !manifest.matchesTinyShieldHost("apple.com"), "matchesTinyShieldHost")

        try await withTempDir("ag-extra-manifest") { root in
            let scriptsDir = root.appendingPathComponent("userscripts", isDirectory: true)
            let dataDir = root.appendingPathComponent("data", isDirectory: true)
            let remoteDir = root.appendingPathComponent("remote", isDirectory: true)
            try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
            defer {
                UserScriptManager.scriptsDirectoryOverrideForTesting = nil
                UserScriptManager.adGuardExtraHostManifestURLOverrideForTesting = nil
                UserScriptManager.skipsStartupDownloadsForTesting = false
            }
            UserScriptManager.scriptsDirectoryOverrideForTesting = scriptsDir
            UserScriptManager.skipsStartupDownloadsForTesting = true

            let dataManager = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: dataDir)
            await dataManager.loadData()
            let manager = UserScriptManager.makeIsolatedForTesting(dataManager: dataManager)
            await manager.waitUntilReady()
            guard let adGuardExtra = manager.userScripts.first(where: { $0.name == "AdGuard Extra" }),
                  let tinyShield = manager.userScripts.first(where: { $0.name == "tinyShield" }),
                  let vaft = manager.userScripts.first(where: { $0.name == "TwitchAdSolutions (vaft)" }) else {
                check(false, "missing built-in scripts"); return
            }
            func writeScript(_ script: UserScript, _ source: String) throws {
                try source.write(to: scriptsDir.appendingPathComponent("\(script.id.uuidString).user.js"), atomically: true, encoding: .utf8)
            }
            try writeScript(adGuardExtra, "// ==UserScript==\n// @name AdGuard Extra\n// @version 1.1.41\n// @match *://*/*\n// ==/UserScript==\nvoid 0;\n")
            try writeScript(tinyShield, "// ==UserScript==\n// @name tinyShield\n// @version 4.1.0\n// @match *://1000logos.net/*\n// @match *://*.1000logos.net/*\n// @match *://overlap.example/*\n// @match *://*.overlap.example/*\n// ==/UserScript==\nvoid 0;\n")
            try writeScript(vaft, "// ==UserScript==\n// @name TwitchAdSolutions (vaft)\n// @version 1.0.0\n// @match *://twitch.tv/*\n// @match *://*.twitch.tv/*\n// ==/UserScript==\nvoid 0;\n")

            await manager.setUserScript(tinyShield, isEnabled: false)
            await manager.setUserScript(tinyShield, isEnabled: true)
            await manager.setUserScript(adGuardExtra, isEnabled: true)
            await manager.refreshFromDiskForExecution()

            @MainActor func names(_ url: String) -> Set<String> { Set(manager.getEnabledUserScriptsForURL(url).map(\.name)) }
            @MainActor func pageNames(_ url: String) -> Set<String> { Set(manager.pageUserScripts(for: url).map(\.script.name)) }

            check(names("https://apple.com/").contains("AdGuard Extra"), "missing manifest falls back to *://*/*")
            let revBefore = manager.payloadMutationRevision
            let remoteFile = remoteDir.appendingPathComponent("adguard-extra-hosts.json")
            try manifestData.write(to: remoteFile, options: .atomic)
            UserScriptManager.adGuardExtraHostManifestURLOverrideForTesting = remoteFile
            check(await manager.refreshAdGuardExtraHostManifestIfNeeded() && manager.payloadMutationRevision != revBefore, "manifest refresh advances revision")
            check(!(await manager.refreshAdGuardExtraHostManifestIfNeeded()), "matching cached manifest skips refetch")

            check(!names("https://apple.com/").contains("AdGuard Extra") && !pageNames("https://apple.com/").contains("AdGuard Extra"), "unrelated host skips AdGuard Extra")
            check(names("https://www.facebook.com/").contains("AdGuard Extra") && names("https://hd.kinopoisk.ru/film/1").contains("AdGuard Extra"), "manifest hosts run AdGuard Extra")
            check(names("https://1000logos.net/") == ["tinyShield"], "tinyShield-only host")
            check(names("https://overlap.example/") == ["AdGuard Extra"], "overlap suppresses duplicate tinyShield")

            _ = await manager.setUserScript(withId: adGuardExtra.id, disabledOnHost: "overlap.example", disabled: true)
            check(names("https://overlap.example/") == ["tinyShield"], "disabling AdGuard Extra restores tinyShield")
            _ = await manager.setUserScript(withId: adGuardExtra.id, disabledOnHost: "overlap.example", disabled: false)

            await manager.setUserScript(vaft, isEnabled: true)
            await manager.refreshFromDiskForExecution()
            check(names("https://www.twitch.tv/test") == ["TwitchAdSolutions (vaft)"], "VAFT suppresses AdGuard Extra on Twitch")
            await manager.setUserScript(vaft, isEnabled: false)
            await manager.refreshFromDiskForExecution()
            check(names("https://www.twitch.tv/test").contains("AdGuard Extra"), "Twitch runs AdGuard Extra when VAFT off")

            await manager.setUserScript(tinyShield, isEnabled: false)
            await manager.refreshFromDiskForExecution()
            check(names("https://sub.1000logos.net/logo").contains("AdGuard Extra")
                  && names("https://facebook.com/").contains("AdGuard Extra")
                  && !names("https://apple.com/").contains("AdGuard Extra"), "standalone tinyShield off delegates domains to AdGuard Extra")

            let mismatched = manifestJSON.replacingOccurrences(of: "\"1.1.41\"", with: "\"1.1.40\"")
            try Data(mismatched.utf8).write(to: scriptsDir.appendingPathComponent(AdGuardExtraHostManifest.fileName), options: .atomic)
            check(names("https://apple.com/").contains("AdGuard Extra"), "version mismatch falls back to *://*/*")
        }
    }

    private static func testBlockingStateEngineTimestampAndCosmeticFiltering() async throws {
        func send(_ message: [String: Any]) async -> [String: Any] {
            await withCheckedContinuation { cont in
                WebExtensionRequestHandler.respond(to: message) { cont.resume(returning: $0 as? [String: Any] ?? [:]) }
            }
        }
        try await withTempDir("blocking-state-meta") { root in
            let container = root.appendingPathComponent("container", isDirectory: true)
            let data = root.appendingPathComponent("data", isDirectory: true)
            try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
            defer {
                BlockingPauseStore.setPausedComponents([])
                WebExtensionRequestHandler.dataManagerOverrideForTesting = nil
            }

            check(FilterEngineStore.currentTimestamp(groupIdentifier: GroupIdentifier.shared.value, containerURL: container) == 0,
                  "currentTimestamp is 0 before engine publish")
            try FilterEngineStore.publish(runtimeRules: "example.com##.ad", groupIdentifier: GroupIdentifier.shared.value, containerURL: container)
            let publishedTimestamp = FilterEngineStore.currentTimestamp(groupIdentifier: GroupIdentifier.shared.value, containerURL: container)
            check(publishedTimestamp > 0, "currentTimestamp returns published snapshot timestamp")

            let extData = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: data)
            await extData.loadData()
            await extData.setFilterDisabledDomains(["disabled.example"])
            _ = await extData.saveDataImmediately()
            WebExtensionRequestHandler.dataManagerOverrideForTesting = extData

            let active = await send(["action": "getBlockingState", "host": "example.com"])
            check(active["disabled"] as? Bool == false && active["paused"] as? Bool == false,
                  "getBlockingState reports active host")
            check((active["engineTimestamp"] as? Int64).map { $0 >= 0 } == true,
                  "getBlockingState includes numeric engineTimestamp")
            check(active["cosmeticFiltering"] is Bool,
                  "getBlockingState includes cosmeticFiltering flag")

            let disabled = await send(["action": "getBlockingState", "host": "disabled.example"])
            check(disabled["disabled"] as? Bool == true,
                  "getBlockingState reports filter-disabled host")
        }
    }
}
