//
//  EnterSpaceTVUITests.swift
//  EnterSpaceTVUITests
//
//  tvOS UI suite on the deterministic `-UITestMode` demo world (DEBUG only):
//  five fictional remotes, demo Theater library, favorites and recently played,
//  demo folder trees served without a network. Navigation is driven with the
//  Siri Remote (XCUIRemote) through the focus engine, as a user would.
//

import XCTest

@MainActor
class TVUITestCase: XCTestCase {
    var app: XCUIApplication!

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

    func launch(_ scene: String) {
        app = XCUIApplication()
        app.launchArguments = ["-UITestMode", "-UITestScene", scene,
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
    }

    func text(_ label: String) -> XCUIElement { app.staticTexts[label].firstMatch }
    func button(_ label: String) -> XCUIElement { app.buttons[label].firstMatch }

    func press(_ b: XCUIRemote.Button, _ times: Int = 1) {
        for _ in 0..<times { XCUIRemote.shared.press(b) }
    }

    /// Move focus with `direction` until `element` has focus.
    @discardableResult
    func focus(_ element: XCUIElement, moving direction: XCUIRemote.Button, max: Int = 12) -> Bool {
        var n = 0
        while !(element.exists && element.hasFocus) && n < max {
            press(direction)
            n += 1
            _ = element.waitForExistence(timeout: 0.5)
        }
        return element.exists && element.hasFocus
    }

    func waitGone(_ element: XCUIElement, _ timeout: TimeInterval = 10) -> Bool {
        let exp = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        return XCTWaiter().wait(for: [exp], timeout: timeout) == .completed
    }
}

final class TVHomeUITests: TVUITestCase {

    func testHomeShowsContinueWatchingAndFavorites() {
        launch("home")
        XCTAssertTrue(text("Continue Watching").waitForExistence(timeout: 30))
        for title in ["M, Metropolis, 1927", "SH, Sherlock Holmes, 1954", "C, Charade, 1963"] {
            XCTAssertTrue(button(title).exists, "\(title) missing from Continue Watching")
        }
        XCTAssertTrue(text("Favorite Media").exists)
        for fav in ["Predator (2024), Home NAS", "Orbit (2025), Media Library", "Sea Stack, Family Photos"] {
            XCTAssertTrue(button(fav).exists, "favorite \(fav) missing")
        }
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.exists)
        for t in ["Home", "Theater", "Photos", "Music", "Search", "Settings"] { XCTAssertTrue(tabs.buttons[t].exists, "\(t) tab missing") }
        XCTAssertTrue(tabs.buttons["Home"].hasFocus, "Home tab starts focused")
    }

    func testSelectingAContinueWatchingTileOpensItsDetail() {
        launch("home")
        XCTAssertTrue(text("Continue Watching").waitForExistence(timeout: 30))
        press(.down)
        press(.select)
        XCTAssertTrue(button("Fix Match…").waitForExistence(timeout: 15), "selecting a tile did not open its detail page")
        XCTAssertTrue(text("Add a TMDB key for artwork, cast & episode details — playback works without it.").exists)
        let play = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Continue' OR label == 'Resume' OR label == 'Play'")).firstMatch
        XCTAssertTrue(play.exists && play.hasFocus, "the play/resume control should take focus on the detail page")
        press(.menu)
        XCTAssertTrue(text("Continue Watching").waitForExistence(timeout: 10), "Menu should return to Home")
    }

    func testMovingRightAlongTheTabBarOpensTheaterAndSearch() {
        launch("home")
        XCTAssertTrue(text("Continue Watching").waitForExistence(timeout: 30))
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(focus(tabs.buttons["Theater"], moving: .right, max: 3))
        XCTAssertTrue(text("Suggested for You").waitForExistence(timeout: 10), "Theater tab content did not appear")
        XCTAssertTrue(focus(tabs.buttons["Search"], moving: .right, max: 3))
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 10))
    }
}

final class TVTheaterUITests: TVUITestCase {

    func testTheaterShowsHeroAndShelves() {
        launch("theater")
        XCTAssertTrue(text("Suggested for You").waitForExistence(timeout: 30))
        XCTAssertTrue(text("Continue Watching").exists)
        XCTAssertTrue(button("View").exists, "hero View button missing")
        for movie in ["HG, His Girl Friday, 1940", "TG, The General, 1926", "D, Dragnet, 1951"] {
            XCTAssertTrue(button(movie).exists, "\(movie) missing from Suggested")
        }
    }

