import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}
@main
struct SiteComponentDisablePolicyTest {
    @MainActor
    static func main() async {
        let master = ["example.com"]
        let filterOnly = ["filter-only.test"]
        let effective = DisabledSitesNormalizer.effectiveFilterDisabledDomains(master: master, filterOnly: filterOnly)

        check(HostMatcher.isHostDisabled(host: "www.example.com", disabledSites: master), "master subdomain should be disabled")
        check(HostMatcher.isHostDisabled(host: "example.com", disabledSites: effective), "master domain should bypass filtering")
        check(effective.contains("filter-only.test"), "filter-only domain should be effective for filtering")
        check(!HostMatcher.isHostDisabled(host: "filter-only.test", disabledSites: master), "filter-only domain must not be globally disabled")
        check(HostMatcher.isHostDisabled(host: "sub.filter-only.test", disabledSites: effective), "filter-only subdomain should bypass filtering")
        check(HostMatcher.isHostDisabled(host: "  WWW.Example.COM \n", disabledSites: ["", " example.com "]), "host matcher normalizes whitespace and case")
        check(!HostMatcher.isHostDisabled(host: "notexample.com", disabledSites: master), "dot boundary is required for subdomain matching")
        check(!HostMatcher.isHostDisabled(host: "   ", disabledSites: master), "empty host is never disabled")
        check(HostMatcher.isHostDisabled(host: "sub.bücher.example", disabledSites: ["BÜCHER.example"]), "unicode host matching preserves casefolding and dot boundary")
        check(!HostMatcher.isHostDisabled(host: "notbücher.example", disabledSites: ["bücher.example"]), "unicode host requires dot boundary")
        check(HostMatcher.isHostDisabled(host: "sub.cafe\u{0301}.example", disabledSites: ["caf\u{00E9}.example"]), "unicode host matching preserves canonical equivalence")

        // #870: an autoplay exception covers subdomains; the closest entry wins.
        let override = { (host: String) in
            HostMatcher.override(host: host, allowedSites: ["bandcamp.com", "x.blocked.test"], blockedSites: ["loud.bandcamp.com", "blocked.test"])
        }
        check(override("artist.bandcamp.com") == true, "autoplay exception should cover artist subdomains")
        check(override("loud.bandcamp.com") == false, "more specific blocked entry should win")
        check(override("x.blocked.test") == true, "more specific allowed entry should win")
        check(override("notbandcamp.com") == nil, "suffix without a dot boundary must not match")
        check(HostMatcher.override(host: "a.b.test", allowedSites: ["b.test"], blockedSites: ["b.test"]) == false, "blocked wins a tie")

        check(override("https://artist.bandcamp.com/") == true, "URL inputs keep their normalized host semantics")
        check(HostMatcher.override(host: "a.b.test", allowedSites: [" B.TEST "], blockedSites: ["b.test"]) == false, "normalization must precede specificity comparison")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let manager = ProtobufDataManager.makeIsolatedForTesting(
            dataDirectoryURL: directory
        )
        _ = await manager.setNoAutoplayEnabled(true)
        _ = await manager.setAutoplayAllowed(true, onHost: "*.bandcamp.com")
        check(manager.isNoAutoplayEnabled, "site exception must leave global No Autoplay enabled")
        check(manager.isAutoplayAllowed(onHost: "artist.bandcamp.com"), "persisted parent exception covers artists")
        check(!manager.isAutoplayAllowed(onHost: "other.test"), "unrelated hosts keep the global policy")
        _ = await manager.setAutoplayAllowed(false, onHost: "artist.bandcamp.com")
        check(manager.noAutoplayBlockedSites == ["artist.bandcamp.com"], "child can override an allowed parent")
        check(!manager.isAutoplayAllowed(onHost: "artist.bandcamp.com"), "child block overrides parent allow")
        check(manager.isAutoplayAllowed(onHost: "another.bandcamp.com"), "child override must not affect siblings")
        _ = await manager.setAutoplayAllowed(true, onHost: "artist.bandcamp.com")
        check(manager.noAutoplayBlockedSites.isEmpty, "returning to inherited policy removes child override")
        check(manager.noAutoplayAllowedSites == ["bandcamp.com"], "no redundant child allow entry")

        let reloaded = ProtobufDataManager.makeIsolatedForTesting(
            dataDirectoryURL: directory
        )
        _ = await reloaded.refreshFromDiskIfModified(forceRead: true)
        check(reloaded.isNoAutoplayEnabled, "global policy persists")
        check(reloaded.isAutoplayAllowed(onHost: "artist.bandcamp.com"), "wildcard exception survives reload")
        // A whole-site edit uses the existing preferences, including an empty zapper rule set.
        _ = await manager.setNoAutoplayEnabled(false)
        let host = "whole.test"
        await manager.setFilterDisabledDomains([host])
        check(!manager.areAllSiteComponentsDisabled(onHost: host), "filter-only must remain a mixed state")
        let disabled = await manager.setAllSiteComponentsDisabled(true, onHost: "https://WHOLE.test/path")
        check(disabled && manager.areAllSiteComponentsDisabled(onHost: host), "all components turn off together")
        check(manager.filterDisabledSites.contains(host), "Site Settings sees filtering off")
        check(manager.areUserScriptsDisabled(onHost: host), "Site Settings sees userscripts off")
        check(manager.isZapperDisabled(forHost: host), "zapper off persists without rules")
        check(manager.isAutoplayAllowed(onHost: host), "off preserves autoplay when globally allowed")
        // Issue #1175: toggling autoplay must not flip "wBlock on this site", and vice versa.
        _ = await manager.setAutoplayAllowed(false, onHost: host)
        check(manager.areAllSiteComponentsDisabled(onHost: host), "blocking autoplay on a disabled site must not re-enable wBlock on this site")
        _ = await manager.setAutoplayAllowed(true, onHost: host)
        check(manager.areAllSiteComponentsDisabled(onHost: host), "re-enabling autoplay preserves wBlock disabled state")
        _ = await manager.synchronizeZapperRules(forHost: host, rules: [])
        check(manager.areAllSiteComponentsDisabled(onHost: host), "empty browser sync must not re-enable zapper")
        await manager.setZapperRules(forHost: host, rules: [".ad"])
        check(manager.isZapperDisabled(forHost: host), "adding a selector preserves the site choice")
        await manager.deleteAllZapperRules(forHost: host)
        _ = await manager.synchronizeZapperRules(forHost: host, rules: [])
        check(manager.isZapperDisabled(forHost: host), "clearing selectors preserves the site choice")
        _ = await reloaded.refreshFromDiskIfModified(forceRead: true)
        check(reloaded.areAllSiteComponentsDisabled(onHost: host), "all-off state survives a disk reload")
        let enabled = await manager.setAllSiteComponentsDisabled(false, onHost: host)
        check(enabled && !manager.filterDisabledSites.contains(host), "on restores filtering")
        check(!manager.areUserScriptsDisabled(onHost: host) && !manager.isZapperDisabled(forHost: host), "on restores scripts and zapper")
        check(manager.isAutoplayAllowed(onHost: host), "on keeps autoplay allowed when globally off")
        check(!manager.isNoAutoplayEnabled, "combined switch does not change global autoplay")
        _ = await manager.setNoAutoplayEnabled(true)
        _ = await manager.setAllSiteComponentsDisabled(true, onHost: host)
        check(!manager.isAutoplayAllowed(onHost: host), "toggling wBlock off preserves autoplay blocking when globally on")
        _ = await manager.setAutoplayAllowed(true, onHost: host)
        check(manager.areAllSiteComponentsDisabled(onHost: host), "enabling autoplay on a disabled site keeps wBlock off")
        _ = await manager.setAllSiteComponentsDisabled(false, onHost: host)
        check(manager.isAutoplayAllowed(onHost: host), "toggling wBlock back on preserves per-site autoplay allow")
        _ = await manager.setAutoplayAllowed(false, onHost: host)
        check(!manager.areAllSiteComponentsDisabled(onHost: host), "blocking autoplay on an active site keeps wBlock on")
        _ = await manager.setNoAutoplayEnabled(false)
        _ = await manager.setAllSiteComponentsDisabled(true, onHost: "parent.test")
        _ = await manager.setAllSiteComponentsDisabled(false, onHost: "child.parent.test")
        check(!HostMatcher.isHostDisabled(host: "child.parent.test", disabledSites: manager.filterDisabledSites), "on clears inherited filtering exclusions")
        check(!manager.areUserScriptsDisabled(onHost: "child.parent.test"), "on clears inherited userscript exclusions")
        _ = await manager.setUserScriptsDisabled(true, onHost: "www.google.com")
        check(manager.areUserScriptsDisabled(onHost: "classroom.google.com"), "disabling userscripts on www.google.com covers subdomains")
        _ = await manager.setUserScriptsDisabled(false, onHost: "classroom.google.com")
        check(manager.areUserScriptsDisabled(onHost: "classroom.google.com"), "exact removal preserves parent domain entry")
        _ = await manager.setUserScriptsDisabled(false, onHost: "classroom.google.com", includingParents: true)
        check(!manager.areUserScriptsDisabled(onHost: "classroom.google.com"), "popup enable clears covering parent domain (#1220)")
        await manager.setZapperRules(forHost: host, rules: [".ad"])
        await manager.setZapperRulesDisabled(true, forHost: host)
        await manager.setWhitelistedDomains(["locked.test", "*.legacy.test", host])
        let locked = await manager.setAllSiteComponentsDisabled(false, onHost: host)
        check(!locked && manager.areAllSiteComponentsDisabled(onHost: host), "master whitelist stays locked by default")
        let inherited = await manager.setAllSiteComponentsDisabled(false, onHost: "child.locked.test", removingExactWhitelistEntry: true)
        check(!inherited, "Site Settings cannot remove an inherited whitelist entry")
        check(manager.disabledSites == [host, "legacy.test", "locked.test"].sorted(), "whitelist entries are saved normalized")
        let legacy = await manager.setAllSiteComponentsDisabled(false, onHost: "child.legacy.test")
        check(!legacy, "a wildcard whitelist entry locks its subdomains")
        let reenabled = await manager.setAllSiteComponentsDisabled(false, onHost: host, removingExactWhitelistEntry: true)
        check(reenabled && !manager.areAllSiteComponentsDisabled(onHost: host), "Site Settings can turn wBlock on again")
        check(manager.disabledSites == ["legacy.test", "locked.test"], "enabling removes only the site's own whitelist entry")
        check(manager.getActiveZapperRulesByHost()[host] == [".ad"], "enabling restores the saved Zapper rules")
        let invalid = await manager.setAllSiteComponentsDisabled(true, onHost: "")
        check(!invalid, "invalid host cannot save")
        check(manager.isAutoplayAllowed(onHost: "another.bandcamp.com"), "unrelated settings survive combined edits")
        let failingDirectory = directory.appendingPathComponent("blocked-store")
        let failing = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: failingDirectory)
        _ = await failing.setNoAutoplayEnabled(true)
        try! FileManager.default.removeItem(at: failingDirectory)
        try! Data().write(to: failingDirectory)
        let failedSave = await failing.setAllSiteComponentsDisabled(true, onHost: "failure.test")
        check(!failedSave, "unwritable storage must report failure")
        check(failing.filterDisabledSites.isEmpty && !failing.areUserScriptsDisabled(onHost: "failure.test"), "failed write cannot change filtering or scripts")
        check(!failing.isZapperDisabled(forHost: "failure.test") && !failing.isAutoplayAllowed(onHost: "failure.test"), "failed write cannot change zapper or autoplay")
        print("site component disable policy passed")
    }
}
