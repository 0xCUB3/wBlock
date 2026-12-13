import Foundation
import CryptoKit
@testable import wBlockCoreService

/// Cache-hit applies and skipped reloads must avoid re-reading `.advanced.txt`
/// and re-hashing unchanged multi-MB JSON files while still invalidating
/// whenever output files, base files, disabled sites, or reload markers change.
@main
struct ContentBlockerCacheFastPathsTests {
    private static func check(_ condition: Bool, _ message: String) {
        guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func main() async throws {
        let group = "group.wblock.test.cache-fast-paths.\(UUID().uuidString.prefix(8))"
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-cache-fast-paths-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }

        let target = ContentBlockerTargetManager.shared.allTargets(forPlatform: .macOS)[0]
        let list = FilterList(name: "fast-path-probe", url: URL(string: "https://example.com/fast-path.txt")!, category: .ads, isSelected: true)
        let listURL = container.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: list))
        try "||ads.example^\n||tracking.example^\nexample.com##.promo:has-text(Sponsored)\n".write(to: listURL, atomically: true, encoding: .utf8)

        let ordered = ContentBlockerMappingService.orderedForCompilation([list])
        let initialDisabled = ["allowed.example"]
        let outputURL = container.appendingPathComponent(target.rulesFilename)
        let baseFilename = ContentBlockerIncrementalCache.baseRulesFilename(for: target.rulesFilename)
        let baseURL = container.appendingPathComponent(baseFilename)
        let advancedURL = container.appendingPathComponent(ContentBlockerIncrementalCache.baseAdvancedRulesFilename(for: target.rulesFilename))

        func compile(_ disabled: [String] = initialDisabled) throws -> ContentBlockerService.ContentBlockerTargetOutcome {
            try ContentBlockerService.compileTargetRules(
                filters: [list], orderedSelectedFilters: ordered, targetInfo: target, allTargets: [target],
                disabledSites: disabled, extraRulesText: nil, groupIdentifier: group, containerURL: container)
        }
        func fastUpdate(_ disabled: [String]) throws -> (safariRulesCount: Int, truncatedRuleCount: Int, advancedRulesText: String?, outputChanged: Bool) {
            try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
                groupIdentifier: group, targetRulesFilename: target.rulesFilename, disabledSites: disabled, containerURL: container)
        }
        func coherent() -> Bool {
            ContentBlockerIncrementalCache.hasCoherentBaseRulesCache(
                targetRulesFilename: target.rulesFilename, groupIdentifier: group, containerURL: container)
        }

        // 1. Cold compile publishes both the base cache and PublishedOutputState.
        let compiled = try compile()
        check(!compiled.reusedCachedBase && compiled.outputChanged
              && compiled.advancedRulesText?.contains(":has-text(Sponsored)") == true && coherent(),
              "cold compile must build output, preserve advanced rules, and establish coherent cache")
        let originalOutput = try Data(contentsOf: outputURL)

        // 2. Unchanged & identically normalized disabled sites hit PublishedOutputState fast path.
        for sites in [initialDisabled, ["  ALLOWED.EXAMPLE ", "allowed.example"]] {
            let fast = try fastUpdate(sites)
            check(!fast.outputChanged && fast.safariRulesCount == compiled.safariRulesCount
                  && fast.advancedRulesText == compiled.advancedRulesText, "unchanged/normalized disabledSites must hit fast path")
        }

        // 3. Cache-hit compile reuses base + PublishedOutputState; corrupt UTF-8 .advanced.txt triggers full rebuild.
        let cached = try compile()
        check(cached.reusedCachedBase && !cached.outputChanged
              && cached.safariRulesCount == compiled.safariRulesCount && cached.advancedRulesText == compiled.advancedRulesText,
              "unchanged compile must hit cache cleanly")
        try Data([0xFF, 0xFE, 0xFD]).write(to: advancedURL, options: .atomic)
        let rebuilt = try compile()
        check(!rebuilt.reusedCachedBase && rebuilt.safariRulesCount == compiled.safariRulesCount
              && rebuilt.advancedRulesText == compiled.advancedRulesText,
              "corrupt .advanced.txt must trigger fallback rebuild and restore rules")

        // 4. External output overwrite invalidates PublishedOutputState via outputIdentity, then re-primes.
        try Data("[]".utf8).write(to: outputURL, options: .atomic)
        let restored = try fastUpdate(initialDisabled)
        let restoredData = try Data(contentsOf: outputURL)
        check(restored.outputChanged && restored.safariRulesCount == compiled.safariRulesCount && restoredData == originalOutput,
              "external output change must restore finalized rules")
        check(!(try fastUpdate(initialDisabled)).outputChanged, "restored output re-primes PublishedOutputState")

        // 5. Disabled-sites change invalidates PublishedOutputState, batches into 1 ignore rule, then re-primes.
        let updatedDisabled = ["allowed.example", "second.example"]
        let updatedRun = try fastUpdate(updatedDisabled)
        let updatedText = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
        check(updatedRun.outputChanged && updatedRun.safariRulesCount == compiled.safariRulesCount && updatedText.contains("*second.example"),
              "changed disabledSites updates output and batches into single ignore rule")
        let updatedRepeat = try fastUpdate(updatedDisabled)
        check(!updatedRepeat.outputChanged && updatedRepeat.safariRulesCount == updatedRun.safariRulesCount,
              "repeat with updated disabledSites hits fast path")

        // 5b. includeAdvancedRules: false skips reading .advanced.txt on cache hits and site updates while preserving runtimeRuleCount.
        let metricsBefore = ContentBlockerService.cachedAppliedMetrics(targetRulesFilename: target.rulesFilename, containerURL: container)
        check(metricsBefore != nil && metricsBefore!.runtimeRuleCount > 0, "published metrics record runtimeRuleCount before skip check")
        let originalAdvancedData = try Data(contentsOf: advancedURL)
        try Data([0xFF, 0xFE, 0xFD]).write(to: advancedURL, options: .atomic)
        let fastSkipHit = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
            groupIdentifier: group, targetRulesFilename: target.rulesFilename,
            disabledSites: updatedDisabled, containerURL: container, includeAdvancedRules: false)
        check(!fastSkipHit.outputChanged && fastSkipHit.advancedRulesText == nil && fastSkipHit.safariRulesCount == updatedRun.safariRulesCount,
              "cache hit with includeAdvancedRules:false must not read .advanced.txt")
        var hitWithReadThrew = false
        do {
            _ = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
                groupIdentifier: group, targetRulesFilename: target.rulesFilename,
                disabledSites: updatedDisabled, containerURL: container, includeAdvancedRules: true)
        } catch { hitWithReadThrew = true }
        check(hitWithReadThrew, "cache hit with includeAdvancedRules:true reads .advanced.txt")
        try originalAdvancedData.write(to: advancedURL, options: .atomic)
        // Re-prime PublishedOutputState, then point its advancedIdentity at an invalid-UTF-8 .advanced.txt
        // to prove the site-changed update path (Path 3) skips reading .advanced.txt when includeAdvancedRules: false.
        _ = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
            groupIdentifier: group, targetRulesFilename: target.rulesFilename,
            disabledSites: updatedDisabled + ["prime-adv.example"], containerURL: container, includeAdvancedRules: true)
        try Data([0xFF, 0xFE, 0xFD]).write(to: advancedURL, options: .atomic)
        let publishedURL = container.appendingPathComponent("\(target.rulesFilename).published-state.json")
        var publishedObj = try JSONSerialization.jsonObject(with: Data(contentsOf: publishedURL)) as! [String: Any]
        let badStamp = FileStamp.capture(at: advancedURL)!
        publishedObj["advancedIdentity"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(badStamp))
        try JSONSerialization.data(withJSONObject: publishedObj).write(to: publishedURL, options: .atomic)

        let fastSkipSites = updatedDisabled + ["skip-adv.example"]
        let fastSkipUpdate = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
            groupIdentifier: group, targetRulesFilename: target.rulesFilename,
            disabledSites: fastSkipSites, containerURL: container, includeAdvancedRules: false)
        let metricsAfter = ContentBlockerService.cachedAppliedMetrics(targetRulesFilename: target.rulesFilename, containerURL: container)
        check(fastSkipUpdate.outputChanged && fastSkipUpdate.advancedRulesText == nil
              && metricsAfter?.runtimeRuleCount == metricsBefore?.runtimeRuleCount,
              "disabled-sites update with includeAdvancedRules:false must skip reading .advanced.txt and preserve runtimeRuleCount")
        var updateWithReadThrew = false
        do {
            _ = try ContentBlockerService.fastUpdateDisabledSitesWithOutputChange(
                groupIdentifier: group, targetRulesFilename: target.rulesFilename,
                disabledSites: fastSkipSites + ["force-read.example"], containerURL: container, includeAdvancedRules: true)
        } catch { updateWithReadThrew = true }
        check(updateWithReadThrew, "disabled-sites update with includeAdvancedRules:true reads .advanced.txt")
        try originalAdvancedData.write(to: advancedURL, options: .atomic)

        // 6. External base.json replacement invalidates fast path; verified 50k base toggles cleanly; tampered .count throws.
        let smallBase = Data(#"[{"trigger":{"url-filter":"ads"},"action":{"type":"block"}}]"#.utf8)
        try smallBase.write(to: baseURL, options: .atomic)
        try "1".write(to: container.appendingPathComponent("\(baseFilename).count"), atomically: true, encoding: .utf8)
        let baseChanged = try fastUpdate(updatedDisabled)
        check(baseChanged.outputChanged && baseChanged.safariRulesCount == 2, "replaced baseJSON propagates new count")

        let ruleFragment = #"{"trigger":{"url-filter":"example.com"},"action":{"type":"block"}}"#
        let largeRules = Data(("[" + Array(repeating: ruleFragment, count: 50_000).joined(separator: ",") + "]").utf8)
        try largeRules.write(to: baseURL, options: .atomic)
        try "50000".write(to: container.appendingPathComponent("\(baseFilename).count"), atomically: true, encoding: .utf8)
        let largePrimed = try fastUpdate(updatedDisabled)
        check(largePrimed.outputChanged && largePrimed.safariRulesCount == 50_001, "50k base primes PublishedOutputState")
        let largeToggled = try fastUpdate(updatedDisabled + ["third.example"])
        let largeToggledText = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
        check(largeToggled.outputChanged && largeToggled.safariRulesCount == 50_001 && largeToggledText.contains("*third.example"),
              "verified 50k base toggles site without re-counting")

        try smallBase.write(to: baseURL, options: .atomic)
        try "999".write(to: container.appendingPathComponent("\(baseFilename).count"), atomically: true, encoding: .utf8)
        var caughtTampered = false
        do { _ = try fastUpdate(updatedDisabled) } catch let err as CocoaError where err.code == .fileReadCorruptFile { caughtTampered = true }
        check(caughtTampered, "unverified baseIdentity with mismatched .count must throw fileReadCorruptFile")

        // 7. Missing .advanced.txt invalidates base coherence without reading contents.
        try FileManager.default.removeItem(at: advancedURL)
        check(!coherent(), "missing advanced sidecar must mark base cache incoherent")

        // 8. ReloadMarker outputIdentity fast path + invalidation on 50k rules.
        let reloadOutputURL = container.appendingPathComponent("reload-probe.json")
        let markerURL = container.appendingPathComponent("reload-probe.json.reload-marker.json")
        func writeMarker() throws -> Bool {
            try ContentBlockerService.writeReloadMarkerForTesting(
                markerURL: markerURL, outputURL: reloadOutputURL, appGroupURL: container, groupIdentifier: group)
        }
        func readSnapshot() throws -> (outputDigest: String?, markerHasIdentity: Bool) {
            try ContentBlockerService.readReloadSnapshotForTesting(
                markerURL: markerURL, outputURL: reloadOutputURL, appGroupURL: container)
        }

        try largeRules.write(to: reloadOutputURL, options: .atomic)
        let expectedLargeDigest = sha256Hex(largeRules)
        check(try writeMarker(), "reload marker write succeeds")
        let fastStarted = Date()
        let cachedSnap = try readSnapshot()
        let fastElapsedMs = Int(Date().timeIntervalSince(fastStarted) * 1000)
        check(cachedSnap.markerHasIdentity && cachedSnap.outputDigest == expectedLargeDigest, "reload marker persists outputIdentity and digest")

        // Legacy marker without outputIdentity remains decodable and hashes output cleanly.
        var markerObj = try JSONSerialization.jsonObject(with: Data(contentsOf: markerURL)) as? [String: Any] ?? [:]
        markerObj.removeValue(forKey: "outputIdentity")
        try JSONSerialization.data(withJSONObject: markerObj).write(to: markerURL, options: .atomic)
        let legacySnap = try readSnapshot()
        check(!legacySnap.markerHasIdentity && legacySnap.outputDigest == expectedLargeDigest, "legacy marker recomputes digest")

        // Atomic output edit invalidates fast path; sentinel digest proves matching identity+context skips hashing;
        // mismatched context recomputes; corrupt or deleted output yields nil digest.
        _ = try writeMarker()
        let modifiedBytes = Data(#"[{"trigger":{"url-filter":"updated"},"action":{"type":"block"}}]"#.utf8)
        let modifiedDigest = sha256Hex(modifiedBytes)
        try modifiedBytes.write(to: reloadOutputURL, options: .atomic)
        check((try readSnapshot()).outputDigest == modifiedDigest, "atomic output edit recomputes digest")

        check(try writeMarker(), "reload marker refresh succeeds")
        var sentinel = try JSONSerialization.jsonObject(with: Data(contentsOf: markerURL)) as? [String: Any] ?? [:]
        sentinel["outputDigest"] = "sentinel-cached-digest"
        try JSONSerialization.data(withJSONObject: sentinel).write(to: markerURL, options: .atomic)
        check((try readSnapshot()).outputDigest == "sentinel-cached-digest", "matching identity+context reuses stored digest without re-hashing")

        var ctx = sentinel["context"] as? [String: Any] ?? [:]
        ctx["appVersion"] = "0.0-mismatch"
        sentinel["context"] = ctx
        try JSONSerialization.data(withJSONObject: sentinel).write(to: markerURL, options: .atomic)
        check((try readSnapshot()).outputDigest == modifiedDigest, "mismatched marker context recomputes digest")

        try Data("not-valid-json".utf8).write(to: reloadOutputURL, options: .atomic)
        check((try readSnapshot()).outputDigest == nil, "corrupt output fails validation")
        try FileManager.default.removeItem(at: reloadOutputURL)
        check((try readSnapshot()).outputDigest == nil, "deleted output returns nil digest")

        print("PASS: content blocker cache fast paths (reload snapshot hit in \(fastElapsedMs)ms)")
    }
}
