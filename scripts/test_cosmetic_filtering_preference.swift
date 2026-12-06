import Foundation
import wBlockCoreService

@main
struct CosmeticFilteringPreferenceTests {
    static func main() {
        func require(_ condition: Bool, _ message: String) {
            guard condition else {
                fputs("FAIL: \(message)\n", stderr)
                exit(1)
            }
        }

        require(CosmeticFilteringPreference.Sites(includesGeneric: false) != .all, "generic off must change cache identity")
        let decoded = try? JSONDecoder().decode(CosmeticFilteringPreference.Sites.self, from: Data(#"{"excludedSites":[]}"#.utf8))
        require(decoded == .all, "older saved scopes must decode with generic rules on")

        // The master switch and site mode are independent; both lists survive.
        let group = "test.cosmetic.\(UUID().uuidString)"
        CosmeticFilteringPreference.setSites(.init(selectedSites: ["a.com"], excludedSites: ["b.com"]), groupIdentifier: group)
        CosmeticFilteringPreference.setEnabled(true, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"]),
                "on must honor selected-sites mode")
        var saved = CosmeticFilteringPreference.sites(groupIdentifier: group)
        saved.onlySelectedSites = false
        CosmeticFilteringPreference.setSites(saved, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(excludedSites: ["b.com"]),
                "all-sites mode must ignore the saved selection")
        require(CosmeticFilteringPreference.sites(groupIdentifier: group).selectedSites == ["a.com"],
                "switching modes must retain selected sites")
        saved = CosmeticFilteringPreference.sites(groupIdentifier: group)
        require(!saved.onlySelectedSites, "all-sites mode must survive reloading")
        saved.onlySelectedSites = true
        CosmeticFilteringPreference.setSites(saved, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"]),
                "returning to selected mode must restore the saved selection")
        require(CosmeticFilteringPreference.sites(groupIdentifier: group).excludedSites == ["b.com"],
                "switching modes must retain excluded sites")
        CosmeticFilteringPreference.setEnabled(false, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"]),
                "off must keep explicitly included selected sites active")
        require(CosmeticFilteringPreference.isEnabled(onHost: "a.com", groupIdentifier: group),
                "included site must stay active when global cosmetic filtering is off")
        require(!CosmeticFilteringPreference.isEnabled(onHost: "other.com", groupIdentifier: group),
                "non-included site must stay off when global cosmetic filtering is off")
        require(CosmeticFilteringPreference.overrideState(onHost: "a.com", groupIdentifier: group) == .included,
                "included site must report .included when global is off")
        require(CosmeticFilteringPreference.overrideState(onHost: "b.com", groupIdentifier: group) == .dormant,
                "excluded site must report .dormant when global is off")
        CosmeticFilteringPreference.setEnabled(true, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: ["a.com"]),
                "re-enabling must restore the selected scope")
        var empty = CosmeticFilteringPreference.Sites(selectedSites: [], excludedSites: ["b.com"], includesGeneric: false)
        empty.onlySelectedSites = true
        CosmeticFilteringPreference.setSites(empty, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: [], includesGeneric: false),
                "empty selected mode must apply nowhere and preserve generic preference")
        empty.onlySelectedSites = false
        CosmeticFilteringPreference.setSites(empty, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(excludedSites: ["b.com"], includesGeneric: false),
                "changing mode must preserve generic preference")
        CosmeticFilteringPreference.setEnabled(false, groupIdentifier: group)
        CosmeticFilteringPreference.setSites(.all, groupIdentifier: group)
        require(CosmeticFilteringPreference.effectiveSites(groupIdentifier: group) == .init(selectedSites: []),
                "off with no selected sites must apply nowhere")
        let cleared = CosmeticFilteringPreference.clearingOverride(
            sites: .init(selectedSites: ["a.com"], excludedSites: ["b.com"]),
            onHost: "a.com"
        )
        require((cleared.selectedSites ?? []).isEmpty && cleared.excludedSites == ["b.com"],
                "clearingOverride must remove only the target host")

        // Adding a per-site include from Sites.all while globally off must keep all-sites mode
        // when global cosmetic filtering is turned back on.
        let includedFromAll = CosmeticFilteringPreference.updating(
            sites: .all,
            enabled: true,
            onHost: "youtube.com",
            globalEnabled: false
        )
        require(!includedFromAll.onlySelectedSites,
                "adding an include from Sites.all while globally off must preserve all-sites mode")
        require(CosmeticFilteringPreference.isEnabled(onHost: "youtube.com", isEnabled: false, sites: includedFromAll)
                && !CosmeticFilteringPreference.isEnabled(onHost: "other.com", isEnabled: false, sites: includedFromAll),
                "included site must run alone while globally off")
        require(CosmeticFilteringPreference.isEnabled(onHost: "other.com", isEnabled: true, sites: includedFromAll),
                "turning global cosmetic filtering back on must re-enable other sites")

        // Per-site matching (exact, subdomain, TLD wildcard) and toggle helpers.
        require(CosmeticFilteringPreference.matchesHost("sub.example.com", entries: ["example.com"]),
                "parent domain must match subdomain")
        require(!CosmeticFilteringPreference.matchesHost("notexample.com", entries: ["example.com"]),
                "dot boundary is required for exact domain match")
        require(CosmeticFilteringPreference.matchesHost("amazon.com", entries: ["amazon.*"]),
                "name.* wildcard must match root domain")
        require(CosmeticFilteringPreference.matchesHost("www.amazon.co.uk", entries: ["amazon.*"]),
                "name.* wildcard must match country TLDs")
        require(CosmeticFilteringPreference.matchesHost("a.b.amazon.de", entries: ["amazon.*"]),
                "name.* wildcard must match nested subdomains")
        require(CosmeticFilteringPreference.matchesHost("www.foo.amazon.co.uk", entries: ["foo.amazon.*"]),
                "multi-label name.* wildcard must match subdomains and country TLDs")
        require(!CosmeticFilteringPreference.matchesHost("notamazon.com", entries: ["amazon.*"]),
                "name.* wildcard must not match unrelated prefix")
        require(!CosmeticFilteringPreference.matchesHost("amazon", entries: ["amazon.*"]),
                "name.* wildcard must require a TLD label")
        require(!CosmeticFilteringPreference.matchesHost("sub.amazon", entries: ["amazon.*"]),
                "name.* wildcard must not match a trailing label without TLD")
        require(CosmeticFilteringPreference.matchesHost("https://WWW.Amazon.CO.JP/dp/1", entries: [" AMAZON.* "]),
                "name.* wildcard must handle un-normalized host and entry inputs")
        require(CosmeticFilteringPreference.matchesHost("192.168.1.10", entries: ["192.168.1.10"]),
                "IPv4 entries must still match via fallback normalization")
        require(!CosmeticFilteringPreference.matchesHost("example.com", entries: ["bad host", ".*"]),
                "invalid entries must be ignored")
        require(CosmeticFilteringPreference.matchesHost("example.com", entries: ["www.example.com"]),
                "www.-prefixed entries must still normalize via fallback")
        require(CosmeticFilteringPreference.matchesHost("sub.example.com", entries: ["www.example.com"]),
                "www.-prefixed entries must match sibling subdomains after normalization")
        require(!CosmeticFilteringPreference.matchesHost("www.example.com", entries: ["www.*"]),
                "www.-prefixed host must still normalize before wildcard matching")
        require(HostMatcher.matches(host: "sub.example.com", domain: "example.com"),
                "HostMatcher.matches must match subdomains")
        require(HostMatcher.matches(host: "  WWW.Example.COM ", domain: " example.com "),
                "HostMatcher.matches must trim and match ASCII case-insensitively")
        require(!HostMatcher.matches(host: "notexample.com", domain: "example.com"),
                "HostMatcher.matches must enforce dot boundary")

        var allMode = CosmeticFilteringPreference.Sites(selectedSites: ["keep.com"], excludedSites: ["example.com"], includesGeneric: false)
        allMode.onlySelectedSites = false
        let reEnabled = CosmeticFilteringPreference.updating(sites: allMode, enabled: true, onHost: "sub.example.com")
        require(reEnabled.excludedSites.isEmpty, "enabling subdomain must clear parent exclusion")
        require(reEnabled.selectedSites == ["keep.com"] && !reEnabled.includesGeneric && !reEnabled.onlySelectedSites,
                "toggling in all-sites mode must preserve selected list, generic setting, and mode")
        let disabledAgain = CosmeticFilteringPreference.updating(sites: reEnabled, enabled: false, onHost: "sub.example.com")
        require(disabledAgain.excludedSites == ["sub.example.com"], "disabling must record normalized host")

        let fastExcluded = CosmeticFilteringPreference.fastPathDisabledSites(
            isEnabled: true, sites: disabledAgain, compiledSites: .all
        )
        require(fastExcluded == ["sub.example.com"], "fast-path must emit newly excluded site")
        require(CosmeticFilteringPreference.fastPathDisabledSites(
            isEnabled: true, sites: disabledAgain, compiledSites: disabledAgain
        ).isEmpty, "fast-path must not duplicate already-compiled exclusions")
        require(!CosmeticFilteringPreference.requiresFullApply(enablingHost: "sub.example.com", compiledSites: .all),
                "re-enabling a site compiled as allowed must not require full apply")
        require(CosmeticFilteringPreference.requiresFullApply(enablingHost: "sub.example.com", compiledSites: disabledAgain),
                "enabling a site stripped at compile time must require full apply")

        // ContentBlockerService must inject cosmetic-only ignore rules right after leading css-display-none
        // rules and before any network rule, skipping blockers without cosmetic hides.
        let mixedBase = Data("""
        [{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".ad"}},{"trigger":{"url-filter":"ads\\\\.js"},"action":{"type":"block"}}]
        """.utf8)
        let mixedFinal = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: mixedBase,
            disabledSites: ["full-off.com"],
            cosmeticDisabledSites: ["cosmetic-off.com", "full-off.com"]
        )
        require(mixedFinal.ruleCount == 4 && mixedFinal.truncatedRuleCount == 0,
                "expected 2 base + 1 cosmetic ignore + 1 full-site ignore (deduplicated)")
        let parsedMixed = (try? JSONSerialization.jsonObject(with: mixedFinal.json) as? [[String: Any]]) ?? []
        require(parsedMixed.count == 4, "finalized JSON must remain a valid 4-rule array")
        let actionTypes = parsedMixed.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }
        require(actionTypes == ["css-display-none", "ignore-previous-rules", "block", "ignore-previous-rules"],
                "cosmetic ignore must sit after css-display-none and before network block; got \(actionTypes)")
        let cosmeticTrigger = parsedMixed[1]["trigger"] as? [String: Any]
        require((cosmeticTrigger?["resource-type"] as? [String]) == ["document"]
                && (cosmeticTrigger?["if-domain"] as? [String]) == ["*cosmetic-off.com"],
                "cosmetic ignore must scope to document loads on cosmetic-off.com")

        // When GenericHideException sits between GenericHide and SpecificHide,
        // per-site cosmetic ignore rules must still land after SpecificHide and before blocks.
        let tieredBase = Data("""
        [{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":".g"}},{"trigger":{"url-filter":".*","if-domain":["*ghide.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":".*","resource-type":["document"],"if-domain":["*site.com"]},"action":{"type":"css-display-none","selector":".s"}},{"trigger":{"url-filter":".*","if-domain":["*ehide.com"]},"action":{"type":"ignore-previous-rules"}},{"trigger":{"url-filter":"ads\\\\.js"},"action":{"type":"block"}}]
        """.utf8)
        let tieredFinal = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: tieredBase,
            disabledSites: [],
            cosmeticDisabledSites: ["site.com"]
        )
        let parsedTiered = (try? JSONSerialization.jsonObject(with: tieredFinal.json) as? [[String: Any]]) ?? []
        let tieredActions = parsedTiered.compactMap { ($0["action"] as? [String: Any])?["type"] as? String }
        require(tieredActions == ["css-display-none", "ignore-previous-rules", "css-display-none", "ignore-previous-rules", "ignore-previous-rules", "block"],
                "cosmetic ignore must land after SpecificHide and before network block; got \(tieredActions)")
        let tieredCosmeticTrigger = parsedTiered[3]["trigger"] as? [String: Any]
        require((tieredCosmeticTrigger?["if-domain"] as? [String]) == ["*site.com"],
                "cosmetic ignore for site.com must immediately follow SpecificHide")

        let networkOnlyBase = Data("""
        [{"trigger":{"url-filter":"ads\\\\.js"},"action":{"type":"block"}}]
        """.utf8)
        let networkOnlyFinal = ContentBlockerService.finalizeContentBlockerJSON(
            baseJSON: networkOnlyBase,
            disabledSites: [],
            cosmeticDisabledSites: ["cosmetic-off.com"]
        )
        require(networkOnlyFinal.ruleCount == 1 && networkOnlyFinal.json == networkOnlyBase,
                "blockers without leading css-display-none rules must stay untouched")

        UserDefaults().removePersistentDomain(forName: group)

        print("PASS: cosmetic filtering preference")
    }
}
