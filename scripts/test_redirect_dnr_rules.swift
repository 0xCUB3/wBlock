import Foundation
#if canImport(WebKit)
import WebKit
#endif

@main
struct RedirectDNRRuleTests {
    static func main() throws {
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
        let lines = RemoveParamDNRRuleGenerator.extractRedirectLines(from: list + "\n||unrelated.example^\n")
        expect(!lines.contains("unrelated.example"), "extraction keeps only related blocks")
        expect(lines.contains("||blocked.example^"), "extraction keeps the dependency block")

        let generated = RemoveParamDNRRuleGenerator.generateRules(
            from: "", redirectSources: [lines], disabledSites: ["off.example"]
        )
        let redirects = generated.rules.filter { $0.action.redirect?.extensionPath != nil }
        let byFilter = Dictionary(redirects.map { ($0.condition.urlFilter ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        expectEqual(Set(byFilter.keys), ["||ads.example/tag.js", "||cdn.example/a.js", "||api.example/x", "||blocked.example/sdk.js", "||gpt.example/gpt.js", "||scoped.example/s.js"], "supported directives only")
        expectEqual(generated.summary.resourceRedirectRules, 6, "summary counts redirects")
        let gpt = byFilter["||gpt.example/gpt.js"]!
        expectEqual(gpt.condition.excludedDomains, ["elsewhere.example", "news.example"], "domain-scoped exceptions are subtracted")
        expectEqual(RemoveParamDNRRuleGenerator.carveOutLine(for: gpt), "@@||gpt.example/gpt.js$script,domain=~elsewhere.example|~news.example,important", "carve-out keeps the subtraction")
        expectEqual(byFilter["||scoped.example/s.js"]!.condition.domains, ["b.example"], "excepted inclusion removed")
        expectEqual(byFilter["||scoped.example/s.js"]!.condition.excludedDomains, nil, "never both domains and excludedDomains")

        let ads = byFilter["||ads.example/tag.js"]!
        expectEqual(ads.action.redirect?.extensionPath, "/redirects/noopjs.js", "token resolves to bundled path")
        expectEqual(ads.condition.domains, ["site.example"], "wildcard TLD inclusion dropped, rest kept")
        expectEqual(ads.condition.resourceTypes, ["script"], "explicit type")
        expectEqual(ads.priority, 15_000, "normal priority")
        expectEqual(byFilter["||cdn.example/a.js"]!.condition.resourceTypes, ["script", "xmlhttprequest"], "typeless js narrowed")
        expectEqual(byFilter["||api.example/x"]!.action.redirect?.extensionPath, "/redirects/nooptext.txt", "text stand-in")
        expectEqual(byFilter["||api.example/x"]!.priority, 15_100, "important priority")

        expectEqual(
            RemoveParamDNRRuleGenerator.carveOutLine(for: ads),
            "@@||ads.example/tag.js$script,domain=site.example,important",
            "carve-out mirrors the DNR condition"
        )

        let offAllow = generated.rules.first { $0.priority == 20_000 && $0.condition.domains == ["off.example"] }
        expect(offAllow != nil && offAllow!.condition.resourceTypes == nil, "disabled site allows every subresource")

        let now = Date()
        let good = RemoveParamDNRRuleGenerator.RedirectStatus(installedRedirects: 4, hostAccess: true, privateAccess: true, reportedAt: now)
        expect(RemoveParamDNRRuleGenerator.carveOutsAllowed(status: good, redirectCount: 4, now: now), "healthy status allows carve-outs")
        var bad = good; bad.hostAccess = false
        expect(!RemoveParamDNRRuleGenerator.carveOutsAllowed(status: bad, redirectCount: 4, now: now), "no host access")
        bad = good; bad.privateAccess = nil
        expect(!RemoveParamDNRRuleGenerator.carveOutsAllowed(status: bad, redirectCount: 4, now: now), "unknown private access")
        bad = good; bad.installedRedirects = 3
        expect(!RemoveParamDNRRuleGenerator.carveOutsAllowed(status: bad, redirectCount: 4, now: now), "fewer installed than planned")
        expect(!RemoveParamDNRRuleGenerator.carveOutsAllowed(status: good, redirectCount: 4, now: now.addingTimeInterval(4 * 86_400)), "stale report")
        expect(!RemoveParamDNRRuleGenerator.carveOutsAllowed(status: nil, redirectCount: 4, now: now), "never reported")

        plainExceptions()
        uriTransformRules()
        try savedRules()
        print("redirect DNR rule tests passed")
    }

    typealias Rule = RemoveParamDNRRuleGenerator.DeclarativeRule

    /// Redirect rules resolved from `lists`, each extracted as its own list, by URL filter.
    static func redirects(_ lists: String...) -> [String: Rule] {
        let sources = lists.map { RemoveParamDNRRuleGenerator.extractRedirectLines(from: $0) }
        let rules = RemoveParamDNRRuleGenerator.generateRules(from: "", redirectSources: sources).rules
        return Dictionary(
            rules.filter { $0.action.redirect?.extensionPath != nil }.map { ($0.condition.urlFilter ?? "", $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// A blocking exception stops the redirect of the requests it covers, and nothing else.
    static func plainExceptions() {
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
        let kept = RemoveParamDNRRuleGenerator.extractRedirectLines(from: exceptions)
        expect(kept.contains("@@||cdn.example^\n"), "extraction keeps an exception from a list with no redirect")
        expect(!kept.contains("elemhide") && !kept.contains("csp"), "extraction drops exceptions from other than blocking")

        let rules = redirects(directives, exceptions, "@@||revived.example^$script,badfilter")
        expectEqual(Set(rules.keys), [
            "||media.example/audio/", "||media.example/mp3/", "||ads.media.example^", "||tags.example/gpt.js",
            "||typeless.example/a.js", "||party.example/t.js", "||adhost.example/tag.js",
            "||static.site.example/app.js", "||firm.example/x.js", "||revived.example/x.js",
            "||cosmetic.example/x.js", "||wide.example^", "||wild.example/v2/other.js",
        ], "exceptions drop only the directives they cover")
        expectEqual(redirects(directives).count, 17, "every directive resolves without the exceptions")
        expectEqual(redirects(directives)["||media.example/audio/"]!.condition.resourceTypes, ["media"], "the media directive resolves without its exception")
        expectEqual(rules["||media.example/audio/"]!.condition.resourceTypes, ["script"], "a media exception leaves the script directive")

        let tags = rules["||tags.example/gpt.js"]!
        expectEqual(tags.condition.excludedDomains, ["news.example"], "a scoped exception is subtracted")
        expectEqual(RemoveParamDNRRuleGenerator.carveOutLine(for: tags), "@@||tags.example/gpt.js$script,domain=~news.example,important", "the carve-out leaves the excepted site blocked")
        expectEqual(rules["||typeless.example/a.js"]!.condition.resourceTypes, ["xmlhttprequest"], "an excepted type is removed")
        expectEqual(rules["||party.example/t.js"]!.condition.domainType, "firstParty", "an excepted party is removed")
        expectEqual(rules["||adhost.example/tag.js"]!.condition.excludedDomains, nil, "a first-party exception leaves another site's host")
        expectEqual(rules["||adhost.example/tag.js"]!.condition.resourceTypes, ["script"], "a site the condition cannot name is not taken as every site")
        expectEqual(rules["||static.site.example/app.js"]!.condition.excludedDomains, ["site.example"], "a first-party exception covers the site's own host")
        expectEqual(rules["||firm.example/x.js"]!.priority, 15_100, "important outranks an exception")

        let js = "||cdn.example/a.js$redirect=noopjs"
        func unchanged(_ directive: String, _ exception: String, _ message: String) {
            expectEqual(redirects(directive, exception), redirects(directive), message)
        }
        unchanged(js, "@@||cdn.example^$domain=~keep.example", "negative site scope is not global")
        unchanged(js, "@@||cdn.example^$domain=site.example|~keep.site.example", "mixed site scope is not widened")
        unchanged(js, "@@||cdn.example^$script,domain=site.example", "scoped partial type leaves other types intact")
        unchanged("foo$redirect=noopjs", "@@*$1p,domain=site.example", "unknown host does not widen scoped party")
        unchanged(js, "@@||cdn.example^$script,1p", "partial type and party do not remove other parties")
        unchanged("||cdn.example/audio$media,redirect=noop-1s.mp4", "@@||cdn.example/audio^$media", "separator does not cover a URL prefix")
        unchanged("||cdn.example^x$script,redirect=noopjs", "@@||cdn.example/x$script", "literal separator does not cover separator wildcard")
        unchanged("||cdn.example/audio/$media,redirect=noop-1s.mp4", "@@||cdn.example/Audio/$media,match-case", "case-sensitive exception is not widened")
        unchanged("||cdn.example/a.js$script,redirect=noopjs,domain=example.com", "@@||cdn.example^$script,domain=sub.example.com", "partial site subtraction preserves the parent scope")

        // Narrower plain exceptions against catch-all or host-wide redirects emit
        // higher-priority DNR `allow` rules so excepted media/scripts are not redirected.
        let imdbList = """
        *$media,redirect=noopmp3-0.1s,domain=imdb.com,3p
        @@||media-imdb.com^$media,domain=imdb.com
        @@||d28julafmv4ekl.cloudfront.net/*.mp3?$media,domain=imdb.com
        ||wide.example^$script,redirect=noopjs
        @@||wide.example/keep.js$script
        @@||sub.wide.example^$script
        ||firm-wide.example^$script,redirect=noopjs,important
        @@||firm-wide.example/ignored.js$script
        @@||firm-wide.example/allowed.js$script,important
        """
        let imdbExtracted = RemoveParamDNRRuleGenerator.extractRedirectLines(from: imdbList)
        let imdbGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", redirectSources: [imdbExtracted])
        let allows = imdbGenerated.rules.filter { $0.action.type == "allow" }
        let allowByFilter = Dictionary(allows.map { ($0.condition.urlFilter ?? "", $0) }, uniquingKeysWith: { a, _ in a })
        let imdbAllow = allowByFilter["||media-imdb.com^"]
        expect(imdbAllow != nil, "IMDb trailer host exception must emit a DNR allow rule")
        expectEqual(imdbAllow?.priority, 15_050, "normal redirect allow sits above normal redirect")
        expectEqual(imdbAllow?.condition.domains, ["imdb.com"], "IMDb allow stays scoped to imdb.com")
        expectEqual(imdbAllow?.condition.resourceTypes, ["media"], "IMDb allow stays scoped to media")
        expectEqual(imdbAllow?.condition.domainType, "thirdParty", "IMDb allow inherits thirdParty scope")
        expect(allowByFilter["||d28julafmv4ekl.cloudfront.net/*.mp3?"] != nil, "IMDb cloudfront exception emits allow rule")
        expectEqual(allowByFilter["||wide.example/keep.js"]?.priority, 15_050, "narrow path exception emits allow rule")
        expectEqual(allowByFilter["||sub.wide.example^"]?.priority, 15_050, "subdomain exception emits allow rule")
        expect(allowByFilter["||firm-wide.example/ignored.js"] == nil, "non-important exception must not override important redirect")
        expectEqual(allowByFilter["||firm-wide.example/allowed.js"]?.priority, 15_150, "important exception emits allow rule above important redirect")
    }

    /// The saved rules honor the built-in compatibility exceptions, and a
    /// cache written before plain exceptions were extracted is rescanned.
    static func savedRules() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("redirect-dnr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try """
        ||scdn.co/audio/$media,redirect=noop-1s.mp4:10,domain=open.spotify.com
        ||scdn.co/mp3-ad/$media,redirect=noop-1s.mp4:10,domain=open.spotify.com
        ||adstudio-assets.scdn.co^$media,redirect=noop-1s.mp4:10,domain=open.spotify.com
        ||cdn.example/lib.js$script,redirect=noopjs
        @@||cdn.example^
        """.write(to: container.appendingPathComponent("Test.txt"), atomically: true, encoding: .utf8)
        let filter = FilterList(
            name: "Test", url: URL(string: "https://example.com/Test.txt")!, category: .ads, isSelected: true
        )
        func savedFilters(disabledSites: [String] = []) throws -> Set<String> {
            _ = try RemoveParamDNRRuleGenerator.saveRules(
                for: [filter], disabledSites: disabledSites, blockedCount: false,
                groupIdentifier: "unused", containerURL: container
            )
            let data = try Data(contentsOf: container.appendingPathComponent(RemoveParamDNRRuleGenerator.rulesFilename))
            return Set(try JSONDecoder().decode([Rule].self, from: data)
                .filter { $0.action.redirect?.extensionPath != nil }.compactMap(\.condition.urlFilter))
        }
        // Every Spotify ad redirect is excepted for open.spotify.com media, so none is saved.
        let expected: Set<String> = []
        expectEqual(try savedFilters(), expected, "compatibility exceptions stop the redirect of the audio they allow")

        // The cache as an earlier build left it: no format, and no plain exception.
        let cacheURL = container.appendingPathComponent("dnr-extraction-cache.json")
        var cache = try JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as! [String: [String: Any]]
        let lines = cache["Test.txt"]!["redirectLines"] as! String
        expect(lines.contains("@@||cdn.example^"), "the extraction cache holds the plain exception")
        cache["Test.txt"]!["redirectLines"] = lines.replacingOccurrences(of: "@@||cdn.example^\n", with: "")
        cache["Test.txt"]!["redirectFormat"] = nil
        try JSONSerialization.data(withJSONObject: cache).write(to: cacheURL)
        expectEqual(try savedFilters(disabledSites: ["off.example"]), expected, "an older extraction cache is rescanned")

        // Extraction format 2 (before `$uritransform` extraction) is invalidated and rescanned.
        let transformLine = "/^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/\n"
        try transformLine.write(to: container.appendingPathComponent("Test.txt"), atomically: true, encoding: .utf8)
        _ = try RemoveParamDNRRuleGenerator.saveRules(
            for: [filter], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: container
        )
        var staleTransformCache = try JSONSerialization.jsonObject(with: Data(contentsOf: cacheURL)) as! [String: [String: Any]]
        staleTransformCache["Test.txt"]!["redirectLines"] = ""
        staleTransformCache["Test.txt"]!["redirectFormat"] = 2
        try JSONSerialization.data(withJSONObject: staleTransformCache).write(to: cacheURL)
        try? FileManager.default.removeItem(at: container.appendingPathComponent("dnr-generation-state.json"))
        let rescannedSummary = try RemoveParamDNRRuleGenerator.saveRules(
            for: [filter], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: container
        )
        expectEqual(rescannedSummary.resourceRedirectRules, 1, "format bump rescans cached lists for uritransform")
        let rescannedData = try Data(contentsOf: container.appendingPathComponent(RemoveParamDNRRuleGenerator.rulesFilename))
        let rescannedRules = try JSONDecoder().decode([Rule].self, from: rescannedData)
        expectEqual(rescannedRules.first?.action.redirect?.regexSubstitution, "https://kittygr.am/\\1", "rescanned uritransform rule is saved")

        try "@@||cdn.example^$script\n".write(to: container.appendingPathComponent("Scoped.txt"), atomically: true, encoding: .utf8)
        var scoped = FilterList(name: "Scoped", url: URL(string: "https://example.com/Scoped.txt")!, category: .ads, isSelected: true)
        scoped.onlySelectedSites = true
        scoped.selectedSites = ["site.example"]
        try "||cdn.example/lib.js$script,redirect=noopjs\n".write(to: container.appendingPathComponent("Test.txt"), atomically: true, encoding: .utf8)
        _ = try RemoveParamDNRRuleGenerator.saveRules(for: [filter, scoped], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: container)
        let data = try Data(contentsOf: container.appendingPathComponent(RemoveParamDNRRuleGenerator.rulesFilename))
        let scopedRules = try JSONDecoder().decode([Rule].self, from: data)
        expect(scopedRules.contains { $0.condition.urlFilter == "||cdn.example/lib.js" && $0.action.redirect?.extensionPath != nil }, "a scoped list's exception is not global")

        // Built-in compatibility redirect-rule exceptions keep adblock-tester.com
        // out of global gtag/js stand-ins and carve-outs so native blocks score 100/100.
        try "||googletagmanager.com/gtag/js$script,xhr,redirect=googletagmanager_gtm.js:5\n"
            .write(to: container.appendingPathComponent("Test.txt"), atomically: true, encoding: .utf8)
        _ = try RemoveParamDNRRuleGenerator.saveRules(for: [filter], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: container)
        let gtmData = try Data(contentsOf: container.appendingPathComponent(RemoveParamDNRRuleGenerator.rulesFilename))
        let gtmRules = try JSONDecoder().decode([Rule].self, from: gtmData)
        let gtm = gtmRules.first { $0.condition.urlFilter == "||googletagmanager.com/gtag/js" && $0.action.redirect?.extensionPath != nil }
        expect(gtm != nil, "uBO privacy gtag redirect rule is saved")
        expectEqual(
            gtm?.condition.excludedDomains,
            ["adblock-tester.com", "checkadblock.ru"],
            "compatibility redirect-rule exceptions exclude adblock-tester.com and checkadblock.ru"
        )
        expectEqual(
            gtm.flatMap(RemoveParamDNRRuleGenerator.carveOutLine(for:)),
            "@@||googletagmanager.com/gtag/js$script,xmlhttprequest,domain=~adblock-tester.com|~checkadblock.ru,important",
            "carve-out excludes adblock-tester.com and checkadblock.ru"
        )

        // Built-in compatibility redirect-rule exceptions keep adblock.turtlecute.org
        // out of global doubleclick.net / googlesyndication.com XHR stand-ins and
        // carve-outs so native blocks score 100% (130/130) instead of 96% (125/130).
        try """
        ||doubleclick.net^$xhr,redirect=noop.txt
        ||pagead2.googlesyndication.com^$xhr,redirect=noop.js
        """.write(to: container.appendingPathComponent("Test.txt"), atomically: true, encoding: .utf8)
        _ = try RemoveParamDNRRuleGenerator.saveRules(for: [filter], disabledSites: [], blockedCount: false, groupIdentifier: "unused", containerURL: container)
        let tcData = try Data(contentsOf: container.appendingPathComponent(RemoveParamDNRRuleGenerator.rulesFilename))
        let tcRules = try JSONDecoder().decode([Rule].self, from: tcData)
        let doubleclick = tcRules.first { $0.condition.urlFilter == "||doubleclick.net^" && $0.action.redirect?.extensionPath != nil }
        expect(doubleclick != nil, "uBO ads doubleclick xhr redirect rule is saved")
        expectEqual(
            doubleclick?.condition.excludedDomains,
            ["adblock.turtlecute.org"],
            "compatibility redirect-rule exceptions exclude adblock.turtlecute.org from doubleclick stand-in"
        )
        expectEqual(
            doubleclick.flatMap(RemoveParamDNRRuleGenerator.carveOutLine(for:)),
            "@@||doubleclick.net^$xmlhttprequest,domain=~adblock.turtlecute.org,important",
            "doubleclick carve-out excludes adblock.turtlecute.org"
        )
        let googlesyndication = tcRules.first { $0.condition.urlFilter == "||pagead2.googlesyndication.com^" && $0.action.redirect?.extensionPath != nil }
        expect(googlesyndication != nil, "uBO ads pagead2.googlesyndication.com xhr redirect rule is saved")
        expectEqual(
            googlesyndication?.condition.excludedDomains,
            ["adblock-tester.com", "adblock.turtlecute.org", "checkadblock.ru"],
            "compatibility redirect-rule exceptions exclude adblock.turtlecute.org from googlesyndication stand-in"
        )
        expectEqual(
            googlesyndication.flatMap(RemoveParamDNRRuleGenerator.carveOutLine(for:)),
            "@@||pagead2.googlesyndication.com^$xmlhttprequest,domain=~adblock-tester.com|~adblock.turtlecute.org|~checkadblock.ru,important",
            "googlesyndication carve-out excludes adblock.turtlecute.org"
        )
    }

    static func uriTransformRules() {
        let list = """
        ! Motivating example: instagram -> kittygr.am with a specific-path exception
        /^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        @@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform
        ! Multiple capture groups, escaped comma/dollar/slash, quoted value, match-case, important
        /^https:\\/\\/multi\\.example\\/([^\\/]+)\\/(.*)/$doc,match-case,important,uritransform="//https:\\/\\/dst.example\\/a,b\\/$2\\/$1/"
        ! Exception with matching value and domain/to scoping
        @@/^https:\\/\\/multi\\.example\\/keep/$doc,uritransform=//https:\\/\\/dst.example\\/$1/,domain=caller.example
        ! Badfiltered directive
        /^https:\\/\\/gone\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/other\\.example\\/$1/
        /^https:\\/\\/gone\\.example\\/(.*)/$doc,uritransform=//https:\\/\\/other\\.example\\/$1/,badfilter
        ! Incompatible / skipped forms (must never widen)
        ||instagram.com^$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/nonempty\\.example\\/(.*)/$doc,uritransform=/nonempty\\.example/kittygr.am/
        /^https:\\/\\/unescaped\\.example\\/(.*)/$doc,uritransform=//https://kittygr.am/$1/
        /^https:\\/\\/popup\\.example\\/(.*)/$popup,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/ehide\\.example\\/(.*)/$ehide,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/ping\\.example\\/(.*)/$ping,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/mixed\\.example\\/(.*)/$doc,domain=a.example|~b.example,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/unknown\\.example\\/(.*)/$doc,bogusopt,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/missingval\\.example\\/(.*)/$doc,uritransform
        @@/^https:\\/\\/nonempty-ex\\.example\\/(.*)/$doc,uritransform=/a/b/
        """

        let extracted = RemoveParamDNRRuleGenerator.extractRedirectLines(from: list + "\n||unrelated.example^\n")
        expect(!extracted.contains("unrelated.example"), "uritransform extraction keeps only related lines")
        expect(extracted.contains("kittygr.am"), "uritransform extraction keeps directives")
        expect(extracted.contains("specificpath"), "uritransform extraction keeps exceptions")

        let generated = RemoveParamDNRRuleGenerator.generateRules(
            from: "$removeparam=utm_source\n@@||instagram.com^$removeparam=utm_source",
            redirectSources: [extracted + "\n||ads.example/tag.js$script,redirect=noopjs\n"],
            disabledSites: ["off.example"]
        )
        let transforms = generated.rules.filter { $0.action.redirect?.regexSubstitution != nil }
        expectEqual(transforms.count, 2, "only valid empty-pattern regex uritransforms convert")

        let ig = transforms.first { $0.condition.regexFilter == "^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)" }
        expect(ig != nil, "instagram uritransform rule emitted")
        expectEqual(ig?.action.type, "redirect", "uritransform emits redirect action")
        expectEqual(ig?.action.redirect?.regexSubstitution, "https://kittygr.am/\\1", "$1 rewritten to \\1")
        expectEqual(ig?.condition.urlFilter, nil, "uritransform uses regexFilter only")
        expectEqual(ig?.condition.resourceTypes, ["main_frame"], "$doc maps to main_frame")
        expectEqual(ig?.priority, 11_000, "normal uritransform sits above removeparam allows and below redirect stand-ins")
        expectEqual(RemoveParamDNRRuleGenerator.carveOutLine(for: ig!), nil, "uritransform needs no native carve-out")

        let multi = transforms.first { $0.condition.regexFilter == "^https:\\/\\/multi\\.example\\/([^\\/]+)\\/(.*)" }
        expectEqual(multi?.action.redirect?.regexSubstitution, "https://dst.example/a,b/\\2/\\1", "quoted value unescapes and rewrites multiple capture groups")
        expectEqual(multi?.condition.isUrlFilterCaseSensitive, true, "match-case preserved")
        expectEqual(multi?.priority, 13_000, "important uritransform outranks normal exceptions")

        let igAllow = generated.rules.first {
            $0.action.type == "allow" && $0.condition.regexFilter == "^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath"
        }
        expect(igAllow != nil, "valueless uritransform exception emits allow rule")
        expectEqual(igAllow?.priority, 12_000, "uritransform exception outranks normal uritransform")
        expectEqual(igAllow?.condition.resourceTypes, ["main_frame"], "exception keeps $doc scope")

        let multiAllow = generated.rules.first {
            $0.action.type == "allow" && $0.condition.regexFilter == "^https:\\/\\/multi\\.example\\/keep"
        }
        expect(multiAllow != nil, "valued uritransform exception emits allow rule")
        expectEqual(multiAllow?.priority, 12_000, "valued exception priority")
        expectEqual(multiAllow?.condition.domains, ["caller.example"], "exception retains domain scope")

        let standIn = generated.rules.first { $0.action.redirect?.extensionPath != nil }
        let removeParam = generated.rules.first { $0.action.redirect?.transform != nil }
        let removeParamAllow = generated.rules.first { $0.action.type == "allow" && $0.condition.urlFilter == "||instagram.com^" }
        let disabledAllow = generated.rules.first { $0.priority == 20_000 }
        expect(removeParam!.priority < removeParamAllow!.priority, "removeparam < removeparam allow")
        expect(removeParamAllow!.priority < ig!.priority, "removeparam allow < uritransform")
        expect(ig!.priority < igAllow!.priority, "uritransform < uritransform allow")
        expect(igAllow!.priority < multi!.priority, "uritransform allow < important uritransform")
        expect(multi!.priority < standIn!.priority, "important uritransform < redirect stand-in")
        expect(standIn!.priority < disabledAllow!.priority, "redirect stand-in < disabled site allow")

        expectEqual(generated.summary.resourceRedirectRules, 3, "summary counts both stand-ins and uritransform redirects")
        expectEqual(generated.summary.skippedRules, 10, "all incompatible uritransform rules reported as skipped")

        // Issue #1176: user-defined RegexRedirectPreference rules (including slash-delimited
        // regex patterns and $N capture groups, plus raw patterns and disabled/invalid rules).
        let mediumRule = RegexRedirectPreference.Rule(
            pattern: #"/^https?:\/\/(?:www\.)?(?:[a-z0-9]+\.)?medium\.com\/(.*)$/"#,
            replacement: "https://scribe.rawbit.ninja/$1",
            isEnabled: true,
            isDocumentOnly: true
        )
        let rawRule = RegexRedirectPreference.Rule(
            pattern: #"^https?://old\.example/([^/]+)/(.*)$"#,
            replacement: #"https://new.example/\2/$1"#,
            isEnabled: true,
            isDocumentOnly: false
        )
        let disabledRule = RegexRedirectPreference.Rule(
            pattern: #"^https?://disabled\.example/(.*)$"#,
            replacement: "https://other.example/$1",
            isEnabled: false
        )
        let invalidRule = RegexRedirectPreference.Rule(
            pattern: #"/[unterminated/"#,
            replacement: "https://other.example/$1",
            isEnabled: true
        )
        expect(RegexRedirectPreference.validationError(pattern: mediumRule.pattern, replacement: mediumRule.replacement) == nil, "medium rule validates")
        expect(RegexRedirectPreference.validationError(pattern: invalidRule.pattern, replacement: invalidRule.replacement) != nil, "invalid regex rejected")

        let customGenerated = RemoveParamDNRRuleGenerator.generateRules(
            from: "",
            regexRedirects: [mediumRule, rawRule, disabledRule, invalidRule]
        )
        expectEqual(customGenerated.rules.count, 2, "only enabled valid regex redirect rules emit")
        let emittedMedium = customGenerated.rules.first { $0.action.redirect?.regexSubstitution == #"https://scribe.rawbit.ninja/\1"# }
        expect(emittedMedium != nil, "Medium -> Scribe rule emitted with \\1 capture group")
        expectEqual(emittedMedium?.condition.regexFilter, #"^https?://(?:www\.)?(?:[a-z0-9]+\.)?medium\.com/(.*)$"#, "slash-delimited regex unescapes \\/")
        expectEqual(emittedMedium?.condition.resourceTypes, ["main_frame"], "document-only regex redirect scopes to main_frame")
        expectEqual(emittedMedium?.condition.isUrlFilterCaseSensitive, true, "slash-delimited regex without /i preserves case sensitivity")

        let emittedRaw = customGenerated.rules.first { $0.action.redirect?.regexSubstitution == #"https://new.example/\2/\1"# }
        expect(emittedRaw != nil, "raw regex redirect mixes \\2 and $1 cleanly")
        expectEqual(emittedRaw?.condition.resourceTypes, nil, "all-requests redirect leaves resourceTypes nil")

        // Issue #1187: RegexRedirectPreference excludePattern, lookaround validation,
        // legacy JSON decoding, and built-in Google Web Search (udm=14) preset.
        let lookaheadErr = RegexRedirectPreference.validationError(
            pattern: #"^https://www\.google\.com/search\?(?!.*udm=)(.*)$"#,
            replacement: "https://www.google.com/search?$1&udm=14"
        )
        expect(lookaheadErr != nil, "lookahead in match pattern rejected")
        expect(
            RegexRedirectPreference.validationError(
                pattern: #"^https://example\.com/(.*)$"#,
                replacement: "https://other.example/$1",
                excludePattern: #"(?<=foo)bar"#
            ) != nil,
            "lookbehind in exclude pattern rejected"
        )
        expect(
            RegexRedirectPreference.validationError(
                pattern: #"^https://example\.com/[(?!]+/(.*)$"#,
                replacement: "https://other.example/$1"
            ) == nil,
            "literal (?! inside character class is allowed"
        )
        expect(
            RegexRedirectPreference.validationError(
                pattern: #"^https://example\.com/[]a](?!foo)/(.*)$"#,
                replacement: "https://other.example/$1"
            ) != nil,
            "lookahead after character class starting with ] is still rejected"
        )

        let badExcludeRule = RegexRedirectPreference.Rule(
            pattern: #"^(https://loop\.example/.*)$"#,
            replacement: "$1&ok=1",
            excludePattern: "[invalid"
        )
        let badExcludeGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [badExcludeRule])
        expectEqual(badExcludeGenerated.rules.count, 0, "invalid excludePattern drops redirect rather than widening it")

        let legacyJSON = Data(#"[{"id":"00000000-0000-0000-0000-000000000001","pattern":"^https://a\\.example/(.*)$","replacement":"https://b.example/$1","isEnabled":true,"isDocumentOnly":true}]"#.utf8)
        let decodedLegacy = try! JSONDecoder().decode([RegexRedirectPreference.Rule].self, from: legacyJSON)
        expectEqual(decodedLegacy.count, 1, "legacy rule JSON without excludePattern decodes")
        expectEqual(decodedLegacy[0].excludePattern, nil, "legacy rule defaults excludePattern to nil")

        guard let udm14Preset = RegexRedirectPreference.presets.first(where: { $0.id == "google-web-udm14" }) else {
            fatalError("FAIL: missing google-web-udm14 preset")
        }
        expect(
            RegexRedirectPreference.validationError(
                pattern: udm14Preset.rule.pattern,
                replacement: udm14Preset.rule.replacement,
                excludePattern: udm14Preset.rule.excludePattern
            ) == nil,
            "Google Web Search udm=14 preset validates cleanly"
        )
        var presetCopy = udm14Preset.rule
        presetCopy.id = UUID()
        presetCopy.isEnabled = false
        expect(presetCopy.matchesDefinition(of: udm14Preset.rule), "matchesDefinition ignores id and enabled state")

        let presetGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [udm14Preset.rule])
        expectEqual(presetGenerated.summary.resourceRedirectRules, 1, "preset counts 1 redirect rule")
        expectEqual(presetGenerated.summary.exceptionRules, 3, "google udm=14 preset expands (?:udm=|tbm=|source=lnms) into 3 allow rules")
        let presetRedirect = presetGenerated.rules.first { $0.action.type == "redirect" }!
        let presetAllows = presetGenerated.rules.filter { $0.action.type == "allow" }
        expectEqual(presetAllows.count, 3, "preset emits 3 WebKit-compatible allow rules")
        expectEqual(presetRedirect.priority, 11_000, "preset redirect uses uriTransformPriority")
        expect(presetAllows.allSatisfy { $0.priority == 12_000 }, "preset allows outrank redirect")
        expectEqual(presetRedirect.action.redirect?.regexSubstitution, #"\1&udm=14"#, "preset substitution appends &udm=14")
        expectEqual(presetRedirect.condition.resourceTypes, ["main_frame"], "preset redirect is main_frame only")
        expect(presetAllows.allSatisfy { $0.condition.resourceTypes == ["main_frame"] }, "preset allows match main_frame scope")

        let redirectRegex = try! NSRegularExpression(pattern: presetRedirect.condition.regexFilter!, options: [.caseInsensitive])
        let allowRegexes = presetAllows.map { try! NSRegularExpression(pattern: $0.condition.regexFilter!, options: [.caseInsensitive]) }
        func matches(_ regex: NSRegularExpression, _ url: String) -> Bool {
            regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
        }
        func matchesAny(_ regexes: [NSRegularExpression], _ url: String) -> Bool {
            regexes.contains { matches($0, url) }
        }
        let safariSearch = "https://www.google.com/search?client=safari&rls=en&q=hello+world&ie=UTF-8"
        expect(matches(redirectRegex, safariSearch) && !matchesAny(allowRegexes, safariSearch), "Safari Google search redirects")
        let redirectedSearch = redirectRegex.stringByReplacingMatches(
            in: safariSearch,
            range: NSRange(safariSearch.startIndex..., in: safariSearch),
            withTemplate: "$1&udm=14"
        )
        expectEqual(redirectedSearch, safariSearch + "&udm=14", "redirect appends &udm=14")
        expect(matchesAny(allowRegexes, redirectedSearch), "redirected URL with udm=14 matches allow to stop loops")
        expect(matches(redirectRegex, "https://www.google.co.uk/search?q=cats") && !matchesAny(allowRegexes, "https://www.google.co.uk/search?q=cats"), "regional Google TLD redirects")
        expect(matchesAny(allowRegexes, "https://www.google.com/search?q=cats&udm=2"), "Google Images (udm=2) is excluded")
        expect(matchesAny(allowRegexes, "https://www.google.com/search?q=cats&tbm=isch"), "legacy Google Images (tbm=isch) is excluded")
        expect(matchesAny(allowRegexes, "https://www.google.com/search?client=safari&sca_esv=123&hl=ja-jp&q=test&source=lnms&sa=X&ved=abc"), "Google All tab (source=lnms) is excluded (#1218)")
        expect(matches(redirectRegex, "https://www.google.com/search?q=cats&source=hp") && !matchesAny(allowRegexes, "https://www.google.com/search?q=cats&source=hp"), "Google homepage search (source=hp) still redirects")
        expect(matches(redirectRegex, "https://www.google.com/search?q=udm=14") && !matchesAny(allowRegexes, "https://www.google.com/search?q=udm=14"), "query containing literal udm=14 still redirects")
        expect(!matches(redirectRegex, "https://google.evil.com/search?q=cats"), "non-Google lookalike domain does not match")

        // Legacy saved Google Web Search preset migrates to exclude source=lnms (#1218).
        let legacyUdm14 = RegexRedirectPreference.Rule(
            pattern: udm14Preset.rule.pattern,
            replacement: "$1&udm=14",
            excludePattern: #"^https?://(?:www\.)?google\.(?:com?\.)?[a-z]{2,3}/search\?(?:.*&)?(?:udm|tbm)="#,
            isEnabled: true,
            isDocumentOnly: true
        )
        let migratedUdm14 = RegexRedirectPreference.migratedRule(legacyUdm14)
        expect(migratedUdm14.matchesDefinition(of: udm14Preset.rule), "legacy google-web-udm14 migrates to exclude source=lnms")

        guard let aiModePreset = RegexRedirectPreference.presets.first(where: { $0.id == "google-ai-mode-udm50" }) else {
            fatalError("FAIL: missing google-ai-mode-udm50 preset")
        }
        expectEqual(aiModePreset.rule.replacement, "$1&udm=50", "Google AI Mode preset appends &udm=50")

        // Google Forums (udm=18) and Verbatim (tbs=li:1) presets (#1223).
        guard let forumsPreset = RegexRedirectPreference.presets.first(where: { $0.id == "google-forums-udm18" }) else {
            fatalError("FAIL: missing google-forums-udm18 preset")
        }
        expectEqual(forumsPreset.rule.replacement, "$1&udm=18", "Google Forums preset appends &udm=18")
        expectEqual(forumsPreset.rule.excludePattern, udm14Preset.rule.excludePattern, "Google Forums preset shares Google search exclusions")

        guard let verbatimPreset = RegexRedirectPreference.presets.first(where: { $0.id == "google-verbatim-tbs" }) else {
            fatalError("FAIL: missing google-verbatim-tbs preset")
        }
        expectEqual(verbatimPreset.rule.replacement, "$1&tbs=li:1", "Google Verbatim preset appends &tbs=li:1")
        let verbatimGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [verbatimPreset.rule])
        expectEqual(verbatimGenerated.summary.resourceRedirectRules, 1, "Google Verbatim emits 1 redirect rule")
        expectEqual(verbatimGenerated.summary.exceptionRules, 4, "Google Verbatim expands (?:udm=|tbm=|tbs=|source=lnms) into 4 allow rules")
        let verbatimRedirect = verbatimGenerated.rules.first { $0.action.type == "redirect" }!
        let verbatimAllows = verbatimGenerated.rules.filter { $0.action.type == "allow" }
        let verbatimRedirectRegex = try! NSRegularExpression(pattern: verbatimRedirect.condition.regexFilter!, options: [.caseInsensitive])
        let verbatimAllowRegexes = verbatimAllows.map { try! NSRegularExpression(pattern: $0.condition.regexFilter!, options: [.caseInsensitive]) }
        expect(matches(verbatimRedirectRegex, safariSearch) && !matchesAny(verbatimAllowRegexes, safariSearch), "Google Verbatim redirects ordinary search")
        expect(matchesAny(verbatimAllowRegexes, safariSearch + "&tbs=li:1"), "Google Verbatim excludes already-verbatim URLs to prevent loops")
        expect(matchesAny(verbatimAllowRegexes, "https://www.google.com/search?q=cats&tbs=qdr:w"), "Google Verbatim preserves Tools date filters (tbs=qdr:...)")
        expect(matchesAny(verbatimAllowRegexes, "https://www.google.com/search?q=cats&udm=2"), "Google Verbatim excludes udm= tabs")
        expect(matchesAny(verbatimAllowRegexes, "https://www.google.com/search?q=cats&source=lnms"), "Google Verbatim excludes All tab (source=lnms)")
        expect(matches(verbatimRedirectRegex, "https://www.google.com/search?q=cats&source=hp") && !matchesAny(verbatimAllowRegexes, "https://www.google.com/search?q=cats&source=hp"), "Google Verbatim still redirects homepage search (source=hp)")

        // Every built-in preset validates cleanly, emits WebKit-compatible DNR rules, and matches expected URLs.
        expect(RegexRedirectPreference.presets.count >= 4, "expected multiple built-in redirect presets")
        var webkitCheckRules: [RemoveParamDNRRuleGenerator.DeclarativeRule] = []
        for preset in RegexRedirectPreference.presets {
            expect(
                RegexRedirectPreference.validationError(
                    pattern: preset.rule.pattern,
                    replacement: preset.rule.replacement,
                    excludePattern: preset.rule.excludePattern
                ) == nil,
                "preset \(preset.id) validates cleanly"
            )
            let generated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [preset.rule])
            expect(generated.summary.resourceRedirectRules >= 1, "preset \(preset.id) emits at least 1 redirect rule")
            if preset.rule.normalizedExcludePattern != nil {
                expect(generated.summary.exceptionRules >= 1, "preset \(preset.id) emits allow rules for excludePattern")
            } else {
                expectEqual(generated.summary.exceptionRules, 0, "preset \(preset.id) emits no allow rules")
            }
            webkitCheckRules.append(contentsOf: generated.rules)
        }
        expect(!matches(redirectRegex, "https://www.google.com/search?oq=cats"), "search URL without q= does not match")

        // Old Reddit preset (both updated and legacy saved `\b` excludePattern) redirects reddit.com while excluding system paths.
        guard let redditPreset = RegexRedirectPreference.presets.first(where: { $0.id == "old-reddit" }) else {
            fatalError("FAIL: missing old-reddit preset")
        }
        let redditGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [redditPreset.rule])
        let redditRedirect = redditGenerated.rules.first { $0.action.type == "redirect" }!
        let redditAllows = redditGenerated.rules.filter { $0.action.type == "allow" }
        expectEqual(redditAllows.count, 9, "old-reddit preset expands all 9 excluded path segments")
        let redditRedirectRegex = try! NSRegularExpression(pattern: redditRedirect.condition.regexFilter!, options: [.caseInsensitive])
        let redditAllowRegexes = redditAllows.map { try! NSRegularExpression(pattern: $0.condition.regexFilter!, options: [.caseInsensitive]) }
        let redditPost = "https://www.reddit.com/r/apple/comments/abc123/test/"
        expect(matches(redditRedirectRegex, redditPost) && !matchesAny(redditAllowRegexes, redditPost), "Reddit post URL redirects")
        expectEqual(
            redditRedirectRegex.stringByReplacingMatches(in: redditPost, range: NSRange(redditPost.startIndex..., in: redditPost), withTemplate: "https://old.reddit.com/$1"),
            "https://old.reddit.com/r/apple/comments/abc123/test/",
            "Old Reddit redirect preserves path"
        )
        expect(!matches(redditRedirectRegex, "https://old.reddit.com/r/apple/"), "old.reddit.com does not loop")
        expect(matchesAny(redditAllowRegexes, "https://www.reddit.com/media?url=https%3A%2F%2Fi.redd.it%2Ffoo.jpg"), "Reddit /media is excluded")
        expect(matchesAny(redditAllowRegexes, "https://www.reddit.com/gallery/abc123"), "Reddit /gallery is excluded")
        expect(matchesAny(redditAllowRegexes, "https://www.reddit.com/login"), "Reddit /login is excluded")
        expect(!matchesAny(redditAllowRegexes, "https://www.reddit.com/r/media/"), "Subreddit /r/media/ is not excluded")

        // Legacy saved Old Reddit rule with trailing `\b` lowers cleanly into WebKit-compatible rules too.
        let legacyRedditRule = RegexRedirectPreference.Rule(
            pattern: #"^https?://(?:www\.)?reddit\.com/(.*)$"#,
            replacement: "https://old.reddit.com/$1",
            excludePattern: #"^https?://(?:www\.)?reddit\.com/(?:media|poll|gallery|accounts|login|register|verification|api|rpan)\b"#
        )
        let legacyRedditGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [legacyRedditRule])
        expectEqual(legacyRedditGenerated.summary.resourceRedirectRules, 1, "legacy old-reddit emits 1 redirect rule")
        expectEqual(legacyRedditGenerated.summary.exceptionRules, 9, "legacy old-reddit lowers trailing \\b and alternation to 9 allow rules")
        webkitCheckRules.append(contentsOf: legacyRedditGenerated.rules)

        // YouTube Shorts preset expands (?:www\.|m\.)? while preserving capture group 1 across all branches.
        guard let ytPreset = RegexRedirectPreference.presets.first(where: { $0.id == "youtube-shorts-to-watch" }) else {
            fatalError("FAIL: missing youtube-shorts-to-watch preset")
        }
        let ytGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [ytPreset.rule])
        expectEqual(ytGenerated.rules.count, 3, "YouTube Shorts preset expands into bare, www, and m rules")
        for sampleURL in [
            "https://youtube.com/shorts/dQw4w9WgXcQ",
            "https://www.youtube.com/shorts/dQw4w9WgXcQ?feature=share",
            "https://m.youtube.com/shorts/dQw4w9WgXcQ",
        ] {
            let matchingRule = ytGenerated.rules.first { rule in
                let rx = try! NSRegularExpression(pattern: rule.condition.regexFilter!, options: [.caseInsensitive])
                return matches(rx, sampleURL)
            }
            expect(matchingRule != nil, "YouTube Shorts matches \(sampleURL)")
            let rx = try! NSRegularExpression(pattern: matchingRule!.condition.regexFilter!, options: [.caseInsensitive])
            let rewritten = rx.stringByReplacingMatches(in: sampleURL, range: NSRange(sampleURL.startIndex..., in: sampleURL), withTemplate: "https://www.youtube.com/watch?v=$1")
            expectEqual(rewritten, "https://www.youtube.com/watch?v=dQw4w9WgXcQ", "YouTube Shorts preserves video ID capture")
        }

        // Shorthand character classes (\d, \w) and bounded repetitions lower cleanly; unsupported mid-pattern \b and repeating alternations fail validation.
        let shorthandRule = RegexRedirectPreference.Rule(
            pattern: #"^https://example\.com/item/(\d{2,4})/(\w+)$"#,
            replacement: "https://example.com/p/$1-$2"
        )
        let shorthandGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [shorthandRule])
        expectEqual(shorthandGenerated.rules.count, 1, "shorthand \\d{2,4} and \\w+ lower cleanly")
        webkitCheckRules.append(contentsOf: shorthandGenerated.rules)
        expect(
            RegexRedirectPreference.validationError(
                pattern: #"^https://example\.com/\bfoo/(.*)$"#,
                replacement: "https://example.com/$1"
            ) != nil,
            "mid-pattern \\b is rejected by validation"
        )
        expect(
            RegexRedirectPreference.validationError(
                pattern: #"^https://example\.com/(?:a|b)+/(.*)$"#,
                replacement: "https://example.com/$1"
            ) != nil,
            "repeating alternation (?:a|b)+ is rejected by validation"
        )

        // Custom Search Engine builder: every Safari default engine compiles cleanly in WebKit,
        // redirects macOS + iOS/iPadOS address-bar searches with captured query, and leaves direct
        // site visits and on-site searches untouched.
        expect(
            RegexRedirectPreference.searchEngineValidationError(
                engine: .google,
                destinationTemplate: "https://searx.example/search?q="
            ) != nil,
            "search engine URL missing %s placeholder is rejected"
        )
        expect(
            RegexRedirectPreference.searchEngineValidationError(
                engine: .google,
                destinationTemplate: "ftp://searx.example/search?q=%s"
            ) != nil,
            "non-http(s) search engine URL is rejected"
        )
        expect(
            RegexRedirectPreference.searchEngineValidationError(
                engine: .google,
                destinationTemplate: "https://www.google.com/search?client=safari&q=%s"
            ) != nil,
            "self-looping Google client=safari destination URL is rejected"
        )
        expect(
            RegexRedirectPreference.searchEngineValidationError(
                engine: .google,
                destinationTemplate: "https://searx.example/search?q={searchTerms}"
            ) == nil,
            "{searchTerms} placeholder is accepted"
        )
        for template in RegexRedirectPreference.searchEngineTemplates {
            expect(
                RegexRedirectPreference.searchEngineValidationError(
                    engine: .google,
                    destinationTemplate: template.urlTemplate
                ) == nil,
                "quick-fill template \(template.id) validates cleanly"
            )
        }

        let searchEngineCases: [(
            engine: RegexRedirectPreference.SafariSearchEngine,
            shouldMatch: [String],
            shouldSkip: [String],
            expectedQuery: String
        )] = [
            (
                .google,
                [
                    "https://www.google.com/search?client=safari&rls=en&q=hello+world&ie=UTF-8&oe=UTF-8",
                    "https://www.google.com/search?q=hello+world&ie=UTF-8&oe=UTF-8&hl=en-us&client=safari",
                    "https://www.google.com.hk/search?client=safari&q=hello+world",
                ],
                [
                    "https://www.google.com/",
                    "https://www.google.com/search?q=hello+world&source=hp",
                    "https://www.google.com/search?q=client=safari",
                    "https://www.google.com/search?q=hello+world&client=safari-custom",
                ],
                "hello+world"
            ),
            (
                .duckduckgo,
                [
                    "https://duckduckgo.com/?q=hello+world&t=osx",
                    "https://duckduckgo.com/?t=iphone&q=hello+world&ia=web",
                    "https://duckduckgo.com/?q=hello+world&t=ipad",
                ],
                [
                    "https://duckduckgo.com/",
                    "https://duckduckgo.com/?q=hello+world&t=h_&ia=web",
                ],
                "hello+world"
            ),
            (
                .bing,
                [
                    "https://www.bing.com/search?q=hello+world&form=APMCS1&PC=APPL",
                    "https://www.bing.com/search?form=APIPH1&q=hello+world",
                    "https://www.bing.com/search?q=hello+world&form=APIPA1",
                ],
                [
                    "https://www.bing.com/",
                    "https://www.bing.com/search?q=hello+world&form=QBLH",
                ],
                "hello+world"
            ),
            (
                .yahoo,
                [
                    "https://search.yahoo.com/search?p=hello+world&fr=aaplw",
                    "https://fr.search.yahoo.com/search?fr=iphone&p=hello+world",
                    "https://search.yahoo.co.jp/search?p=hello+world&fr=applep1",
                ],
                [
                    "https://www.yahoo.com/",
                    "https://search.yahoo.com/search?p=hello+world&fr=yfp-t",
                ],
                "hello+world"
            ),
            (
                .ecosia,
                [
                    "https://www.ecosia.org/search?method=index&q=hello+world&tts=st_asaf_macos",
                    "https://www.ecosia.org/search?tts=st_asaf_iphone&q=hello+world",
                ],
                [
                    "https://www.ecosia.org/",
                    "https://www.ecosia.org/search?q=hello+world",
                ],
                "hello+world"
            ),
        ]

        let searxTemplate = "https://searx.example/search?q=%s"
        for testCase in searchEngineCases {
            guard let rule = RegexRedirectPreference.makeSearchEngineRule(
                engine: testCase.engine,
                destinationTemplate: searxTemplate
            ) else {
                fatalError("FAIL: failed to construct search engine rule for \(testCase.engine.rawValue)")
            }
            expect(rule.isDocumentOnly, "\(testCase.engine.rawValue) search rule is document-only")
            expectEqual(rule.replacement, "https://searx.example/search?q=$1", "\(testCase.engine.rawValue) rewrites %s to $1")
            let generated = RemoveParamDNRRuleGenerator.generateRules(from: "", regexRedirects: [rule])
            expect(generated.rules.count >= 2, "\(testCase.engine.rawValue) emits DNR rules for both parameter orders")
            expect(
                generated.rules.allSatisfy { $0.action.redirect?.regexSubstitution == #"https://searx.example/search?q=\1"# },
                "\(testCase.engine.rawValue) DNR rules use \\1 substitution"
            )
            expect(
                generated.rules.allSatisfy { $0.condition.resourceTypes == ["main_frame"] },
                "\(testCase.engine.rawValue) DNR rules scope to main_frame"
            )
            for url in testCase.shouldMatch {
                let matched = generated.rules.first { emitted in
                    let rx = try! NSRegularExpression(pattern: emitted.condition.regexFilter!, options: [.caseInsensitive])
                    return matches(rx, url)
                }
                expect(matched != nil, "\(testCase.engine.rawValue) matches address-bar URL \(url)")
                let rx = try! NSRegularExpression(pattern: matched!.condition.regexFilter!, options: [.caseInsensitive])
                let rewritten = rx.stringByReplacingMatches(
                    in: url,
                    range: NSRange(url.startIndex..., in: url),
                    withTemplate: rule.replacement
                )
                expectEqual(
                    rewritten,
                    "https://searx.example/search?q=\(testCase.expectedQuery)",
                    "\(testCase.engine.rawValue) extracts query cleanly from \(url)"
                )
            }
            for url in testCase.shouldSkip {
                let matched = generated.rules.contains { emitted in
                    let rx = try! NSRegularExpression(pattern: emitted.condition.regexFilter!, options: [.caseInsensitive])
                    return matches(rx, url)
                }
                expect(!matched, "\(testCase.engine.rawValue) does not match direct/on-site URL \(url)")
            }
            webkitCheckRules.append(contentsOf: generated.rules)
        }

        verifyWebKitCompilesRegexFilters(webkitCheckRules)

        // Regression test: host-less `$redirect` directives with `.com` domains must NOT
        // collide on the bare `"com"` TLD with thousands of unrelated `.com` plain exceptions.
        let directiveDomains = (["imdb.com"] + (1...30).map { "stream-\($0).com" }).joined(separator: "|")
        var tldLines = [
            "*$media,redirect=noopmp3-0.1s,domain=\(directiveDomains),3p",
            "@@||media-imdb.com^$media,domain=imdb.com",
            "@@||sub-media.example^$media,domain=m.imdb.com"
        ]
        for i in 0..<1500 {
            tldLines.append("@@||cdn-\(i).example.com^$media,domain=unrelated-\(i).com|other-\(i).com")
        }
        let tldSource = tldLines.joined(separator: "\n")
        let tldStart = Date()
        let tldGenerated = RemoveParamDNRRuleGenerator.generateRules(from: "", redirectSources: [tldSource])
        let tldElapsed = Date().timeIntervalSince(tldStart)
        let tldAllows = tldGenerated.rules.filter { $0.action.type == "allow" }
        expectEqual(tldAllows.count, 2, "only imdb.com and m.imdb.com exceptions emit allow rules (no bare TLD collisions)")
        expect(tldElapsed < 2.0, "host-less redirect domain matching completes without bare-TLD blowup (took \(tldElapsed)s)")
    }

    /// Compiles every emitted `regexFilter` with WebKit's actual `WKContentRuleListStore`
    /// (`URLFilterParser`) so no preset or lowered pattern can ship if Safari's DNR
    /// regex compiler would reject it.
    static func verifyWebKitCompilesRegexFilters(_ rules: [RemoveParamDNRRuleGenerator.DeclarativeRule]) {
        #if canImport(WebKit)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-webkit-dnr-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let store = WKContentRuleListStore(url: dir) else {
            fatalError("FAIL: could not create WKContentRuleListStore")
        }
        for (index, rule) in rules.enumerated() {
            guard let regexFilter = rule.condition.regexFilter else { continue }
            var trigger: [String: Any] = ["url-filter": regexFilter]
            if rule.condition.isUrlFilterCaseSensitive == true {
                trigger["url-filter-is-case-sensitive"] = true
            }
            let action: [String: Any]
            if let substitution = rule.action.redirect?.regexSubstitution {
                action = ["type": "redirect", "redirect": ["regex-substitution": substitution]]
            } else {
                action = ["type": "ignore-previous-rules"]
            }
            let jsonData = try! JSONSerialization.data(withJSONObject: [["trigger": trigger, "action": action]])
            let jsonString = String(data: jsonData, encoding: .utf8)!
            var compileError: Error?
            var done = false
            DispatchQueue.main.async {
                store.compileContentRuleList(forIdentifier: "rule-\(index)", encodedContentRuleList: jsonString) { _, error in
                    compileError = error
                    done = true
                }
            }
            while !done {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
            }
            if let compileError {
                fatalError("FAIL: WebKit rejected regexFilter '\(regexFilter)': \(compileError.localizedDescription)")
            }
        }
        #endif
    }

    static func expect(_ condition: Bool, _ message: String) {
        if !condition { fatalError("FAIL: \(message)") }
    }

    static func expectEqual<T: Equatable>(_ a: T, _ b: T, _ message: String) {
        if a != b { fatalError("FAIL: \(message): \(a) != \(b)") }
    }
}
