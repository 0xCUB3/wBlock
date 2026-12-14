import Foundation
@testable import wBlockCoreService

// Consolidated UserStyle parsing, matching, preprocessors (default, USO, Less, Stylus),
// packaged compiler staging, remote Less import inlining, artifact caching, and
// compiler timeout/recovery tests.

private func fail(_ message: String) -> Never { fputs("FAIL: \(message)\n", stderr); exit(1) }
private func expect(_ condition: @autoclosure () -> Bool, _ message: String) { if !condition() { fail(message) } }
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
                guard let path = ProcessInfo.processInfo.environment[envVar], let bundle = try? String(contentsOfFile: path, encoding: .utf8) else {
                    fail("\(envVar) must point to the vendored \(name) bundle")
                }
                overrides[name] = bundle
            }
            UserStyleCompiler.compilerSourceOverrides = overrides
            testDetectionAndMetadata(); testSectionParsingAndMatching(); testEffectiveCSSAssembly(); testVariableResolution()
            testLessAndStylusCompilation(); testCompiledStyleCacheAndArtifactIdentity(); testUserScriptIntegration(); testStyleURLSupport(); testRemoteImportInlining()
        }
        testCompilerTimeoutAndRecovery()
        print("PASS: userstyle compiler suite")
    }

    private static func runWithMainRunLoopPump(timeoutSeconds: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { work(); done.signal() }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while done.wait(timeout: .now()) == .timedOut && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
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
        let dualBlock = "/* ==UserStyle==\n@name Dual\n==/UserStyle== */\n// ==UserScript==\n// @name Exec\n// ==/UserScript==\nalert('no');\n"
        for ext in ["css", "styl"] {
            for content in [execScript, dualBlock] {
                withTempFile(ext: ext, content: content) { url in
                    do { _ = try UserScriptManager.stageUserScriptImport(fromLocalFile: url); fail(".\(ext) script accepted") }
                    catch UserScriptImportError.missingMetadata {}
                }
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

    private static let sampleStyle = "/* ==UserStyle==\n@name           Example Dark\n@namespace      example.com\n@version        1.2.3\n@description    Makes example.com dark.\n@updateURL      https://example.com/styles/dark.user.css\n==/UserStyle== */\n\n:root { color-scheme: dark; }\n\n@-moz-document domain(\"example.com\"), url-prefix(\"https://app.example.net/dash\") {\n    body { background: #111 !important; }\n    @media (max-width: 600px) { body { font-size: 14px; } }\n    .brace-string::before { content: \"}\"; }\n    /* a comment with a sneaky } brace */\n}\n\n@-moz-document regexp(\"https://docs\\\\.example\\\\.org/.*\") {\n    main { max-width: 80ch; }\n}\n\n@-moz-document url(\"https://exact.example.com/page\") {\n    h1 { display: none; }\n}"

    private static func testDetectionAndMetadata() {
        expect(UserStyleSupport.isUserStyleContent(sampleStyle) && !UserStyleSupport.isUserStyleContent("// ==UserScript==\n// ==/UserScript==") && !UserStyleSupport.isUserStyleContent("body {}"), "detection")
        guard let parsed = UserStyleSupport.parsed(from: sampleStyle) else { fail("parse sample") }
        expect(parsed.name == "Example Dark" && parsed.version == "1.2.3" && parsed.description == "Makes example.com dark."
               && parsed.updateURL == "https://example.com/styles/dark.user.css" && parsed.preprocessor == "default" && parsed.isPreprocessorSupported
               && UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name Less\n@preprocessor less\n==/UserStyle== */\n")?.isPreprocessorSupported == true
               && UserStyleSupport.isPreprocessorSupported("uso"), "metadata & supported preprocessors")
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

        // Linear @-moz-document recovery & bounded regexp evaluation
        let unclosedDoc = "/* ==UserStyle==\n@name Unclosed\n==/UserStyle== */\n" + String(repeating: "@-moz-document a(", count: 2_000)
        expect(UserStyleSupport.parsed(from: unclosedDoc) != nil, "repeated unclosed @-moz-document stays linear")
        let hostileRe = "/* ==UserStyle==\n@name ReDoS\n==/UserStyle== */\n@-moz-document regexp(\"(a+)+$\") { body { color: red; } }"
        let hostileSec = UserStyleSupport.parsed(from: hostileRe)!.sections[0]
        expect(!hostileSec.matches(url: String(repeating: "a", count: 12_000) + "!"), "hostile userstyle regexp bounded")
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
        let defVars = "/* ==UserStyle==\n@name Vars\n@var color accent \"Accent color\" #ff0040\n@var checkbox compact \"Compact mode\" 1\n@var text brand 'Brand' \"wBlock\"\n@var range fontSize \"Font size\" [14, 8, 30, 1, \"px\"]\n@var select theme \"Theme\" { \"Light\": \"light\", \"Dark*\": \"dark\" }\n@var select flavor \"Flavor\" [\"latte:Latte\", \"frappe:Frappé\", \"mocha:Mocha*\"]\n==/UserStyle== */\nbody { color: var(--accent); }"
        let css = UserStyleSupport.effectiveCSS(forContent: defVars, url: "https://x.invalid/") ?? ""
        expect(css.hasPrefix(":root {") && css.contains("--accent: #ff0040;") && css.contains("--compact: 1;") && css.contains("--brand: wBlock;")
               && css.contains("--fontSize: 14px;") && css.contains("--theme: dark;") && css.contains("--flavor: mocha;"), "default @var resolution (#578)")

        let uso = "/* ==UserStyle==\n@name USO Vars\n@preprocessor uso\n@advanced dropdown layout \"Layout\" {\n    wide \"Wide*\" <<<EOT\nmain { width: 100%; } EOT;\n    narrow \"Narrow\" <<<EOT\nmain { width: 60ch; } EOT;\n}\n@advanced color bg \"Background\" #222222\n@advanced image hero \"Hero\" { hero1 \"First*\" \"https://example.com/hero.png\" }\n==/UserStyle== */\n/*[[layout]]*/\nbody { background: /*[[bg]]*/; background-image: url(/*[[hero]]*/); }\n/*[[missing]]*/"
        let usoCSS = UserStyleSupport.effectiveCSS(forContent: uso, url: "https://x.invalid/") ?? ""
        expect(usoCSS.contains("main { width: 100%; }") && !usoCSS.contains("width: 60ch") && usoCSS.contains("background: #222222;")
               && usoCSS.contains("url(https://example.com/hero.png)") && usoCSS.contains("/*[[missing]]*/") && !usoCSS.contains(":root {"), "USO @advanced resolution")

        let nestedOK = "/* ==UserStyle==\n@name Nested USO\n@preprocessor uso\n@var text a \"A\" \"/*[[b]]*/\"\n@var text b \"B\" \"/*[[c]]*/\"\n@var text c \"C\" \"resolved\"\n==/UserStyle== */\nbody { content: \"/*[[a]]*/\"; }"
        expect((UserStyleSupport.effectiveCSS(forContent: nestedOK, url: "https://x.invalid/") ?? "").contains("resolved"), "3-level nested USO resolves")
        var bombLines = ["/* ==UserStyle==", "@name Bomb", "@preprocessor uso"]
        for i in (1...8).reversed() { bombLines.append("@var text v\(i) \"\(i)\" \"/*[[v\(i - 1)]]*/ /*[[v\(i - 1)]]*/ /*[[v\(i - 1)]]*/ /*[[v\(i - 1)]]*/\"") }
        bombLines.append("@var text v0 \"0\" \"" + String(repeating: "x", count: 60_000) + "\"")
        bombLines.append(contentsOf: ["==/UserStyle== */", "body { content: \"/*[[v8]]*/\"; }"])
        expect(UserStyleSupport.effectiveCSS(forContent: bombLines.joined(separator: "\n"), url: "https://x.invalid/") == nil, "USO expansion bomb fails closed")
        expect(UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name UnclosedVar\n@var select s \"S\" {\n" + String(repeating: "  \"k\": \"v\",\n", count: 20_000) + "==/UserStyle== */\nbody { color: red; }")?.name == "UnclosedVar", "unclosed @var block parses linearly")
        expect(UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name BrokenEOT\n@preprocessor uso\n@advanced dropdown d \"D\" {\n" + String(repeating: "  opt \"Opt\" bad\n", count: 2_000) + "}\n==/UserStyle== */\nbody { color: red; }")?.name == "BrokenEOT", "missing <<<EOT terminates linearly")
    }

    private static func testLessAndStylusCompilation() {
        let less = "/* ==UserStyle==\n@name Less compilation\n@preprocessor less\n@var color accent \"Accent\" #e91e63\n@var text label \"Label\" \"wBlock\"\n==/UserStyle== */\n@outside: red;\n.outside-mixin() { border: 1px solid blue; }\n@-moz-document domain(\"example.com\") {\n    .card { color: @accent; content: @label; .outside-mixin(); .child { display: block; } }\n}"
        guard let parsed = UserStyleSupport.parsed(from: less), parsed.isCompiled else { fail("Less compile") }
        let css = UserStyleSupport.effectiveCSS(forContent: less, url: "https://example.com/page") ?? ""
        expect(!parsed.serializedConditions.contains("global") && css.contains("color: #e91e63") && css.contains("wBlock")
               && css.contains("border: 1px solid blue") && css.contains(".card .child")
               && UserStyleSupport.effectiveCSS(forContent: less, url: "https://unrelated.invalid/") == nil, "Less output & scope")
        expect((try! UserStyleCompiler.compile("@import url(\"https://example.com/theme.css\"); body { color: red; }", variables: [])).contains("@import url(\"https://example.com/theme.css\")"), "CSS @import kept")

        let malformed = "/* ==UserStyle==\n@name Broken\n@preprocessor less\n==/UserStyle== */\nbody { color: red;"
        let broken = UserStyleSupport.parsed(from: malformed)!, req = UserStyleSupport.compilationRequest(for: malformed, preprocessor: "less", variables: [])
        expect(UserStyleSupport.isUserStyleContent(malformed) && !broken.isCompiled && !req.source.contains("==UserStyle==")
               && req.source.filter { $0 == "\n" }.count == malformed.filter { $0 == "\n" }.count && (broken.compilationError ?? "").contains("line 5")
               && UserStyleSupport.effectiveCSS(forContent: malformed, url: "https://example.com/") == nil, "malformed Less diagnostics")
        expect((UserStyleSupport.parsed(from: ".before { color: red; }\n/* ==UserStyle==\n@name Undef\n@preprocessor less\n==/UserStyle== */\n.after { color: @missing; }")?.compilationError ?? "").contains("line 6"), "Less globals preserve line numbers")

        let stylus = "/* ==UserStyle==\n@name Stylus\n@preprocessor stylus\n==/UserStyle== */\n.card\n  color: red\n  .child\n    display: block"
        expect(UserStyleSupport.parsed(from: stylus)?.isCompiled == true && (UserStyleSupport.effectiveCSS(forContent: stylus, url: "https://example.com/") ?? "").contains(".card .child"), "Stylus compile")

        let stylusBuiltins = "/* ==UserStyle==\n@name Stylus built-ins\n@preprocessor stylus\n@var color accent 'Accent' #123456\n@var range amount 'Amount' [10, 0, 100, 1, '%']\n@var select palette 'Palette' {'First': 'red', 'Chosen*': 'blue'}\n@var select size 'Size' ['10px*', '20px']\n==/UserStyle== */\n@-moz-document domain(\"example.com\") {\n  .icon {\n    filter: invert(65%) sepia(95%) saturate(277%) hue-rotate(357deg) brightness(105%) contrast(80%);\n    color: lighten(accent, amount);\n    border-color: tint(#000, 50%);\n    background-color: palette;\n    width: size * 2;\n    background: url(\"data:image/png;base64,AA==\");\n  }\n}"
        let builtinCSS = UserStyleSupport.effectiveCSS(forContent: stylusBuiltins, url: "https://example.com/") ?? ""
        expect(builtinCSS.contains("invert(65%) sepia(95%) saturate(277%)") && builtinCSS.contains("#194878") && builtinCSS.contains("#7f7f7f")
               && builtinCSS.contains("background-color: #00f") && builtinCSS.contains("width: 20px") && builtinCSS.contains("data:image/png;base64,AA==")
               && (UserStyleSupport.effectiveCSS(forContent: stylusBuiltins, url: "https://unrelated.invalid/") ?? "").isEmpty, "Stylus built-ins & scope")
        expect((UserStyleSupport.effectiveCSS(forContent: "/* ==UserStyle==\n@name Dup\n@preprocessor stylus\n@var color accent \"First\" red\n@var color accent \"Second\" blue\n==/UserStyle== */\nbody\n  color accent", url: "https://example.com/") ?? "").contains("#00f"), "duplicate Stylus var uses last")
        let dupLessCSS = UserStyleSupport.effectiveCSS(forContent: "/* ==UserStyle==\n@name Dup\n@preprocessor less\n@var color accent \"First\" red\n@var color accent \"Second\" blue\n==/UserStyle== */\nbody { color: @accent; }", url: "https://example.com/") ?? ""
        expect(dupLessCSS.contains("#0000ff") || dupLessCSS.contains("blue"), "duplicate Less var uses last")
        expect(UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name I\n@preprocessor stylus\n==/UserStyle== */\n.a { @import 'remote'; color: red; }")?.isCompiled == false
               && UserStyleSupport.parsed(from: "/* ==UserStyle==\n@name I\n@preprocessor stylus\n==/UserStyle== */\n@import 'remote'")?.isCompiled == false, "Stylus imports rejected")
        for (p, rev) in [("less", UserStylePreprocessorService.lessRevision), ("stylus", UserStylePreprocessorService.stylusRevision)] {
            expect(UserStylePreprocessorService.backend(for: p) != nil && UserStylePreprocessorService.compilerRevision(for: p) == rev, "\(p) backend/revision")
        }
        do { _ = try UserStyleCompiler.compile(String(repeating: "a", count: UserStyleCompiler.maximumSourceBytes + 1), variables: []); fail("oversized Less should throw") }
        catch let e as UserStyleCompiler.CompilationError { expect(e.message.contains("2 MiB"), "oversized reports bound") } catch { fail("wrong error for oversized Less") }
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
        let style = "/* ==UserStyle==\n@name Remote import\n@preprocessor less\n==/UserStyle== */\n@import (less) \"https://example.com/lib/palette.less\";\n@-moz-document domain(\"example.com\") { body { color: @accent-from-lib; .lib-border(); } }"
        expect(UserStyleRemoteImportInliner.containsRemoteLessImports(in: style)
               && UserStyleRemoteImportInliner.containsRemoteLessImports(in: style.replacingOccurrences(of: "@preprocessor less", with: "@preprocessor Less"))
               && !UserStyleRemoteImportInliner.containsRemoteLessImports(in: style.replacingOccurrences(of: "@preprocessor less", with: "@preprocessor uso")), "remote less detection")
        expectEqual(UserStyleRemoteImportInliner.inlineableImports(in: style).map(\.url), ["https://example.com/lib/palette.less"], "extracts import URL")

        let skipped = "@import \"local/thing.less\";\n@import \"https://example.com/screen.less\" print;\n@import (css) \"https://example.com/forced-css.less\";\n@import \"https://example.com/plain.css\";\n@import (reference) \"https://example.com/ref.less\";\n/* @import (less) \"https://example.com/comment.less\"; */\n// @import (less) \"https://example.com/line-comment.less\";\n.rule { content: \"@import (less) 'https://example.com/string.less';\"; }"
        expect(UserStyleRemoteImportInliner.inlineableImports(in: skipped).isEmpty && !UserStyleRemoteImportInliner.inlineableImports(in: "@import url( 'https://example.com/via-url.less' );").isEmpty
               && UserStyleRemoteImportInliner.inlineableImports(in: String(repeating: "@import(", count: 4_000)).isEmpty, "import scanner rules")
        expectEqual(UserStyleRemoteImportInliner.inlineableImports(in: "a { background: url(//cdn.example/a.png); }\n@import (less) \"https://example.com/after-url.less\";").map(\.url), ["https://example.com/after-url.less"], "url(//...) does not start line comment")

        let done = DispatchSemaphore(value: 0); var ok = false
        Task {
            defer { done.signal() }
            func expectInlineError(_ src: String, _ label: String, fetch: @escaping @Sendable (URL) async throws -> String) async {
                do { _ = try await UserStyleRemoteImportInliner.inliningRemoteImports(in: src, fetch: fetch); fail(label) }
                catch is UserStyleRemoteImportInliner.InlineError {} catch { fail("wrong error for \(label)") }
            }
            var fetches = 0
            let inlined = try! await UserStyleRemoteImportInliner.inliningRemoteImports(in: style) { url in
                fetches += 1; expectEqual(url.absoluteString, "https://example.com/lib/palette.less", "fetch URL")
                return "@accent-from-lib: #abcdef;\n.lib-border() { border-width: 2px; }\n"
            }
            let css = UserStyleSupport.effectiveCSS(forContent: inlined, url: "https://example.com/page") ?? ""
            expect(fetches == 1 && UserStyleRemoteImportInliner.inlineableImports(in: inlined).isEmpty && inlined.contains("@accent-from-lib: #abcdef;")
                   && UserStyleSupport.parsed(from: inlined)?.isCompiled == true && css.contains("#abcdef") && css.contains("border-width: 2px"), "inlined compiles & resolves")

            let nested = "/* ==UserStyle==\n@name Nested\n@preprocessor less\n==/UserStyle== */\n@import (less) \"https://example.com/a.less\";\n@import (less) \"https://example.com/a.less\";"
            var seen: [String] = []
            let nestedOut = try! await UserStyleRemoteImportInliner.inliningRemoteImports(in: nested) { url in
                seen.append(url.absoluteString)
                return url.absoluteString.hasSuffix("a.less") ? "@import (less) \"https://example.com/b.less\";\n.from-a() {}" : ".from-b() {}"
            }
            expect(seen == ["https://example.com/a.less", "https://example.com/b.less"] && nestedOut.contains(".from-a") && nestedOut.contains(".from-b"), "recursive import-once")
            var depth = 0
            await expectInlineError(nested, "over-deep chain") { _ in depth += 1; return "@import (less) \"https://example.com/deep-\(depth).less\";" }
            struct StubError: Error {}
            do { _ = try await UserStyleRemoteImportInliner.inliningRemoteImports(in: style) { _ in throw StubError() }; fail("fetch failure must throw") }
            catch let e as UserStyleRemoteImportInliner.InlineError { expect(e.message.contains("palette.less"), "names URL") } catch { fail("wrong fetch error") }
            let plain = "/* ==UserStyle==\n@name Plain\n==/UserStyle== */\n@import \"https://example.com/x.less\";\nbody { color: red; }"
            expectEqual(try! await UserStyleRemoteImportInliner.inliningRemoteImports(in: plain) { _ in fail("plain CSS must not fetch") }, plain, "plain CSS untouched")

            for badURL in ["http://127.0.0.1/a.less", "https://localhost/a.less", "http://example.com/a.less"] {
                await expectInlineError("/* ==UserStyle==\n@name Bad\n@preprocessor less\n==/UserStyle== */\n@import (less) \"\(badURL)\";", "disallowed \(badURL)") { _ in fail("disallowed URL \(badURL) must not fetch") }
            }
            let twoImports = "/* ==UserStyle==\n@name Big\n@preprocessor less\n==/UserStyle== */\n@import (less) \"https://example.com/1.less\";\n@import (less) \"https://example.com/2.less\";"
            var bigFetches = 0
            await expectInlineError(twoImports, "oversized import") { _ in bigFetches += 1; return String(repeating: "a", count: UserStylePreprocessorService.maximumSourceBytes + 1) }
            expectEqual(bigFetches, 1, "stops before second fetch")
            let manyImports = "/* ==UserStyle==\n@name Many\n@preprocessor less\n==/UserStyle== */\n" + (0..<35).map { "@import (less) \"https://example.com/\($0).less\";" }.joined(separator: "\n")
            await expectInlineError(manyImports, ">32 imports") { _ in "/* ok */" }
            await expectInlineError(style, "smuggled UserScript header") { _ in "// ==UserScript==\n// @name Smuggled\n// ==/UserScript==\nalert(1);" }
            ok = true
        }
        done.wait(); expect(ok, "remote import inlining completed")
    }

    private static func testCompilerTimeoutAndRecovery() {
        defer { UserStyleCompiler.debugDeadlineOverride = nil; UserStyleCompiler.compilerSourceOverrides = [:] }
        func runCompile(_ script: String, deadline: TimeInterval) -> Result<String, Error> {
            UserStyleCompiler.debugDeadlineOverride = deadline; UserStyleCompiler.compilerSourceOverrides = ["less.min": script]
            nonisolated(unsafe) var res: Result<String, Error>!
            runWithMainRunLoopPump(timeoutSeconds: 5) { res = Result { try UserStyleCompiler.compile("body { color: red; }", variables: []) } }
            return res
        }
        if case .failure(let e) = runCompile("while (true) {}", deadline: 0.25) { expect(e.localizedDescription.contains("timed out"), "localized timeout error") } else { fail("expected timeout") }
        let capCheck = "if (typeof fetch !== 'undefined' || typeof XMLHttpRequest !== 'undefined' || typeof WebSocket !== 'undefined' || typeof importScripts !== 'undefined' || typeof navigator !== 'undefined' || typeof crypto !== 'undefined' || typeof BroadcastChannel !== 'undefined' || typeof webkit !== 'undefined') { throw new Error('worker capability leak'); } self.less={render:function(source, options, callback){callback(null,{css:source});}}"
        expect((try? runCompile(capCheck, deadline: 0.25).get())?.contains("color: red") == true, "recovers after timeout without worker capability leaks")
        if case .failure(let e as UserStyleCompiler.CompilationError) = runCompile("self.less={render:function(s,o,cb){cb(null,{css:'a'.repeat(\(UserStyleCompiler.maximumOutputBytes + 64))});}}", deadline: 5) {
            expect(e.message.contains("10 MiB"), "oversized CSS rejected page-side")
        } else { fail("expected oversized CSS error") }
        if case .failure(let e as UserStyleCompiler.CompilationError) = runCompile("self.less={render:function(s,o,cb){cb({message:'HEAD_MARKER ' + 'x'.repeat(20000) + ' TAIL_MARKER', line: 1});}}", deadline: 5) {
            expect(e.message.count <= 4200 && e.message.contains("HEAD_MARKER") && e.message.contains("TAIL_MARKER"), "oversized diagnostic bounded keeping head & tail")
        } else { fail("expected oversized diagnostic error") }
    }
}
