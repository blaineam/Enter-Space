//
//  WatchVideoAspectTests.swift
//  EnterSpaceTests
//
//  PRIORITY 1b: the player's FILL ↔ FIT aspect toggle.
//

import XCTest
@testable import EnterSpace

final class WatchVideoAspectTests: XCTestCase {

    func testToggleFlipsBetweenFitAndFill() {
        XCTAssertEqual(WatchVideoAspectMode.fit.toggled, .fill)
        XCTAssertEqual(WatchVideoAspectMode.fill.toggled, .fit)
        // Double toggle returns to the start.
        XCTAssertEqual(WatchVideoAspectMode.fit.toggled.toggled, .fit)
    }

    func testIsFillMapping() {
        XCTAssertTrue(WatchVideoAspectMode.fill.isFill)
        XCTAssertFalse(WatchVideoAspectMode.fit.isFill)
    }

    func testInitFromPersistedBool() {
        XCTAssertEqual(WatchVideoAspectMode(fill: true), .fill)
        XCTAssertEqual(WatchVideoAspectMode(fill: false), .fit)
    }
}
