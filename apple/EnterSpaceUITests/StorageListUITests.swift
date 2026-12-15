//
//  StorageListUITests.swift
//  EnterSpaceUITests
//
//  Per-remote actions from the Storage list's context menu. Config writes are
//  refused in UI-test mode, so these assert presentation and validation only.
//

#if os(iOS)
import XCTest

final class StorageListUITests: ESUITestCase {

    func testContextMenuOffersEveryRemoteAction() {
        launch()
        contextMenu(forRemote: "Home NAS")
        XCTAssertEqual(app.buttons["remote.edit"].label, "Edit Remote")
        XCTAssertEqual(app.buttons["remote.rename"].label, "Rename Remote")
        XCTAssertEqual(app.buttons["remote.versioning"].label, "Versioning Settings")
        XCTAssertTrue(button("Hide from Apple TV").exists)
        XCTAssertTrue(button("Remove Remote").exists)
        XCTAssertTrue(app.buttons["Disable in Files"].exists || app.buttons["Enable in Files"].exists)
    }

    func testRenameSheetValidatesTheNewName() {
        launch()
        contextMenu(forRemote: "Home NAS")
        app.buttons["remote.rename"].tap()
        let bar = app.navigationBars["Rename Remote"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        XCTAssertTrue(text("Current name: Home NAS").exists)
        let field = app.textFields["Remote Name"].firstMatch
        XCTAssertEqual(field.value as? String, "Home NAS")
        // Unchanged name: nothing to rename.
        XCTAssertFalse(bar.buttons["Rename"].isEnabled)
        field.tap()
        field.typeText(" 2")
        XCTAssertEqual(field.value as? String, "Home NAS 2")
        XCTAssertTrue(bar.buttons["Rename"].isEnabled, "a new, valid name should enable Rename")
        // A name colliding with another remote is refused.
        selectAllAndType(field, "Backups")
        XCTAssertFalse(bar.buttons["Rename"].isEnabled, "renaming onto an existing remote must be blocked")
        bar.buttons["Cancel"].tap()
        XCTAssertTrue(bar.waitToDisappear())
        XCTAssertTrue(app.buttons["storage.row.Home NAS"].exists)
    }

    func testRemoveRemoteAsksForConfirmationAndCancelKeepsIt() {
        launch()
        contextMenu(forRemote: "Media Library")
        button("Remove Remote").tap()
        XCTAssertTrue(button("Delete 'Media Library'").waitForExistence(timeout: 10))
        XCTAssertTrue(text("Are you sure you want to delete this remote configuration? This action cannot be undone.").exists)
        dismissPopover()
        XCTAssertTrue(button("Delete 'Media Library'").waitToDisappear())
        XCTAssertTrue(app.buttons["storage.row.Media Library"].exists)
    }

    func testVersioningSheetTogglesRetentionOptions() {
        launch()
        contextMenu(forRemote: "Home NAS")
        app.buttons["remote.versioning"].tap()
        let bar = app.navigationBars["Versioning: Home NAS"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        let toggle = app.switches["Enable File Versioning"].firstMatch
        XCTAssertEqual(toggle.value as? String, "0")
        flip(toggle)
        XCTAssertTrue(toggle.waitFor(value: "1"))
        bar.buttons["Cancel"].tap()
        XCTAssertTrue(bar.waitToDisappear())
    }

    func testEditRemoteLoadsTheRemoteConfiguration() {
        launch()
        contextMenu(forRemote: "Home NAS")
        app.buttons["remote.edit"].tap()
        let bar = app.navigationBars["Edit Remote"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        XCTAssertTrue(text("Type: smb").waitForExistence(timeout: 20))
        XCTAssertTrue(text("Home NAS").exists)
        XCTAssertTrue(text("Loading configuration...").waitToDisappear(10))
        XCTAssertFalse(app.alerts["Error"].waitForExistence(timeout: 3), "Edit Remote failed to load the demo config")
        XCTAssertTrue(bar.buttons["Save"].exists)
        bar.buttons["Cancel"].tap()
        XCTAssertTrue(bar.waitToDisappear())
    }

    func testAppDocumentsOpensTheLocalBrowser() {
        launch()
        openStorageTab()
        app.buttons["storage.row.appDocuments"].tap()
        XCTAssertTrue(app.searchFields["Search files"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.navigationBars["App Documents"].exists || text("App Documents").exists)
        XCTAssertTrue(text("File With Spaces 01.txt").waitForExistence(timeout: 20) && text("• 10 bytes").exists,
                      "the UI-test App Documents fixtures are missing")
        let search = app.searchFields["Search files"]
        search.tap()
        search.typeText("UITest")
        XCTAssertTrue(text("UITest Sample.txt").waitForExistence(timeout: 20))
        XCTAssertTrue(text("File With Spaces 01.txt").waitToDisappear(), "search did not filter the local listing")
    }

    private func selectAllAndType(_ field: XCUIElement, _ text: String) {
        let current = (field.value as? String) ?? ""
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 2))
        field.typeText(text)
    }
}
#endif
