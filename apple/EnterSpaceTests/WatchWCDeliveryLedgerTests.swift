//
//  WatchWCDeliveryLedgerTests.swift
//  EnterSpaceTests
//
//  Pure tests for the WatchConnectivity delivery ledger + push reconciler
//  (Group B1/B2):
//    - an already-delivered item at its current version is NOT re-pushed,
//    - a version bump (re-transcode) re-pushes,
//    - FORCE RE-SEND (a fresh/empty ledger) re-pushes the whole cached set,
//    - PRUNE drops items no longer in the library (an unsynced folder).
//

import XCTest
@testable import EnterSpace

final class WatchWCDeliveryLedgerTests: XCTestCase {

    private func entry(_ id: String, version: String) -> WatchManifestEntry {
        WatchManifestEntry(
            id: id, remote: "r", path: "F/\(id)", name: id, folder: "F",
            kind: .video, version: version)
    }

    func testUndeliveredItemIsPending() {
        let entries = [entry("a", version: "1"), entry("b", version: "1")]
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: entries,
            cachedItemIDs: ["a", "b"],
            ledger: WatchWCDeliveryLedger())
        XCTAssertEqual(Set(pending), ["a", "b"])
    }

    func testDeliveredSameVersionIsSkipped() {
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: "a", version: "1")
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: [entry("a", version: "1")],
            cachedItemIDs: ["a"],
            ledger: ledger)
        XCTAssertTrue(pending.isEmpty, "Same-version delivered item must not re-push")
    }

    func testVersionBumpRePushes() {
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: "a", version: "1")
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: [entry("a", version: "2")],   // re-transcoded
            cachedItemIDs: ["a"],
            ledger: ledger)
        XCTAssertEqual(pending, ["a"], "A new version must re-push")
    }

    func testUncachedItemIsNotPending() {
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: [entry("a", version: "1")],
            cachedItemIDs: [],            // blob not on disk
            ledger: WatchWCDeliveryLedger())
        XCTAssertTrue(pending.isEmpty, "An uncached blob can't be transferred")
    }

    func testForceResendEmptyLedgerRePushesEverything() {
        // Simulate FORCE RE-SEND: the ledger is reset, so every cached item
        // becomes pending again (the watch-updated/reinstalled recovery).
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: "a", version: "1")
        ledger.markEnqueued(id: "b", version: "1")
        let reset = WatchWCDeliveryLedger()  // forceResendAllToWatch resets to this
        let entries = [entry("a", version: "1"), entry("b", version: "1")]
        let pendingBefore = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: entries, cachedItemIDs: ["a", "b"], ledger: ledger)
        let pendingAfter = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: entries, cachedItemIDs: ["a", "b"], ledger: reset)
        XCTAssertTrue(pendingBefore.isEmpty)
        XCTAssertEqual(Set(pendingAfter), ["a", "b"], "Force re-send must re-push the whole cached set")
    }

    func testPruneDropsRemovedItems() {
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: "a", version: "1")
        ledger.markEnqueued(id: "b", version: "1")
        // Folder containing "b" was unsynced — only "a" remains valid.
        ledger.prune(keepingOnly: ["a"])
        XCTAssertEqual(ledger.delivered.keys.sorted(), ["a"])
        XCTAssertNil(ledger.delivered["b"], "Pruned item must leave the ledger")
    }

    func testReAddedItemAfterPruneIsTreatedAsNew() {
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: "a", version: "1")
        ledger.prune(keepingOnly: [])        // a removed
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: [entry("a", version: "1")],
            cachedItemIDs: ["a"],
            ledger: ledger)
        XCTAssertEqual(pending, ["a"], "A re-added id (pruned then back) must re-deliver")
    }
}
