import Foundation

@main
struct FilterListValidationTests {
    static func main() {
        expectValidURL("https://example.com/filter.txt", "expected .txt filter URLs to be accepted")
        expectValidURL("https://example.com/subscriptions/filter", "expected extensionless filter URLs to remain accepted")
        expectInvalidURL("https://example.com/script.user.js", "expected .user.js URLs to be rejected as filters")
        expectInvalidURL(
            "https://testcases.agrd.dev/Userscripts/GMapiV4Tester/GMapi_v4-tester.user.js",
            "expected the GMapi tester userscript URL to be rejected as a filter"
        )
        expectInvalidURL("https://example.com/script.js", "expected .js URLs to be rejected as filters")
        expectInvalidURL("ftp://example.com/filter.txt", "expected non-http(s) URLs to be rejected")

        expectParsedURLs(
            """
            https://example.com/one.txt
            https://example.com/two.list
            """,
            expected: ["https://example.com/one.txt", "https://example.com/two.list"],
            invalidLineNumbers: [],
            "expected newline-separated filter URLs to be parsed"
        )
        expectParsedURLs(
            "\r\n<https://example.com/filter.txt?parts=one,two;three>\r\n\r\nhttps://example.com/filter.txt?parts=one,two;three",
            expected: ["https://example.com/filter.txt?parts=one,two;three"],
            invalidLineNumbers: [],
            "expected CRLF, blank lines, URL punctuation, wrappers, and duplicates to be handled"
        )
        expectParsedURLs(
            "https://example.com/Filter.txt\nhttps://example.com/filter.txt\nnot-a-url\nhttps://example.com/script.user.js",
            expected: ["https://example.com/Filter.txt", "https://example.com/filter.txt"],
            invalidLineNumbers: [3, 4],
            "expected exact URL identity and invalid line numbers to be preserved"
        )

        expectNormalizedURLInput(
            from: "",
            to: "\n\nhttps://example.com/filter.txt\n\n\n",
            expected: "https://example.com/filter.txt",
            "expected a pasted URL with extra blank lines to collapse onto one visible line"
        )
        expectNormalizedURLInput(
            from: "",
            to: """
            https://raw.githubusercontent.com/easylist/easylist/master/easylist/
            easylist_general_block.txt
            """,
            expected: "https://raw.githubusercontent.com/easylist/easylist/master/easylist/easylist_general_block.txt",
            "expected a wrapped pasted URL to be rejoined"
        )
        expectNormalizedURLInput(
            from: "",
            to: """
            https://example.com/one.txt

            https://example.com/two.list
            """,
            expected: "https://example.com/one.txt\nhttps://example.com/two.list",
            "expected multiple pasted URLs to stay one per line"
        )
        expectSingleNormalizedURLInput(
            from: "",
            to: """
            https://example.com/one.txt
            https://example.com/two.list
            """,
            expected: "https://example.com/one.txt",
            "expected single URL mode to keep only the first pasted URL"
        )
        expectNormalizedURLInput(
            from: "https://example.com/one.txt",
            to: "https://example.com/one.txt\n",
            expected: "https://example.com/one.txt\n",
            "expected Return after a typed URL to keep a single trailing newline"
        )
        expectEqual(
            FilterListURLSupport.looksLikePaste(from: "https://example.com/one.txt", to: "https://example.com/one.txt\n"),
            false,
            "expected a single Return not to be treated as a paste"
        )
        expectEqual(
            FilterListURLSupport.looksLikePaste(from: "", to: "https://example.com/filter.txt\n\n"),
            true,
            "expected inserting a full URL to be treated as a paste"
        )

        // #772: typing must never merge lines.
        expectNormalizedURLInput(
            from: "https://example.com/one.txt\n",
            to: "https://example.com/one.txt\nww",
            expected: "https://example.com/one.txt\nww",
            "expected fast typing on a new line to stay on that line"
        )
        expectNormalizedURLInput(
            from: "https://example.com/one.txt\nwww.example.com/two.txt",
            to: "https://example.com/one.txt\nhttps://www.example.com/two.txt",
            expected: "https://example.com/one.txt\nhttps://www.example.com/two.txt",
            "expected fixing a line by inserting a scheme to leave the other lines alone"
        )
        expectNormalizedURLInput(
            from: "https://example.com/one.txt\nwww.example.com/two.txt\nbad line",
            to: "https://example.com/one.tx\nwww.example.com/two.txt\nbad line",
            expected: "https://example.com/one.tx\nwww.example.com/two.txt\nbad line",
            "expected deleting inside a valid URL not to pull the invalid lines below into it"
        )
        expectNormalizedURLInput(
            from: "https://example.com/one.txt\nwww.example.com/two.txt",
            to: "https://example.com/one.txt\nwww.example.com/two.txt\nhttps://example.com/three.txt",
            expected: "https://example.com/one.txt\nwww.example.com/two.txt\nhttps://example.com/three.txt",
            "expected pasting a URL below an invalid line to leave the invalid line in place"
        )
        expectNormalizedURLInput(
            from: "https://example.com/one.txt\n",
            to: "https://example.com/one.txt\nhttps://raw.githubusercontent.com/easylist/easylist/master/easylist/\neasylist_general_block.txt",
            expected: "https://example.com/one.txt\nhttps://raw.githubusercontent.com/easylist/easylist/master/easylist/easylist_general_block.txt",
            "expected a wrapped URL pasted after an existing line to rejoin only itself"
        )
        expectNormalizedURLInput(
            from: "",
            to: "https://example.com/one.txt\nwww.example.com/two.txt",
            expected: "https://example.com/one.txt\nwww.example.com/two.txt",
            "expected a pasted complete URL not to absorb the invalid line under it"
        )

        expectValidContent(
            """
            ! Title: Test List
            ||example.com^
            """,
            "expected ordinary Adblock syntax to be accepted"
        )
        expectValidContent(
            """
            import.example.com
            class.example.com
            return.example.com
            """,
            "expected keyword-looking host-only ABP rules to be accepted"
        )
        expectValidContent(
            """
            # Title: Hosts
            127.0.0.1 localhost
            0.0.0.0 ads.example.com # tracker
            """,
            "expected hosts-file lists to be accepted"
        )
        precondition(
            FilterListContentProcessing.normalizedContent(from: "0.0.0.0 localhost\n127.0.0.1 a.example b.example")
                == "||a.example^\n||b.example^",
            "expected hosts entries to become domain rules"
        )
        let mixedHosts = "0.0.0.0 K.example\r\nfe80::1%en0 _sub.Example.com bad_tld.com_\u{2028}!#unsupported arg\n"
        var stripped: [String] = []
        let normalizedHosts = FilterListContentProcessing.normalizedContent(from: mixedHosts) { stripped.append($0) }
        expectEqual(normalizedHosts, "||k.example^\n||_sub.example.com^\n", "hosts normalization preserves valid lowercase domains and IPv6 zones")
        expectEqual(stripped, ["!#unsupported arg"], "normalization still reports stripped directives")
        precondition(
            FilterListContentProcessing.normalizedContent(from: "! Title: Domains\nAds.example\n\nb.example")
                == "! Title: Domains\n||ads.example^\n\n||b.example^"
                && FilterListContentProcessing.normalizedContent(from: "||a.example^\n_werbung.php\nexample.com##.ad")
                == "||a.example^\n_werbung.php\nexample.com##.ad",
            "expected only domain-only lists to become domain rules"
        )
        precondition(
            FilterListContentProcessing.normalizedContent(from: "||a.example^\n||b.example^\nC.example")
                == "||a.example^\n||b.example^\n||c.example^",
            "expected domains added to a converted domain list to become domain rules"
        )
        for pasted in [
            "a.example\r\nb.example\n", "  ||a.example^\n##.ad  \n\n", "0.0.0.0 a.example b.example",
            "!#if adguard\n||a.example^\n!#endif\nc.example",
        ] {
            let saved = FilterListContentProcessing.userListContent(from: pasted)
            precondition(
                FilterListContentProcessing.userListContent(from: saved + "\n") == saved,
                "expected Done on an unchanged user list to save the same content: \(pasted.debugDescription)"
            )
        }
        precondition(
            FilterListMetadataParser.parse(from: "# Note: prose\n# Title: Hosts").title == "Hosts",
            "expected # Title headers to be read"
        )
        expectValidContent(
            """
            [Adblock Plus]
            ! Title: Referral Allowlist
            @@||example.com^
            """,
            "expected allowlist-only exception rules to be accepted"
        )
        expectValidContent(
            """
            ! This documentation mentions window.alert() and console.log().
            ! Header: document.querySelector and function examples are prose.
            ||example.com^
            """,
            "expected JavaScript-looking adblock comments and headers to be ignored"
        )
        expectValidContent(
            """
            ||window.example^$script,domain=document.example
            document.example##.paywall
            window.example#@#.allowed
            """,
            "expected hostnames containing window/document and ABP options/cosmetic rules to be accepted"
        )
        expectValidContent(
            """
            ! comments are valid filter-list lines
            !#include /filters/ads.txt
            ||ads.example^
            """,
            "expected comments and directives alongside a network rule to be accepted"
        )
        expectValidContent(
            """
            example.com#%#(()=>{window.advertising = false;})();
            example.com#$#.sponsor { display: none !important; }
            example.com#$?#div:has(> .promotion) { remove: true; }
            example.com#@%#//scriptlet('set-constant', 'adblock', 'false')
            """,
            "expected AdGuard scriptlet and CSS injection rules to be accepted"
        )
        expectValidContent(
            """
            ! Title: YouTube
            www.youtube.com##yt-tab-shape:has-text(/^(Shorts|ショート)$/i)
            www.youtube.com##ytd-guide-entry-renderer:has(a[href*="/shorts"])
            m.youtube.com##ytm-pivot-bar-item-renderer:has(a[href*="/shorts"])
            """,
            "expected cosmetic-only YouTube gist lists to be accepted"
        )
        expectInvalidContent(
            """
            // ==UserScript==
            // @name GMapi V4 Tester
            // @match *://*/*
            // ==/UserScript==
            console.log('not a filter');
            """,
            "expected userscript metadata blocks to be rejected as filters"
        )
        expectInvalidContent("<html><body>challenge</body></html>", "expected HTML to be rejected")
        expectEqual(FilterListContentValidator.firstInvalidRuleLine(in: "||ads.example^\nnot a rule\nexample.com##.ad"), 2,
                    "expected a prose line to fail even beside valid rules")
        expectEqual(FilterListContentValidator.firstInvalidRuleLine(in: [
            "! comment", "# hosts comment", "[Adblock Plus 2.0]", "0.0.0.0 ads.example", "127.0.0.1\ttracker.example",
            "example.com##div[title=\"a b\"]", "example.com#$#body { color: red !important; }",
            "example.com##+js(set, a b)", "/ad banner/$script", "||a.com^$domain=x.com|y.com", "",
        ].joined(separator: "\n")), nil, "expected selectors, scriptlets, regexes, and hosts entries to stay valid")
        expectInvalidContent(
            "[{\"trigger\":{\"url-filter\":\"example\"},\"action\":{\"type\":\"block\"}}]",
            "expected Safari content blocker JSON to be rejected without a semantic importer"
        )
        expectInvalidContent("console.log('masquerading as a filter');", "expected JavaScript content to be rejected")
        expectInvalidContent(
            "! harmless comment\nwindow.alert('executable');",
            "expected executable JavaScript outside comments to remain rejected"
        )
        expectInvalidContent(
            "const rule = '||example.com^';",
            "expected JavaScript declarations to be rejected even when they contain filter text"
        )
        expectInvalidContent(
            "(() => { document.example = true; })();",
            "expected JavaScript arrow-function files to be rejected"
        )
        expectSupportedFile("rules.txt", "expected .txt filter files to be accepted")
        expectSupportedFile("rules.list", "expected .list filter files to be accepted")
        expectUnsupportedFile("rules.json", "expected Safari content blocker JSON files to be rejected")
        expectUnsupportedFile("script.js", "expected JavaScript files to be rejected as filters")
        expectUnsupportedFile("rules.user.js", "expected userscript files to be rejected as filters")

        // Filter list subscription links (ABP, uBlock Origin, AdGuard, wBlock).
        expectSubscription(
            "abp:subscribe?location=https%3A%2F%2Fexample.com%2Flist.txt&title=My%20Filter",
            location: "https://example.com/list.txt",
            title: "My Filter",
            "expected opaque abp:subscribe links to parse"
        )
        expectSubscription(
            "abp://subscribe/?location=https%3A%2F%2Fexample.com%2Flist.txt&title=My+Filter+%2B+Rules",
            location: "https://example.com/list.txt",
            title: "My Filter + Rules",
            "expected hierarchical abp://subscribe links and + space encoding to parse"
        )
        expectSubscription(
            "ubo:subscribe?location=https%3A%2F%2Fexample.com%2Fubo.txt&amp;title=FilterLists%20Fix",
            location: "https://example.com/ubo.txt",
            title: "FilterLists Fix",
            "expected ubo:subscribe links and &amp;title= quirk to parse"
        )
        expectSubscription(
            "adguard:subscribe?location=https%3A%2F%2Fexample.com%2Fag.txt&title=AdGuard%20List",
            location: "https://example.com/ag.txt",
            title: "AdGuard List",
            "expected adguard:subscribe links to parse"
        )
        expectSubscription(
            "https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Flist.txt%3Fa%3D1%26b%3D2&title=Query%20List",
            location: "https://example.com/list.txt?a=1&b=2",
            title: "Query List",
            "expected subscribe.adblockplus.org links with query parameters in location to parse"
        )
        expectSubscription(
            "wblockapp://subscribe?url=https%3A%2F%2Fexample.com%2Fwb.txt",
            location: "https://example.com/wb.txt",
            title: nil,
            "expected wblockapp://subscribe url= alias without title to parse"
        )
        let roundTripLocation = URL(string: "https://example.com/list.txt?a=1&b=2")!
        guard let builtAppURL = FilterListSubscriptionLink.appURL(location: roundTripLocation, title: "Test + List"),
              let parsedRoundTrip = FilterListSubscriptionLink.parse(builtAppURL) else {
            fail("expected FilterListSubscriptionLink.appURL to build a round-trippable wblockapp://subscribe URL")
        }
        expectEqual(parsedRoundTrip.location, roundTripLocation, "expected round-trip location to match")
        expectEqual(parsedRoundTrip.title, "Test + List", "expected round-trip title to preserve +")

        expectInvalidSubscription("abp:other?location=https%3A%2F%2Fexample.com%2Flist.txt", "expected non-subscribe abp actions to be rejected")
        expectInvalidSubscription("adguard://activate?location=https%3A%2F%2Fexample.com%2Flist.txt", "expected non-subscribe adguard deep links to be rejected")
        expectInvalidSubscription("wblockapp://open?location=https%3A%2F%2Fexample.com%2Flist.txt", "expected non-subscribe wblockapp URLs to be rejected")
        expectInvalidSubscription("abp:subscribe?location=javascript%3Aalert(1)&title=XSS", "expected javascript: location to be rejected")
        expectInvalidSubscription("abp:subscribe?location=file%3A%2F%2F%2Fetc%2Fpasswd&title=File", "expected file:// location to be rejected")
        expectInvalidSubscription("abp:subscribe?location=https%3A%2F%2Fexample.com%2Fevil.user.js&title=Script", "expected .user.js location to be rejected")
        expectInvalidSubscription("https://subscribe.adblockplus.org/?location=https%3A%2F%2Fsubscribe.adblockplus.org%2F%3Flocation%3Dhttps%3A%2F%2Fexample.com%2Fa.txt", "expected nested subscribe redirect to be rejected")
        expectInvalidURL("https://subscribe.adblockplus.org/", "expected bare subscribe.adblockplus.org not to pass validatedRemoteURL")
        expectParsedURLs(
            """
            abp:subscribe?location=https%3A%2F%2Fexample.com%2Fone.txt&title=One
            https://subscribe.adblockplus.org/?location=https%3A%2F%2Fexample.com%2Ftwo.txt&title=Two
            https://subscribe.adblockplus.org/
            """,
            expected: ["https://example.com/one.txt", "https://example.com/two.txt"],
            invalidLineNumbers: [3],
            "expected parseRemoteURLs to unwrap valid subscribe links and reject broken ones"
        )

        print("PASS")
    }

