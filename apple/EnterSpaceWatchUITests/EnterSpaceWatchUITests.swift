//
//  EnterSpaceWatchUITests.swift
//  EnterSpaceWatchUITests
//
//  watchOS UI suite on the watch app's PII-free LOCAL demo library
//  (`-ESScreenshotScene <scene>`, WatchScreenshotDemo): generated media, a
//  fixed demo key, no CloudKit and no paired iPhone. `-uiTestNoICloud` keeps
//  the library and playback stores off iCloud KVS.
//

import XCTest

final class EnterSpaceWatchUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        if let app, let run = testRun, run.failureCount > 0 {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "failure-screen"; shot.lifetime = .keepAlways
            add(shot)
            print("UITEST-FAILURE-TREE \(name)\n\(app.debugDescription)\nUITEST-FAILURE-TREE-END")
        }
        app?.terminate()
        app = nil
    }

    private func launch(_ scene: String) {
        app = XCUIApplication()
        app.launchArguments = ["-ESScreenshotScene", scene, "-uiTestNoICloud",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
    }

    private func gone(_ e: XCUIElement, _ timeout: TimeInterval = 10) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: e)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }

    /// Scrolls about a row and a half: a full swipe goes to the end of the list.
    private func nudgeUp() {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        from.press(forDuration: 0.05, thenDragTo: to)
    }

    func testRootListsTheSyncedLibraryFolders() {
        launch("root")
        XCTAssertTrue(app.navigationBars["Enter Space"].waitForExistence(timeout: 30))
        // Music sits above the Library now, so the folders can start below the fold.
        if !app.buttons["Road Trip, 4 items"].waitForExistence(timeout: 5) { nudgeUp() }
        XCTAssertTrue(app.buttons["Road Trip, 4 items"].waitForExistence(timeout: 10))
        if !app.buttons["Trips, 6 items"].exists { nudgeUp() }
        XCTAssertTrue(app.buttons["Trips, 6 items"].waitForExistence(timeout: 10))
        // Finding the second folder can scroll the first one off the top.
        if !app.buttons["Road Trip, 4 items"].exists {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            from.press(forDuration: 0.05, thenDragTo: to)
        }
        app.buttons["Road Trip, 4 items"].tap()
        XCTAssertTrue(app.navigationBars["Road Trip"].waitForExistence(timeout: 10), "folder did not open")
    }

    func testMusicIsOneRootMenuWithArtistsAlbumsAndSongs() {
        launch("root")
        XCTAssertTrue(app.navigationBars["Enter Space"].waitForExistence(timeout: 30))
        let music = app.buttons["music-library-link"]
        XCTAssertTrue(music.waitForExistence(timeout: 10), "Music should be one entry on the root screen")
        music.tap()
        XCTAssertTrue(app.navigationBars["Music"].waitForExistence(timeout: 10), "the Music menu did not open")
        for row in ["Artists", "Albums", "Songs"] {
            XCTAssertTrue(app.staticTexts[row].firstMatch.waitForExistence(timeout: 10), "\(row) is missing from Music")
        }
    }

    func testMusicExplainsHowToAddSongsWhenNoneAreSynced() {
        launch("musicempty")
        XCTAssertTrue(app.staticTexts["No Music Yet"].waitForExistence(timeout: 30),
                      "Music with nothing synced should say so, not show empty lists")
        XCTAssertFalse(app.staticTexts["Artists"].exists)
    }

    func testFolderGridListsTheDemoMediaAndOpensThePlayer() {
        launch("folder")
        XCTAssertTrue(app.navigationBars["Vacation"].waitForExistence(timeout: 30))
        let cells = app.buttons.matching(identifier: "grid-cell")
        XCTAssertTrue(cells.firstMatch.waitForExistence(timeout: 10))
        XCTAssertGreaterThanOrEqual(cells.count, 8)
        for name in ["Curved Span.heic", "Orbital Aurora.heic", "Desk Moment.mov", "Wild Cat.mov"] {
            XCTAssertTrue(app.buttons[name].exists, "\(name) missing from the grid")
        }
        XCTAssertTrue(app.buttons["browse-options"].firstMatch.exists)
        app.buttons["Desk Moment.mov"].tap()
        XCTAssertTrue(app.buttons["player-playpause"].waitForExistence(timeout: 15), "the player did not open")
        XCTAssertTrue(app.navigationBars["Desk Moment.mov"].exists)
    }

    func testStructuredFolderDrillsIntoSubfolders() {
        launch("structured")
        XCTAssertTrue(app.navigationBars["Trips"].waitForExistence(timeout: 30))
        let rows = app.buttons.matching(identifier: "structured-folder-row")
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(app.buttons["Iceland, 4"].exists)
        XCTAssertTrue(app.buttons["Japan, 2"].exists)
        app.buttons["Japan, 2"].tap()
        XCTAssertTrue(app.navigationBars["Japan"].waitForExistence(timeout: 10))
    }

    func testStorageShowsUsageAndTheLimitPicker() {
        launch("storage")
        XCTAssertTrue(app.navigationBars["Storage"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.cells["Used, 53 MB"].exists)
        let limit = app.buttons["Limit, 1 GB"]
        XCTAssertTrue(limit.exists)
        XCTAssertTrue(app.staticTexts["With a limit set, the least recently played items are removed first. They stay in your library and re-download when opened."].exists)
        limit.tap()
        // The picker sheet lists the caps, with the current one selected.
        XCTAssertTrue(app.buttons["250 MB"].waitForExistence(timeout: 10), "the limit picker did not open")
        XCTAssertTrue(app.buttons["No Limit"].exists)
        XCTAssertTrue(app.buttons["500 MB"].exists)
        XCTAssertTrue(app.buttons["1 GB"].isSelected)
        app.buttons["close-sheet"].firstMatch.tap()
        XCTAssertTrue(gone(app.buttons["250 MB"]))
        XCTAssertTrue(app.buttons["Limit, 1 GB"].exists, "closing without a choice keeps the cap")
    }

    func testHiddenItemsStayOutOfStorageUntilRevealed() {
        launch("hidden")
        XCTAssertTrue(app.navigationBars["Storage"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.cells["Used, 5.5 MB"].exists, "concealed: only the visible downloads count")
        app.terminate()
        launch("hiddenrevealed")
        XCTAssertTrue(app.navigationBars["Storage"].waitForExistence(timeout: 30))
        XCTAssertTrue(app.cells["Used, 13.8 MB"].waitForExistence(timeout: 10), "revealed: hidden downloads count too")
    }

    func testPasscodePadTracksDigits() {
        launch("passcode")
        let title = app.staticTexts["passcode-title"]
        XCTAssertTrue(title.waitForExistence(timeout: 30))
        XCTAssertEqual(title.label, "Set Passcode")
        let dots = app.otherElements["passcode-dots"]
        XCTAssertEqual(dots.value as? String ?? "\(dots.value ?? "")", "0")
        for d in ["1", "2", "3"] { app.buttons["passcode-key-\(d)"].tap() }
        XCTAssertTrue(dots.waitFor(value: "3"), "three digits should fill three dots")
        app.buttons["passcode-delete"].tap()
        XCTAssertTrue(dots.waitFor(value: "2"), "delete removes one digit")
        for d in 0...9 { XCTAssertTrue(app.buttons["passcode-key-\(d)"].exists) }
        XCTAssertTrue(app.buttons["passcode-cancel"].exists)
    }

    func testVideoPlayerTransportSkipsToTheNextItem() {
        launch("videoplayer")
        let playPause = app.buttons["player-playpause"]
        XCTAssertTrue(playPause.waitForExistence(timeout: 30))
        XCTAssertTrue(app.navigationBars["Desk Moment.mov"].exists)
        XCTAssertTrue(app.buttons["player-previous"].exists)
        XCTAssertTrue(app.buttons["player-menu"].exists)
        app.buttons["player-next"].tap()
        XCTAssertTrue(gone(app.navigationBars["Desk Moment.mov"]), "Next should move to another item")
    }
}

private extension XCUIElement {
    func waitFor(value: String, timeout: TimeInterval = 5) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: self)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }
}
