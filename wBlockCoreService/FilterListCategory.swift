//
//  FilterListCategory.swift
//  wBlock
//
//  Created by Alexander Skula on 5/23/25.
//

import Combine
import Foundation

public enum FilterListCategory: String, CaseIterable, Identifiable, Codable, Sendable {
    case all = "All"
    case ads = "Ads"
    case privacy = "Privacy"
    case security = "Security"
    case multipurpose = "Multipurpose"
    case annoyances = "Annoyances"
    case experimental = "Experimental"
    case custom = "Custom"
    case foreign = "Foreign"
    case scripts = "Scripts"
    case scriptBlocking = "Blocking"
    case scriptFunctionality = "Functionality"
    case scriptExperimental = "ScriptExperimental"
    case scriptAppearance = "Appearance"
    case scriptOther = "Other"
    case scriptProtection = "Protection"
    case scriptVideo = "Video"
    case scriptReading = "Reading"

    public var isUserScriptOnly: Bool {
        [
            .scriptProtection, .scriptVideo, .scriptReading,
            .scriptBlocking, .scriptFunctionality,
            .scriptExperimental, .scriptAppearance, .scriptOther
        ].contains(self)
    }

    /// This category if a user's filter list may be in it, `.custom` otherwise.
    public var userListCategory: FilterListCategory {
        self != .all && self != .scripts && !isUserScriptOnly ? self : .custom
    }

    public var id: String { self.rawValue }
}
