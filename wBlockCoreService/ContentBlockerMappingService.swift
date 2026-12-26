//
//  ContentBlockerMappingService.swift
//  wBlockCoreService
//
//  Created by Alexander Skula on 8/12/25.
//

import Foundation

/// Shared slot-mapping logic used by the app and background auto-update flows.
/// This keeps target distribution behavior identical across processes.
public enum ContentBlockerMappingService {
    /// Refreshes download-derived metadata without changing the user configuration
    /// captured at the start of an apply run.
    public static func refreshingCompilationMetadata(
        snapshot: [FilterList],
        latest: [FilterList]
    ) -> [FilterList] {
        let latestByID = Dictionary(latest.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GroupIdentifier.shared.value)
        return snapshot.map { filter in
            guard let current = latestByID[filter.id] else { return filter }
            var refreshed = filter
            refreshed.version = current.version
            refreshed.sourceRuleCount = current.sourceRuleCount
            let sourceURL = container?.appendingPathComponent(ContentBlockerIncrementalCache.localFilename(for: current))
            refreshed.sourceSizeBytes = (try? sourceURL?.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                ?? current.sourceSizeBytes
            refreshed.rawSourceRuleCount = current.rawSourceRuleCount
            refreshed.lastUpdated = current.lastUpdated
            refreshed.etag = current.etag
            refreshed.serverLastModified = current.serverLastModified
            return refreshed
        }
    }

    /// Stable compile order by list ID so routine list updates do not shift
    /// list indices or `#681` duplicate ownership across unrelated blockers.
    public static func orderedForCompilation(_ selectedFilters: [FilterList]) -> [FilterList] {
        let latestByID = Dictionary(selectedFilters.map { ($0.id, $0) }, uniquingKeysWith: { _, newer in newer })
        return ContentBlockerIncrementalCache.canonicalFilterOrder(Array(latestByID.values))
    }

    public static func orderedForDistribution(_ selectedFilters: [FilterList]) -> [FilterList] {
        orderedForCompilation(selectedFilters).sorted {
            ($1.sourceRuleCount ?? 0, $0.id.uuidString) < ($0.sourceRuleCount ?? 0, $1.id.uuidString)
        }
    }

    /// Distributes selected filters across available content blocker targets by
    /// estimated rule count and output size.
    public static func distribute(
        selectedFilters: [FilterList],
        across targets: [ContentBlockerTargetInfo]
    ) -> [ContentBlockerTargetInfo: [FilterList]] {
        plan(selectedFilters: selectedFilters, across: targets).filtersByTarget
    }

    /// A list estimated above this many rules is split across blockers. The
    /// margin covers affinity rules, replicated exceptions, and conversion
    /// growth, none of which the source count includes.
    static let shardBudget = ContentBlockerService.safariContentBlockerRuleLimit * 4 / 5

    // Base and Tracking JSON measured about 3.9x their downloaded UTF-8 size.
    // Reserve the same 20% margin for replicated rules and conversion growth.
    static let sourceByteBudget = ContentBlockerService.safariContentBlockerJSONSizeLimit / 5

    /// Each list goes whole to the least-filled blocker, largest first. A list
    /// too big for one blocker is split into equal shards that land on
    /// different blockers, so one list can no longer overflow a blocker
    /// while the others sit half empty.
    public static func plan(
        selectedFilters: [FilterList],
        across targets: [ContentBlockerTargetInfo]
    ) -> ContentBlockerDistribution {
        let ordered = orderedForDistribution(selectedFilters)
        var budget = shardBudget
        while true {
            let (distribution, largest) = pack(ordered, across: targets, budget: budget)
            // Large shards can strand free space in other blockers. Refine the
            // same plan until it fits, or every list has reached the shard cap.
            if largest <= 1 || budget == 1 { return distribution }
            budget = max(1, budget / 2)
        }
    }

    private static func pack(
        _ ordered: [FilterList], across targets: [ContentBlockerTargetInfo], budget: Int
    ) -> (ContentBlockerDistribution, Double) {
        var distribution = ContentBlockerDistribution(
            filtersByTarget: Dictionary(uniqueKeysWithValues: targets.map { ($0, []) })
        )
        guard !targets.isEmpty else { return (distribution, 0) }

        struct Item { let filter: FilterList; let order: Int; let shard: ContentBlockerShard?; let cost: Double }
        var items: [Item] = []
        for (order, filter) in ordered.enumerated() {
            // Cost in whole blockers: rule count always counts, and JSON size counts on platforms with a byte budget.
            let ruleCost = Double(max(0, filter.sourceRuleCount ?? 0)) / Double(shardBudget)
            let byteCost = sourceByteBudget > 0
                ? Double(max(0, filter.sourceSizeBytes ?? 0)) / Double(sourceByteBudget)
                : 0
            let cost = max(ruleCost, byteCost)
            let split = cost * Double(shardBudget) / Double(budget)
            let parts = Int(min(Double(targets.count), max(1, split.rounded(.up))))
            for index in 0..<parts {
                items.append(Item(
                    filter: filter, order: order,
                    shard: parts > 1 ? ContentBlockerShard(index: index, count: parts) : nil,
                    cost: cost / Double(parts)
                ))
            }
        }
        items.sort { ($0.cost, $1.order, $1.shard?.index ?? 0) > ($1.cost, $0.order, $0.shard?.index ?? 0) }

        var load: [ContentBlockerTargetInfo: Double] = [:]
        for item in items {
            let free = targets.filter { distribution.shardsByTarget[$0]?[item.filter.id] == nil }
            guard let destination = (free.isEmpty ? targets : free).min(by: { load[$0, default: 0] < load[$1, default: 0] })
            else { break }
            distribution.filtersByTarget[destination, default: []].append(item.filter)
            if let shard = item.shard { distribution.shardsByTarget[destination, default: [:]][item.filter.id] = shard }
            load[destination, default: 0] += item.cost
        }
        return (distribution, load.values.max() ?? 0)
    }
}

public struct ContentBlockerDistribution: Sendable {
    public var filtersByTarget: [ContentBlockerTargetInfo: [FilterList]]
    /// The part of a split list each blocker compiles. Lists absent here
    /// compile whole into their blocker.
    public var shardsByTarget: [ContentBlockerTargetInfo: [UUID: ContentBlockerShard]] = [:]
}

/// One of `count` parts of a list too big for one blocker. The engine splits
/// block rules between the parts by a stable hash and keeps exceptions,
/// `$badfilter`, and directives in every part (wbe apply.rs).
public struct ContentBlockerShard: Hashable, Sendable {
    public let index: Int
    public let count: Int
}
