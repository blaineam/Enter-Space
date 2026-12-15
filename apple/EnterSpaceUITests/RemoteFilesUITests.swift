//
//  RemoteFilesUITests.swift
//  EnterSpaceUITests
//
//  The remote file browser over the demo "Home NAS" tree (served by the RC
//  interception, no network): navigation, sizes, search, Get Info, selection
//  and the More menu.
//

#if os(iOS)
import XCTest

final class RemoteFilesUITests: ESUITestCase {

    private func openHomeNAS() {
        launch("files")
        XCTAssertTrue(app.navigationBars["Home NAS"].waitForExistence(timeout: 20))
        XCTAssertTrue(text("Movies").waitForExistence(timeout: 30))
    }

    private func openMovies() {
        openHomeNAS()
        text("Movies").tap()
        XCTAssertTrue(text("Golden Fields.mkv").waitForExistence(timeout: 30))
    }

    func testRootListsTheSixDemoFolders() {
        openHomeNAS()
        for f in ESUITestApp.demoRootFolders {
            XCTAssertTrue(text(f).exists, "root folder \(f) missing")
        }
    }

    func testDrillingIntoMoviesShowsTwelveFilesWithSizes() {
        openMovies()
        let expected = ["Deadline (2023).mkv": "• 3.64 GB", "First Light.mp4": "• 5.32 GB",
                        "Golden Fields.mkv": "• 1.4 GB", "Orbit (2025).mp4": "• 6.44 GB",
                        "Tidewater (2021).mp4": "• 7.56 GB"]
        for (name, size) in expected {
            XCTAssertTrue(text(name).exists, "\(name) missing")
            XCTAssertTrue(text(size).exists, "size \(size) missing")
        }
        let movies = app.staticTexts.matching(NSPredicate(format: "label ENDSWITH '.mkv' OR label ENDSWITH '.mp4'"))
        XCTAssertEqual(movies.count, 12)
        // Breadcrumb back to the root.
        button("Root").tap()
        XCTAssertTrue(text("TV Shows").waitForExistence(timeout: 20))
        XCTAssertTrue(text("Golden Fields.mkv").waitToDisappear())
    }

    func testSearchFindsMatchingFiles() {
        openMovies()
        let search = app.searchFields["Search files"]
        search.tap()
        search.typeText("Orbit")
        XCTAssertTrue(text("Orbit (2025).mp4").waitForExistence(timeout: 20))
        XCTAssertTrue(text("Golden Fields.mkv").waitToDisappear(10), "search did not filter the listing")
    }

    func testGetInfoShowsNameAndKind() {
        openMovies()
        text("Golden Fields.mkv").press(forDuration: 1.2)
        let info = button("Get Info")
        XCTAssertTrue(info.waitForExistence(timeout: 10))
        XCTAssertTrue(button("Keep Offline").exists)
        XCTAssertTrue(button("Delete").exists)
        info.tap()
        XCTAssertTrue(app.navigationBars["Get Info"].waitForExistence(timeout: 20))
        // iPad presents Get Info as a medium-detent sheet: expand it.
        let grabber = app.buttons["Sheet Grabber"].firstMatch
        if grabber.exists, (grabber.value as? String) == "Collapsed" { grabber.tap() }
        reveal(text("video/x-matroska"))
        XCTAssertTrue(text("Name").exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == 'Golden Fields.mkv'")).count >= 1)
        XCTAssertTrue(text("Kind").exists)
    }

    func testSelectModeShowsSelectionControlsAndExits() {
        openMovies()
        button("More").tap()
        let select = button("Select")
        XCTAssertTrue(select.waitForExistence(timeout: 10))
        XCTAssertTrue(button("Refresh").exists || button("Loading...").exists)
        XCTAssertTrue(button("New Folder").exists)
        select.tap()
        let circles = app.buttons.matching(identifier: "circle")
        XCTAssertTrue(circles.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(circles.count, 12, "every file should get a selection circle")
        circles.element(boundBy: 0).tap()
        XCTAssertTrue(text("1 item selected").waitForExistence(timeout: 10) || text("1 selected").exists)
        app.navigationBars["Home NAS"].buttons["Close"].tap()
        XCTAssertTrue(circles.firstMatch.waitToDisappear())
    }

    func testMoreMenuOffersSortAndTools() {
        openHomeNAS()
        button("More").tap()
        XCTAssertTrue(button("Inspect Space Usage").waitForExistence(timeout: 10))
        XCTAssertTrue(button("Find Duplicates with Doppel").exists)
        let sort = button("Sort By")
        // On the iPhone the menu is taller than the screen and scrolls;
        // Sort By can start below its visible part.
        if !sort.waitUntilHittable(5) { button("New Folder").swipeUp(velocity: .slow) }
        XCTAssertTrue(sort.waitUntilHittable(), "Sort By not ready")
        sort.tap()
        // A tap that lands while the menu is still animating open can be
        // dropped (seen on the iPad); retry once if the submenu is not up.
        if !button("Name").waitForExistence(timeout: 3), sort.exists, sort.isHittable { sort.tap() }
        XCTAssertTrue(button("Name").waitForExistence(timeout: 10))
        XCTAssertTrue(button("Date").exists)
        XCTAssertTrue(button("Size").exists)
    }

    func testOpeningAFolderFromStorageBrowsesTheRemote() {
        launch()
        openStorageTab()
        app.buttons["storage.row.Media Library"].tap()
        XCTAssertTrue(app.navigationBars["Media Library"].waitForExistence(timeout: 30))
        XCTAssertTrue(text("Photos").waitForExistence(timeout: 20))
        text("Photos").tap()
        XCTAssertTrue(text("Orbital Aurora.jpg").waitForExistence(timeout: 20))
        XCTAssertTrue(text("• 4.7 MB").exists)
    }
}
#endif
