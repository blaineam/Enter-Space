//
//  MacUITests.swift
//  EnterSpaceUITests
//
//  macOS UI suite. Runs ONLY against the isolated test identity
//  (com.blainemiller.ReSpace.uitest[.<ext>], ES_FSKIT_TEST so the App Group
//  and FSKit names are the test variant's), built by the ui-macos Soren
//  suite's setting overrides — never against the
//  user's real Enter Space, whose File Provider and FSKit volumes are live on
//  this Mac (XCUIApplication.launch() terminates a running instance of its
//  target). ESUITestApp.launch refuses any other identity.
//
//  In -UITestMode the storage/home scenes pin the real menu-bar popover open;
//  every other scene opens its feature window (AppDelegate.openScreenshotWindow).
//

#if os(macOS)
import XCTest

final class MacIdentityGuardUITests: XCTestCase {
    /// The guard that keeps the suite off the production app.
    func testTargetIsTheIsolatedTestIdentityNotProduction() {
        let app = XCUIApplication()
        let id = ESUITestApp.bundleID(of: app)
        XCTAssertNotEqual(id, ESUITestApp.productionBundleID,
                          "the Mac UI suite must never target the production app")
        XCTAssertEqual(id, ESUITestApp.isolatedBundleID)
    }
}

class MacUITestCase: ESUITestCase {
    /// macOS exposes SwiftUI Text through `value`; match label or value.
    func mtext(_ s: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", s, s)).firstMatch
    }
    func mtextBeginning(_ s: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", s, s)).firstMatch
    }
    func window(_ identifierPrefix: String) -> XCUIElement {
        app.windows.matching(NSPredicate(format: "identifier BEGINSWITH %@", identifierPrefix)).firstMatch
    }
}

/// The upload row in the popover, fed a fixed queue (UploadQueueMonitor's UI-test source).
final class MacUploadRowUITests: MacUITestCase {

    func testRowSaysWhatIsStillUploadingAndListsTheFiles() {
        launch("storage", ["-UITestUploadsUploading"])
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45), "menu-bar popover never opened")

        let summary = popover.buttons["uploads.summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 20), "the upload row did not appear for a non-empty queue")
        let label = summary.label
        XCTAssertTrue(label.hasPrefix("Uploading 2 files"), "summary was: \(label)")
        XCTAssertFalse(popover.buttons["uploads.saveCopies"].exists, "nothing is failing, so no Save Copies")

        summary.click()
        // Each file is one combined accessibility element, whatever role macOS gives it.
        func fileRow(_ name: String) -> XCUIElement { popover.descendants(matching: .any)["uploads.item.\(name)"] }
        XCTAssertTrue(fileRow("holiday.mov").waitForExistence(timeout: 10), "the expanded row should list holiday.mov")
        XCTAssertTrue(fileRow("birthday.mov").exists, "the expanded row should list birthday.mov")
        XCTAssertTrue(fileRow("holiday.mov").label.contains("Uploading"), "holiday.mov is the one uploading: \(fileRow("holiday.mov").label)")
    }

    func testAFailingFileIsFlaggedAndOffersSaveCopies() {
        launch("storage", ["-UITestUploadsFailing"])
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45))

        let summary = popover.buttons["uploads.summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 20))
        XCTAssertTrue(summary.label.contains("couldn't upload"), "summary was: \(summary.label)")
        XCTAssertTrue(popover.buttons["uploads.saveCopies"].waitForExistence(timeout: 10),
                      "a failing file must offer to save copies of it")
    }
}

final class MacPopoverUITests: MacUITestCase {

