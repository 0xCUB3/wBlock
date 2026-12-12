import Foundation

public enum BackgroundUpdateSchedule {
    public static func intervalHours(_ stored: Double) -> Double {
        stored.isFinite && stored > 0 ? min(max(stored, 1), 24 * 7) : 6
    }

    /// No run schedules further than one interval out. A clock correction
    /// must not leave the app, extension and system scheduler waiting years.
    static func dueTime(now: TimeInterval, intervalHours: Double, nextEligibleTime: Int64, lastCheckTime: Int64) -> TimeInterval? {
        let interval = Self.intervalHours(intervalHours) * 3600
        guard nextEligibleTime > 0 || lastCheckTime > 0 else { return nil }
        let due = nextEligibleTime > 0 ? TimeInterval(nextEligibleTime) : TimeInterval(lastCheckTime) + interval
        return due > now + interval ? now : due
    }

    public static func earliestBeginDate(
        now: Date,
        intervalHours: Double,
        nextEligibleTime: Int64,
        lastCheckTime: Int64
    ) -> Date {
        let timestamp = now.timeIntervalSince1970
        let due = dueTime(now: timestamp, intervalHours: intervalHours, nextEligibleTime: nextEligibleTime, lastCheckTime: lastCheckTime)
        return Date(timeIntervalSince1970: max(due ?? timestamp, timestamp + 60))
    }
}
