//
//  LaunchAndTabsUITests.swift
//  EnterSpaceUITests
//
//  Root surfaces: the Storage list with the five demo remotes and their usage
//  bars, the Home tab's launcher cards / favorites, tab switching and the
//  header buttons.
//

#if os(iOS)
import XCTest

final class LaunchAndTabsUITests: ESUITestCase {

    func testStorageTabListsEveryDemoRemoteWithProviderAndUsage() {
        launch()
        openStorageTab()
        let providers = ["Home NAS": "SMB/CIFS", "My Cloud": "Google Drive", "Media Library": "WebDAV",
                         "Family Photos": "Crypt (Encrypted)", "Backups": "Amazon S3"]
        for (remote, provider) in providers {
            let row = app.buttons["storage.row.\(remote)"]
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(remote) missing from Storage")
            XCTAssertEqual(row.label, "\(remote), \(provider)")
        }
        let docs = app.buttons["storage.row.appDocuments"]
        XCTAssertTrue(docs.exists)
        XCTAssertEqual(docs.label, "App Documents, Local Folder")
        // Demo quotas render as per-row usage bars with a spoken readout.
        XCTAssertTrue(app.otherElements["6.24 TB of 8 TB used · 1.76 TB free"].waitForExistence(timeout: 20),
                      "Home NAS usage bar readout missing")
        XCTAssertTrue(app.otherElements["630 GB of 1 TB used · 370 GB free"].exists)
        XCTAssertTrue(app.otherElements["1.84 TB of 2 TB used · 160 GB free"].exists)
    }

    func testStorageListIsAlphabeticalByDefault() {
        launch()
        openStorageTab()
        let names = ["storage.row.appDocuments", "storage.row.Backups", "storage.row.Family Photos",
                     "storage.row.Home NAS", "storage.row.Media Library", "storage.row.My Cloud"]
        let ys = names.map { app.buttons[$0].frame.minY }
        XCTAssertEqual(ys, ys.sorted(), "Storage rows are not in name order: \(zip(names, ys).map { "\($0)@\($1)" })")
    }

    func testHomeTabShowsLauncherCardsFavoritesAndSyncShortcut() {
        launch()
        tab("Home")
        XCTAssertTrue(app.buttons["home.scheduledSyncs"].waitForExistence(timeout: 20))
        XCTAssertTrue(button("Photos").exists, "Photos launcher card missing")
        XCTAssertTrue(button("Theater").exists, "Theater launcher card missing")
        XCTAssertTrue(text("Favorite Media").exists)
        for fav in ["Predator (2024), Home NAS", "Orbit (2025), Media Library", "Sea Stack, Family Photos",
                    "Wildflower Hill, Home NAS", "Tidewater (2021), Media Library"] {
            // Favorites load lazily (and sit off-screen on a narrow row): wait, then scroll the row into view.
            XCTAssertTrue(button(fav).waitForExistence(timeout: 10), "favorite '\(fav)' missing")
        }
        // Backup-health banners reflect the demo syncs (never restore-tested).
        XCTAssertTrue(button("No backup has been restore-tested yet").exists)
        // Below the fold on the iPhone, and the list builds its rows lazily.
        reveal(text("Recently Played"))
    }

    func testSwitchingTabsKeepsHeaderAndSelection() {
        launch()
        tab("Home")
        XCTAssertTrue(tabButton("Home").isSelected)
        XCTAssertTrue(app.buttons["home.scheduledSyncs"].waitForExistence(timeout: 10))
        tab("Storage")
        XCTAssertTrue(tabButton("Storage").isSelected)
        XCTAssertTrue(app.buttons["storage.row.Backups"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["home.scheduledSyncs"].exists)
        for id in ["header.openInFiles", "header.addStorage", "header.help", "header.settings"] {
            XCTAssertTrue(app.buttons[id].exists, "\(id) missing from the header")
        }
        XCTAssertEqual(app.buttons["header.settings"].label, "Settings")
        XCTAssertEqual(app.buttons["header.help"].label, "Help")
    }

    func testAddStorageMenuOpensNewRemoteSheet() {
        launch()
        openStorageTab()
        app.buttons["header.addStorage"].tap()
        let addRemote = app.buttons["header.addRemote"]
        XCTAssertTrue(addRemote.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["header.addLocalFolder"].exists)
        addRemote.tap()
        XCTAssertTrue(app.navigationBars["New Remote"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.navigationBars["New Remote"].buttons["Next"].isEnabled, "Next must wait for a name and provider")
        app.navigationBars["New Remote"].buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["New Remote"].waitToDisappear())
        XCTAssertTrue(app.buttons["storage.row.Home NAS"].exists)
    }

    func testScheduledSyncsShortcutOpensTheSyncList() {
        launch()
        tab("Home")
        app.buttons["home.scheduledSyncs"].waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Scheduled Syncs"].waitForExistence(timeout: 20))
        XCTAssertTrue(text("Nightly Documents Backup").exists)
        app.navigationBars["Scheduled Syncs"].buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Scheduled Syncs"].waitToDisappear())
    }
}
#endif
