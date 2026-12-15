//
//  ScheduledSyncsUITests.swift
//  EnterSpaceUITests
//
//  The Scheduled Syncs list over the demo syncs, the editor and the Add menu.
//  Nothing is executed: UI-test mode never arms triggers.
//

#if os(iOS)
import XCTest

final class ScheduledSyncsUITests: ESUITestCase {

    private var bar: XCUIElement { app.navigationBars["Scheduled Syncs"] }

    func testListShowsTheDemoSyncsWithRoutes() {
        launch("syncs")
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        let syncs = [("Nightly Documents Backup", "Home NAS:/Documents", "Backups:/backup/documents"),
                     ("Photo Library Sync", "Family Photos:/Photos", "My Cloud:/Photos"),
                     ("Media Mirror", "Media Library:/Movies", "Backups:/Movies")]
        for (name, src, dst) in syncs {
            XCTAssertTrue(text(name).exists, "\(name) missing")
            XCTAssertTrue(text(src).exists, "\(name) source missing")
            XCTAssertTrue(text(dst).exists, "\(name) destination missing")
        }
        XCTAssertTrue(button("Create Shortcut").exists)
    }

    func testEditingASyncShowsItsConfiguration() {
        launch("syncs")
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        text("Nightly Documents Backup").tap()
        let edit = app.navigationBars["Edit Scheduled Sync"]
        XCTAssertTrue(edit.waitForExistence(timeout: 20))
        XCTAssertTrue(button("Sync Type, Copy").waitForExistence(timeout: 10))
        let src = app.textFields.matching(NSPredicate(format: "value == '/Documents'")).firstMatch
        reveal(src)
        let dst = app.textFields.matching(NSPredicate(format: "value == '/backup/documents'")).firstMatch
        reveal(dst)
        reveal(button("Add Trigger"))
        XCTAssertTrue(text("Every 24 hours").exists)
        edit.buttons["Cancel"].tap()
        XCTAssertTrue(edit.waitToDisappear())
        XCTAssertTrue(bar.exists)
    }

    func testAddMenuOffersTemplatesAndCustomSyncForm() {
        launch("syncs")
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        bar.buttons["Add"].tap()
        XCTAssertTrue(button("Photos Library Backup").waitForExistence(timeout: 10))
        XCTAssertTrue(button("iCloud Drive Backup").exists)
        button("Custom Sync…").tap()
        let add = app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS[c] 'Sync'")).element(boundBy: 1)
        XCTAssertTrue(add.waitForExistence(timeout: 20))
        XCTAssertTrue(text("Sync Details").exists)
        XCTAssertTrue(text("Triggers").exists || text("Source").exists)
        let save = add.buttons["Save"]
        if save.exists { XCTAssertFalse(save.isEnabled, "an empty sync must not be saveable") }
        add.buttons["Cancel"].tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
    }

    func testMoreMenuOffersBackupRestoreAndRecoveryConfidence() {
        launch("syncs")
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        bar.buttons["More"].tap()
        XCTAssertTrue(button("Backup / Restore").waitForExistence(timeout: 10))
        button("Recovery Confidence…").tap()
        XCTAssertTrue(app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS[c] 'Recovery'")).firstMatch.waitForExistence(timeout: 20))
    }
}
#endif
