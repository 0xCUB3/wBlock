import Foundation
@testable import wBlockCoreService

// Consolidated UserStyle parsing, matching, preprocessors (default, USO, Less, Stylus),
// packaged compiler staging, remote Less import inlining, artifact caching, and
// compiler timeout/recovery tests.

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fail(message) }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected { fail("\(message)\nactual: \(actual)\nexpected: \(expected)") }
}

@main
struct UserStyleCompilerSuite {
    static func main() {
        runWithMainRunLoopPump(timeoutSeconds: 60) {
            testPackagedCompilersAndStaging()

            var overrides: [String: String] = [:]
            for (name, envVar) in [("less.min", "WBLOCK_LESS_BUNDLE"), ("stylus-jsc", "WBLOCK_STYLUS_BUNDLE")] {
                guard let path = ProcessInfo.processInfo.environment[envVar],
                      let bundle = try? String(contentsOfFile: path, encoding: .utf8) else {
                    fail("\(envVar) must point to the vendored \(name) bundle")
                }
                overrides[name] = bundle
            }
            UserStyleCompiler.compilerSourceOverrides = overrides

            testDetectionAndMetadata()
            testSectionParsingAndMatching()
            testEffectiveCSSAssembly()
            testVariableResolution()
            testLessAndStylusCompilation()
            testCompiledStyleCacheAndArtifactIdentity()
            testUserScriptIntegration()
            testStyleURLSupport()
            testRemoteImportInlining()
        }

        // Timeout & recovery test manipulates compilerSourceOverrides and debugDeadlineOverride
        // and runs on a tight deadline pump.
        testCompilerTimeoutAndRecovery()

        print("PASS: userstyle compiler suite")
    }

    private static func runWithMainRunLoopPump(timeoutSeconds: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            work()
            done.signal()
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while done.wait(timeout: .now()) == .timedOut && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        expect(Date() < deadline, "userstyle test exceeded \(timeoutSeconds)s wall bound")
    }

    // MARK: - 1. Packaged Compilers & Local Import Staging (#511)

