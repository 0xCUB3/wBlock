#if os(macOS)
import Foundation
import ServiceManagement
import os.log
import wBlockCoreService

@MainActor
final class AutoUpdateLaunchAgentManager {
    static let shared = AutoUpdateLaunchAgentManager()
    static let plistName = "skula.wBlock.FilterUpdateAgent.plist"
    static let loginItemBundleIdentifier = "skula.wBlock.FilterUpdateLoginItem"

    struct RegistrationStatus: Equatable {
        enum State: Equatable {
            case enabled
            case requiresApproval
            case notRegistered
            case notFound
            case unavailable
        }

        let state: State
        let detail: String

        var isRegistered: Bool {
            state == .enabled || state == .requiresApproval
        }

        var needsApproval: Bool {
            state == .requiresApproval
        }

        func satisfies(desiredEnabled: Bool) -> Bool {
            if desiredEnabled {
                return state == .enabled || state == .requiresApproval
            }
            return state == .notRegistered || state == .notFound
        }
    }

    private let logger = Logger(subsystem: "skula.wBlock", category: "AutoUpdateLaunchAgent")

    private init() {}

    /// ServiceManagement can block on XPC; opening Settings must not wait on the UI thread.
    func currentStatusForDisplay() async -> RegistrationStatus {
        if #available(macOS 13.0, *) {
            let plistName = Self.plistName
            let serviceStatus = await Task.detached(priority: .userInitiated) {
                SMAppService.agent(plistName: plistName).status
            }.value
            return status(from: serviceStatus)
        }
        return legacyStatus()
    }

    @discardableResult
    func reconcileWithAutoUpdateSetting(_ enabled: Bool) -> RegistrationStatus {
        if #available(macOS 13.0, *) {
            return reconcileModernService(enabled)
        }
        return reconcileLegacyLoginItem(enabled)
    }

    func openLoginItemsSettings() {
        if #available(macOS 13.0, *) {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    @available(macOS 13.0, *)
    private var modernService: SMAppService {
        SMAppService.agent(plistName: Self.plistName)
    }

    private static let registeredVersionKey = "wBlock.registeredBackgroundAgentVersion"

    private var currentAgentVersionToken: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return "\(short)|\(build)"
    }

    private var needsAgentBinaryRefresh: Bool {
        let defaults = UserDefaults(suiteName: GroupIdentifier.shared.value)
        return defaults?.string(forKey: Self.registeredVersionKey) != currentAgentVersionToken
    }

    private func recordRegisteredAgentVersion() {
        UserDefaults(suiteName: GroupIdentifier.shared.value)?
            .set(currentAgentVersionToken, forKey: Self.registeredVersionKey)
    }

    @available(macOS 13.0, *)
    private func reconcileModernService(_ enabled: Bool) -> RegistrationStatus {
        let service = modernService
        let current = service.status

        do {
            if enabled {
                if current == .enabled && needsAgentBinaryRefresh {
                    try? service.unregister()
                    try service.register()
                    recordRegisteredAgentVersion()
                } else if current != .enabled && current != .requiresApproval {
                    try service.register()
                    recordRegisteredAgentVersion()
                } else if current == .enabled {
                    recordRegisteredAgentVersion()
                }
            } else if current == .enabled || current == .requiresApproval {
                try service.unregister()
            }
        } catch {
            logger.error("Launch agent reconcile failed: \(error.localizedDescription, privacy: .public)")
            let refreshed = service.status
            if refreshed == .enabled || refreshed == .requiresApproval || refreshed == .notRegistered || refreshed == .notFound {
                return status(from: refreshed)
            }
            return RegistrationStatus(
                state: .unavailable,
                detail: LocalizedStrings.format(
                    "Background agent error: %@",
                    comment: "Background auto-update agent status detail",
                    error.localizedDescription
                )
            )
        }

        return status(from: service.status)
    }

    private func reconcileLegacyLoginItem(_ enabled: Bool) -> RegistrationStatus {
        guard legacyLoginItemExists else {
            return notFoundStatus()
        }

        if enabled && needsAgentBinaryRefresh {
            _ = SMLoginItemSetEnabled(Self.loginItemBundleIdentifier as CFString, false)
        }
        let succeeded = SMLoginItemSetEnabled(Self.loginItemBundleIdentifier as CFString, enabled)
        guard succeeded else {
            logger.error("Legacy login item reconcile failed")
            return unavailableStatus()
        }
        if enabled {
            recordRegisteredAgentVersion()
        }

        return enabled ? enabledStatus() : notRegisteredStatus()
    }

    private func legacyStatus() -> RegistrationStatus {
        guard legacyLoginItemExists else {
            return notFoundStatus()
        }

        let desired = ProtobufDataManager.shared.isAutoUpdateScheduleActive
            && !ProtobufDataManager.shared.backgroundAgentDisabled
        return desired ? enabledStatus() : notRegisteredStatus()
    }

    private var legacyLoginItemExists: Bool {
        let loginItemURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents")
            .appendingPathComponent("Library")
            .appendingPathComponent("LoginItems")
            .appendingPathComponent("FilterUpdateLoginItem.app")
        return FileManager.default.fileExists(atPath: loginItemURL.path)
    }

    @available(macOS 13.0, *)
    private func status(from serviceStatus: SMAppService.Status) -> RegistrationStatus {
        switch serviceStatus {
        case .enabled:
            return enabledStatus()
        case .requiresApproval:
            return RegistrationStatus(
                state: .requiresApproval,
                detail: LocalizedStrings.text(
                    "Background agent needs approval in Login Items",
                    comment: "Background auto-update agent status detail"
                )
            )
        case .notRegistered:
            return notRegisteredStatus()
        case .notFound:
            return notFoundStatus()
        @unknown default:
            return unavailableStatus()
        }
    }

    private func enabledStatus() -> RegistrationStatus {
        RegistrationStatus(
            state: .enabled,
            detail: LocalizedStrings.text(
                "Background agent registered",
                comment: "Background auto-update agent status detail"
            )
        )
    }

    private func notRegisteredStatus() -> RegistrationStatus {
        RegistrationStatus(
            state: .notRegistered,
            detail: LocalizedStrings.text(
                "Background agent not registered",
                comment: "Background auto-update agent status detail"
            )
        )
    }

    private func notFoundStatus() -> RegistrationStatus {
        RegistrationStatus(
            state: .notFound,
            detail: LocalizedStrings.text(
                "Bundled background agent missing from app build",
                comment: "Background auto-update agent status detail"
            )
        )
    }

    private func unavailableStatus() -> RegistrationStatus {
        RegistrationStatus(
            state: .unavailable,
            detail: LocalizedStrings.text(
                "Background agent status unavailable",
                comment: "Background auto-update agent status detail"
            )
        )
    }
}
#endif
