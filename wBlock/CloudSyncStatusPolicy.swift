import Foundation

enum CloudSyncStatus: String, Equatable, Sendable {
    case off = "Sync: Off"
    case on = "Sync: On"
    case working = "Sync: Working…"
    case downloading = "Sync: Downloading…"
    case error = "Sync: Error"
    case uploading = "Sync: Uploading…"
    case upToDate = "Sync: Up to date"
    case checking = "Sync: Checking…"

    var isInFlight: Bool {
        switch self {
        case .working, .downloading, .uploading, .checking:
            return true
        case .off, .on, .error, .upToDate:
            return false
        }
    }
}

/// Governs `CloudSyncManager.isSyncing` and `CloudSyncManager.status` together
/// so ending a sync cycle can never leave an idle manager stuck in an in-flight
/// status (such as `.working` or `.checking`).
struct CloudSyncStatusState: Equatable, Sendable {
    private(set) var isCloudKitAvailable: Bool
    private(set) var isEnabled: Bool
    private(set) var isSyncing: Bool
    private(set) var status: CloudSyncStatus

    init(
        isCloudKitAvailable: Bool = false,
        isEnabled: Bool = false,
        isSyncing: Bool = false,
        status: CloudSyncStatus = .off
    ) {
        self.isCloudKitAvailable = isCloudKitAvailable
        self.isEnabled = isEnabled
        self.isSyncing = isSyncing
        self.status = status
    }

    var isActive: Bool {
        isCloudKitAvailable && isEnabled
    }

    @discardableResult
    mutating func beginSync(phase: CloudSyncStatus) -> Bool {
        guard isActive, !isSyncing, phase.isInFlight else { return false }
        isSyncing = true
        status = phase
        return true
    }

    mutating func setPhase(_ phase: CloudSyncStatus) {
        guard isActive, isSyncing, phase.isInFlight else { return }
        status = phase
    }

    mutating func markUpToDate() {
        status = isActive ? .upToDate : .off
    }

    mutating func markError() {
        status = isActive ? .error : .off
    }

    mutating func refreshFromDefaults(isCloudKitAvailable: Bool, isEnabled: Bool) {
        self.isCloudKitAvailable = isCloudKitAvailable
        self.isEnabled = isEnabled
        guard isActive else {
            status = .off
            return
        }
        if isSyncing {
            if !status.isInFlight {
                status = .working
            }
        } else {
            status = .on
        }
    }

    mutating func finishSyncCycle() {
        isSyncing = false
        guard isActive else {
            status = .off
            return
        }
        if status.isInFlight {
            status = .on
        }
    }
}
