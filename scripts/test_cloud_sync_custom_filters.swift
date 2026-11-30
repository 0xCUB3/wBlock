import Foundation

@main struct CloudSyncCustomFilterTests {
  static func main() async throws {
    // Tombstone decisions are proven and compared with Swift in scripts/proofs.
    // Keep canonicalization and real file reads outside that abstract model.
    let gitflic = "https://gitflic.ru/bpc.txt"
    let mirror = "https://r2.example/bpc.txt"
    // A pre-3.1.3 payload lists a custom list in selectedURLs (#871): the built-in
    // list it canonicalizes to is neither selected nor deselected.
    let selection = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
      local: [], baseline: [], remote: [gitflic, "https://example.com/base.txt"],
      remoteKnown: [mirror, "https://example.com/base.txt"],
      remoteCustomURLs: [gitflic], canonicalize: { $0 == gitflic ? mirror : $0 }, olderVersionsReconcile: { _ in true })
    precondition(selection.selected == ["https://example.com/base.txt"] && !selection.known.contains(mirror))
    precondition(
      CloudSyncCustomFilterReconciler.deletedURLsToMergeDuringUploadReconciliation(
        remoteDeletedURLs: [" https://example.com/list ", ""], localCustomURLs: ["https://example.com/list"]
      ).isEmpty)
    // A purged list's kept copy is never imported, at the address the 3.2.3 registry gave it or another spelling of it.
    let purgedCopy = "https://curbengh.github.io/malware-filter/urlhaus-filter-vivaldi-online.txt"
    precondition(!CloudSyncCustomFilterReconciler.isImportable(
      purgedCopy, builtInURLs: [], canonicalize: { $0 }))
    precondition(!CloudSyncCustomFilterReconciler.isImportable(
      "https://CURBENGH.github.io/malware-filter/urlhaus-filter-vivaldi-online.txt/#copy", builtInURLs: [], canonicalize: { $0 }))
    precondition(CloudSyncCustomFilterReconciler.isImportable(
      "https://curbengh.github.io/malware-filter/other.txt", builtInURLs: [], canonicalize: { $0 }))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let readable = directory.appendingPathComponent("list")
    let empty = directory.appendingPathComponent("empty")
    let invalid = directory.appendingPathComponent("invalid")
    try "||example.com^".write(to: readable, atomically: true, encoding: .utf8)
    try "".write(to: empty, atomically: true, encoding: .utf8)
    try Data([0xff]).write(to: invalid)
    let contents = try await CloudSyncInlineFilterContents.read([("list", readable), ("empty", empty)])
    precondition(contents == ["list": "||example.com^", "empty": ""])
    for file in [directory.appendingPathComponent("missing"), invalid] {
      do {
        _ = try await CloudSyncInlineFilterContents.read([("list", readable), ("failed", file)])
        fatalError("unreadable inline content must fail the payload")
      } catch {}
    }
    // Upgraded device whose own 3.x sync base held old addresses follows a 4.0 peer's deselection instead of overriding it.
    let reg118 = "https://raw.githubusercontent.com/AdguardTeam/FiltersRegistry/master/platforms/extension/safari/filters/118_optimized.txt"
    let ep4 = "https://cdn.jsdelivr.net/gh/uBlockOrigin/uAssetsCDN@main/thirdparties/easyprivacy.txt"
    let upgradedSync = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
      local: [ep4], baseline: [reg118], remote: [], remoteKnown: [ep4], remoteCustomURLs: [],
      canonicalize: { $0 == reg118 ? ep4 : $0 }, olderVersionsReconcile: { _ in false })
    precondition(upgradedSync.selected.isEmpty && upgradedSync.known == [ep4], "3.x baseline must canonicalize so remote deselection applies")
    let adopted3x = CloudSyncCustomFilterReconciler.remoteBuiltInSelection(
      local: [], baseline: [], remote: [reg118], remoteKnown: [reg118], remoteCustomURLs: [],
      canonicalize: { $0 == reg118 ? ep4 : $0 }, olderVersionsReconcile: { _ in false }, adoptLegacyAddresses: true)
    precondition(adopted3x.selected == [ep4] && adopted3x.known == [ep4], "fresh 4.0 device adopting 3.x iCloud setup must keep moved lists")
    print("PASS: custom filter canonicalization and inline file reads")
  }
}
