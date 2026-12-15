//
//  SettingsHelpUITests.swift
//  EnterSpaceUITests
//
//  The Settings sheet (every collapsible section renders its content) and the
//  Help sheet. Toggles never persist: UI-test mode starts from empty defaults.
//

#if os(iOS)
import XCTest

final class SettingsHelpUITests: ESUITestCase {

    private var settingsBar: XCUIElement { app.navigationBars["Settings"] }

    private func openSettings() {
        launch()
        app.buttons["header.settings"].waitToAppear(20).tap()
        XCTAssertTrue(settingsBar.waitForExistence(timeout: 20))
    }

    /// Expand `section` and assert `child` renders inside it. Sections are
    /// visited top to bottom and left expanded, so scrolling only goes down.
    private func expect(section: String, shows child: String, file: StaticString = #filePath, line: UInt = #line) {
        let header = section == "Apple Watch" ? app.buttons["settings.appleWatch.disclosure"].firstMatch : button(section)
        reveal(header)
        header.tap()
        let target = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", child)).firstMatch
        var n = 0
        while !(target.exists && target.isHittable) && n < 8 { app.swipeUp(velocity: .slow); n += 1 }
        XCTAssertTrue(target.waitForExistence(timeout: 10), "'\(section)' did not reveal '\(child)'", file: file, line: line)
    }

    func testTopOfSettingsListsSubscriptionAndSyncs() {
        openSettings()
        XCTAssertTrue(button("Subscription Details").exists)
        XCTAssertTrue(button("Scheduled Syncs").exists)
        XCTAssertTrue(button("Serve").exists)
        settingsBar.buttons["Done"].tap()
        XCTAssertTrue(settingsBar.waitToDisappear())
    }

    func testNetworkAndFilesSectionsExpand() {
        openSettings()
        expect(section: "Serve", shows: "Web Access")
        expect(section: "File Locking", shows: "Enable File Locking")
        expect(section: "Files App: Save to Enter Space", shows: "Enable write routing")
        expect(section: "System", shows: "Reset Files Integration")
    }

    func testMediaSectionsExpand() {
        openSettings()
        expect(section: "Media", shows: "Remember Recently Played")
        expect(section: "Media Libraries", shows: "Show shortcuts to your media libraries")
        expect(section: "Spotlight", shows: "Index File Contents")
        expect(section: "Sensitive Content", shows: "Turn on Sensitive Content Warning")
        expect(section: "Offline Files", shows: "Sync Offline Folders")
    }

    func testDeviceAndMaintenanceSectionsExpand() {
        openSettings()
        expect(section: "Apple Watch", shows: "Folders you mark")
        expect(section: "Cache & Maintenance", shows: "Clear All Caches")
        expect(section: "Environment", shows: "Environment Variables")
        expect(section: "Config Encryption", shows: "This option allows you to encrypt your rclone.conf")
        expect(section: "Apple TV Hidden Remotes", shows: "Apple TV is typically in a shared space")
        expect(section: "Version Info", shows: "Rclone")
    }

    func testTogglingKeepDisplayAwakeFlipsTheSwitch() {
        openSettings()
        reveal(button("System"))
        button("System").tap()
        let sw = app.switches["Keep Display Awake"].firstMatch
        reveal(sw)
        XCTAssertEqual(sw.value as? String, "0")
        flip(sw)
        XCTAssertTrue(sw.waitFor(value: "1"), "Keep Display Awake did not turn on")
        flip(sw)
        XCTAssertTrue(sw.waitFor(value: "0"), "Keep Display Awake did not turn off")
    }

    func testRememberRecentlyPlayedFollowsTaps() {
        openSettings()
        reveal(button("Media"))
        button("Media").tap()
        let recent = app.switches["Remember Recently Played"].firstMatch
        reveal(recent)
        XCTAssertEqual(recent.value as? String, "1")
        flip(recent)
        XCTAssertTrue(recent.waitFor(value: "0"), "Remember Recently Played did not turn off")
        flip(recent)
        XCTAssertTrue(recent.waitFor(value: "1"))
    }

    func testSkipOnExpensiveNetworksFollowsTaps() {
        openSettings()
        reveal(button("System"))
        button("System").tap()
        let expensive = app.switches["Skip on Expensive Networks"].firstMatch
        reveal(expensive, maxSwipes: 30, fast: true)
        XCTAssertEqual(expensive.value as? String, "0")
        flip(expensive)
        XCTAssertTrue(expensive.waitFor(value: "1"), "Skip on Expensive Networks did not turn on")
        flip(expensive)
        XCTAssertTrue(expensive.waitFor(value: "0"))
    }

    func testSettingsScheduledSyncsLinkOpensTheList() {
        openSettings()
        button("Scheduled Syncs").tap()
        XCTAssertTrue(settingsBar.waitToDisappear(), "Settings should close to make way for Scheduled Syncs")
        XCTAssertTrue(app.navigationBars["Scheduled Syncs"].waitForExistence(timeout: 20),
                      "the Scheduled Syncs row in Settings did nothing")
        XCTAssertTrue(text("Nightly Documents Backup").exists)
    }

    func testHelpListsTopicsAndOpensOne() {
        launch()
        app.buttons["header.help"].waitToAppear(20).tap()
        let help = app.navigationBars["Help"]
        XCTAssertTrue(help.waitForExistence(timeout: 20))
        for topic in ["View Welcome Guide", "Set up Backups", "Recovery Guide", "Getting Started"] {
            XCTAssertTrue(button(topic).waitForExistence(timeout: 10), "help topic '\(topic)' missing")
        }
        for topic in ["Cloud Storage", "File Browser", "Doppel Duplicate Finder", "Space Inspector"] {
            reveal(button(topic), maxSwipes: 6)
        }
        button("Space Inspector").tap()
        XCTAssertTrue(app.navigationBars["Space Inspector"].waitForExistence(timeout: 20))
        app.navigationBars["Space Inspector"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(button("File Browser").waitForExistence(timeout: 10))
        help.buttons["Done"].tap()
        XCTAssertTrue(help.waitToDisappear())
    }

    func testHelpOpensTheBackupWizard() {
        launch()
        app.buttons["header.help"].waitToAppear(20).tap()
        button("Set up Backups").waitToAppear().tap()
        XCTAssertTrue(text("Welcome").waitForExistence(timeout: 20) || text("Set up Backups").waitForExistence(timeout: 2))
        let next = button("Continue")
        XCTAssertTrue(next.waitForExistence(timeout: 10))
        next.tap()
        XCTAssertTrue(text("Where will your backups live?").waitForExistence(timeout: 20))
        XCTAssertTrue(button("Back").exists)
        button("Back").tap()
        XCTAssertTrue(button("Continue").waitForExistence(timeout: 10))
    }
}
#endif
