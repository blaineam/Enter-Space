//
//  MusicUITests.swift
//  EnterSpaceUITests
//
//  The Music library on the fictional UI-suite library (four albums, three
//  artists, one playlist). Nothing is streamed: the songs have no remote
//  behind them, so the assertions stop at what is queued and shown.
//

#if os(iOS)
import XCTest

final class MusicUITests: ESUITestCase {

    /// Launches straight into Music and shows `section`. The section is
    /// remembered between launches, so every test picks its own.
    private func openMusic(_ section: String = "Albums") {
        launch("music")
        XCTAssertTrue(app.navigationBars["Music"].waitForExistence(timeout: 30), "Music did not open")
        show(section)
    }

    private func show(_ section: String) {
        let segment = button(section)
        XCTAssertTrue(segment.waitForExistence(timeout: 20), "\(section) segment missing")
        segment.tap()
    }

    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    func testMusicOpensFromTheHomeCardAndCloses() {
        launch()
        tab("Home")
        button("Music").waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Music"].waitForExistence(timeout: 30))
        for section in ["Artists", "Albums", "Songs", "Playlists"] {
            XCTAssertTrue(button(section).exists, "\(section) segment missing")
        }
        XCTAssertTrue(app.searchFields["Search music"].exists)
        app.navigationBars["Music"].buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Music"].waitToDisappear())
    }

    func testAlbumsGridOpensAnAlbumWithItsSongs() {
        openMusic("Albums")
        for album in ["Field Notes", "Low Tide", "Night Ferry", "Small Hours"] {
            XCTAssertTrue(text(album).waitForExistence(timeout: 10), "\(album) missing from Albums")
        }
        XCTAssertTrue(text("Juniper Row").exists, "albums should name their artist")
        text("Field Notes").tap()
        XCTAssertTrue(app.navigationBars["Field Notes"].waitForExistence(timeout: 10), "the album page did not open")
        XCTAssertTrue(button("Play").exists)
        XCTAssertTrue(button("Shuffle").exists)
        for song in ["Meadowlark", "Fence Line", "After Rain", "Dusk"] {
            XCTAssertTrue(text(song).exists, "\(song) missing from the album")
        }
        back()
        XCTAssertTrue(app.navigationBars["Music"].waitForExistence(timeout: 10))
    }

    func testArtistsListOpensAnArtistWithTheirAlbums() {
        openMusic("Artists")
        XCTAssertTrue(text("Harbor Lights").waitForExistence(timeout: 10))
        XCTAssertTrue(text("2 albums · 9 songs").exists, "the artist's counts are wrong")
        XCTAssertTrue(text("Juniper Row").exists)
        XCTAssertTrue(text("The Paper Kites Club").exists)
        text("Harbor Lights").tap()
        XCTAssertTrue(app.navigationBars["Harbor Lights"].waitForExistence(timeout: 10), "the artist page did not open")
        XCTAssertTrue(text("Low Tide").waitForExistence(timeout: 10))
        XCTAssertTrue(text("Night Ferry").exists)
        XCTAssertFalse(text("Field Notes").exists, "another artist's album is listed")
        text("Night Ferry").tap()
        XCTAssertTrue(app.navigationBars["Night Ferry"].waitForExistence(timeout: 10))
        XCTAssertTrue(text("Departure").exists)
    }

