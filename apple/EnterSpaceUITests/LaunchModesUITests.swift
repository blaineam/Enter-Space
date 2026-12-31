//
//  LaunchModesUITests.swift
//  EnterSpaceUITests
//
//  Launch-time surfaces: the Welcome guide, the paywall and the biometric lock.
//

#if os(iOS)
import XCTest

final class LaunchModesUITests: ESUITestCase {

    func testWelcomeGuideSkipsToTheRoot() {
        launch("welcome")
        let skip = button("Skip")
        XCTAssertTrue(skip.waitForExistence(timeout: 20))
        app.swipeLeft()
        XCTAssertTrue(skip.waitForExistence(timeout: 10), "Skip stays until the last card")
        skip.tap()
        XCTAssertTrue(skip.waitToDisappear())
        XCTAssertTrue(app.buttons["storage.row.Home NAS"].waitForExistence(timeout: 20))
    }

    func testWelcomeGuideLastCardSaysDone() {
        launch("welcome")
        XCTAssertTrue(button("Skip").waitForExistence(timeout: 20))
        var n = 0
        while !button("Done").exists && n < 15 { app.swipeLeft(); n += 1 }
        XCTAssertTrue(button("Done").waitForExistence(timeout: 10), "never reached the last welcome card")
        button("Done").tap()
        XCTAssertTrue(app.buttons["storage.row.Home NAS"].waitForExistence(timeout: 20))
    }

    func testPaywallShowsFeaturesAndRestore() {
        launch(nil, ["-UITestShowPaywall"])
        let headline = app.descendants(matching: .any)["SuiteShowcaseHeadline"].firstMatch
        XCTAssertTrue(headline.waitForExistence(timeout: 20))
        for f in ["Right inside Files and Finder", "Syncs that run themselves"] {
            XCTAssertTrue(app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", f)).firstMatch.exists,
                          "feature '\(f)' missing from the paywall")
        }
        for id in ["SuiteShowcaseRestore", "SuiteShowcaseTerms", "SuiteShowcasePrivacy"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].firstMatch.exists, id)
        }
        XCTAssertFalse(app.buttons["storage.row.Home NAS"].exists, "the app must stay gated behind the paywall")
    }

    func testBiometricLockCoversTheAppAfterBackgroundingAndUnlocks() {
        launch(nil, ["-UITestBiometricEnabled"])
        XCTAssertTrue(app.buttons["storage.row.Home NAS"].waitForExistence(timeout: 20),
                      "the first launch stays unlocked, as in production")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackgroundSuspended, timeout: 10) || app.state == .runningBackground)
        app.activate()
        let unlock = button("Unlock")
        XCTAssertTrue(unlock.waitForExistence(timeout: 20), "returning from background must show the lock screen")
        XCTAssertTrue(text("Authentication failed. Please try again.").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["storage.row.Home NAS"].isEnabled, "content must be disabled while locked")
        unlock.tap()
        XCTAssertTrue(unlock.waitToDisappear())
        XCTAssertTrue(app.buttons["storage.row.Home NAS"].isEnabled)
    }
}
#endif
