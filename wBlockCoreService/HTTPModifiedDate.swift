//
//  HTTPModifiedDate.swift
//  wBlockCoreService
//

import Foundation

/// Parses HTTP date headers so rows can show when the upstream content
/// actually changed instead of when wBlock happened to download it.
public enum HTTPModifiedDate {
    private static let parsers: [DateFormatter] = {
        // RFC 1123 plus the two legacy variants a server may still send.
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        return formats.map { format in
            let formatter = DateFormatter()
            formatter.dateFormat = format
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            return formatter
        }
    }()

    public static func date(from headerValue: String?) -> Date? {
        guard let headerValue, !headerValue.isEmpty else { return nil }
        for parser in parsers {
            if let date = parser.date(from: headerValue) { return date }
        }
        return nil
    }
}

/// Last-Modified headers of downloaded userscript content, keyed by source
/// URL. The protobuf schema carries no script validator fields, so this
/// display hint lives in the app group defaults; losing it only falls back to
/// the local download time.
public enum UserScriptModifiedStore {
    private static let key = "wblock.userScriptLastModified"
    private static let maximumURLBytes = 4096
    private static let maximumHeaderBytes = 128

    #if DEBUG
    nonisolated(unsafe) static var defaultsOverrideForTesting: UserDefaults?
    #endif

    private static var defaults: UserDefaults {
        #if DEBUG
        if let override = defaultsOverrideForTesting { return override }
        #endif
        return UserDefaults(suiteName: GroupIdentifier.shared.value) ?? .standard
    }

    private static func entryKey(for url: URL) -> String? {
        let urlString = url.absoluteString
        return urlString.utf8.count <= maximumURLBytes ? urlString : nil
    }

    public static func date(for url: URL?) -> Date? {
        guard let url, let urlString = entryKey(for: url) else { return nil }
        guard let map = defaults.dictionary(forKey: key) as? [String: String] else { return nil }
        return HTTPModifiedDate.date(from: map[urlString])
    }

    /// Resolves the newest recorded Last-Modified date across a script's
    /// `@downloadURL` and catalog/source URL so updates fetched from a
    /// script-declared `@downloadURL` never display a stale initial-install date.
    public static func date(for script: UserScript) -> Date? {
        let candidates = [script.resolvedDownloadURL, script.url].compactMap { date(for: $0) }
        return candidates.max()
    }

    public static func record(_ headerValue: String?, for url: URL?) {
        guard let url else { return }
        record(headerValue, for: [url])
    }

    public static func record(_ headerValue: String?, for urls: [URL]) {
        let urlStrings = Set(urls.compactMap(entryKey(for:)))
        guard !urlStrings.isEmpty else { return }
        var map = (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
        var changed = false
        if let headerValue, !headerValue.isEmpty, headerValue.utf8.count <= maximumHeaderBytes {
            for urlString in urlStrings where map[urlString] != headerValue {
                map[urlString] = headerValue
                changed = true
            }
        } else {
            for urlString in urlStrings where map.removeValue(forKey: urlString) != nil {
                changed = true
            }
        }
        if changed {
            defaults.set(map, forKey: key)
        }
    }

    /// Drops entries no longer referenced by any installed script's source or `@downloadURL`.
    public static func prune(keeping scripts: [UserScript]) {
        guard let map = defaults.dictionary(forKey: key) as? [String: String], !map.isEmpty else { return }
        var live = Set<String>()
        for script in scripts {
            for url in [script.resolvedDownloadURL, script.url] {
                if let url, let urlString = entryKey(for: url) { live.insert(urlString) }
            }
        }
        let kept = map.filter { live.contains($0.key) }
        if kept.count != map.count {
            defaults.set(kept, forKey: key)
        }
    }
}
