import Foundation
import WebKit

/// Safari rejects a whole content blocker over a single rule its WebKit cannot
/// compile. When a reload fails, this compiles the output with the same WebKit,
/// finds the rejected rules by bisection, and drops them, so one bad rule costs
/// that rule instead of the blocker.
enum ContentBlockerRuleRepair {
    /// The output without the rules WebKit rejects, with how many were dropped,
    /// or nil when WebKit compiles it as is (the failure had another cause) or
    /// it is not a rule array.
    static func repaired(_ data: Data) async -> (data: Data, dropped: [String])? {
        guard let ranges = ContentBlockerRuleArray.objectRanges(in: data), !ranges.isEmpty,
              await !compiles(data)
        else { return nil }
        let rejected = await rejectedIndices(data, ranges[...])
        guard !rejected.isEmpty else { return nil }
        // Losing an exception or the top-document barrier can expose a page to
        // every earlier action. Keep the previous blocker in that case.
        for index in rejected {
            guard let rule = try? JSONSerialization.jsonObject(with: data[ranges[index]]) as? [String: Any],
                  let action = rule["action"] as? [String: Any],
                  let type = action["type"] as? String, type != "ignore-previous-rules" else { return nil }
        }
        let drop = Set(rejected)
        let kept = ranges.indices.filter { !drop.contains($0) }.map { ranges[$0] }
        let dropped = rejected.prefix(5).map { String(decoding: data[ranges[$0]], as: UTF8.self) }
        let output = kept.isEmpty ? Data(ContentBlockerService.inertContentBlockerRulesJSON.utf8) : assemble(data, kept)
        return (output, dropped)
    }

    /// Indices of the rules WebKit rejects, found by compiling halves.
    private static func rejectedIndices(_ data: Data, _ ranges: ArraySlice<Range<Int>>) async -> [Int] {
        if ranges.count == 1 { return [ranges.startIndex] }
        let middle = ranges.startIndex + ranges.count / 2
        var rejected: [Int] = []
        for part in [ranges[..<middle], ranges[middle...]] where await !compiles(assemble(data, part)) {
            rejected += await rejectedIndices(data, part)
        }
        return rejected
    }

    /// The array of the rules at `ranges`, copied byte for byte from `data`.
    private static func assemble<Ranges: Sequence>(_ data: Data, _ ranges: Ranges) -> Data where Ranges.Element == Range<Int> {
        var json = Data([UInt8(ascii: "[")])
        for (index, range) in ranges.enumerated() {
            if index > 0 { json.append(UInt8(ascii: ",")) }
            json.append(data[range])
        }
        json.append(UInt8(ascii: "]"))
        return json
    }

    @MainActor
    private static func compiles(_ json: Data) async -> Bool {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-rule-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
              let store = WKContentRuleListStore(url: directory)
        else { return true }
        return await withCheckedContinuation { continuation in
            store.compileContentRuleList(
                forIdentifier: "check", encodedContentRuleList: String(decoding: json, as: UTF8.self)
            ) { list, error in
                continuation.resume(returning: list != nil && error == nil)
            }
        }
    }
}
