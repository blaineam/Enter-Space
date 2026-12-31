//
//  PlansButtonUITests.swift
//  EnterSpaceUITests
//
//  The way to the plans is on both root tabs, covers nothing in the header and
//  opens the plans screen.
//

#if os(iOS)
import XCTest

final class PlansButtonUITests: ESUITestCase {

    private var plans: XCUIElement { app.buttons["SuitePlansButton"].firstMatch }

    private func checkHeader(_ name: String) {
        XCTAssertTrue(plans.waitForExistence(timeout: 30), "no plans button on \(name)")
        XCTAssertTrue(plans.waitUntilHittable(), "the plans button on \(name) is covered")
        for id in ["header.addStorage", "header.help", "header.settings"] {
            let other = app.buttons[id].firstMatch
            XCTAssertTrue(other.isHittable, "\(id) is covered on \(name)")
            XCTAssertFalse(plans.frame.intersects(other.frame), "the plans button overlaps \(id) on \(name)")
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "plans-\(name)"; shot.lifetime = .keepAlways
        add(shot)
    }

    func testTheFreePlanHasTheButtonOnBothTabsAndItOpensThePlans() {
        launch(nil, ["-UITestFreePlan"])
        tab("Home")
        checkHeader("free-home")
        tab("Storage")
        checkHeader("free-storage")
        plans.tap()
        let close = app.buttons["SuiteShowcaseClose"].firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 20), "the plans screen did not open")
        close.tap()
        XCTAssertTrue(close.waitToDisappear())
        XCTAssertTrue(plans.waitUntilHittable())
    }

    func testAPaidPlanKeepsAQuietIconInTheSamePlace() {
        launch()
        tab("Storage")
        checkHeader("paid-storage")
        XCTAssertLessThanOrEqual(plans.frame.width, 50, "the paid icon should be small")
        plans.tap()
        XCTAssertTrue(app.buttons["SuiteShowcaseClose"].firstMatch.waitForExistence(timeout: 20))
    }
}
#endif

#if os(macOS)
import XCTest

final class MacPlansButtonUITests: MacUITestCase {

    private func check(_ arguments: [String], shot name: String) {
        launch("storage", arguments)
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45), "menu-bar popover never opened")
        let plans = popover.buttons["SuitePlansButton"].firstMatch
        XCTAssertTrue(plans.waitForExistence(timeout: 20), "no plans button in the popover")
        XCTAssertTrue(plans.waitUntilHittable())
        XCTAssertFalse(plans.frame.intersects(popover.buttons["Quit App"].frame))
        let shot = XCTAttachment(screenshot: popover.screenshot())
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
    }

    func testTheFreePlanPopoverHasTheButton() { check(["-UITestFreePlan"], shot: "plans-mac-free") }
    func testAPaidPlanPopoverKeepsTheQuietIcon() { check([], shot: "plans-mac-paid") }
}
#endif