    func testFixMatchOpensTheTitleSearch() {
        launch("theater")
        XCTAssertTrue(button("View").waitForExistence(timeout: 30))
        XCTAssertTrue(focus(button("View"), moving: .down, max: 3))
        press(.select)
        let fix = button("Fix Match…")
        XCTAssertTrue(fix.waitForExistence(timeout: 15))
        XCTAssertTrue(focus(fix, moving: .down, max: 6), "could not focus Fix Match")
        press(.select)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 10)
                      || app.textFields.firstMatch.waitForExistence(timeout: 2),
                      "Fix Match did not open a title search")
    }

    func testHeroViewOpensMovieDetail() {
        launch("theater")
        XCTAssertTrue(button("View").waitForExistence(timeout: 30))
        XCTAssertTrue(focus(button("View"), moving: .down, max: 3))
        press(.select)
        let resume = button("Resume")
        XCTAssertTrue(resume.waitForExistence(timeout: 15) || button("Play").waitForExistence(timeout: 2),
                      "hero did not open a playable detail page")
        XCTAssertTrue(text("Movie").exists)
        XCTAssertTrue(button("Fix Match…").exists)
        XCTAssertTrue(text("1920 × 1080").exists || text("1280 × 720").exists, "technical details missing")
    }
}

final class TVBrowseUITests: TVUITestCase {

    func testSearchShowsMatchingFiles() {
        launch("search")
        let field = app.searchFields["Search files, movies, shows & photos..."]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        XCTAssertEqual(field.value as? String, "Sea")
        XCTAssertTrue(text("Sea Stack.jpg").waitForExistence(timeout: 15))
        XCTAssertTrue(text("6.3 MB").exists)
        XCTAssertTrue(text("Sea View.jpg").exists)
        XCTAssertTrue(text("11 MB").exists)
        XCTAssertFalse(text("Orbital Aurora.jpg").exists, "non-matching files must not be listed")
    }

    func testFilesSceneListsMoviesWithSizes() {
        launch("files")
        XCTAssertTrue(text("Movies").waitForExistence(timeout: 30))
        for (name, size) in [("Deadline (2023).mkv", "3.64 GB"), ("Golden Fields.mkv", "1.4 GB"), ("Orbit (2025).mp4", "6.44 GB")] {
            XCTAssertTrue(button("\(name), \(size)").exists, "\(name) missing")
        }
        XCTAssertTrue(button("Sort").exists)
        XCTAssertTrue(button("Favorite").exists)
    }

    func testGallerySceneListsPhotos() {
        launch("gallery")
        XCTAssertTrue(text("Photos").waitForExistence(timeout: 30))
        let photos = app.buttons.matching(NSPredicate(format: "label CONTAINS '.jpg, '"))
        XCTAssertTrue(photos.firstMatch.waitForExistence(timeout: 15))
        XCTAssertGreaterThanOrEqual(photos.count, 10)
        XCTAssertTrue(button("Orbital Aurora.jpg, 4.7 MB").exists)
    }
}

final class TVSettingsUITests: TVUITestCase {

    func testSettingsShowsCachePlaybackAndRemotes() {
        launch("settings")
        XCTAssertTrue(text("SUBSCRIPTION").waitForExistence(timeout: 30))
        for section in ["CACHE", "PLAYBACK", "FAVORITES", "REMOTES"] {
            XCTAssertTrue(text(section).exists, "\(section) section missing")
        }
        XCTAssertTrue(app.cells["Visible on Apple TV, 5"].exists, "all five demo remotes should be visible on the TV")
        XCTAssertEqual(app.switches["Remember Recently Played, On"].firstMatch.value as? String, "1")
        XCTAssertTrue(button("Clear Cache").exists)
        XCTAssertTrue(button("Add Remote").exists)
    }

