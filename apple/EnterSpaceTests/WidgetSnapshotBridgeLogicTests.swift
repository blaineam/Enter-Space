//
//  WidgetSnapshotBridgeLogicTests.swift
//  EnterSpaceTests
//
//  The pure helpers behind the home-screen widget bridge: the next-run
//  projection the Sync widget shows, the deep links every widget tap opens, the
//  image classifier for folder listings, and the stable hash that names cached
//  thumbnails. A wrong value here is invisible until a user taps a widget.
//

import XCTest
@testable import EnterSpace

@MainActor
final class WidgetSnapshotBridgeLogicTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func sync(triggers: [SyncTrigger], lastRun: Date?) -> ScheduledSync {
        var s = ScheduledSync(name: "T", sourcePath: "/s", sourceRemote: nil,
                              destinationPath: "/d", destinationRemote: "r",
                              syncType: .copy, triggers: triggers)
        s.lastRunDate = lastRun
        return s
    }

    // MARK: nextRunDate

    func testNextRunIsLastRunPlusSoonestInterval() {
        let s = sync(triggers: [.timeInterval(hours: 1, minutes: 0, name: "h"),
                                .timeInterval(hours: 0, minutes: 30, name: "m")],
                     lastRun: now.addingTimeInterval(-100))
        XCTAssertEqual(WidgetSnapshotBridge.nextRunDate(for: s, now: now),
                       now.addingTimeInterval(1700))
    }

    func testNextRunRollsForwardPastMissedIntervals() {
        let s = sync(triggers: [.timeInterval(hours: 0, minutes: 30, name: "m")],
                     lastRun: now.addingTimeInterval(-4000))
        // last+1800 is 2200s in the past -> two missed intervals -> now+1400.
        XCTAssertEqual(WidgetSnapshotBridge.nextRunDate(for: s, now: now),
                       now.addingTimeInterval(1400))
    }

    func testNextRunExactlyOnAnIntervalBoundaryIsNow() {
        let s = sync(triggers: [.timeInterval(hours: 1, minutes: 0, name: "h")],
                     lastRun: now.addingTimeInterval(-3600))
        XCTAssertEqual(WidgetSnapshotBridge.nextRunDate(for: s, now: now), now)
    }

    func testNextRunWithoutLastRunStartsFromNow() {
        let s = sync(triggers: [.timeInterval(hours: 0, minutes: 30, name: "m")], lastRun: nil)
        XCTAssertEqual(WidgetSnapshotBridge.nextRunDate(for: s, now: now),
                       now.addingTimeInterval(1800))
    }

    func testNextRunIsNilWithoutAPositiveIntervalTrigger() {
        XCTAssertNil(WidgetSnapshotBridge.nextRunDate(for: sync(triggers: [.manual, .appIntent], lastRun: now), now: now))
        XCTAssertNil(WidgetSnapshotBridge.nextRunDate(
            for: sync(triggers: [.timeInterval(hours: 0, minutes: 0, name: "zero")], lastRun: now), now: now))
    }

    // MARK: Storage widget remote selection

    private func picked(enabled: [String] = [], initialized: Bool = true,
                        cached: [String] = [], configured: Set<String> = ["a", "b", "c"],
                        off: Set<String> = [], fskit: Set<String> = []) -> [String] {
        WidgetSnapshotBridge.storageSnapshotRemotes(
            enabled: enabled, enabledInitialized: initialized, cached: cached,
            configured: configured, switchedOff: off, usesFSKit: { fskit.contains($0) })
    }

    /// The regression: with everything disabled, the cached figures named the
    /// remotes to log in to again every five minutes.
    func testDisablingEverythingQueriesNothingDespiteCachedFigures() {
        XCTAssertEqual(picked(cached: ["a", "b"]), [])
        XCTAssertEqual(picked(cached: ["a", "b"], off: ["a", "b"]), [])
    }

    func testEnabledRemotesKeepTheirOrderAndAreCappedAtEight() {
        XCTAssertEqual(picked(enabled: ["c", "a"], cached: ["b"]), ["c", "a"])
        let many = (0..<12).map { "r\($0)" }
        XCTAssertEqual(picked(enabled: many, configured: Set(many)), Array(many.prefix(8)))
    }

    func testSwitchedOffAndDeletedRemotesAreNeverQueried() {
        XCTAssertEqual(picked(enabled: ["a", "gone", "b"], off: ["b"]), ["a"])
        XCTAssertEqual(picked(initialized: false, cached: ["c", "gone", "b", "a"], off: ["b"]), ["a", "c"])
    }

    func testFSKitOnlyRemotesStillShowUnlessSwitchedOff() {
        XCTAssertEqual(picked(cached: ["a", "b"], fskit: ["b"]), ["b"])
        XCTAssertEqual(picked(cached: ["a", "b"], off: ["b"], fskit: ["b"]), [])
    }

    // MARK: Deep links

    func testScheduledSyncDeepLinkCarriesTheIdAsAQueryItem() {
        XCTAssertEqual(WidgetSnapshotBridge.scheduledSyncDeepLink(id: "abc-123"),
                       "enterspace://scheduled-sync?id=abc-123")
        let tricky = "a b&c=d"
        let link = WidgetSnapshotBridge.scheduledSyncDeepLink(id: tricky)
        let comps = link.flatMap { URLComponents(string: $0) }
        XCTAssertEqual(comps?.host, "scheduled-sync")
        XCTAssertEqual(comps?.queryItems?.first(where: { $0.name == "id" })?.value, tricky,
                       "the id must survive percent-encoding round trip")
    }

    func testStorageDeepLinkPercentEncodesTheRemoteName() {
        XCTAssertEqual(WidgetSnapshotBridge.storageDeepLink(remote: "B2"), "enterspace://B2/")
        XCTAssertEqual(WidgetSnapshotBridge.storageDeepLink(remote: "My Drive"), "enterspace://My%20Drive/")
        XCTAssertEqual(WidgetSnapshotBridge.storageDeepLink(remote: "a/b"), "enterspace://a%2Fb/",
                       "a slash in the name must not split the host from the path")
    }

    func testMediaGalleryDeepLinkRoundTripsTheRemotePath() throws {
        let path = "My Drive:/Photos/a b.jpg"
        let link = try XCTUnwrap(WidgetSnapshotBridge.mediaGalleryDeepLink(remotePath: path))
        let comps = try XCTUnwrap(URLComponents(string: link))
        XCTAssertEqual(comps.scheme, "enterspace")
        XCTAssertEqual(comps.host, "media-gallery")
        XCTAssertEqual(comps.queryItems?.first(where: { $0.name == "path" })?.value, path)
    }

    // MARK: Image classification

    func testIsImagePathPrefersMimeThenExtension() {
        XCTAssertTrue(WidgetSnapshotBridge.isImagePath("x/IMG_1.HEIC", mimeType: nil))
        XCTAssertTrue(WidgetSnapshotBridge.isImagePath("x/blob.bin", mimeType: "image/png"))
        XCTAssertTrue(WidgetSnapshotBridge.isImagePath("x/a.jpg", mimeType: "application/octet-stream"),
                      "rclone often reports octet-stream; the extension decides")
        XCTAssertFalse(WidgetSnapshotBridge.isImagePath("x/a.txt", mimeType: "text/plain"))
        XCTAssertFalse(WidgetSnapshotBridge.isImagePath("x/noext", mimeType: nil))
    }

    // MARK: Hash

    func testFnv1aMatchesPublishedVectors() {
        XCTAssertEqual(WidgetSnapshotBridge.fnv1a(""), "cbf29ce484222325")
        XCTAssertEqual(WidgetSnapshotBridge.fnv1a("a"), "af63dc4c8601ec8c")
        XCTAssertEqual(WidgetSnapshotBridge.fnv1a("foobar"), "85944171f73967e8")
        XCTAssertNotEqual(WidgetSnapshotBridge.fnv1a("remote:a"), WidgetSnapshotBridge.fnv1a("remote:b"))
    }
}
