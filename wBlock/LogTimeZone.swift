//
//  LogTimeZone.swift
//  wBlock
//
//  Created by Codex on 2/13/26.
//

import Foundation
import SwiftUI

/// User-facing preference controlling the time zone used to render log timestamps.
///
/// See GitHub issue #472. By default log timestamps follow the device's current
/// time zone ("Sync with device"). Users may instead pin timestamps to a specific
/// time zone from Logs options.
enum LogTimeZonePreference {
    /// Storage key for the chosen `TimeZone` identifier (empty == device timezone).
    static let storageKey = "logTimeZoneIdentifier"

    /// Sentinel meaning "use the device's current time zone".
    static let deviceIdentifier = ""

    /// Whether the user opted to pin log timestamps to a specific time zone.
    static var usesCustomTimeZone: Bool {
        !storedIdentifier.isEmpty
    }

    static var storedIdentifier: String {
        UserDefaults.standard.string(forKey: storageKey) ?? deviceIdentifier
    }

    /// The effective time zone applied to log timestamps.
    static var current: TimeZone {
        let id = storedIdentifier
        if id.isEmpty { return .autoupdatingCurrent }
        return TimeZone(identifier: id) ?? .autoupdatingCurrent
    }
}

/// Display preferences for in-app logs (#1192, #1211).
enum LogDisplayPreference {
    static let showDateStorageKey = "logShowDate"
    static let defaultShowDate = true
    static let loggingEnabledStorageKey = "logRecordingEnabled"
    static let defaultLoggingEnabled = true

    static var isLoggingEnabled: Bool {
        UserDefaults.standard.object(forKey: loggingEnabledStorageKey) as? Bool ?? defaultLoggingEnabled
    }
}

/// How long log entries are kept before automatic deletion (#1192, #1211).
public enum LogRetentionPeriod: String, CaseIterable, Identifiable, Sendable {
    case sixHours = "6h"
    case oneDay = "1d"
    case sevenDays = "7d"
    case thirtyDays = "30d"
    case never = "never"

    public static let storageKey = "logRetentionPeriod"
    public static let defaultPeriod: LogRetentionPeriod = .sevenDays

    public var id: String { rawValue }

    public var timeInterval: TimeInterval? {
        switch self {
        case .sixHours: return 6 * 3600
        case .oneDay: return 24 * 3600
        case .sevenDays: return 7 * 24 * 3600
        case .thirtyDays: return 30 * 24 * 3600
        case .never: return nil
        }
    }

    var localizedName: LocalizedStringKey {
        switch self {
        case .sixHours: return "6 Hours"
        case .oneDay: return "1 Day"
        case .sevenDays: return "7 Days"
        case .thirtyDays: return "30 Days"
        case .never: return "Never"
        }
    }

    public static var current: LogRetentionPeriod {
        UserDefaults.standard.string(forKey: storageKey)
            .flatMap(Self.init(rawValue:)) ?? defaultPeriod
    }

    public func cutoffDate(relativeTo now: Date = Date()) -> Date? {
        timeInterval.map { now.addingTimeInterval(-$0) }
    }
}

/// Centralized, preference-aware date formatters for log timestamps.
///
/// `DateFormatter` is mutated only on the settings change path (under a lock);
/// reads return the cached formatter. Existing call sites previously created
/// their own static formatters with no explicit time zone, which silently used
/// the device time zone. This keeps that default while honoring an optional
/// user-chosen time zone.
enum LogDateFormatters {
    private static let lock = NSLock()
    private static var cachedIdentifier: String? = nil
    private static var timeFormatterCache: DateFormatter = makeFormatter(dateFormat: "HH:mm:ss")
    private static var exportTimeFormatterCache: DateFormatter = makeFormatter(dateFormat: "yyyy-MM-dd HH:mm:ss")

    private static func makeFormatter(dateFormat: String, timeZone: TimeZone = .autoupdatingCurrent) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = dateFormat
        formatter.timeZone = timeZone
        return formatter
    }

    /// Rebuild and swap cached formatters if the stored time zone preference changed.
    /// New immutable formatter instances are swapped in under the lock so concurrent
    /// readers safely keep using the previously cached (unmutated) instance.
    static func configureIfNeeded() {
        let id = LogTimeZonePreference.storedIdentifier
        lock.lock()
        guard id != cachedIdentifier else {
            lock.unlock()
            return
        }
        cachedIdentifier = id
        let timeZone = LogTimeZonePreference.current
        timeFormatterCache = makeFormatter(dateFormat: "HH:mm:ss", timeZone: timeZone)
        exportTimeFormatterCache = makeFormatter(dateFormat: "yyyy-MM-dd HH:mm:ss", timeZone: timeZone)
        lock.unlock()
    }

    /// Formatter used for the compact in-app log row timestamp.
    static var timeFormatter: DateFormatter {
        configureIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return timeFormatterCache
    }

    /// Formatter used for in-app log rows when showing date and time (#1192).
    static var dateTimeFormatter: DateFormatter {
        exportTimeFormatter
    }

    /// Formatter used when exporting logs to a text file.
    static var exportTimeFormatter: DateFormatter {
        configureIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return exportTimeFormatterCache
    }
}