    func testSongsListAndSearchNarrowsIt() {
        openMusic("Songs")
        XCTAssertTrue(button("Shuffle All").waitForExistence(timeout: 10))
        XCTAssertTrue(text("After Rain").exists)
        XCTAssertTrue(text("Breakwater").exists)

        let search = app.searchFields["Search music"]
        search.tap()
        search.typeText("ferry")
        XCTAssertTrue(text("Night Ferry").waitForExistence(timeout: 10), "search did not find the song")
        XCTAssertTrue(text("Breakwater").waitToDisappear(), "search did not narrow the list")

        search.typeText("zzz")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'No Results'")).firstMatch
            .waitForExistence(timeout: 10), "an empty search should say so")
    }

    func testPlayingAnAlbumShowsTheMiniPlayerAndNowPlaying() {
        openMusic("Albums")
        text("Field Notes").waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Field Notes"].waitForExistence(timeout: 10))
        button("Play").tap()

        // The mini player floats over the library with the first song.
        let next = button("Next")
        XCTAssertTrue(next.waitForExistence(timeout: 15), "the mini player did not appear")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == 'Meadowlark'")).count >= 2,
                      "the mini player should name the first song")
        next.tap()
        let fenceLine = app.staticTexts.matching(NSPredicate(format: "label == 'Fence Line'"))
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count >= 2"), object: fenceLine)
        XCTAssertEqual(XCTWaiter().wait(for: [advanced], timeout: 15), .completed, "Next did not move to the second song")

        // Tapping the mini player (anywhere off its buttons) opens Now Playing.
        let mini = app.descendants(matching: .any)["music.miniPlayer"].firstMatch
        XCTAssertTrue(mini.exists, "the mini player is missing")
        mini.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).tap()
        let close = button("Close")
        XCTAssertTrue(close.waitForExistence(timeout: 10), "Now Playing did not open")
        XCTAssertTrue(app.staticTexts["Juniper Row — Field Notes"].exists, "Now Playing should name the artist and album")
        XCTAssertTrue(app.sliders.firstMatch.exists, "the scrubber is missing")
        close.tap()
        XCTAssertTrue(close.waitToDisappear())
        XCTAssertTrue(next.exists, "the mini player should stay after Now Playing closes")
    }

    func testPlaylistsListTheSyncedPlaylistAndCreateANewOne() {
        openMusic("Playlists")
        XCTAssertTrue(button("New Playlist…").waitForExistence(timeout: 10))
        XCTAssertTrue(button("Import Playlist…").exists)
        XCTAssertTrue(text("Evening Drive").exists, "the playlist is missing")
        XCTAssertTrue(text("6 songs").exists, "the playlist's song count is wrong")

        text("Evening Drive").tap()
        XCTAssertTrue(app.navigationBars["Evening Drive"].waitForExistence(timeout: 10), "the playlist page did not open")
        XCTAssertTrue(text("Lanterns").waitForExistence(timeout: 10))
        XCTAssertTrue(text("Field Notes").exists, "the playlist's songs are missing")
        button("More").tap()
        XCTAssertTrue(button("Rename…").waitForExistence(timeout: 10))
        XCTAssertTrue(button("Delete Playlist").exists)
        dismissPopover()
        back()

        let name = "Road Trip \(Int.random(in: 100...999))"
        button("New Playlist…").waitToAppear().tap()
        let alert = app.alerts["New Playlist"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        alert.textFields["Name"].typeText(name)
        alert.buttons["Create"].tap()
        XCTAssertTrue(text(name).waitForExistence(timeout: 10), "the new playlist was not listed")
        text(name).tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 10))
    }

    func testAutomaticPlaylistsOpen() {
        openMusic("Playlists")
        XCTAssertTrue(text("Automatic").waitForExistence(timeout: 10), "the automatic playlists are missing")
        let first = text("Recently Added")
        XCTAssertTrue(first.waitForExistence(timeout: 10), "Recently Added is missing")
        first.tap()
        XCTAssertTrue(app.navigationBars["Recently Added"].waitForExistence(timeout: 10))
        XCTAssertTrue(button("Play").waitForExistence(timeout: 10))
    }

    func testSourcesMenuOffersFoldersAndRescan() {
        openMusic("Albums")
        button("Sources").tap()
        XCTAssertTrue(button("Add Folder…").waitForExistence(timeout: 10))
        XCTAssertTrue(button("Rescan").exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '")).firstMatch.exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS 'to Watch'")).firstMatch.exists,
                       "a whole music folder is not offered for the watch here")
        button("Add Folder…").tap()
        XCTAssertTrue(text("Add Music Folder").waitForExistence(timeout: 10), "the folder picker did not open")
    }

    /// Opens More, picks Sync to Watch, and checks the sheet names `title`
    /// and its song count. Cancels: nothing is synced in the UI suite.
    private func assertSyncToWatchSheet(title: String, songs: String) {
        button("More").waitToAppear().tap()
        let sync = button("Sync to Watch")
        XCTAssertTrue(sync.waitForExistence(timeout: 10), "the menu should offer Sync to Watch")
        sync.tap()
        XCTAssertTrue(app.navigationBars["Sync to Watch"].waitForExistence(timeout: 10), "the watch sheet did not open")
        XCTAssertTrue(app.staticTexts[title].firstMatch.exists, "the sheet should name what is synced")
        XCTAssertTrue(app.staticTexts[songs].firstMatch.exists, "the sheet should say how many songs go")
        XCTAssertFalse(app.switches["Photos"].exists, "Music syncs songs only")
        XCTAssertTrue(button("Start Syncing").isEnabled)
        button("Cancel").tap()
        XCTAssertTrue(app.navigationBars["Sync to Watch"].waitToDisappear())
    }

    func testStartingAWatchSyncShowsProgressAndCanBeRemoved() {
        openMusic("Albums")
        text("Small Hours").waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Small Hours"].waitForExistence(timeout: 10))
        button("More").waitToAppear().tap()
        button("Sync to Watch").waitToAppear().tap()
        button("Start Syncing").waitToAppear().tap()

        // The sheet stays up and says where the songs are.
        XCTAssertTrue(text("Downloading to this iPhone").waitForExistence(timeout: 10), "starting a sync should show progress")
        XCTAssertTrue(text("Preparing for Apple Watch").exists)
        XCTAssertTrue(app.staticTexts["0 of 3"].firstMatch.exists, "the steps should count the album's songs")
        XCTAssertTrue(text("Streetlamp").exists, "each song should be listed with where it stands")
        // It must still be there a few seconds on: it used to close itself.
        sleep(4)
        XCTAssertTrue(app.navigationBars["Sync to Watch"].exists, "the sheet should stay open while syncing")
        XCTAssertTrue(text("Downloading to this iPhone").exists)
        button("Done").tap()
        XCTAssertTrue(app.navigationBars["Sync to Watch"].waitToDisappear())

        // The menu now leads back to the status, where it can be removed.
        button("More").waitToAppear().tap()
        button("Watch Sync Status").waitToAppear().tap()
        XCTAssertTrue(text("Downloading to this iPhone").waitForExistence(timeout: 10))
        let remove = button("Remove from Watch")
        if !remove.isHittable { app.swipeUp() }
        remove.tap()
        XCTAssertTrue(app.navigationBars["Sync to Watch"].waitToDisappear())
        button("More").waitToAppear().tap()
        XCTAssertTrue(button("Sync to Watch").waitForExistence(timeout: 10), "removing it offers Sync to Watch again")
    }

    func testAnAlbumCanBeSyncedToTheWatch() {
        openMusic("Albums")
        text("Field Notes").waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Field Notes"].waitForExistence(timeout: 10))
        assertSyncToWatchSheet(title: "Field Notes", songs: "5 songs")
    }

    func testAnArtistCanBeSyncedToTheWatch() {
        openMusic("Artists")
        text("Harbor Lights").waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Harbor Lights"].waitForExistence(timeout: 10))
        assertSyncToWatchSheet(title: "Harbor Lights", songs: "9 songs")
    }

    func testAPlaylistCanBeSyncedToTheWatch() {
        openMusic("Playlists")
        text("Evening Drive").waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Evening Drive"].waitForExistence(timeout: 10))
        assertSyncToWatchSheet(title: "Evening Drive", songs: "6 songs")
    }

    func testASongCanBeAddedToAPlaylistFromItsMenu() {
        openMusic("Songs")
        let song = text("After Rain")
        XCTAssertTrue(song.waitForExistence(timeout: 10))
        song.press(forDuration: 1.2)
        let add = button("Add to Playlist")
        XCTAssertTrue(add.waitForExistence(timeout: 10), "the song's menu did not open")
        add.tap()
        let playlist = button("Evening Drive")
        XCTAssertTrue(playlist.waitForExistence(timeout: 10), "the playlist is not offered")
        playlist.tap()
        show("Playlists")
        XCTAssertTrue(text("7 songs").waitForExistence(timeout: 10), "the song was not added to the playlist")
    }
}
#endif