    func testRememberRecentlyPlayedToggleFollowsSelect() {
        launch("settings")
        let on = app.switches["Remember Recently Played, On"].firstMatch
        XCTAssertTrue(on.waitForExistence(timeout: 30))
        let cell = app.cells["Remember Recently Played, On"].firstMatch
        XCTAssertTrue(focus(cell, moving: .down, max: 8), "could not focus the toggle")
        press(.select)
        XCTAssertTrue(app.switches["Remember Recently Played, Off"].firstMatch.waitForExistence(timeout: 5),
                      "the switch did not move when selected")
        press(.select)
        XCTAssertTrue(app.switches["Remember Recently Played, On"].firstMatch.waitForExistence(timeout: 5))
    }

    func testAddRemoteOpensTheRemoteForm() {
        launch("settings")
        XCTAssertTrue(button("Add Remote").waitForExistence(timeout: 30))
        // The focusable element is the List cell wrapping the button.
        let add = app.cells["Add Remote"].firstMatch
        XCTAssertTrue(focus(add, moving: .down, max: 12), "could not move focus to Add Remote")
        press(.select)
        let chooser = app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Choose a Provider'")).firstMatch
        XCTAssertTrue(chooser.waitForExistence(timeout: 15), "Add Remote did not open the provider chooser")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label ==[c] 'Add Remote'")).firstMatch.exists,
                      "form title missing")
        XCTAssertTrue(button("Cancel").exists)
        press(.menu)
        XCTAssertTrue(waitGone(chooser), "Menu should close the Add Remote form")
        XCTAssertTrue(app.cells["Visible on Apple TV, 5"].waitForExistence(timeout: 10))
    }
}

/// The Photos grid on a fabricated 40,000-item library (`TVPHOTOS_SYNTH`),
/// driven with the remote. Each row is one focus target; the row's value
/// says which cell is highlighted.
final class TVPhotosGridUITests: TVUITestCase {

    private func row(_ index: Int) -> XCUIElement {
        app.descendants(matching: .any)["photos-row-\(index)"].firstMatch
    }

    private func launchSyntheticLibrary() {
        app = XCUIApplication()
        app.launchArguments = ["-UITestMode", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment = ["TVPHOTOS_SYNTH": "1"]
        app.launch()
    }

    func testRemoteMovesThroughTheWindowedGridAndOpensThePhoto() {
        launchSyntheticLibrary()
        XCTAssertTrue(row(1).waitForExistence(timeout: 30), "the first row of photos did not appear")
        XCTAssertTrue(focus(row(1), moving: .down, max: 4), "Down from the tab bar should reach the first row")
        XCTAssertEqual(row(1).value as? String, "1 of 6")

        // Left and right move the highlight inside the row.
        press(.right, 2)
        XCTAssertEqual(row(1).value as? String, "3 of 6")
        XCTAssertTrue(row(1).hasFocus, "the row keeps the focus while its highlight moves")

        // Down keeps the column, and rows left behind stop existing.
        press(.down, 30)
        XCTAssertTrue(row(31).waitForExistence(timeout: 10) && row(31).hasFocus, "30 presses down should land on row 31")
        XCTAssertEqual(row(31).value as? String, "3 of 6")
        XCTAssertFalse(row(1).exists, "rows far above the focus are no longer built")
        XCTAssertFalse(row(60).exists, "rows far below the focus are not built yet")

        press(.right, 9)
        XCTAssertEqual(row(31).value as? String, "6 of 6", "the highlight stops at the last cell")
        press(.left)
        XCTAssertEqual(row(31).value as? String, "5 of 6")

        // Select opens that photo: row 31 starts at item 180, fifth cell.
        press(.select)
        XCTAssertTrue(text("IMG_184.jpg").waitForExistence(timeout: 10), "one press of Select should open the highlighted photo")
        // The viewer pages through the whole library, not the loaded rows.
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '185 of 40'")).firstMatch.exists,
                      "the counter should cover the whole library")
        press(.right)
        XCTAssertTrue(text("IMG_185.jpg").waitForExistence(timeout: 10))
        press(.left, 2)
        XCTAssertTrue(text("IMG_183.jpg").waitForExistence(timeout: 10))

        // Select opens the options bar; the transition button cycles.
        press(.select)
        XCTAssertTrue(button("Start Slideshow").waitForExistence(timeout: 10), "Select in the viewer should open the options")
        let startFocused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasFocus == true"),
                                                     object: button("Start Slideshow"))
        XCTAssertEqual(XCTWaiter().wait(for: [startFocused], timeout: 5), .completed,
                       "the options open on Start Slideshow")
        let transition = app.buttons["photos-slideshow-transition"].firstMatch
        let before = transition.label
        XCTAssertTrue(focus(transition, moving: .right, max: 2), "Right should reach the transition button")
        press(.select)
        XCTAssertTrue(transition.waitForExistence(timeout: 5), "the options stay open after changing one")
        XCTAssertNotEqual(transition.label, before, "the transition button should change the transition")
        // Start the show; it moves on by itself, and Left still goes back.
        press(.left)
        press(.select)
        let slide = app.descendants(matching: .any)["photos-viewer-slide"].firstMatch
        func waitForSlide(_ name: String, _ timeout: TimeInterval) -> Bool {
            let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", name), object: slide)
            return XCTWaiter().wait(for: [shown], timeout: timeout) == .completed
        }
        XCTAssertTrue(slide.waitForExistence(timeout: 10))
        XCTAssertTrue(waitForSlide("IMG_184.jpg", 25), "the slideshow should advance on its own")
        XCTAssertFalse(text("IMG_184.jpg").exists, "the details stay hidden while the slideshow runs")
        press(.left)
        XCTAssertTrue(waitForSlide("IMG_183.jpg", 10), "Left should go back during a slideshow")
        XCTAssertFalse(text("IMG_183.jpg").exists)
        // One press of Select brings the details and the controls up.
        press(.select)
        XCTAssertTrue(button("Stop Slideshow").waitForExistence(timeout: 10), "Select during a slideshow opens the options")
        XCTAssertTrue(text("IMG_183.jpg").exists || text("IMG_184.jpg").exists, "the details show with the options")
        press(.menu)
        XCTAssertTrue(waitGone(button("Stop Slideshow")), "Menu closes the options first")
        press(.menu)
        XCTAssertTrue(row(31).waitForExistence(timeout: 10))
        XCTAssertTrue(focus(row(31), moving: .down, max: 1) || row(32).hasFocus, "Menu should return to the grid")

