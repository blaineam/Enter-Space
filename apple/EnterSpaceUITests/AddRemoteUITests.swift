//
//  AddRemoteUITests.swift
//  EnterSpaceUITests
//
//  The New Remote flow up to (not including) saving: provider picker, search,
//  the provider form and Next/Cancel gating. Saving would write rclone.conf,
//  which UI-test mode refuses; OAuth needs the network and is not driven.
//

#if os(iOS)
import XCTest

final class AddRemoteUITests: ESUITestCase {

    private var picker: XCUIElement { app.navigationBars["Select Provider"] }

    func testProviderPickerListsPopularProviders() {
        launch("providers")
        XCTAssertTrue(picker.waitForExistence(timeout: 30))
        for p in ["Google Drive, Google Drive", "Dropbox, Dropbox", "Microsoft OneDrive, Microsoft OneDrive",
                  "Backblaze B2, Backblaze B2", "WebDAV, WebDAV", "SSH/SFTP, SFTP", "SMB / CIFS, SMB"] {
            // The iPad form sheet is short and the list is lazy: rows below the fold are not in the tree until scrolled to.
            if !button(p).exists { reveal(button(p)) }
            XCTAssertTrue(button(p).exists, "provider row '\(p)' missing")
        }
        XCTAssertTrue(app.searchFields["Search providers"].exists)
    }

    func testSearchFiltersProviders() {
        launch("providers")
        XCTAssertTrue(picker.waitForExistence(timeout: 30))
        let search = app.searchFields["Search providers"]
        search.tap()
        search.typeText("dropbox")
        XCTAssertTrue(button("Dropbox, Dropbox").waitForExistence(timeout: 10))
        XCTAssertTrue(button("Google Drive, Google Drive").waitToDisappear(5), "search did not filter out non-matching providers")
        XCTAssertFalse(button("SMB / CIFS, SMB").exists)
    }

    func testChoosingAProviderFillsTheFormAndNameGatesNext() {
        launch("providers")
        XCTAssertTrue(picker.waitForExistence(timeout: 30))
        reveal(button("SMB / CIFS, SMB"))
        button("SMB / CIFS, SMB").tap()
        let bar = app.navigationBars["New Remote"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        XCTAssertTrue(picker.waitToDisappear())
        XCTAssertTrue(button("SMB / CIFS").exists, "chosen provider not shown on the form")
        XCTAssertTrue(text("Remote Name").exists)
        XCTAssertFalse(bar.buttons["Next"].isEnabled, "Next must stay disabled without a name")
        let name = app.textFields.firstMatch
        name.tap()
        // The first keyboard on a freshly booted simulator can outlast the
        // tap's wait and leave the field without focus: tap once more.
        if !((name.value(forKey: "hasKeyboardFocus") as? Bool) ?? false) { name.tap() }
        name.typeText("Office NAS")
        XCTAssertTrue(bar.buttons["Next"].isEnabled, "Next should enable once a name is entered")
        bar.buttons["Cancel"].tap()
        XCTAssertTrue(bar.waitToDisappear())
    }

    func testCancelFromThePickerDismissesTheFlow() {
        launch("providers")
        XCTAssertTrue(picker.waitForExistence(timeout: 30))
        picker.buttons["Cancel"].tap()
        XCTAssertTrue(picker.waitToDisappear())
        let bar = app.navigationBars["New Remote"]
        if bar.exists { bar.buttons["Cancel"].tap() }
        XCTAssertTrue(bar.waitToDisappear())
        XCTAssertTrue(app.buttons["storage.row.Home NAS"].waitForExistence(timeout: 10))
    }
}
#endif
