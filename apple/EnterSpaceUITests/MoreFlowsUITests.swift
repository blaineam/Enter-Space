//
//  MoreFlowsUITests.swift
//  EnterSpaceUITests
//
//  Second-level flows: the provider options form, Time Portal's restore
//  confirmation, per-file version history, Secure Drop, the sync-config
//  backup sheet, the Git panel, the Photos item viewer and the Help topics.
//  Nothing here commits a change: every sheet is cancelled.
//

#if os(iOS)
import XCTest

final class MoreFlowsUITests: ESUITestCase {

    func testProviderFormShowsTheChosenProvidersOptions() {
        launch("providers")
        XCTAssertTrue(app.navigationBars["Select Provider"].waitForExistence(timeout: 30))
        reveal(button("SMB / CIFS, SMB"))
        button("SMB / CIFS, SMB").tap()
        let form = app.navigationBars["New Remote"]
        XCTAssertTrue(form.waitForExistence(timeout: 20))
        let name = app.textFields.firstMatch
        name.tap()
        name.typeText("Office NAS")
        form.buttons["Next"].tap()
        let options = app.navigationBars["Configure Office NAS"]
        XCTAssertTrue(options.waitForExistence(timeout: 20), "Next did not open the options form")
        // Required options are expanded; Optional and Advanced start collapsed.
        XCTAssertTrue(text("Required").waitForExistence(timeout: 10))
        XCTAssertTrue(text("host").exists, "the SMB host option is missing")
        XCTAssertFalse(text("user").exists)
        app.buttons.matching(identifier: "chevron.right").element(boundBy: 0).tap()
        XCTAssertTrue(text("user").waitForExistence(timeout: 10), "Optional did not expand")
        XCTAssertTrue(text("port").exists)
        XCTAssertTrue(text("pass").exists)
        let advanced = app.buttons.matching(identifier: "chevron.right").firstMatch
        reveal(advanced, maxSwipes: 4)
        advanced.tap()
        XCTAssertTrue(text("domain").waitForExistence(timeout: 10), "Advanced did not expand")
        options.buttons["BackButton"].tap()
        XCTAssertTrue(form.waitForExistence(timeout: 10))
    }

    func testTimePortalRestoreAsksHowToRestore() {
        launch("timeportal")
        XCTAssertTrue(text("notes.md").waitForExistence(timeout: 45))
        text("notes.md").tap()
        XCTAssertTrue(text("Restore Version").waitForExistence(timeout: 20))
        XCTAssertTrue(text("8 KB").exists)
        let replace = button("Replace Current File")
        XCTAssertTrue(replace.isSelected, "replacing is the default restore mode")
        XCTAssertTrue(text("The current file will be backed up before being replaced. You can undo this later.").exists)
        button("Copy to New Location").tap()
        XCTAssertTrue(button("Copy to New Location").waitForSelected(), "the restore mode should switch")
        XCTAssertFalse(replace.isSelected)
        button("Cancel").tap()
        XCTAssertTrue(text("Restore Version").waitToDisappear())
    }

    func testFileVersionHistoryShowsTheEmptyState() {
        launch("files")
        XCTAssertTrue(text("Documents").waitForExistence(timeout: 20))
        text("Documents").tap()
        XCTAssertTrue(text("Notes.txt").waitForExistence(timeout: 20))
        text("Notes.txt").press(forDuration: 1.2)
        button("Time Portal").waitToAppear().tap()
        XCTAssertTrue(text("No Versions Found").waitForExistence(timeout: 20))
        XCTAssertTrue(text("0 versions").exists)
        XCTAssertTrue(text("Home NAS: /Documents").exists)
        button("Done").tap()
        XCTAssertTrue(text("No Versions Found").waitToDisappear())
    }

