//
//  WatchSyncManagerValueTests.swift
//  EnterSpaceTests
//
//  The value types and static rules WatchSyncManager hands to the Apple Watch
//  settings UI. The manager itself is NOT instantiated here: its singleton
//  opens the real watch-sync store under Application Support with the
//  keychain-held KEK, activates WCSession and talks to OfflinePinManager —
//  in the macos-unit host, that is the owner's data. Its pipeline decisions
//  live in WatchSyncKit and are covered by WatchSyncTests.
//

import XCTest
@testable import EnterSpace

@MainActor
final class WatchSyncManagerValueTests: XCTestCase {

    func testProgressFractionNeverDividesByZero() {
        XCTAssertEqual(WatchSyncManager.WatchSyncProgress(completed: 0, total: 0).fraction, 1,
                       "an empty plan is finished, not NaN")
        XCTAssertEqual(WatchSyncManager.WatchSyncProgress(completed: 1, total: 4).fraction, 0.25)
        XCTAssertEqual(WatchSyncManager.WatchSyncProgress(completed: 4, total: 4).fraction, 1)
    }

    /// The last pass's diagnostic is persisted across launches, so it has to
    /// round-trip exactly — a stale or half-decoded headline would describe a
    /// pass that never happened.
    func testDiagnosticRoundTripsThroughItsPersistedForm() throws {
        let diagnostic = WatchSyncManager.WatchSyncDiagnostic(
            date: Date(timeIntervalSince1970: 1_780_000_000), trigger: "selection-added",
            selectionCount: 2, sourceFileCount: 40, mirroredEntryCount: 55,
            uplinkMode: "iCloud", wcState: "watch paired (not reachable)",
            uploaded: 12, unchanged: 28, failed: 0, firstError: nil,
            headline: "Synced 12 new items to Apple Watch", isHealthy: true)
        let data = try JSONEncoder().encode(diagnostic)
        XCTAssertEqual(try JSONDecoder().decode(WatchSyncManager.WatchSyncDiagnostic.self, from: data), diagnostic)
        XCTAssertEqual(WatchSyncManager.WatchSyncDiagnostic.storageKey, "watchSync.lastDiagnostic.v1",
                       "renaming the key would orphan every persisted diagnostic")
    }

    func testPairedScreenClassDefaultsToTheCommonPanel() {
        XCTAssertEqual(WatchSyncManager.pairedScreenClass(), .regular)
    }

    func testBlobCacheLivesUnderApplicationSupport() {
        let base = WatchSyncManager.defaultBaseDirectory()
        XCTAssertTrue(base.path.hasSuffix("Enter Space/WatchSync"), base.path)
        XCTAssertTrue(base.path.contains("Application Support"), base.path)
    }

    func testLiveRollupEquality() {
        let at = Date(timeIntervalSince1970: 1)
        XCTAssertEqual(WatchSyncManager.LiveSelectionRollup(items: 3, bytes: 10, lastUpdated: at),
                       WatchSyncManager.LiveSelectionRollup(items: 3, bytes: 10, lastUpdated: at))
        XCTAssertNotEqual(WatchSyncManager.LiveSelectionRollup(items: 3, bytes: 10, lastUpdated: at),
                          WatchSyncManager.LiveSelectionRollup(items: 4, bytes: 10, lastUpdated: at))
    }
}
