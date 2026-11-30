import Foundation

public enum UserScriptDisplayCategory: String, CaseIterable, Hashable, Sendable, Identifiable {
    case protection = "Protection"
    case video = "Video"
    case reading = "Reading"
    case experimental = "Experimental"
    case appearance = "Appearance"
    case other = "Other"

    public var id: String { rawValue }
}

public struct UserScriptDisplayCategorySupport {
    public static func category(
        isUserStyle: Bool,
        builtInGroup: BuiltInUserScriptBasicGroup?,
        persistedCategory: FilterListCategory,
        isBeta: Bool = false
    ) -> UserScriptDisplayCategory {
        switch persistedCategory {
        case .scriptProtection, .scriptBlocking: return .protection
        case .scriptVideo: return .video
        case .scriptReading: return .reading
        case .scriptExperimental: return .experimental
        case .scriptAppearance: return .appearance
        case .scriptOther, .scriptFunctionality: return .other
        default: break
        }
        if isUserStyle { return .appearance }
        if let builtInGroup {
            switch builtInGroup {
            case .protection: return .protection
            case .video: return .video
            case .reading: return .reading
            }
        }
        if isBeta { return .experimental }
        return .other
    }
}