    private static func expectSubscription(
        _ rawURL: String,
        location expectedLocation: String,
        title expectedTitle: String?,
        _ message: String
    ) {
        guard let parsed = FilterListSubscriptionLink.parse(rawURL) else {
            fail("\(message)\nfailed to parse: \(rawURL)")
        }
        expectEqual(parsed.location.absoluteString, expectedLocation, "\(message) (location)")
        expectEqual(parsed.title, expectedTitle, "\(message) (title)")
    }

    private static func expectInvalidSubscription(_ rawURL: String, _ message: String) {
        if let parsed = FilterListSubscriptionLink.parse(rawURL) {
            fail("\(message)\nunexpectedly parsed: \(parsed)")
        }
    }

    private static func expectValidURL(_ rawURL: String, _ message: String) {
        guard FilterListURLSupport.validatedRemoteURL(from: rawURL) != nil else {
            fail(message)
        }
    }

    private static func expectInvalidURL(_ rawURL: String, _ message: String) {
        guard FilterListURLSupport.validatedRemoteURL(from: rawURL) == nil else {
            fail(message)
        }
    }

    private static func expectParsedURLs(
        _ input: String,
        expected: [String],
        invalidLineNumbers: [Int],
        _ message: String
    ) {
        let result = FilterListURLSupport.parseRemoteURLs(from: input)
        guard result.urls.map(\.absoluteString) == expected,
              result.invalidLineNumbers == invalidLineNumbers else {
            fail(message)
        }
    }