        // Up goes back the way it came.
        let back = row(31).hasFocus ? 31 : 32
        press(.up, 3)
        XCTAssertTrue(row(back - 3).hasFocus)

        // Play/Pause jumps to the next month (1,000 items = header + 167 rows).
        press(.playPause)
        XCTAssertTrue(row(169).waitForExistence(timeout: 10), "Play/Pause did not jump to the next month")
        let landed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasFocus == true"), object: row(169))
        XCTAssertEqual(XCTWaiter().wait(for: [landed], timeout: 10), .completed, "the next month's first row should take focus")
        XCTAssertTrue(text("Synth Month 1").exists)
    }

    func testJumpToPickerMovesTheGridToTheChosenMonth() {
        launchSyntheticLibrary()
        XCTAssertTrue(row(1).waitForExistence(timeout: 30))
        // Tab bar → filter row, then along it to Jump To.
        press(.down)
        XCTAssertTrue(focus(button("Jump To"), moving: .right, max: 8), "Jump To should be in the filter row")
        press(.select)

        // The synthetic library's months count back from this one; the
        // picker opens on the current month. Last month is the next button,
        // or the first of the next year down when this is January.
        let then = Calendar.current.date(byAdding: .month, value: -1, to: Date())!
        let parts = Calendar.current.dateComponents([.year, .month], from: then)
        let monthID = String(format: "month:%04d-%02d", parts.year!, parts.month!)
        let month = app.buttons["photos-jump-\(monthID)"].firstMatch
        XCTAssertTrue(month.waitForExistence(timeout: 10), "the picker did not open")
        XCTAssertTrue(month.label.contains(Calendar.current.monthSymbols[parts.month! - 1]),
                      "a month button names its month, got \(month.label)")
        XCTAssertTrue(focus(month, moving: .right, max: 1) || focus(month, moving: .down, max: 1),
                      "could not reach last month in the picker")
        press(.select)

        // Month 1 starts after one month of header + 167 rows.
        let target = row(168 + 1)
        XCTAssertTrue(target.waitForExistence(timeout: 10), "the grid did not move to the chosen month")
        let landed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasFocus == true"), object: target)
        XCTAssertEqual(XCTWaiter().wait(for: [landed], timeout: 10), .completed, "the chosen month's first row should take focus")
        XCTAssertTrue(text("Synth Month 1").exists)
        XCTAssertFalse(row(1).exists)

        // And the grid still moves normally from there.
        press(.down, 2)
        XCTAssertTrue(row(168 + 3).hasFocus)

        // Menu goes up to the filters without losing the place: the rows
        // stay where they were, and Down returns to them.
        press(.menu)
        let filterFocused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasFocus == true"),
                                                      object: button("All"))
        XCTAssertEqual(XCTWaiter().wait(for: [filterFocused], timeout: 5), .completed,
                       "Menu in the grid should move to the filter row")
        XCTAssertTrue(row(168 + 3).exists, "the place in the library is kept")
        XCTAssertFalse(row(1).exists, "the grid did not go back to the top")
        press(.down)
        let back = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'photos-row-' AND hasFocus == true")).firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "Down from the filters should return to the grid")
        let landedRow = Int(back.identifier.replacingOccurrences(of: "photos-row-", with: "")) ?? -1
        XCTAssertTrue((165...176).contains(landedRow), "back where it was, got row \(landedRow)")
    }
}

