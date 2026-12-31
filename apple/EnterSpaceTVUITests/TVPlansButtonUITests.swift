//
//  TVPlansButtonUITests.swift
//  EnterSpaceTVUITests
//
//  The way to the plans on the Apple TV home screens, reached with the remote.
//

import XCTest

final class TVPlansButtonUITests: TVUITestCase {

    private var plans: XCUIElement { app.buttons["SuitePlansButton"].firstMatch }

    private func shot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
    }

    func testOwnedHomeKeepsAQuietIconThatOpensThePlans() {
        launch("home")
        XCTAssertTrue(text("Continue Watching").waitForExistence(timeout: 30))
        shot("plans-tv-paid-home")
        // After the shelves, so the first press down still lands on them.
        XCTAssertTrue(focus(plans, moving: .down, max: 12) || focus(plans, moving: .right, max: 6),
                      "the remote cannot reach the plans button")
        shot("plans-tv-paid-focused")
        press(.select)
        XCTAssertTrue(button("Back").waitForExistence(timeout: 15), "the plans screen did not open")
    }

    func testFreeHomeHasTheBrightButtonThatOpensThePlans() {
        app = XCUIApplication()
        app.launchArguments = ["-UITestMode", "-UITestFreePlan", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(plans.waitForExistence(timeout: 60), "no plans button on the free home")
        shot("plans-tv-free")
        XCTAssertTrue(focus(plans, moving: .up, max: 3) || focus(plans, moving: .right, max: 6),
                      "the remote cannot reach the plans button")
        shot("plans-tv-free-focused")
        press(.select)
        XCTAssertTrue(button("Back").waitForExistence(timeout: 15), "the plans screen did not open")
    }
}
