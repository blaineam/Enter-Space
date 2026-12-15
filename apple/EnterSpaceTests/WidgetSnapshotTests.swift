//
//  WidgetSnapshotTests.swift
//  EnterSpaceTests
//
//  The widgets (Storage, Bandwidth, Sync Status, Photos) render JSON snapshots
//  the app writes into the App Group. They can't call back into the app, so
//  the derived values they show — used fractions, cap fractions, which sync
//  the small widget features — must be right in the model itself, and the
//  JSON must survive the app↔widget round trip (ISO-8601 dates).
//

import XCTest
@testable import EnterSpace

final class WidgetSnapshotTests: XCTestCase {

    func testStorageUsedFractionDerivationAndClamping() {
        func loc(_ used: Int64?, _ free: Int64?, _ total: Int64?) -> WidgetStorageLocation {
            WidgetStorageLocation(remote: "r", used: used, free: free, total: total, deepLink: nil)
        }
        XCTAssertEqual(loc(25, nil, 100).usedFraction, 0.25)
        XCTAssertEqual(loc(nil, 75, 100).usedFraction, 0.25, "derived from free when used is unknown")
        XCTAssertEqual(loc(150, nil, 100).usedFraction, 1, "over-quota clamps to full")
        XCTAssertEqual(loc(nil, 200, 100).usedFraction, 0, "bogus free clamps to empty")
        XCTAssertNil(loc(10, nil, 0).usedFraction, "unlimited / unknown total has no fraction")
        XCTAssertNil(loc(10, 10, nil).usedFraction)
    }

    func testBandwidthCapFractions() {
        let b = WidgetBandwidthSnapshot(todayBytes: 50, monthBytes: 900, dailyCapBytes: 200, monthlyCapBytes: 600)
        XCTAssertEqual(b.dailyFraction, 0.25)
        XCTAssertEqual(b.monthlyFraction, 1, "over the monthly cap clamps")
        XCTAssertNil(WidgetBandwidthSnapshot.empty.dailyFraction)
        XCTAssertNil(WidgetBandwidthSnapshot(todayBytes: 1, monthBytes: 1, dailyCapBytes: 0, monthlyCapBytes: nil).dailyFraction)
    }

    func testPrimarySyncPrefersRunningThenSoonestNextRun() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func s(_ id: String, _ r: WidgetSyncResult, next: TimeInterval?) -> WidgetScheduledSync {
            WidgetScheduledSync(id: id, name: id, result: r, lastRunDate: nil,
                                nextRunDate: next.map { now.addingTimeInterval($0) },
                                itemsMoved: nil, bytesMoved: nil, deepLink: nil)
        }
        XCTAssertEqual(WidgetSyncSnapshot(syncs: [s("a", .success, next: 60), s("b", .running, next: nil)]).primary?.id, "b")
        XCTAssertEqual(WidgetSyncSnapshot(syncs: [s("a", .success, next: 600), s("b", .failure, next: 60), s("c", .idle, next: nil)]).primary?.id, "b")
        XCTAssertEqual(WidgetSyncSnapshot(syncs: [s("x", .idle, next: nil), s("y", .idle, next: nil)]).primary?.id, "x")
        XCTAssertNil(WidgetSyncSnapshot.empty.primary)
    }

    func testSnapshotsRoundTripWithISODates() throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let sync = WidgetSyncSnapshot(updated: when, syncs: [
            WidgetScheduledSync(id: "1", name: "Photos", result: .failure, lastRunDate: when,
                                nextRunDate: nil, itemsMoved: 3, bytesMoved: 4096,
                                deepLink: "enterspace://scheduled-sync?id=1")])
        XCTAssertEqual(try dec.decode(WidgetSyncSnapshot.self, from: enc.encode(sync)), sync)

        let storage = WidgetStorageSnapshot(updated: when, locations: [
            WidgetStorageLocation(remote: "nas", used: 1, free: 2, total: 3, deepLink: "enterspace://nas",
                                  providerType: "sftp", iconFile: "nas.png")])
        XCTAssertEqual(try dec.decode(WidgetStorageSnapshot.self, from: enc.encode(storage)), storage)

        let photos = WidgetPhotoSnapshot(updated: when, items: [WidgetPhotoItem(id: "p", name: "IMG.jpg", thumbFile: "p.jpg", deepLink: nil)])
        XCTAssertEqual(try dec.decode(WidgetPhotoSnapshot.self, from: enc.encode(photos)), photos)

        // A widget built before iconFile/providerType existed still decodes the new JSON,
        // and new code decodes old JSON without those keys.
        let old = #"{"updated":"2023-11-14T22:13:20Z","locations":[{"remote":"x","used":1,"free":null,"total":2,"deepLink":null}]}"#
        let decoded = try dec.decode(WidgetStorageSnapshot.self, from: Data(old.utf8))
        XCTAssertNil(decoded.locations[0].iconFile)
        XCTAssertEqual(decoded.locations[0].usedFraction, 0.5)
    }
}