final class TVMusicUITests: TVUITestCase {

    /// Opens the Music tab from Home and moves focus down into its content.
    private func openMusic() {
        launch("home")
        XCTAssertTrue(text("Continue Watching").waitForExistence(timeout: 30))
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(focus(tabs.buttons["Music"], moving: .right, max: 4), "could not reach the Music tab")
        XCTAssertTrue(button("Low Tide, Harbor Lights").waitForExistence(timeout: 15), "Music tab content did not appear")
        press(.down)
        XCTAssertFalse(tabs.buttons["Music"].hasFocus, "Down should move focus from the tab bar into the Music tab")
    }

    private var chips: [XCUIElement] { ["Albums", "Artists", "Songs", "Playlists"].map(button) }

    /// Moves focus to `element` in the header row (section chips, Shuffle All, Now Playing).
    private func focusInHeader(_ element: XCUIElement) -> Bool {
        var n = 0
        while !(chips + [button("Shuffle All")]).contains(where: { $0.hasFocus }) && n < 4 {
            press(.up)
            n += 1
        }
        return focus(element, moving: .left, max: 5) || focus(element, moving: .right, max: 6)
    }

    /// Tries each direction in turn until `element` has focus.
    private func focus(_ element: XCUIElement, trying directions: [XCUIRemote.Button]) -> Bool {
        for direction in directions where !element.hasFocus {
            _ = focus(element, moving: direction, max: 4)
        }
        return element.hasFocus
    }

    func testMusicTabListsAlbumsArtistsAndSongs() {
        openMusic()
        for album in ["Field Notes, Juniper Row", "Night Ferry, Harbor Lights", "Small Hours, The Paper Kites Club"] {
            XCTAssertTrue(button(album).exists, "\(album) missing from Albums")
        }
        XCTAssertTrue(button("Shuffle All").exists)
        XCTAssertTrue(button("Manage Folders").exists)
        XCTAssertTrue(button("Albums").isSelected, "Albums is the section shown first")

        XCTAssertTrue(focusInHeader(button("Artists")), "could not focus the Artists chip")
        press(.select)
        XCTAssertTrue(button("Harbor Lights, 2 albums · 9 songs").waitForExistence(timeout: 10), "Artists did not appear")
        XCTAssertTrue(button("Juniper Row, 1 album · 5 songs").exists)

        XCTAssertTrue(focusInHeader(button("Songs")), "could not focus the Songs chip")
        press(.select)
        XCTAssertTrue(button("After Rain").waitForExistence(timeout: 10), "Songs did not appear")
        XCTAssertTrue(button("Breakwater").exists)
    }

