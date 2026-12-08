import Foundation
@testable import wBlockCoreService

/// Verifies `getPopupState` returns a combined payload matching each individual
/// popup state action and refreshes from disk when app-side state changes.
@main
@MainActor
struct PopupStateBatchTests {
    private static func fail(_ message: String) -> Never {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fail(message)
        }
    }

    private static func send(_ message: [String: Any]) async -> [String: Any] {
        await withCheckedContinuation { continuation in
            WebExtensionRequestHandler.respond(to: message) { reply in
                continuation.resume(returning: reply as? [String: Any] ?? [:])
            }
        }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-popup-batch-\(UUID().uuidString)", isDirectory: true)
        let scripts = root.appendingPathComponent("userscripts", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
        defer {
            WebExtensionRequestHandler.dataManagerOverrideForTesting = nil
            WebExtensionRequestHandler.userScriptManagerOverrideForTesting = nil
            UserScriptManager.scriptsDirectoryOverrideForTesting = nil
            UserScriptManager.skipsStartupDownloadsForTesting = false
            try? FileManager.default.removeItem(at: root)
        }

        UserScriptManager.scriptsDirectoryOverrideForTesting = scripts
        UserScriptManager.skipsStartupDownloadsForTesting = true

        var adsList = FilterList(
            name: "Batch Ads",
            url: URL(string: "https://example.invalid/ads.txt")!,
            category: .ads,
            isSelected: true
        )
        adsList.excludedSites = []

        var annoyancesList = FilterList(
            name: "Batch Annoyances",
            url: URL(string: "https://example.invalid/annoy.txt")!,
            category: .annoyances,
            isSelected: true
        )
        annoyancesList.excludedSites = ["example.com"]

        let scriptSource = """
        // ==UserScript==
        // @name Batch Popup Probe
        // @match *://example.com/*
        // ==/UserScript==
        window.__batchProbe = true;
        """
        var script = UserScript(name: "Batch Popup Probe", content: scriptSource)
        script.parseMetadata()
        script.isLocal = true
        script.isEnabled = true

        let appData = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: data)
        await appData.loadData()
        _ = await appData.updateFilterLists([adsList, annoyancesList])
        await appData.setFilterDisabledDomains(["filter-disabled.test"])
        await appData.setWhitelistedDomains(["whitelisted.test"])
        await appData.setZapperRules(forHost: "example.com", rules: [".ad-banner", ".promo"])
        await appData.setZapperRulesDisabled(true, forHost: "example.com")
        _ = await appData.setNoAutoplayEnabled(true)
        _ = await appData.setAutoplayAllowed(true, onHost: "example.com")
        _ = await appData.replaceUserScripts([script])
        try scriptSource.write(
            to: scripts.appendingPathComponent("\(script.id.uuidString).user.js"),
            atomically: true,
            encoding: .utf8
        )
        _ = await appData.saveDataImmediately()

        let extData = ProtobufDataManager.makeIsolatedForTesting(dataDirectoryURL: data)
        await extData.loadData()
        let extScripts = UserScriptManager.makeIsolatedForTesting(dataManager: extData)
        await extScripts.waitUntilReady()

        WebExtensionRequestHandler.dataManagerOverrideForTesting = extData
        WebExtensionRequestHandler.userScriptManagerOverrideForTesting = extScripts

        let host = "example.com"
        let url = "https://example.com/article"

        let batched = await send(["action": "getPopupState", "host": host, "url": url])
        expect(batched["ok"] as? Bool == true, "getPopupState should return ok=true")

        let individualPause = await send(["action": "getBlockingPausedState"])
        let individualSite = await send(["action": "getSiteFilterDisabledState", "host": host])
        let individualLists = await send(["action": "getSiteFilterLists", "host": host])
        let individualZapper = await send(["action": "getZapperRules", "hostname": host])
        let individualAutoplay = await send(["action": "getNoAutoplayState", "host": host])
        let individualCosmetic = await send(["action": "getSiteCosmeticFilteringState", "host": host])
        let individualScripts = await send(["action": "getPageUserScripts", "url": url])

        let pauseState = batched["pauseState"] as? [String: Any] ?? [:]
        expect(
            pauseState["paused"] as? Bool == individualPause["paused"] as? Bool
                && pauseState["filtersPaused"] as? Bool == individualPause["filtersPaused"] as? Bool
                && pauseState["userScriptsPaused"] as? Bool == individualPause["userScriptsPaused"] as? Bool
                && pauseState["elementZapperPaused"] as? Bool == individualPause["elementZapperPaused"] as? Bool
                && pauseState["resumeAvailable"] as? Bool == individualPause["resumeAvailable"] as? Bool,
            "pauseState should match getBlockingPausedState"
        )

        let siteState = batched["siteState"] as? [String: Any] ?? [:]
        expect(
            siteState["disabled"] as? Bool == individualSite["disabled"] as? Bool
                && siteState["whitelisted"] as? Bool == individualSite["whitelisted"] as? Bool
                && siteState["allDisabled"] as? Bool == individualSite["allDisabled"] as? Bool,
            "siteState should match getSiteFilterDisabledState"
        )

        let siteFilterLists = batched["siteFilterLists"] as? [String: Any] ?? [:]
        let batchCats = siteFilterLists["categories"] as? [[String: Any]] ?? []
        let indCats = individualLists["categories"] as? [[String: Any]] ?? []
        let batchLists = siteFilterLists["lists"] as? [[String: Any]] ?? []
        let indLists = individualLists["lists"] as? [[String: Any]] ?? []
        expect(
            siteFilterLists["ok"] as? Bool == true
                && batchCats.count == indCats.count
                && batchLists.count == indLists.count
                && batchCats.map { $0["id"] as? String } == indCats.map { $0["id"] as? String }
                && batchCats.map { $0["overridden"] as? Bool } == indCats.map { $0["overridden"] as? Bool },
            "siteFilterLists should match getSiteFilterLists"
        )

        let zapperState = batched["zapperState"] as? [String: Any] ?? [:]
        expect(
            zapperState["ok"] as? Bool == true
                && (zapperState["rules"] as? [String]) == (individualZapper["rules"] as? [String])
                && (zapperState["inheritedRules"] as? [String]) == (individualZapper["inheritedRules"] as? [String])
                && zapperState["disabled"] as? Bool == individualZapper["disabled"] as? Bool
                && zapperState["paused"] as? Bool == individualZapper["paused"] as? Bool,
            "zapperState should match getZapperRules"
        )

        let noAutoplayState = batched["noAutoplayState"] as? [String: Any] ?? [:]
        expect(
            noAutoplayState["enabled"] as? Bool == individualAutoplay["enabled"] as? Bool
                && noAutoplayState["siteAllowed"] as? Bool == individualAutoplay["siteAllowed"] as? Bool
                && noAutoplayState["globalEnabled"] as? Bool == individualAutoplay["globalEnabled"] as? Bool
                && noAutoplayState["overrideState"] as? String == individualAutoplay["overrideState"] as? String
                && noAutoplayState["active"] as? Bool == individualAutoplay["active"] as? Bool,
            "noAutoplayState should match getNoAutoplayState"
        )

        let cosmeticState = batched["cosmeticState"] as? [String: Any] ?? [:]
        expect(
            cosmeticState["ok"] as? Bool == individualCosmetic["ok"] as? Bool
                && cosmeticState["enabled"] as? Bool == individualCosmetic["enabled"] as? Bool
                && cosmeticState["globalEnabled"] as? Bool == individualCosmetic["globalEnabled"] as? Bool
                && cosmeticState["overrideState"] as? String == individualCosmetic["overrideState"] as? String,
            "cosmeticState should match getSiteCosmeticFilteringState"
        )

        let pageScripts = batched["pageUserScripts"] as? [String: Any] ?? [:]
        let batchScriptItems = pageScripts["userScripts"] as? [[String: Any]] ?? []
        let indScriptItems = individualScripts["userScripts"] as? [[String: Any]] ?? []
        expect(
            pageScripts["siteDisabled"] as? Bool == individualScripts["siteDisabled"] as? Bool
                && batchScriptItems.map { $0["id"] as? String } == indScriptItems.map { $0["id"] as? String }
                && batchScriptItems.count == 1,
            "pageUserScripts should match getPageUserScripts (batched=\(pageScripts), individual=\(individualScripts))"
        )

        // Mutate appData on disk and verify getPopupState refreshes from disk in one call.
        await appData.setFilterDisabledDomains(["example.com"])
        await appData.setZapperRules(forHost: "example.com", rules: [".ad-banner", ".promo", ".modal"])
        _ = await appData.saveDataImmediately()

        let refreshed = await send(["action": "getPopupState", "url": url])
        let refreshedSite = refreshed["siteState"] as? [String: Any] ?? [:]
        let refreshedZapper = refreshed["zapperState"] as? [String: Any] ?? [:]
        expect(
            refreshedSite["disabled"] as? Bool == true
                && (refreshedZapper["rules"] as? [String])?.count == 3,
            "getPopupState should infer host from url and refresh appData from disk"
        )

        // Empty host/url should still return a well-formed payload without crashing.
        let emptyReply = await send(["action": "getPopupState"])
        expect(
            emptyReply["ok"] as? Bool == true
                && (emptyReply["pauseState"] as? [String: Any])?["paused"] is Bool
                && ((emptyReply["pageUserScripts"] as? [String: Any])?["userScripts"] as? [Any])?.isEmpty == true,
            "getPopupState should handle empty host and url cleanly"
        )

        // Pausing all protection also pauses autoplay blocking, while pausing only filters leaves autoplay active (#1227).
        await appData.setNoAutoplayEnabled(true)
        _ = await appData.saveDataImmediately()
        let unoverriddenHost = "autoplay-check.example"
        BlockingPauseStore.setPausedComponents(.all)
        let pausedAllAutoplay = await send(["action": "getNoAutoplayState", "host": unoverriddenHost])
        expect(
            pausedAllAutoplay["enabled"] as? Bool == false
                && pausedAllAutoplay["siteAllowed"] as? Bool == true
                && pausedAllAutoplay["active"] as? Bool == false
                && pausedAllAutoplay["globalEnabled"] as? Bool == true,
            "full pause should suspend autoplay blocking while keeping saved globalEnabled (got \(pausedAllAutoplay))"
        )
        BlockingPauseStore.setPausedComponents([.filters])
        let pausedFiltersAutoplay = await send(["action": "getNoAutoplayState", "host": unoverriddenHost])
        expect(
            pausedFiltersAutoplay["enabled"] as? Bool == true
                && pausedFiltersAutoplay["siteAllowed"] as? Bool == false
                && pausedFiltersAutoplay["active"] as? Bool == true,
            "filters-only pause should leave autoplay blocking active (got \(pausedFiltersAutoplay))"
        )
        BlockingPauseStore.setPausedComponents([])

        print("PASS: WebExtensionRequestHandler getPopupState matches individual handlers and refreshes from disk")
    }
}