    private static func testPackagedCompilersAndStaging() {
        for (preprocessor, body, expected) in [
            ("less", "@accent: red; .a { color: @accent; .b { display: block; } }", ".a .b"),
            ("stylus", "accent = red\n.a\n  color accent\n  .b\n    filter invert(65%) saturate(277%)\n    color tint(#000, 50%)", "#7f7f7f"),
        ] {
            let source = "/* ==UserStyle==\n@name \(preprocessor)\n@preprocessor \(preprocessor)\n==/UserStyle== */\n\(body)\n"
            guard let parsed = UserStyleSupport.parsed(from: source) else { fail("\(preprocessor) did not parse") }
            expect(parsed.isCompiled, "\(preprocessor) failed: \(parsed.compilationError ?? "unknown")")
            let css = UserStyleSupport.effectiveCSS(forContent: source, url: "https://example.com/") ?? ""
            expect(css.contains(expected), "\(preprocessor) output was \(css)")
        }

        func withTempFile(ext: String, content: String, _ body: (URL) throws -> Void) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            try! content.write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: url) }
            try! body(url)
        }

        let execScript = "// ==UserScript==\n// @name Wrong\n// ==/UserScript==\nalert('no');\n"
        for ext in ["css", "styl"] {
            withTempFile(ext: ext, content: execScript) { url in
                do { _ = try UserScriptManager.stageUserScriptImport(fromLocalFile: url); fail(".\(ext) script accepted") }
                catch UserScriptImportError.missingMetadata {}
            }
        }
        let mismatch = "/* ==UserStyle==\n@name Wrong\n@preprocessor less\n==/UserStyle== */\nbody { color: red; }\n"
        withTempFile(ext: "styl", content: mismatch) { url in
            do { _ = try UserScriptManager.stageUserScriptImport(fromLocalFile: url); fail("mismatched .styl accepted") }
            catch UserScriptImportError.stylePreprocessorMismatch(let expected, let declared) {
                expect(expected == "stylus" && declared == "less", "mismatch details")
            }
        }
    }

    // MARK: - 2. Parsing, Matching, Assembly, Variables, Compilation, Cache & Inlining

    private static let sampleStyle = """
    /* ==UserStyle==
    @name           Example Dark
    @namespace      example.com
    @version        1.2.3
    @description    Makes example.com dark.
    @updateURL      https://example.com/styles/dark.user.css
    ==/UserStyle== */

    :root { color-scheme: dark; }

    @-moz-document domain("example.com"), url-prefix("https://app.example.net/dash") {
        body { background: #111 !important; }
        @media (max-width: 600px) { body { font-size: 14px; } }
        .brace-string::before { content: "}"; }
        /* a comment with a sneaky } brace */
    }

    @-moz-document regexp("https://docs\\\\.example\\\\.org/.*") {
        main { max-width: 80ch; }
    }

    @-moz-document url("https://exact.example.com/page") {
        h1 { display: none; }
    }
    """

    private static func testDetectionAndMetadata() {
        expect(UserStyleSupport.isUserStyleContent(sampleStyle), "detects userstyle")
        expect(!UserStyleSupport.isUserStyleContent("// ==UserScript==\n// ==/UserScript=="), "script != style")
        expect(!UserStyleSupport.isUserStyleContent("body {}"), "plain css != style")

        guard let parsed = UserStyleSupport.parsed(from: sampleStyle) else { fail("parse sample") }
        expect(parsed.name == "Example Dark" && parsed.version == "1.2.3" && parsed.description == "Makes example.com dark."
               && parsed.updateURL == "https://example.com/styles/dark.user.css" && parsed.preprocessor == "default" && parsed.isPreprocessorSupported, "metadata")
        let lessParsed = UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name Less\n@preprocessor less\n==/UserStyle== */\n")
        expect(lessParsed?.isPreprocessorSupported == true && UserStyleSupport.isPreprocessorSupported("uso"), "supported preprocessors")
    }

    private static func testSectionParsingAndMatching() {
        guard let parsed = UserStyleSupport.parsed(from: sampleStyle) else { fail("parse sample") }
        expectEqual(parsed.sections.count, 3, "3 sections")
        expect(!parsed.globalCSS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
               && parsed.globalCSS.contains("color-scheme: dark") && !parsed.globalCSS.contains("background: #111"), "global css")

        let s0 = parsed.sections[0]
        expect(s0.conditions.count == 2 && s0.css.contains("@media (max-width: 600px)") && s0.css.contains("content: \"}\"") && s0.css.contains("sneaky } brace"), "section 0 body")
        expect(s0.matches(url: "https://example.com/") && s0.matches(url: "https://www.example.com/x") && !s0.matches(url: "https://notexample.com/"), "domain matching")
        expect(s0.matches(url: "https://app.example.net/dashboard") && !s0.matches(url: "https://app.example.net/other"), "url-prefix matching")

        let s1 = parsed.sections[1]
        expect(s1.matches(url: "https://docs.example.org/guide") && !s1.matches(url: "https://docs.example.org") && !s1.matches(url: "https://prefix.docs.example.org/guide"), "regexp matching")

        let s2 = parsed.sections[2]
        expect(s2.matches(url: "https://exact.example.com/page") && !s2.matches(url: "https://exact.example.com/page2"), "exact url matching")

        let serialized = parsed.serializedConditions
        expect(serialized.contains("global") && serialized.contains("domain:example.com") && serialized.contains("url-prefix:https://app.example.net/dash"), "serialized tokens")
        expect(UserStyleSupport.matches(serializedConditions: serialized, url: "https://anything.invalid/"), "global matches all")
        let sectionOnly = serialized.filter { $0 != "global" }
        expect(UserStyleSupport.matches(serializedConditions: sectionOnly, url: "https://example.com/") && !UserStyleSupport.matches(serializedConditions: sectionOnly, url: "https://unrelated.invalid/"), "serialized section matching")
    }

    private static func testEffectiveCSSAssembly() {
        let css = UserStyleSupport.effectiveCSS(forContent: sampleStyle, url: "https://example.com/") ?? ""
        expect(css.contains("color-scheme: dark") && css.contains("background: #111") && !css.contains("max-width: 80ch") && !css.contains("@-moz-document") && !css.contains("==UserStyle=="), "effective css matching")
        let unrelated = UserStyleSupport.effectiveCSS(forContent: sampleStyle, url: "https://unrelated.invalid/") ?? ""
        expect(unrelated.contains("color-scheme: dark") && !unrelated.contains("background: #111"), "global only on unrelated")

        let sectionOnly = "/* ==UserStyle==\n@name Sections Only\n==/UserStyle== */\n@-moz-document domain(\"example.com\") { body { margin: 0; } }"
        expect(UserStyleSupport.effectiveCSS(forContent: sectionOnly, url: "https://other.invalid/") == nil, "no css when unmatched")

        let commentHeader = "/* ==UserStyle==\n@name Comment\n==/UserStyle== */\n/** Theme header **/\n@-moz-document domain(\"example.com\") { body { margin: 0; } }"
        expect(UserStyleSupport.parsed(from: commentHeader)?.serializedConditions.contains("global") == false
               && UserStyleSupport.effectiveCSS(forContent: commentHeader, url: "https://other.invalid/") == nil
               && UserStyleSupport.effectiveCSS(forContent: commentHeader, url: "https://example.com/")?.contains("margin: 0") == true, "comment header not global")

        expect(UserStyleSupport.containsMeaningfulCSS("/**/x") && !UserStyleSupport.containsMeaningfulCSS("/* a */ \n\t /* b */") && !UserStyleSupport.containsMeaningfulCSS("/* unterminated"), "meaningful css")

        let nsStyle = "/* ==UserStyle==\n@name NS\n==/UserStyle== */\n@namespace url(http://www.w3.org/1999/xhtml);\n@-moz-document domain(\"example.com\") { body { margin: 0; } }"
        let nsCSS = UserStyleSupport.effectiveCSS(forContent: nsStyle, url: "https://example.com/") ?? ""
        expect(UserStyleSupport.parsed(from: nsStyle)?.serializedConditions.contains("global") == false
               && UserStyleSupport.effectiveCSS(forContent: nsStyle, url: "https://other.invalid/") == nil
               && nsCSS.contains("@namespace url(http://www.w3.org/1999/xhtml);") && nsCSS.contains("margin: 0"), "@namespace preamble")
    }

    private static func testVariableResolution() {
        let defVars = """
        /* ==UserStyle==
        @name Vars
        @var color accent "Accent color" #ff0040
        @var checkbox compact "Compact mode" 1
        @var text brand 'Brand' "wBlock"
        @var range fontSize "Font size" [14, 8, 30, 1, "px"]
        @var select theme "Theme" { "Light": "light", "Dark*": "dark" }
        @var select flavor "Flavor" ["latte:Latte", "frappe:Frappé", "mocha:Mocha*"]
        ==/UserStyle== */
        body { color: var(--accent); }
        """
        let css = UserStyleSupport.effectiveCSS(forContent: defVars, url: "https://x.invalid/") ?? ""
        expect(css.hasPrefix(":root {") && css.contains("--accent: #ff0040;") && css.contains("--compact: 1;")
               && css.contains("--brand: wBlock;") && css.contains("--fontSize: 14px;")
               && css.contains("--theme: dark;") && css.contains("--flavor: mocha;"), "default @var resolution (#578)")

        let uso = """
        /* ==UserStyle==
        @name USO Vars
        @preprocessor uso
        @advanced dropdown layout "Layout" {
            wide "Wide*" <<<EOT
        main { width: 100%; } EOT;
            narrow "Narrow" <<<EOT
        main { width: 60ch; } EOT;
        }
        @advanced color bg "Background" #222222
        @advanced image hero "Hero" { hero1 "First*" "https://example.com/hero.png" }
        ==/UserStyle== */
        /*[[layout]]*/
        body { background: /*[[bg]]*/; background-image: url(/*[[hero]]*/); }
        /*[[missing]]*/
        """
        let usoCSS = UserStyleSupport.effectiveCSS(forContent: uso, url: "https://x.invalid/") ?? ""
        expect(usoCSS.contains("main { width: 100%; }") && !usoCSS.contains("width: 60ch")
               && usoCSS.contains("background: #222222;") && usoCSS.contains("url(https://example.com/hero.png)")
               && usoCSS.contains("/*[[missing]]*/") && !usoCSS.contains(":root {"), "USO @advanced resolution")
    }

    private static func testLessAndStylusCompilation() {
        let less = """
        /* ==UserStyle==
        @name Less compilation
        @preprocessor less
        @var color accent "Accent" #e91e63
        @var text label "Label" "wBlock"
        ==/UserStyle== */
        @outside: red;
        .outside-mixin() { border: 1px solid blue; }
        @-moz-document domain("example.com") {
            .card { color: @accent; content: @label; .outside-mixin(); .child { display: block; } }
        }
        """
        guard let parsed = UserStyleSupport.parsed(from: less), parsed.isCompiled else { fail("Less compile") }
        expect(!parsed.serializedConditions.contains("global"), "Less decls not global")
        let css = UserStyleSupport.effectiveCSS(forContent: less, url: "https://example.com/page") ?? ""
        expect(css.contains("color: #e91e63") && css.contains("wBlock") && css.contains("border: 1px solid blue") && css.contains(".card .child"), "Less output")
        expect(UserStyleSupport.effectiveCSS(forContent: less, url: "https://unrelated.invalid/") == nil, "scoped Less")

        let importedCSS = try! UserStyleCompiler.compile("@import url(\"https://example.com/theme.css\"); body { color: red; }", variables: [])
        expect(importedCSS.contains("@import url(\"https://example.com/theme.css\")"), "CSS @import kept")

        let malformed = "/* ==UserStyle==\n@name Broken\n@preprocessor less\n==/UserStyle== */\nbody { color: red;"
        let broken = UserStyleSupport.parsed(from: malformed)!
        let req = UserStyleSupport.compilationRequest(for: malformed, preprocessor: "less", variables: [])
        expect(UserStyleSupport.isUserStyleContent(malformed) && !broken.isCompiled && !req.source.contains("==UserStyle==")
               && req.source.filter { $0 == "\n" }.count == malformed.filter { $0 == "\n" }.count
               && (broken.compilationError ?? "").contains("line 5")
               && UserStyleSupport.effectiveCSS(forContent: malformed, url: "https://example.com/") == nil, "malformed Less diagnostics")

        let undef = ".before { color: red; }\n/* ==UserStyle==\n@name Undef\n@preprocessor less\n==/UserStyle== */\n.after { color: @missing; }"
        expect((UserStyleSupport.parsed(from: undef)?.compilationError ?? "").contains("line 6"), "Less globals preserve line numbers")

        let stylus = "/* ==UserStyle==\n@name Stylus\n@preprocessor stylus\n==/UserStyle== */\n.card\n  color: red\n  .child\n    display: block"
        expect(UserStyleSupport.parsed(from: stylus)?.isCompiled == true
               && (UserStyleSupport.effectiveCSS(forContent: stylus, url: "https://example.com/") ?? "").contains(".card .child"), "Stylus compile")

        let stylusBuiltins = """
        /* ==UserStyle==
        @name Stylus built-ins
        @preprocessor stylus
        @var color accent 'Accent' #123456
        @var range amount 'Amount' [10, 0, 100, 1, '%']
        @var select palette 'Palette' {'First': 'red', 'Chosen*': 'blue'}
        @var select size 'Size' ['10px*', '20px']
        ==/UserStyle== */
        @-moz-document domain("example.com") {
          .icon {
            filter: invert(65%) sepia(95%) saturate(277%) hue-rotate(357deg) brightness(105%) contrast(80%);
            color: lighten(accent, amount);
            border-color: tint(#000, 50%);
            background-color: palette;
            width: size * 2;
            background: url("data:image/png;base64,AA==");
          }
        }
        """
        let builtinCSS = UserStyleSupport.effectiveCSS(forContent: stylusBuiltins, url: "https://example.com/") ?? ""
        expect(builtinCSS.contains("invert(65%) sepia(95%) saturate(277%)") && builtinCSS.contains("#194878") && builtinCSS.contains("#7f7f7f")
               && builtinCSS.contains("background-color: #00f") && builtinCSS.contains("width: 20px") && builtinCSS.contains("data:image/png;base64,AA==")
               && (UserStyleSupport.effectiveCSS(forContent: stylusBuiltins, url: "https://unrelated.invalid/") ?? "").isEmpty, "Stylus built-ins & scope")

        let dupStylus = "/* ==UserStyle==\n@name Dup\n@preprocessor stylus\n@var color accent \"First\" red\n@var color accent \"Second\" blue\n==/UserStyle== */\nbody\n  color accent"
        expect((UserStyleSupport.effectiveCSS(forContent: dupStylus, url: "https://example.com/") ?? "").contains("#00f"), "duplicate Stylus var uses last")
        let dupLess = "/* ==UserStyle==\n@name Dup\n@preprocessor less\n@var color accent \"First\" red\n@var color accent \"Second\" blue\n==/UserStyle== */\nbody { color: @accent; }"
        let dupLessCSS = UserStyleSupport.effectiveCSS(forContent: dupLess, url: "https://example.com/") ?? ""
        expect(dupLessCSS.contains("#0000ff") || dupLessCSS.contains("blue"), "duplicate Less var uses last")

        expect(UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name I\n@preprocessor stylus\n==/UserStyle== */\n.a { @import 'remote'; color: red; }")?.isCompiled == false, "inline import rejected")
        expect(UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name I\n@preprocessor stylus\n==/UserStyle== */\n@import 'remote'")?.isCompiled == false, "Stylus import rejected")

        for (p, rev) in [("less", UserStylePreprocessorService.lessRevision), ("stylus", UserStylePreprocessorService.stylusRevision)] {
            expect(UserStylePreprocessorService.backend(for: p) != nil && UserStylePreprocessorService.compilerRevision(for: p) == rev, "\(p) backend/revision")
        }

        do {
            _ = try UserStyleCompiler.compile(String(repeating: "a", count: UserStyleCompiler.maximumSourceBytes + 1), variables: [])
            fail("oversized Less should throw")
        } catch let e as UserStyleCompiler.CompilationError {
            expect(e.message.contains("2 MiB"), "oversized reports bound")
        } catch { fail("wrong error for oversized Less") }
    }

    private static func testCompiledStyleCacheAndArtifactIdentity() {
        let source = "/* ==UserStyle==\n@name Cache Probe\n@preprocessor less\n==/UserStyle== */\nbody { color: red; }"
        let changed = source.replacingOccurrences(of: "red", with: "blue")
        let id = UUID()
        var installed = UserScript(id: id, name: "Cache Probe", content: source)
        installed.replaceContentAndParseMetadata(source, compiledBody: "installed-css")
        var candidate = installed
        candidate.replaceContentAndParseMetadata(changed, compiledBody: "candidate-css")
        expect(installed.compiledStyleBody == "installed-css" && candidate.compiledStyleBody == "candidate-css" && installed.content == source, "transient body keyed by source")

        expect(UserStyleSupport.effectiveCSS(forContent: source, compiledBody: "body { color: red; }", url: "https://example.com")?.contains("color: red") == true, "precompiled works")
        expect(UserStyleSupport.effectiveCSS(forContent: source, compiledBody: nil, url: "https://example.com") == nil, "fails closed without compiled body")

        let req = UserStyleSupport.compilationRequest(for: source, preprocessor: "less", variables: [])
        let artifact = UserStyleCompiledArtifact(request: req, compilerRevision: UserStylePreprocessorService.lessRevision, body: "body { color: red; }")
        expect(UserStylePreprocessorService.validate(artifact, for: req), "exact artifact validates")
        expect(!UserStylePreprocessorService.validate(artifact, for: UserStyleSupport.compilationRequest(for: changed, preprocessor: "less", variables: [])), "changed source rejects")
        expect(!UserStylePreprocessorService.validate(artifact, for: UserStyleCompilationRequest(source: req.source, preprocessor: "less", variables: [], options: ["compress": "true"], sourceDigest: req.sourceDigest)), "changed options rejects")
        expect(!UserStylePreprocessorService.validate(UserStyleCompiledArtifact(request: req, compilerRevision: "other", body: artifact.body), for: req), "changed revision rejects")

        var tampered = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(artifact)) as! [String: Any]
        tampered["body"] = "body { color: blue; }"
        let decoded = try! JSONDecoder().decode(UserStyleCompiledArtifact.self, from: JSONSerialization.data(withJSONObject: tampered))
        expect(!UserStylePreprocessorService.validate(decoded, for: req), "tampered body rejects")
    }

    private static func testUserScriptIntegration() {
        var style = UserScript(name: "fallback", content: sampleStyle); style.parseMetadata()
        expect(style.isUserStyle && style.name == "Example Dark" && style.version == "1.2.3" && style.runAt == "document-start"
               && style.updateURL == "https://example.com/styles/dark.user.css" && style.grant.isEmpty && style.require.isEmpty
               && style.matches(url: "https://example.com/") && style.matches(url: "https://unrelated.invalid/"), "UserScript style integration")

        var scoped = UserScript(name: "x", content: "/* ==UserStyle==\n@name Scoped\n==/UserStyle== */\n@-moz-document domain(\"example.com\") { body { margin: 0; } }")
        scoped.parseMetadata()
        expect(scoped.isUserStyle && scoped.matches(url: "https://example.com/a") && !scoped.matches(url: "https://other.invalid/"), "scoped UserScript style")

        var matchScoped = UserScript(name: "m", content: "/* ==UserStyle==\n@name DDG\n@match *://*.duckduckgo.com/*\n@exclude-match *://*.duckduckgo.com/settings*\n==/UserStyle== */\ndiv { visibility: hidden; }")
        matchScoped.parseMetadata()
        expect(matchScoped.isUserStyle && matchScoped.matches(url: "https://duckduckgo.com/?q=x") && matchScoped.matches(url: "https://html.duckduckgo.com/html")
               && !matchScoped.matches(url: "https://duckduckgo.com/settings?x") && !matchScoped.matches(url: "https://example.com/") && !matchScoped.matches.contains("global")
               && UserStyleSupport.effectiveCSS(forContent: matchScoped.content, url: "https://duckduckgo.com/") != nil
               && UserStyleSupport.effectiveCSS(forContent: matchScoped.content, url: "https://example.com/") == nil, "@match userstyle (#599)")

        var script = UserScript(name: "s", content: "// ==UserScript==\n// @name JS\n// ==/UserScript==\nconst s = \"/* ==UserStyle== */ ==/UserStyle==\";")
        script.parseMetadata()
        expect(!script.isUserStyle, "userscript wins over embedded UserStyle markers")
    }

    private static func testStyleURLSupport() {
        for valid in ["https://example.com/styles/dark.user.css", "https://example.com/styles/site.css",
                      "https://example.com/styles/theme.less", "https://example.com/raw?filename=theme.less"] {
            expect(UserScriptURLSupport.validatedRemoteURL(from: valid) != nil, "valid style URL \(valid)")
        }
        expect(UserScriptURLSupport.validatedRemoteURL(from: "https://example.com/styles/dark.scss") == nil, ".scss rejected")
        expect(UserStyleSupport.isUserStylePath("/styles/theme.less"), ".less path")
        for (ext, prep) in [("less", "less"), ("styl", "stylus")] {
            let pURL = URL(string: "https://example.com/styles/theme.\(ext)")!
            let qURL = URL(string: "https://example.com/raw?filename=theme.\(ext)")!
            expect(UserScriptURLSupport.validatedRemoteURL(from: pURL.absoluteString) != nil
                   && UserScriptURLSupport.validatedRemoteURL(from: qURL.absoluteString) != nil
                   && UserStyleSupport.isUserStyleURL(qURL)
                   && UserStyleSupport.expectedPreprocessor(for: pURL) == prep
                   && UserStyleSupport.expectedPreprocessor(for: qURL) == prep
                   && UserScriptURLSupport.displayName(forFilename: "theme.\(ext)") == "theme", ".\(ext) URL support")
        }
        expectEqual(UserScriptURLSupport.displayName(forFilename: "dark.user.css"), "dark", "strip .user.css")
        expectEqual(UserScriptURLSupport.displayName(forFilename: "site.css"), "site", "strip .css")
        expectEqual(UserScriptURLSupport.displayName(forRemoteURL: URL(string: "https://example.com/raw?filename=theme.less")!), "theme", "strip query .less")
    }

    private static func testRemoteImportInlining() {
        let style = """
        /* ==UserStyle==
        @name Remote import
        @preprocessor less
        ==/UserStyle== */
        @import (less) "https://example.com/lib/palette.less";
        @-moz-document domain("example.com") { body { color: @accent-from-lib; .lib-border(); } }
        """
        expect(UserStyleRemoteImportInliner.containsRemoteLessImports(in: style), "detects remote less import")
        expect(UserStyleRemoteImportInliner.containsRemoteLessImports(in: style.replacingOccurrences(of: "@preprocessor less", with: "@preprocessor Less")), "case-insensitive preprocessor")
        expect(!UserStyleRemoteImportInliner.containsRemoteLessImports(in: style.replacingOccurrences(of: "@preprocessor less", with: "@preprocessor uso")), "non-Less skipped")
        expectEqual(UserStyleRemoteImportInliner.inlineableImports(in: style).map(\.url), ["https://example.com/lib/palette.less"], "extracts import URL")

        let skipped = """
        @import "local/thing.less";
        @import "https://example.com/screen.less" print;
        @import (css) "https://example.com/forced-css.less";
        @import "https://example.com/plain.css";
        @import (reference) "https://example.com/ref.less";
        /* @import (less) "https://example.com/comment.less"; */
        // @import (less) "https://example.com/line-comment.less";
        .rule { content: "@import (less) 'https://example.com/string.less';"; }
        """
        expect(UserStyleRemoteImportInliner.inlineableImports(in: skipped).isEmpty, "disqualified imports skipped")
        expect(!UserStyleRemoteImportInliner.inlineableImports(in: "@import url( 'https://example.com/via-url.less' );").isEmpty, "url() form qualifies")

        let done = DispatchSemaphore(value: 0)
        var ok = false
        Task {
            defer { done.signal() }
            var fetches = 0
            let inlined = try! await UserStyleRemoteImportInliner.inliningRemoteImports(in: style) { url in
                fetches += 1
                expectEqual(url.absoluteString, "https://example.com/lib/palette.less", "fetch URL")
                return "@accent-from-lib: #abcdef;\n.lib-border() { border-width: 2px; }\n"
            }
            expect(fetches == 1 && UserStyleRemoteImportInliner.inlineableImports(in: inlined).isEmpty && inlined.contains("@accent-from-lib: #abcdef;"), "inlined once")
            expect(UserStyleSupport.parsed(from: inlined)?.isCompiled == true, "inlined compiles")
            let css = UserStyleSupport.effectiveCSS(forContent: inlined, url: "https://example.com/page") ?? ""
            expect(css.contains("#abcdef") && css.contains("border-width: 2px"), "library symbols resolve (#578)")

            let nested = "/* ==UserStyle==\n@name Nested\n@preprocessor less\n==/UserStyle== */\n@import (less) \"https://example.com/a.less\";\n@import (less) \"https://example.com/a.less\";"
            var seen: [String] = []
            let nestedOut = try! await UserStyleRemoteImportInliner.inliningRemoteImports(in: nested) { url in
                seen.append(url.absoluteString)
                return url.absoluteString.hasSuffix("a.less") ? "@import (less) \"https://example.com/b.less\";\n.from-a() {}" : ".from-b() {}"
            }
            expect(seen == ["https://example.com/a.less", "https://example.com/b.less"] && nestedOut.contains(".from-a") && nestedOut.contains(".from-b"), "recursive import-once")

            do {
                var n = 0
                _ = try await UserStyleRemoteImportInliner.inliningRemoteImports(in: nested) { _ in n += 1; return "@import (less) \"https://example.com/deep-\(n).less\";" }
                fail("over-deep chain must fail")
            } catch is UserStyleRemoteImportInliner.InlineError {} catch { fail("wrong depth error") }

            struct StubError: Error {}
            do {
                _ = try await UserStyleRemoteImportInliner.inliningRemoteImports(in: style) { _ in throw StubError() }
                fail("fetch failure must throw")
            } catch let e as UserStyleRemoteImportInliner.InlineError { expect(e.message.contains("palette.less"), "names URL") }
            catch { fail("wrong fetch error") }

            let plain = "/* ==UserStyle==\n@name Plain\n==/UserStyle== */\n@import \"https://example.com/x.less\";\nbody { color: red; }"
            let untouched = try! await UserStyleRemoteImportInliner.inliningRemoteImports(in: plain) { _ in fail("plain CSS must not fetch") }
            expectEqual(untouched, plain, "plain CSS untouched")
            ok = true
        }
        done.wait()
        expect(ok, "remote import inlining completed")
    }

    // MARK: - 3. Compiler Timeout & Sandbox Recovery (#511)

    private static func testCompilerTimeoutAndRecovery() {
        defer {
            UserStyleCompiler.debugDeadlineOverride = nil
            UserStyleCompiler.compilerSourceOverrides = [:]
        }
        UserStyleCompiler.debugDeadlineOverride = 0.25
        UserStyleCompiler.compilerSourceOverrides = ["less.min": "while (true) {}"]
        nonisolated(unsafe) var timeoutError: Error?
        runWithMainRunLoopPump(timeoutSeconds: 5) {
            do { _ = try UserStyleCompiler.compile("body { color: red; }", variables: []) }
            catch { timeoutError = error }
        }
        expect(timeoutError?.localizedDescription.contains("timed out") == true, "localized timeout error")

        UserStyleCompiler.compilerSourceOverrides = ["less.min":
            "if (typeof fetch !== 'undefined' || typeof XMLHttpRequest !== 'undefined' || " +
            "typeof WebSocket !== 'undefined' || typeof importScripts !== 'undefined' || " +
            "typeof navigator !== 'undefined' || typeof crypto !== 'undefined' || " +
            "typeof BroadcastChannel !== 'undefined' || typeof webkit !== 'undefined') " +
            "{ throw new Error('worker capability leak'); } " +
            "self.less={render:function(source, options, callback){callback(null,{css:source});}}"
        ]
        nonisolated(unsafe) var recoveredCSS: String?
        runWithMainRunLoopPump(timeoutSeconds: 5) {
            recoveredCSS = try? UserStyleCompiler.compile("body { color: red; }", variables: [])
        }
        expect(recoveredCSS?.contains("color: red") == true, "recovers after timeout without worker capability leaks")
    }
}
