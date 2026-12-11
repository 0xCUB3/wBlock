//
//  TubeCleanerDeArrowPreference.swift
//  wBlockCoreService
//

import Foundation

/// Legacy storage keys are retained for standalone DeArrow options and Tube Cleaner features.
public enum TubeCleanerDeArrowPreference {
    public struct Settings: Codable, Equatable, Sendable {
        public var enabled = false
        public var replaceTitles = true
        public var replaceThumbnails = true
        public var randomThumbnails = false
        public var showOriginalOnHover = true
        public var originalThumbnailChannels: [String]? = nil

        public init() {}
    }

    /// Per-feature switches for Tube Cleaner (issue #671). The original features
    /// default to on so the script behaves as before; hiding Shorts (#884) is
    /// opt-in. Native controls and ad handling are not switchable.
    public struct Features: Codable, Equatable, Sendable {
        public var chapters = true
        public var captions = true
        public var pictureInPicture = true
        public var backgroundPlayback = true
        public var sponsorBlock = true
        public var resumePosition = true
        public var toolbar = true
        public var hideShorts = false
        public var disableAutoplay = false
        public var disableStableVolume = false
        public var disableAmbientMode = false

        public init() {}

        public init(from decoder: Decoder) throws {
            let defaults = Features()
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func value(_ key: CodingKeys, _ fallback: Bool) throws -> Bool {
                try container.decodeIfPresent(Bool.self, forKey: key) ?? fallback
            }
            chapters = try value(.chapters, defaults.chapters)
            captions = try value(.captions, defaults.captions)
            pictureInPicture = try value(.pictureInPicture, defaults.pictureInPicture)
            backgroundPlayback = try value(.backgroundPlayback, defaults.backgroundPlayback)
            sponsorBlock = try value(.sponsorBlock, defaults.sponsorBlock)
            resumePosition = try value(.resumePosition, defaults.resumePosition)
            toolbar = try value(.toolbar, defaults.toolbar)
            hideShorts = try value(.hideShorts, defaults.hideShorts)
            disableAutoplay = try value(.disableAutoplay, defaults.disableAutoplay)
            disableStableVolume = try value(.disableStableVolume, defaults.disableStableVolume)
            disableAmbientMode = try value(.disableAmbientMode, defaults.disableAmbientMode)
        }

        public var allEnabled: Bool {
            var features = self
            features.hideShorts = false
            features.disableAutoplay = false
            features.disableStableVolume = false
            features.disableAmbientMode = false
            return features == Features()
        }
        public var disabledCount: Int {
            [chapters, captions, pictureInPicture, backgroundPlayback, sponsorBlock, resumePosition, toolbar]
                .filter { !$0 }.count
        }
    }

    /// Optional-preserving wire form for iCloud Sync so 3.2.3 peers omitting
    /// 4.0-only keys never reset them or cause a hash ping-pong loop when off.
    public struct SyncFeatures: Codable, Equatable, Sendable {
        public var chapters, captions, pictureInPicture, backgroundPlayback, sponsorBlock, resumePosition, toolbar, hideShorts: Bool
        public var disableAutoplay, disableStableVolume, disableAmbientMode: Bool?

        public init(from f: Features, omitDefaultNewKeys: Bool = true) {
            (chapters, captions, pictureInPicture, backgroundPlayback) = (f.chapters, f.captions, f.pictureInPicture, f.backgroundPlayback)
            (sponsorBlock, resumePosition, toolbar, hideShorts) = (f.sponsorBlock, f.resumePosition, f.toolbar, f.hideShorts)
            disableAutoplay = (omitDefaultNewKeys && !f.disableAutoplay) ? nil : f.disableAutoplay
            disableStableVolume = (omitDefaultNewKeys && !f.disableStableVolume) ? nil : f.disableStableVolume
            disableAmbientMode = (omitDefaultNewKeys && !f.disableAmbientMode) ? nil : f.disableAmbientMode
        }

        public init(from decoder: Decoder) throws {
            let d = Features(), c = try decoder.container(keyedBy: CodingKeys.self)
            func v(_ k: CodingKeys, _ fb: Bool) throws -> Bool { try c.decodeIfPresent(Bool.self, forKey: k) ?? fb }
            (chapters, captions, pictureInPicture, backgroundPlayback) = try (v(.chapters, d.chapters), v(.captions, d.captions), v(.pictureInPicture, d.pictureInPicture), v(.backgroundPlayback, d.backgroundPlayback))
            (sponsorBlock, resumePosition, toolbar, hideShorts) = try (v(.sponsorBlock, d.sponsorBlock), v(.resumePosition, d.resumePosition), v(.toolbar, d.toolbar), v(.hideShorts, d.hideShorts))
            (disableAutoplay, disableStableVolume, disableAmbientMode) = try (c.decodeIfPresent(Bool.self, forKey: .disableAutoplay), c.decodeIfPresent(Bool.self, forKey: .disableStableVolume), c.decodeIfPresent(Bool.self, forKey: .disableAmbientMode))
        }