    private static func expectNormalizedURLInput(
        from oldValue: String,
        to newValue: String,
        expected: String,
        _ message: String
    ) {
        expectEqual(
            FilterListURLSupport.normalizeURLInput(from: oldValue, to: newValue),
            expected,
            message
        )
    }

    private static func expectSingleNormalizedURLInput(
        from oldValue: String,
        to newValue: String,
        expected: String,
        _ message: String
    ) {
        expectEqual(
            FilterListURLSupport.normalizeSingleURLInput(from: oldValue, to: newValue),
            expected,
            message
        )
    }

    private static func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
        guard actual == expected else {
            fail("\(message)\nactual: \(actual)\nexpected: \(expected)")
        }
    }

    private static func expectValidContent(_ content: String, _ message: String) {
        guard FilterListContentValidator.appearsToBeFilterList(content) else {
            fail(message)
        }
    }

    private static func expectInvalidContent(_ content: String, _ message: String) {
        guard !FilterListContentValidator.appearsToBeFilterList(content) else {
            fail(message)
        }
    }

    private static func expectSupportedFile(_ filename: String, _ message: String) {
        guard FilterListContentValidator.isSupportedLocalFile(URL(fileURLWithPath: filename)) else {
            fail(message)
        }
    }

    private static func expectUnsupportedFile(_ filename: String, _ message: String) {
        guard !FilterListContentValidator.isSupportedLocalFile(URL(fileURLWithPath: filename)) else {
            fail(message)
        }
    }

    private static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}
