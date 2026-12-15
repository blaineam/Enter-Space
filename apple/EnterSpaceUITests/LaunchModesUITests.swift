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
        XCTAssertTrue(text("Your files. Everywhere.").waitForExistence(timeout: 20))
        for f in ["90+ Cloud Providers", "Scheduled Syncs", "Doppel Duplicates", "Space Inspector", "Time Portal"] {
            XCTAssertTrue(text(f).exists, "feature '\(f)' missing from the paywall")
        }
        XCTAssertTrue(button("Restore Purchases").exists)
        // SwiftUI `Link`s: newer runtimes expose them as links, older ones as buttons.
        XCTAssertTrue(app.descendants(matching: .any)["Privacy Policy"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["Terms of Use (EULA)"].exists)
        XCTAssertFalse(app.buttons["storage.row.Home NAS"].exists, "the app must stay gated behind the paywall")
        // Plans come from StoreKit; with none loaded the purchase button stays disabled.
        if text("Loading plans...").exists {
            XCTAssertFalse(button("Select a Plan").isEnabled)
        }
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
