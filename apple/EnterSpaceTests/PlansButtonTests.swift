//
//  PlansButtonTests.swift
//  EnterSpaceTests
//
//  When the main screen's way to the plans is bright, quiet or not there.
//

import XCTest
@testable import EnterSpace

@MainActor
final class PlansButtonTests: XCTestCase {

    private func style(_ status: SubscriptionStatus, checked: Bool = true, capture: Bool = false) -> PlansButtonStyle {
        PlansButtonStyle.of(status: status, planChecked: checked, storeCapture: capture)
    }

    func testSomeoneWithoutAPlanSeesTheBrightButton() {
        XCTAssertEqual(style(.notSubscribed), .loud)
    }

    /// A Suite plan and a Lifetime or monthly purchase are `.subscribed`; an earlier buyer is `.grandfathered`.
    func testAnyoneWhoHasPaidSeesTheQuietIcon() {
        for status in [SubscriptionStatus.subscribed, .grandfathered] {
            for checked in [true, false] {
                XCTAssertEqual(style(status, checked: checked), .quiet, "\(status)")
            }
        }
    }

    func testNothingShowsBeforeThePlanIsKnown() {
        XCTAssertEqual(style(.loading), .hidden)
        XCTAssertEqual(style(.loading, checked: false), .hidden)
    }

    func testItDoesNotAskLoudlyWhileASuitePlanMayStillArrive() {
        XCTAssertEqual(style(.notSubscribed, checked: false), .quiet)
    }

    func testStoreScreenshotsShowTheAppWithoutIt() {
        for status in [SubscriptionStatus.notSubscribed, .subscribed, .grandfathered] {
            XCTAssertEqual(style(status, capture: true), .hidden)
        }
    }
}