        public func merged(local: Features, baseline: SyncFeatures?, isLegacyRemote: Bool = true) -> Features {
            func pick(_ l: Bool, _ b: Bool?, _ r: Bool) -> Bool { (b != nil && l != b) ? l : r }
            func pickNew(_ l: Bool, _ b: Bool?, _ r: Bool?) -> Bool {
                if let r { return pick(l, b, r) }
                return isLegacyRemote ? l : pick(l, b ?? false, false)
            }
            var out = local
            out.chapters = pick(local.chapters, baseline?.chapters, chapters)
            out.captions = pick(local.captions, baseline?.captions, captions)
            out.pictureInPicture = pick(local.pictureInPicture, baseline?.pictureInPicture, pictureInPicture)
            out.backgroundPlayback = pick(local.backgroundPlayback, baseline?.backgroundPlayback, backgroundPlayback)
            out.sponsorBlock = pick(local.sponsorBlock, baseline?.sponsorBlock, sponsorBlock)
            out.resumePosition = pick(local.resumePosition, baseline?.resumePosition, resumePosition)
            out.toolbar = pick(local.toolbar, baseline?.toolbar, toolbar)
            out.hideShorts = pick(local.hideShorts, baseline?.hideShorts, hideShorts)
            out.disableAutoplay = pickNew(local.disableAutoplay, baseline?.disableAutoplay, disableAutoplay)
            out.disableStableVolume = pickNew(local.disableStableVolume, baseline?.disableStableVolume, disableStableVolume)
            out.disableAmbientMode = pickNew(local.disableAmbientMode, baseline?.disableAmbientMode, disableAmbientMode)
            return out
        }

        public func carryingForwardMissingNewKeys(from previous: SyncFeatures?) -> SyncFeatures {
            var copy = self
            copy.disableAutoplay = copy.disableAutoplay ?? previous?.disableAutoplay
            copy.disableStableVolume = copy.disableStableVolume ?? previous?.disableStableVolume
            copy.disableAmbientMode = copy.disableAmbientMode ?? previous?.disableAmbientMode
            return copy
        }
    }

    public static let storageKey = "tubeCleanerDeArrow"
    public static let featuresStorageKey = "tubeCleanerFeatures"
    public static var storageSuiteName: String { GroupIdentifier.shared.value }
    public static let scriptURL =
        "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/tube-cleaner/dist/tube-cleaner.user.js"
    public static let settingsConstantName = "__wblockTubeCleanerDeArrow"
    public static let featuresConstantName = "__wblockTubeCleanerFeatures"

    public static func settings(groupIdentifier: String = storageSuiteName) -> Settings {
        guard let data = GroupIdentifier.shared.userDefaults(for: groupIdentifier)?.data(forKey: storageKey),
              let settings = try? JSONDecoder().decode(Settings.self, from: data)
        else { return Settings() }
        return settings
    }

    public static func setSettings(_ settings: Settings, groupIdentifier: String = storageSuiteName) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        GroupIdentifier.shared.userDefaults(for: groupIdentifier)?.set(data, forKey: storageKey)
    }

    public static func features(groupIdentifier: String = storageSuiteName) -> Features {
        guard let data = GroupIdentifier.shared.userDefaults(for: groupIdentifier)?.data(forKey: featuresStorageKey),
              let features = try? JSONDecoder().decode(Features.self, from: data)
        else { return Features() }
        return features
    }

    public static func setFeatures(_ features: Features, groupIdentifier: String = storageSuiteName) {
        guard let data = try? JSONEncoder().encode(features) else { return }
        GroupIdentifier.shared.userDefaults(for: groupIdentifier)?.set(data, forKey: featuresStorageKey)
    }

    public static func matches(scriptURL: URL?) -> Bool {
        scriptURL?.absoluteString == self.scriptURL
    }

    public static func configuredExecutableContent(
        _ executableContent: String,
        settings: Settings,
        features: Features = Features()
    ) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = (try? encoder.encode(settings)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let featuresJSON = (try? encoder.encode(features)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "const \(settingsConstantName) = \(json);\nconst \(featuresConstantName) = \(featuresJSON);\n\(executableContent)"
    }
}