    func testStoragePopoverListsTheDemoRemotes() {
        launch("storage")
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45), "menu-bar popover never opened")
        XCTAssertEqual(popover.radioButtons["Storage"].value as? Int, 1)
        for row in ["Home NAS, SMB/CIFS", "My Cloud, Google Drive", "Media Library, WebDAV",
                    "Family Photos, Crypt (Encrypted)", "Backups, Amazon S3"] {
            XCTAssertTrue(popover.buttons[row].exists, "\(row) missing from the popover")
        }
        for id in ["header.openInFiles", "header.help", "header.settings"] {
            XCTAssertTrue(popover.buttons[id].exists, "\(id) missing")
        }
        XCTAssertTrue(popover.menuButtons["header.addStorage"].exists)
        XCTAssertTrue(popover.buttons["Quit App"].exists)
    }

    func testHomeSegmentShowsFavorites() {
        launch("storage")
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45))
        popover.radioButtons["Home"].click()
        XCTAssertTrue(popover.buttons["Scheduled Syncs"].waitForExistence(timeout: 20), "Home segment content missing")
        XCTAssertEqual(popover.radioButtons["Home"].value as? Int, 1)
        XCTAssertTrue(popover.buttons["Photos"].exists)
        XCTAssertTrue(popover.buttons["Theater"].exists)
        XCTAssertTrue(popover.buttons["Run All"].exists)
        XCTAssertTrue(popover.buttons["No backup has been restore-tested yet"].exists)
        XCTAssertFalse(popover.buttons["Backups, Amazon S3"].exists, "Storage rows belong to the other segment")
    }

    func testClickingARemoteOpensItsFilesWindow() {
        launch("storage")
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45))
        popover.buttons["Media Library, WebDAV"].click()
        let win = app.windows.matching(NSPredicate(format: "title CONTAINS 'Media Library'")).firstMatch
        XCTAssertTrue(win.waitForExistence(timeout: 30), "no Remote Files window for Media Library")
        XCTAssertTrue(win.staticTexts.matching(NSPredicate(format: "value == 'Photos'")).firstMatch.waitForExistence(timeout: 20))
    }

    func testSettingsButtonOpensTheSettingsWindow() {
        launch("storage")
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45))
        popover.buttons["header.settings"].click()
        let settings = app.windows.matching(NSPredicate(format: "title CONTAINS[c] 'Settings'")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 30), "Settings window did not open")
        XCTAssertTrue(settings.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Serve' OR value CONTAINS[c] 'Serve' OR title CONTAINS[c] 'Serve'")).firstMatch.waitForExistence(timeout: 20))
    }

    func testHelpButtonOpensHelp() {
        launch("storage")
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 45))
        popover.buttons["header.help"].click()
        let help = window("help-window")
        XCTAssertTrue(help.waitForExistence(timeout: 30), "Help window did not open")
        XCTAssertTrue(help.buttons["View Welcome Guide"].exists)
        XCTAssertTrue(help.buttons["Recovery Guide"].exists)
        for topic in ["Getting Started", "Cloud Storage", "File Browser", "Space Inspector", "Troubleshooting"] {
            XCTAssertTrue(help.staticTexts.matching(NSPredicate(format: "value == %@", topic)).firstMatch.exists, "\(topic) missing")
        }
        // The detail pane opens on the first topic.
        XCTAssertEqual(help.title, "Getting Started")
        XCTAssertTrue(help.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Welcome to Enter S'")).firstMatch.exists)
        XCTAssertTrue(help.buttons["Report an Issue"].exists)
    }
}

final class MacFeatureWindowUITests: MacUITestCase {

