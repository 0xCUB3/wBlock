import Foundation
import wBlockCoreService

enum FilterListSetup {
    /// Categories a user's filter list has a visible row for in both the Filters tab and popup.
    static func normalizedUserListCategory(_ category: FilterListCategory) -> FilterListCategory {
        category != .all && category != .scripts && !category.isUserScriptOnly ? category : .custom
    }

    static func hydrate(_ filters: [FilterList], defaults: [FilterList]) -> [FilterList] {
        let defaultsByURL = Dictionary(defaults.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        var defaultsByIdentity: [String: URL] = [:]
        for item in defaults {
            let primaryKey = FilterListURLSupport.identityKey(for: item.url)
            if defaultsByIdentity[primaryKey] == nil {
                defaultsByIdentity[primaryKey] = item.url
            }
            for mirror in FilterListURLMirror.fallbackURLs(for: item.url) {
                let mirrorKey = FilterListURLSupport.identityKey(for: mirror)
                if defaultsByIdentity[mirrorKey] == nil {
                    defaultsByIdentity[mirrorKey] = item.url
                }
            }
        }
        var result: [FilterList] = []
        for var filter in filters {
            // A custom copy of a catalog list is that list again, e.g. a retired list that came back,
            // a mirror of a catalog list, or a registry address the catalog carries under another URL.
            // It folds into the catalog entry and keeps its ID, selection, and per-list settings.
            if filter.isCustom {
                let address = FilterListLoader.migratedURL(for: filter.url.absoluteString) ?? filter.url
                if let catalogURL = defaultsByIdentity[FilterListURLSupport.identityKey(for: address)] {
                    if filter.url != catalogURL {
                        filter.version = ""
                        filter.sourceRuleCount = nil
                        filter.lastUpdated = nil
                    }
                    filter.url = catalogURL
                    filter.etag = nil
                    filter.serverLastModified = nil
                    filter.isCustom = false
                    filter.hasUserProvidedName = false
                } else if !filter.hasUserProvidedName, !filter.name.removingEmoji.isEmpty {
                    // Names taken from list headers before titles dropped emoji.
                    filter.name = filter.name.removingEmoji
                }
            }
            if filter.isCustom {
                filter.category = Self.normalizedUserListCategory(filter.category)
            }
            if !filter.isCustom {
                if let index = result.firstIndex(where: { !$0.isCustom && $0.url == filter.url }) {
                    let wasSelected = result[index].isSelected
                    result[index].isSelected = wasSelected || filter.isSelected
                    if !wasSelected && filter.isSelected {
                        result[index].updatesAutomatically = filter.updatesAutomatically
                        result[index].autoUpdateOptIn = filter.updatesAutomatically && filter.autoUpdateOptIn
                        result[index].excludedSites = filter.excludedSites
                        result[index].onlySelectedSites = filter.onlySelectedSites
                        result[index].selectedSites = filter.selectedSites
                    } else if wasSelected && filter.isSelected {
                        result[index].updatesAutomatically = result[index].updatesAutomatically && filter.updatesAutomatically
                        result[index].autoUpdateOptIn = result[index].updatesAutomatically && (result[index].autoUpdateOptIn || filter.autoUpdateOptIn)
                        result[index].excludedSites = Array(Set(result[index].excludedSites + filter.excludedSites)).sorted()
                        if result[index].onlySelectedSites && filter.onlySelectedSites {
                            result[index].selectedSites = Array(Set(result[index].selectedSites + filter.selectedSites)).sorted()
                        } else {
                            result[index].onlySelectedSites = false
                            result[index].selectedSites = []
                        }
                    }
                    let adoptIncomingMetadata =
                        (result[index].lastUpdated == nil && (filter.lastUpdated != nil || filter.sourceRuleCount != nil))
                        || (!wasSelected && filter.isSelected && (filter.lastUpdated != nil || filter.sourceRuleCount != nil))
                    if adoptIncomingMetadata {
                        result[index].version = filter.version
                        result[index].sourceRuleCount = filter.sourceRuleCount
                        result[index].lastUpdated = filter.lastUpdated
                        result[index].etag = filter.etag
                        result[index].serverLastModified = filter.serverLastModified
                    }
                    continue
                }
                if let catalog = defaultsByURL[filter.url] {
                    filter.name = catalog.name
                    // Built-in lists can't be moved, so a stored category is only ever stale.
                    filter.category = catalog.category
                    filter.description = catalog.description
                    filter.languages = catalog.languages
                    filter.trustLevel = catalog.trustLevel
                }
            }
            result.append(filter)
        }
        // Stored arrays append newly introduced lists. Saved user ordering is
        // applied separately, so the base order must come from the current catalog.
        let ranks = Dictionary(defaults.enumerated().map { ($0.element.url, $0.offset) }, uniquingKeysWith: min)
        return result.sorted {
            let lhs = $0.isCustom ? defaults.count : ranks[$0.url, default: defaults.count]
            let rhs = $1.isCustom ? defaults.count : ranks[$1.url, default: defaults.count]
            return lhs < rhs
        }
    }
}
