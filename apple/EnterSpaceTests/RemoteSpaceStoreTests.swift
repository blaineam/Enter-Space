//
//  RemoteSpaceStoreTests.swift
//  EnterSpaceTests
//
//  Storage usage figures are remembered between launches, survive a failed
//  refresh, and are only republished when they actually change.
//

import Combine
import XCTest
@testable import EnterSpace

@MainActor
final class RemoteSpaceStoreTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let name = "remote-space-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testFiguresAreShownAgainAfterARelaunch() {
        let defaults = makeDefaults()
        let first = RemoteSpaceStore(defaults: defaults)
        first.store(RemoteSpaceInfo(total: 100, used: 40, free: 60), for: "Drive")

        let relaunched = RemoteSpaceStore(defaults: defaults)
        XCTAssertEqual(relaunched.info(for: "Drive")?.usedFraction, 0.4,
                       "the last known usage should be there before anything is fetched")
    }

    func testAFailedRefreshKeepsTheKnownFigures() {
        let store = RemoteSpaceStore(defaults: nil)
        store.store(RemoteSpaceInfo(total: 100, used: 40, free: 60), for: "Drive")
        store.store(RemoteSpaceInfo(supported: false, errored: true), for: "Drive")
        XCTAssertEqual(store.info(for: "Drive")?.usedFraction, 0.4, "a failed query must not blank the bar")

        // With nothing known, the failure is what there is to show.
        store.store(RemoteSpaceInfo(supported: false, errored: true), for: "Other")
        XCTAssertEqual(store.info(for: "Other")?.errored, true)
    }

    func testAnUnchangedRefreshPublishesNothing() {
        let store = RemoteSpaceStore(defaults: nil)
        store.store(RemoteSpaceInfo(total: 100, used: 40, free: 60), for: "Drive")
        var publishes = 0
        let watching = store.objectWillChange.sink { publishes += 1 }
        defer { watching.cancel() }

        store.store(RemoteSpaceInfo(total: 100, used: 40, free: 60, fetchedAt: Date().addingTimeInterval(600)), for: "Drive")
        XCTAssertEqual(publishes, 0, "the same figures at a later time are not a change")

        store.store(RemoteSpaceInfo(total: 100, used: 55, free: 45), for: "Drive")
        XCTAssertEqual(publishes, 1, "new figures are")
        XCTAssertEqual(store.info(for: "Drive")?.usedFraction, 0.55)
    }

    func testASwitchedOffRemoteIsNotContactedEvenWhenForced() async {
        let store = RemoteSpaceStore(defaults: nil)
        store.isSwitchedOff = { _ in true }
        store.store(RemoteSpaceInfo(total: 100, used: 40, free: 60, fetchedAt: .distantPast), for: "Drive")

        let known = await store.fetchInfo(for: "Drive", force: true)
        XCTAssertEqual(known.usedFraction, 0.4, "it gets the last known figures")
        XCTAssertFalse(known.errored, "a query would have failed: there is no such remote")

        let unknown = await store.fetchInfo(for: "Never seen", force: true)
        XCTAssertFalse(unknown.errored)
        XCTAssertNil(store.info(for: "Never seen"), "nothing was fetched or stored")
    }
}
