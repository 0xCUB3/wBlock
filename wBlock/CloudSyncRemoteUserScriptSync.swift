import Foundation
import wBlockCoreService

enum CloudSyncRemoteUserScriptReconciler {
    private static let retiredTinyShieldPrefix =
        "https://cdn.jsdelivr.net/npm/@filteringdev/tinyshield@latest/dist/grouped/"
    private static let retiredYouTubeAdBlockURL =
        "https://raw.githubusercontent.com/SysAdminDoc/YoutubeAdblock/main/YoutubeAdblock.user.js"
    private static let legacyBundledURLs: [String: String] = [
        "https://bundled.wblock.invalid/tube-cleaner.user.js": "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/tube-cleaner/dist/tube-cleaner.user.js",
        "https://bundled.wblock.invalid/player-cleaner.user.js": "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/player-cleaner/dist/player-cleaner.user.js",
        "https://bundled.wblock.invalid/dark-reader.user.js": "https://raw.githubusercontent.com/0xCUB3/wBlock-userscripts/main/packages/dark-reader/dist/dark-reader.user.js",
    ]

    static func normalizedURL(_ url: String) -> String {
        let normalized = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix(retiredTinyShieldPrefix) || isRetiredYouTubeScript(normalized) {
            return ""
        }
        return legacyBundledURLs[normalized] ?? normalized
    }

    private static func isRetiredYouTubeScript(_ urlString: String) -> Bool {
        urlString == retiredYouTubeAdBlockURL
            || URL(string: urlString).map(RetiredUserScriptSources.isYouTubeClassic) == true
    }

    /// Entries of a synced record are untrusted: a remote script must be an http(s) web URL with a host.
    static func canonicalURL(_ url: String) -> URL? {
        let normalized = normalizedURL(url)
        guard !normalized.isEmpty,
              let parsed = URL(string: normalized),
              let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parsed.host, !host.isEmpty
        else { return nil }
        return parsed
    }

    static func makePendingAdditionToken(at timestamp: TimeInterval = Date().timeIntervalSince1970) -> String {
        "\(Int64(floor(timestamp)))|\(UUID().uuidString)"
    }

    static func pendingAdditionTimestamp(from token: String) -> TimeInterval? {
        guard let sep = token.firstIndex(of: "|") else { return nil }
        return TimeInterval(token[..<sep])
    }

    /// Pending local additions that are genuinely newer than a remote deletion tombstone.
    /// Additions made while sync was off (or offline) before another device deleted the script
    /// must not override the newer deletion.
    static func activeLocallyAddedURLs(
        pendingAdditions: [String: String],
        remoteDeletedTimes: [String: TimeInterval]?,
        remoteUpdatedAt: TimeInterval?,
        hasSyncBase: Bool
    ) -> Set<String> {
        let normalizedDeletedTimes: [String: TimeInterval] = Dictionary(
            (remoteDeletedTimes ?? [:]).compactMap { rawURL, ts in
                let norm = normalizedURL(rawURL)
                return (!norm.isEmpty && ts > 0) ? (norm, ts) : nil
            },
            uniquingKeysWith: max
        )
        return Set(pendingAdditions.compactMap { rawURL, token in
            let url = normalizedURL(rawURL)
            guard !url.isEmpty else { return nil }
            let addedAt = pendingAdditionTimestamp(from: token)
            if let deletedAt = normalizedDeletedTimes[url] {
                return (addedAt.map { $0 > deletedAt } ?? false) ? url : nil
            }
            if !hasSyncBase, let remoteUpdatedAt, remoteUpdatedAt > 0, let addedAt, addedAt <= remoteUpdatedAt {
                return nil
            }
            return url
        })
    }

    static func deletedURLsToClearDuringUploadReconciliation(
        existingDeletedURLs: Set<String>,
        localRemoteScriptURLs: Set<String>,
        locallyAddedURLs: Set<String> = []
    ) -> Set<String> {
        normalizedURLs(existingDeletedURLs)
            .intersection(normalizedURLs(localRemoteScriptURLs))
            .intersection(normalizedURLs(locallyAddedURLs))
    }

    static func deletedURLsToMergeDuringUploadReconciliation(
        remoteDeletedURLs: Set<String>,
        localRemoteScriptURLs: Set<String>,
        locallyAddedURLs: Set<String> = []
    ) -> Set<String> {
        deletedURLsToMerge(
            remoteDeletedURLs: remoteDeletedURLs,
            liveRemoteScriptURLs: normalizedURLs(localRemoteScriptURLs)
                .intersection(normalizedURLs(locallyAddedURLs))
        )
    }

    static func deletedURLsToMergeDuringRemoteApply(
        remoteDeletedURLs: Set<String>,
        remoteRemoteScriptURLs: Set<String>,
        localRemoteScriptURLs: Set<String>,
        locallyAddedURLs: Set<String> = []
    ) -> Set<String> {
        deletedURLsToMerge(
            remoteDeletedURLs: remoteDeletedURLs,
            liveRemoteScriptURLs: normalizedURLs(remoteRemoteScriptURLs)
                .union(normalizedURLs(localRemoteScriptURLs).intersection(normalizedURLs(locallyAddedURLs)))
        )
    }

    static func deletedURLsToClearDuringReconciliation(
        existingDeletedURLs: Set<String>,
        remoteRemoteScriptURLs: Set<String>,
        localRemoteScriptURLs: Set<String>,
        locallyAddedURLs: Set<String> = []
    ) -> Set<String> {
        normalizedURLs(existingDeletedURLs)
            .intersection(normalizedURLs(remoteRemoteScriptURLs).union(
                normalizedURLs(localRemoteScriptURLs).intersection(normalizedURLs(locallyAddedURLs))
            ))
    }

    /// A successful sync acknowledges only the local add generation it actually
    /// observed. A remove/re-add while CloudKit is suspended must remain pending.
    static func additionsAfterAcknowledging(
        current: [String: String],
        snapshot: [String: String],
        syncedURLs: Set<String>
    ) -> [String: String] {
        let synced = normalizedURLs(syncedURLs)
        return current.filter { url, generation in
            !synced.contains(normalizedURL(url)) || snapshot[url] != generation
        }
    }

    private static func deletedURLsToMerge(
        remoteDeletedURLs: Set<String>,
        liveRemoteScriptURLs: Set<String>
    ) -> Set<String> {
        normalizedURLs(remoteDeletedURLs).filter { remoteURL in
            !remoteURL.isEmpty && !liveRemoteScriptURLs.contains(remoteURL)
        }
    }

    private static func normalizedURLs(_ urls: Set<String>) -> Set<String> {
        Set(urls.map(normalizedURL).filter { !$0.isEmpty })
    }
}
