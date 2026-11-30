import Foundation

@main
struct TubeCleanerDeArrowPreferenceTests {
    static func main() {
        let suite = "test.wblock.tube-cleaner-dearrow.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("missing test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }

        expect(
            TubeCleanerDeArrowPreference.matches(scriptURL: URL(string: TubeCleanerDeArrowPreference.scriptURL)),
            "the canonical Tube Cleaner URL must receive runtime configuration"
        )
        expect(
            !TubeCleanerDeArrowPreference.matches(scriptURL: URL(string: DarkReaderAppearancePreference.scriptURL)),
            "Dark Reader must not receive Tube Cleaner configuration"
        )

        let defaultsValue = TubeCleanerDeArrowPreference.settings(groupIdentifier: suite)
        expect(!defaultsValue.enabled, "DeArrow must default to off")
        expect(defaultsValue.replaceTitles && defaultsValue.replaceThumbnails && defaultsValue.showOriginalOnHover
            && !defaultsValue.randomThumbnails, "defaults must match the script's previous localStorage defaults")

        var settings = defaultsValue
        settings.enabled = true
        settings.randomThumbnails = true
        TubeCleanerDeArrowPreference.setSettings(settings, groupIdentifier: suite)
        expect(
            TubeCleanerDeArrowPreference.settings(groupIdentifier: suite) == settings,
            "settings must round-trip through the app group"
        )

        let configured = TubeCleanerDeArrowPreference.configuredExecutableContent(
            "window.__probe = true;", settings: settings
        )
        expect(
            configured.hasPrefix("const __wblockTubeCleanerDeArrow = {\"enabled\":true,\"randomThumbnails\":true,\"replaceThumbnails\":true,\"replaceTitles\":true,\"showOriginalOnHover\":true};\n"),
            "the prepended constant must carry sorted JSON the script can read: \(configured.prefix(160))"
        )
        expect(configured.hasSuffix("window.__probe = true;"), "script content was not preserved")
        expect(
            configured.contains("\nconst __wblockTubeCleanerFeatures = {\"backgroundPlayback\":true,\"captions\":true,\"chapters\":true,\"disableAmbientMode\":false,\"disableAutoplay\":false,\"disableStableVolume\":false,\"hideShorts\":false,\"pictureInPicture\":true,\"resumePosition\":true,\"sponsorBlock\":true,\"toolbar\":true};\n"),
            "default features constant must be prepended (#671): \(configured.prefix(400))"
        )
        var features = TubeCleanerDeArrowPreference.Features()
        features.sponsorBlock = false
        features.backgroundPlayback = false
        TubeCleanerDeArrowPreference.setFeatures(features, groupIdentifier: suite)
        expect(TubeCleanerDeArrowPreference.features(groupIdentifier: suite) == features, "features must round-trip through the app group")
        expect(features.disabledCount == 2 && !features.allEnabled, "disabled count reflects switched-off features")
        let withFeatures = TubeCleanerDeArrowPreference.configuredExecutableContent("x", settings: settings, features: features)
        expect(withFeatures.contains("\"backgroundPlayback\":false") && withFeatures.contains("\"sponsorBlock\":false"), "disabled features reach the script")
        // Features saved before hideShorts existed must keep the user's switches (#884).
        defaults.set(Data(#"{"chapters":false,"captions":true,"pictureInPicture":true,"backgroundPlayback":true,"sponsorBlock":true,"resumePosition":true,"toolbar":true}"#.utf8), forKey: TubeCleanerDeArrowPreference.featuresStorageKey)
        let legacy = TubeCleanerDeArrowPreference.features(groupIdentifier: suite)
        expect(!legacy.chapters && !legacy.hideShorts, "older saved features must decode without resetting")
        var shortsHidden = TubeCleanerDeArrowPreference.Features()
        shortsHidden.hideShorts = true
        shortsHidden.disableAutoplay = true
        shortsHidden.disableStableVolume = true
        shortsHidden.disableAmbientMode = true
        expect(shortsHidden.allEnabled && shortsHidden.disabledCount == 0, "opt-in switches are not disabled features")
        let configuredOptIn = TubeCleanerDeArrowPreference.configuredExecutableContent("x", settings: settings, features: shortsHidden)
        expect(configuredOptIn.contains("\"hideShorts\":true"), "Shorts preference reaches the script")
        expect(
            configuredOptIn.contains("\"disableAutoplay\":true")
                && configuredOptIn.contains("\"disableStableVolume\":true")
                && configuredOptIn.contains("\"disableAmbientMode\":true"),
            "autoplay, stable volume, and ambient mode preferences reach the script"
        )
        // 3.2.3 SyncFeatures omitting 4.0-only keys must preserve local 4.0 toggles and omit default-false keys on encode.
        let encodedDefaultSync = try! JSONEncoder().encode(TubeCleanerDeArrowPreference.SyncFeatures(from: .init(), omitDefaultNewKeys: true))
        let encodedDefaultText = String(decoding: encodedDefaultSync, as: UTF8.self)
        expect(!encodedDefaultText.contains("disableAutoplay") && !encodedDefaultText.contains("disableAmbientMode"), "default-false 4.0 keys omitted for 3.2.3 hash parity")
        let legacySync = try! JSONDecoder().decode(
            TubeCleanerDeArrowPreference.SyncFeatures.self,
            from: Data(#"{"chapters":false,"captions":true,"pictureInPicture":true,"backgroundPlayback":true,"sponsorBlock":true,"resumePosition":true,"toolbar":true,"hideShorts":false}"#.utf8)
        )
        let mergedFrom323 = legacySync.merged(local: shortsHidden, baseline: nil, isLegacyRemote: true)
        expect(!mergedFrom323.chapters && mergedFrom323.disableAutoplay && mergedFrom323.disableStableVolume && mergedFrom323.disableAmbientMode,
               "3.2.3 peer omitting new keys must apply shared changes without resetting 4.0 toggles")
        // 4.0 peer turning off a 4.0 toggle (encoded as omitted/nil) must propagate to another 4.0 device.
        let turnedOff40 = TubeCleanerDeArrowPreference.SyncFeatures(from: .init(), omitDefaultNewKeys: true)
        let prev40Base = TubeCleanerDeArrowPreference.SyncFeatures(from: shortsHidden, omitDefaultNewKeys: true)
        let mergedFrom40 = turnedOff40.merged(local: shortsHidden, baseline: prev40Base, isLegacyRemote: false)
        expect(!mergedFrom40.disableAutoplay && !mergedFrom40.disableStableVolume && !mergedFrom40.disableAmbientMode,
               "4.0 peer turning off 4.0 toggles must turn them off on other 4.0 devices")
        print("PASS: Tube Cleaner DeArrow preference")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }
}
