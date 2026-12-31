//
//  ZapperMenuPreference.swift
//  wBlockCoreService
//

import Foundation

/// Whether Element Zapper appears in Safari's right-click menu on the Mac (#1304).
public enum ZapperMenuPreference {
    public static let storageKey = "elementZapperMenuEnabled"

    public static func isEnabled(groupIdentifier: String = GroupIdentifier.shared.value) -> Bool {
        GroupIdentifier.shared.userDefaults(for: groupIdentifier)?.object(forKey: storageKey) as? Bool ?? true
    }

    public static func setEnabled(_ enabled: Bool, groupIdentifier: String = GroupIdentifier.shared.value) {
        GroupIdentifier.shared.userDefaults(for: groupIdentifier)?.set(enabled, forKey: storageKey)
    }
}