    func testPlaylistsMadeOnAnotherDeviceAppearAndOpen() {
        openMusic()
        XCTAssertTrue(focusInHeader(button("Playlists")), "could not focus the Playlists chip")
        press(.select)
        let playlist = app.buttons["music.playlist.Evening Drive"].firstMatch
        XCTAssertTrue(playlist.waitForExistence(timeout: 10), "the playlist is missing from Playlists")

        XCTAssertTrue(focus(playlist, trying: [.down, .left, .up]), "could not focus the playlist")
        press(.select)
        XCTAssertTrue(button("Play").waitForExistence(timeout: 10), "selecting a playlist did not open its page")
        XCTAssertTrue(text("6 songs").exists, "the playlist's song count is wrong")
        XCTAssertTrue(button("Shuffle").exists)
        // Songs from two different albums, as the playlist lists them.
        XCTAssertTrue(button("Lanterns").exists && button("Field Notes").exists, "the playlist's songs are missing")
    }

    func testSelectingAnAlbumThenASongOpensNowPlaying() {
        openMusic()
        // Focus may still be settling on the chips when this runs, so go
        // down to the albums first, then left to the first one.
        let firstAlbum = button("Field Notes, Juniper Row")
        let albums = ["Field Notes, Juniper Row", "Low Tide, Harbor Lights", "Night Ferry, Harbor Lights",
                      "Small Hours, The Paper Kites Club"].map(button)
        for _ in 0..<3 where !albums.contains(where: { $0.hasFocus }) {
            press(.down)
            _ = firstAlbum.waitForExistence(timeout: 0.5)
        }
        XCTAssertTrue(albums.contains(where: { $0.hasFocus }), "Down should reach the albums")
        XCTAssertTrue(focus(firstAlbum, moving: .left, max: 4), "could not focus the first album")
        press(.select)
        let play = button("Play")
        XCTAssertTrue(play.waitForExistence(timeout: 10), "selecting an album did not open its page")
        XCTAssertTrue(text("5 songs · 18 min").exists)
        XCTAssertTrue(button("Meadowlark").exists && button("Dusk").exists, "the album's songs are missing")

        XCTAssertTrue(focus(play, trying: [.left, .down, .up]), "could not focus Play")
        press(.select)
        let title = app.staticTexts["music.nowPlaying.title"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 15), "Play did not open Now Playing")
        XCTAssertEqual(title.label, "Meadowlark", "an album plays from its first song")
        XCTAssertTrue(text("Queue").waitForExistence(timeout: 5), "the queue is missing")
        XCTAssertTrue(text("1 of 5").waitForExistence(timeout: 5), "the queue position is missing")
        let pause = button("Pause")
        expectation(for: NSPredicate(format: "hasFocus == true"), evaluatedWith: pause)
        waitForExpectations(timeout: 10)

        XCTAssertTrue(focus(button("Next"), moving: .right, max: 3))
        press(.select)
        expectation(for: NSPredicate(format: "label == 'Fence Line'"), evaluatedWith: title)
        waitForExpectations(timeout: 15)
        XCTAssertTrue(text("2 of 5").exists)

        press(.menu)
        XCTAssertTrue(play.waitForExistence(timeout: 10), "Menu should return to the album")
        press(.menu)
        let nowPlaying = app.buttons["music.nowPlaying"].firstMatch
        XCTAssertTrue(nowPlaying.waitForExistence(timeout: 10), "the Music tab should offer Now Playing while a song is loaded")
        XCTAssertEqual(nowPlaying.label, "Now Playing, Fence Line")
    }

    func testTheSongStaysLoadedWhileBrowsingOtherTabs() {
        openMusic()
        XCTAssertTrue(focusInHeader(button("Shuffle All")), "could not focus Shuffle All")
        press(.select)
        XCTAssertTrue(app.staticTexts["music.nowPlaying.title"].firstMatch.waitForExistence(timeout: 15))
        press(.menu)
        let nowPlaying = app.buttons["music.nowPlaying"].firstMatch
        XCTAssertTrue(nowPlaying.waitForExistence(timeout: 10))
        let playing = nowPlaying.label

        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(focus(tabs.buttons["Music"], moving: .up, max: 4), "Up should return to the tab bar")
        XCTAssertTrue(focus(tabs.buttons["Theater"], moving: .left, max: 4))
        XCTAssertTrue(text("Suggested for You").waitForExistence(timeout: 10))
        XCTAssertTrue(focus(tabs.buttons["Music"], moving: .right, max: 4))
        XCTAssertTrue(nowPlaying.waitForExistence(timeout: 10), "the song should still be loaded after visiting Theater")
        XCTAssertEqual(nowPlaying.label, playing)
    }
}