    func testRemoteFilesWindowBrowsesTheDemoTree() {
        launch("files")
        let win = window("remote-files-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45))
        XCTAssertEqual(win.title, "Home NAS")
        for f in ESUITestApp.demoRootFolders { XCTAssertTrue(mtext(f).waitForExistence(timeout: 20), "\(f) missing") }
        mtext("Movies").doubleClick()
        XCTAssertTrue(mtext("Golden Fields.mkv").waitForExistence(timeout: 30), "Movies did not open")
        XCTAssertTrue(mtext("Tidewater (2021).mp4").exists)
    }

    func testGalleryWindowShowsTheDemoSlideAndCounter() {
        launch("gallery")
        let win = window("media-gallery-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45))
        XCTAssertEqual(win.title, "Media Library")
        XCTAssertTrue(win.otherElements.matching(NSPredicate(format: "identifier CONTAINS 'Orbital Aurora.jpg'")).firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(mtext("6 / 12").exists, "Orbital Aurora is photo 6 of 12")
        win.typeKey(.rightArrow, modifierFlags: [])
        XCTAssertTrue(mtext("7 / 12").waitForExistence(timeout: 20), "right arrow should advance the slideshow")
        XCTAssertTrue(win.buttons["sca.slideshow.share"].exists)
        XCTAssertTrue(win.buttons["sca.slideshow.backToGrid"].exists)
    }

    func testCodeEditorWindowOpensTheDemoFile() {
        launch("codeeditor")
        let win = window("text-editor-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45))
        XCTAssertEqual(win.title, "UsageBar.swift")
        XCTAssertTrue(mtext("Lines: 44").waitForExistence(timeout: 20))
        XCTAssertFalse(win.buttons["Undo"].isEnabled, "nothing to undo in a freshly opened file")
        XCTAssertTrue(win.buttons["UsageBar.swift"].exists, "the open file's tab")
        XCTAssertTrue(win.buttons["Search"].exists)
        XCTAssertTrue(mtext("1").exists && mtext("25").exists, "line-number gutter missing")
    }

    func testScheduledSyncsWindowListsTheDemoSyncs() {
        launch("syncs")
        let win = window("scheduled-syncs-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45))
        XCTAssertTrue(mtext("Photo Library Sync").waitForExistence(timeout: 20))
        XCTAssertTrue(mtext("Media Mirror").exists)
        XCTAssertTrue(mtext("My Cloud:/Photos").exists)
        XCTAssertTrue(mtextBeginning("Nightly Documents").exists)
        XCTAssertTrue(win.buttons["Create Shortcut"].exists)
    }

    func testSpaceInspectorSheetRanksFolders() {
        launch("spaceinspector")
        XCTAssertTrue(mtext("59.46 GB total").waitForExistence(timeout: 45))
        XCTAssertTrue(mtext("53.76 GB").exists)
        XCTAssertTrue(mtext("90.4%").exists)
        XCTAssertTrue(mtext("22.9 MB").exists)
    }

    func testDoppelSheetReportsGroups() {
        launch("doppel")
        XCTAssertTrue(mtext("3 groups · 7 files").waitForExistence(timeout: 45))
        XCTAssertTrue(mtext("3.66 GB recoverable").exists)
        XCTAssertEqual(app.radioButtons["Exact"].value as? Int, 1)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'EXACT, Roadmap.pdf'")).firstMatch.waitForExistence(timeout: 10))
        app.radioButtons["Visual"].click()
        XCTAssertTrue(app.radioButtons["Visual"].waitFor(value: "1") || (app.radioButtons["Visual"].value as? Int) == 1)
    }

    func testTimePortalSheetShowsSnapshots() {
        launch("timeportal")
        XCTAssertTrue(mtext("5 snapshots").waitForExistence(timeout: 45))
        XCTAssertTrue(mtext("5 runs").exists)
        XCTAssertTrue(app.buttons["All"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "value == 'Unchanged' OR label == 'Unchanged'")).count >= 2)
    }

    func testTheaterWindowShowsShelves() {
        launch("theater")
        let win = window("theater-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45))
        XCTAssertTrue(mtext("Continue Watching").waitForExistence(timeout: 20))
        XCTAssertTrue(mtext("Suggested for You").exists)
        XCTAssertTrue(mtext("Recently Added").exists)
        XCTAssertTrue(win.buttons["Metropolis, 1927"].firstMatch.exists)
        XCTAssertTrue(win.buttons["The Cabinet of Dr. Caligari, 1920"].firstMatch.exists)
    }

    func testPhotosWindowShowsTheSidebar() {
        launch("photos")
        let win = window("photos-library-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45))
        XCTAssertEqual(win.title, "Library")
        for t in ["Timeline", "Places", "Favorites", "Videos", "Live Photos", "Screenshots"] {
            XCTAssertTrue(mtext(t).exists, "sidebar entry \(t) missing")
        }
        XCTAssertTrue(win.buttons["Albums"].exists)
    }

    func testWelcomeWindowSkipCloses() {
        launch("welcome")
        let win = window("welcome-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45))
        let skip = win.buttons["Skip"]
        XCTAssertTrue(skip.exists)
        skip.click()
        XCTAssertTrue(win.waitToDisappear(10), "Skip should close the Welcome window")
    }
}
#endif