    func testSecureDropNeedsADestinationAndPassword() {
        launch("files")
        XCTAssertTrue(text("Movies").waitForExistence(timeout: 20))
        text("Movies").tap()
        XCTAssertTrue(text("Golden Fields.mkv").waitForExistence(timeout: 20))
        text("Golden Fields.mkv").press(forDuration: 1.2)
        button("Secure Drop").waitToAppear().tap()
        let bar = app.navigationBars["Secure Drop"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        XCTAssertTrue(text("Home NAS:/Movies/Golden Fields.mkv").exists)
        XCTAssertTrue(text("Encryption Password").exists)
        XCTAssertFalse(button("Start Secure Drop").isEnabled, "nothing to start without a destination and password")
        bar.buttons["Cancel"].tap()
        XCTAssertTrue(bar.waitToDisappear())
    }

    func testSyncConfigBackupSheetSwitchesModes() {
        launch("syncs")
        let syncs = app.navigationBars["Scheduled Syncs"]
        XCTAssertTrue(syncs.waitForExistence(timeout: 20))
        syncs.buttons["More"].tap()
        button("Backup / Restore").waitToAppear().tap()
        let bar = app.navigationBars["Sync Config Backup"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        XCTAssertTrue(text("Backup Location").exists)
        XCTAssertFalse(bar.buttons["Backup"].isEnabled, "no location chosen yet")
        app.buttons.matching(NSPredicate(format: "label == 'Restore'")).firstMatch.tap()
        XCTAssertTrue(text("Backup Location").waitToDisappear(5) || !text("Backup Location").isHittable,
                      "Restore mode should replace the backup form")
        bar.buttons["Cancel"].tap()
        XCTAssertTrue(bar.waitToDisappear())
    }

    func testGitPanelOffersALocalMirrorForARemoteFile() {
        launch("codeeditor")
        XCTAssertTrue(text("Lines: 44").waitForExistence(timeout: 20))
        button("Git Panel").tap()
        let git = app.navigationBars["Git"]
        XCTAssertTrue(git.waitForExistence(timeout: 20))
        XCTAssertTrue(text("Local Mirror").exists)
        XCTAssertTrue(text("Home NAS:Documents").exists)
        XCTAssertTrue(button("Set Up Local Mirror").exists)
        XCTAssertTrue(text("No git repository detected for this file.").exists)
        git.buttons["Done"].tap()
        XCTAssertTrue(git.waitToDisappear())
    }

    func testPhotosItemViewerOpensOnTheFirstItem() {
        launch("photos")
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 20))
        XCTAssertTrue(text("Monday, Jun 15, 2026").waitForExistence(timeout: 20))
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.25)).tap()
        XCTAssertTrue(text("1 / 12").waitForExistence(timeout: 20), "the viewer did not open")
        XCTAssertTrue(app.buttons["Favorite"].exists)
        XCTAssertFalse(app.buttons["Delete"].isEnabled, "the demo library is read-only")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(text("1 / 12").waitToDisappear())
    }

    func testHelpTopicsOpenTheirArticles() {
        launch()
        app.buttons["header.help"].waitToAppear(20).tap()
        let help = app.navigationBars["Help"]
        XCTAssertTrue(help.waitForExistence(timeout: 20))
        for topic in ["Getting Started", "Cloud Storage", "File Browser", "Doppel Duplicate Finder",
                      "Space Inspector", "Code Editor & Git", "Git Mirror", "Scheduled Syncs",
                      "Photos Backup", "Files & Finder Integration"] {
            let row = button(topic)
            reveal(row, maxSwipes: 6)
            row.tap()
            XCTAssertTrue(app.navigationBars[topic].waitForExistence(timeout: 20), "\(topic) article did not open")
            app.navigationBars[topic].buttons.element(boundBy: 0).tap()
            XCTAssertTrue(help.waitForExistence(timeout: 10))
        }
    }
}

private extension XCUIElement {
    func waitForSelected(_ timeout: TimeInterval = 5) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "selected == true"), object: self)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }
}
#endif
