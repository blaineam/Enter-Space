//
//  EnterSpaceTVUITestsLaunchTests.swift
//  EnterSpaceTVUITests
//
//  Launch smoke test. The Xcode template's `testLaunchPerformance` (five cold
//  launches under XCTApplicationLaunchMetric) measured performance rather than
//  behaviour and took most of a minute on a shared simulator; it is replaced by
//  a single launch that must reach the tab bar past the loading splash.
//

import XCTest

@MainActor
final class EnterSpaceTVUITestsLaunchTests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLaunchReachesTheTabBar() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestMode", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 30), "the loading splash never gave way to the tab bar")
        XCTAssertTrue(tabs.buttons["Home"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Launch Screen"
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
    }
}
