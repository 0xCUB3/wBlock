import Foundation
import wBlockCoreService

enum FilterContextMenuAction: String {
    case info
    case settings
    case download
    case viewRules
    case editRules
    case editInfo
    case fallbacks
    case deleteList
}

enum UserScriptContextMenuAction: String {
    case info
    case settings
    case viewContent
    case editContent
    case editInfo
    case matchPatterns
    case fallbacks
    case download
    case deleteScript
}

enum ContextMenuActionAvailability {
    static func filterActions(for filter: FilterList, isDownloaded: Bool) -> [FilterContextMenuAction] {
        var actions: [FilterContextMenuAction] = [.info, .settings]
        if filter.isRemoteURL {
            actions.append(.fallbacks)
        }
        if isDownloaded || filter.isInlineUserList {
            actions.append(filter.isInlineUserList ? .editRules : .viewRules)
        }
        if filter.isCustom {
            actions.append(.editInfo)
            actions.append(.deleteList)
        }
        return actions
    }

    static func userScriptActions(
        isBuiltIn: Bool,
        isLocal: Bool,
        isDownloaded: Bool,
        hasMatchPatterns: Bool = false,
        hasFallbacks: Bool = false
    ) -> [UserScriptContextMenuAction] {
        var actions: [UserScriptContextMenuAction] = [.info, .settings]
        if hasMatchPatterns {
            actions.append(.matchPatterns)
        }
        if !isLocal && hasFallbacks {
            actions.append(.fallbacks)
        }
        if isDownloaded {
            // URL-sourced content remains read-only because updates replace it.
            actions.append(!isBuiltIn && isLocal ? .editContent : .viewContent)
        }
        if !isBuiltIn { actions += [.editInfo, .deleteScript] }
        return actions
    }
}
