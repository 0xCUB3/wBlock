import Foundation
import wBlockCoreService

@main
struct Test {
    static func main() throws {
        func require(_ c: Bool, _ m: String) { guard c else { fputs("FAIL: \(m)\n", stderr); exit(1) } }

        // #675: the rules viewer classifies every line so it can highlight and
        // filter unsupported, duplicate, and Scripts-only rules.
        let content = """
        ! Title: Sample
        [Adblock Plus 2.0]
        ||ads.example.com^
        example.com##.banner
        example.com#?#.card:has(> .ad)
        example.com#%#//scriptlet('set-constant', 'adsEnabled', 'false')
        ||ads.example.com^
        ||
        # hosts-style comment
        example.com#$#body { overflow: auto !important; }
        @@||example.com^$jsinject
        """
        let analysis = FilterRuleAnalysis.analyze(content: content, seenInEarlierLists: ["example.com##.banner"])
        let kinds = analysis.lines.map(\.kind)
        let expected: [FilterRuleKind] = [
            .comment, .comment, .network, .duplicate, .elementHiding, .advanced,
            .duplicate, .unsupported, .comment, .advanced, .network
        ]
        require(kinds == expected, "line kinds: \(kinds.map(\.rawValue))")
        require(analysis.count(of: .duplicate) == 2, "duplicate count \(analysis.count(of: .duplicate))")
        require(analysis.count(of: .unsupported) == 1, "unsupported count")
        require(analysis.lines.map(\.text) == content.components(separatedBy: "\n"), "original text is preserved line for line")

        let earlier = FilterRuleAnalysis.ruleSet(from: "! c\n  ||a.com^  \n\n||b.com^")
        require(earlier == ["||a.com^", "||b.com^"], "ruleSet trims and drops comments: \(earlier)")

        let cleaning = FilterRuleAnalysis.analyze(content: """
        $removeparam=gclid
        $removeparam=utm_source
        @@||example.com^$removeparam
        $removeparam=/^utm_/
        $removeparam=~keep
        $removeparam=x,unsupported-option
        /^https:\\/\\/(?:www\\.)?instagram\\.com\\/(.*)/$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        @@/^https:\\/\\/(?:www\\.)?instagram\\.com\\/specificpath/$doc,uritransform
        ||instagram.com^$doc,uritransform=//https:\\/\\/kittygr.am\\/$1/
        /^https:\\/\\/example\\.com\\/(.*)/$doc,uritransform=/a/b/
        """)
        require(cleaning.lines.map(\.kind) == [
            .removeParam, .removeParam, .removeParam, .removeParam, .removeParam, .unsupported,
            .removeParam, .removeParam, .unsupported, .unsupported
        ], "removeparam and uritransform use DNR and page support")
        require(cleaning.count(of: .removeParam) == 7, "removeparam and uritransform rules are counted on their own")

        let identities = FilterRuleAnalysis.analyze(content: """
        ||EXAMPLE.com^
        ||example.com^
        EXAMPLE.com##.Ad
        example.com##.Ad
        example.com##.ad
        ||example.com/Ad$match-case
        ||example.com/ad$match-case
        /\\D/
        /\\d/
        $removeparam=Name
        $removeparam=name
        """)
        require(identities.count(of: .duplicate) == 2, "fold domains, not CSS, regex escapes, match-case paths or parameter names")
        let mixedEarlier = FilterRuleAnalysis.analyze(content: "||example.com^", seenInEarlierLists: ["||EXAMPLE.COM^"])
        require(mixedEarlier.count(of: .duplicate) == 1, "normalize earlier-list identities")

        let cancelled = FilterRuleAnalysis.analyze(content: content, isCancelled: { true })
        require(cancelled.lines.isEmpty, "cancellation yields an empty analysis")

        // #1169: negative integers in set-cookie are supported; invalid scriptlet
        // parameter values are marked unsupported in the filter viewer.
        let scriptletParams = FilterRuleAnalysis.analyze(content: """
        duckduckgo.com##+js(set-cookie, bg, -1)
        duckduckgo.com#%#//scriptlet('set-cookie', 'bg', '-1')
        duckduckgo.com##+js(set-cookie-reload, bg, -1)
        duckduckgo.com##+js(set-cookie, bg, -32767, /)
        duckduckgo.com##+js(set-cookie, bg, invalid)
        duckduckgo.com#%#//scriptlet('set-cookie', 'bg', 'invalid')
        duckduckgo.com##+js(set-cookie, bg, -32768)
        duckduckgo.com##+js(set-cookie, bg, -1, /badpath)
        duckduckgo.com#@#+js(set-cookie, bg)
        duckduckgo.com##+js(trusted-set-cookie, bg, custom, 1day, /)
        duckduckgo.com##+js(trusted-set-cookie, bg, custom, bad-expiry)
        duckduckgo.com##+js(set-local-storage-item, k, -1)
        duckduckgo.com##+js(set-local-storage-item, k, invalid)
        duckduckgo.com##+js(set-attr, div, data-x, true)
        duckduckgo.com##+js(set-attr, div, data-x, -1)
        """)
        let expectedScriptletKinds: [FilterRuleKind] = [
            .advanced, .advanced, .advanced, .advanced,
            .unsupported, .unsupported, .unsupported, .unsupported,
            .advanced, .advanced, .unsupported,
            .advanced, .unsupported, .advanced, .unsupported
        ]
        require(
            scriptletParams.lines.map(\.kind) == expectedScriptletKinds,
            "scriptlet parameter classification: \(scriptletParams.lines.map(\.kind.rawValue))"
        )

        // #1199: AppliedRuleCounts.load records exact compiled JSON byte sizes per blocker.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("applied-rule-counts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let targets = Array(ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS).prefix(2))
        let firstPayload = Data("[{\"trigger\":{\"url-filter\":\".*\"},\"action\":{\"type\":\"css-display-none\",\"selector\":\".ad\"}}]".utf8)
        let secondPayload = Data("[{\"trigger\":{\"url-filter\":\"ads\"},\"action\":{\"type\":\"block\"}}]".utf8)
        try firstPayload.write(to: tempDir.appendingPathComponent(targets[0].rulesFilename))
        try secondPayload.write(to: tempDir.appendingPathComponent(targets[1].rulesFilename))
        let loaded = AppliedRuleCounts.load(targets: targets, groupIdentifier: "test.group", containerURL: tempDir)
        require(loaded.jsonBytesByTarget[targets[0].bundleIdentifier] == firstPayload.count, "first blocker byte count")
        require(loaded.jsonBytesByTarget[targets[1].bundleIdentifier] == secondPayload.count, "second blocker byte count")
        require(loaded.elementHidingByTarget[targets[0].bundleIdentifier] == 1, "first blocker hiding count")
        require(loaded.elementHidingByTarget[targets[1].bundleIdentifier] == 0, "second blocker hiding count")

        let empty = FilterRuleAnalysis.analyze(content: "")
        require(empty.lines.isEmpty, "empty content yields zero lines")

        let trailingNewline = FilterRuleAnalysis.analyze(content: "! header\n\n||example.com^\n")
        require(trailingNewline.lines.map(\.kind) == [.comment, .comment, .network], "blank line is comment and trailing newline does not add an extra line")
        require(trailingNewline.lines.map(\.text) == ["! header", "", "||example.com^"], "trailing newline preserves exact lines")

        let crlfContent = "! Title: CRLF\r\n||one.example^\r\n\r\nexample.com##.ad\r\n||one.example^"
        let crlfAnalysis = FilterRuleAnalysis.analyze(content: crlfContent)
        require(crlfAnalysis.lines.map(\.kind) == [.comment, .network, .comment, .elementHiding, .duplicate], "CRLF batch classification matches LF")
        require(crlfAnalysis.lines.map(\.text) == ["! Title: CRLF", "||one.example^", "", "example.com##.ad", "||one.example^"], "CRLF line text preserves lines without CR")

        let unicode = FilterRuleAnalysis.analyze(content: "||café.example^\nexample.com##.ad😀\n||café.example^")
        require(unicode.lines.map(\.kind) == [.network, .elementHiding, .duplicate], "UTF-8 batch classification preserves indices across multi-byte lines")

        print("PASS test_issue_675_rule_analysis")
    }
}
