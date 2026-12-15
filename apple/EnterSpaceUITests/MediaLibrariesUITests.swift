//
//  MediaLibrariesUITests.swift
//  EnterSpaceUITests
//
//  Theater, Photos Library and the media gallery on demo data. Nothing is
//  streamed: the assertions stop at the library / detail surfaces.
//

#if os(iOS)
import XCTest

final class MediaLibrariesUITests: ESUITestCase {

    func testTheaterShowsHeroAndShelves() {
        launch("theater")
        XCTAssertTrue(app.navigationBars["Theater"].waitForExistence(timeout: 20))
        XCTAssertTrue(text("Continue Watching").waitForExistence(timeout: 30))
        XCTAssertTrue(text("Suggested for You").exists)
        XCTAssertTrue(text("Recently Added").exists || text("Recently Added").waitForExistence(timeout: 2))
        for movie in ["Metropolis, 1927", "Sherlock Holmes, 1954", "Charade, 1963"] {
            XCTAssertTrue(button(movie).exists, "\(movie) poster missing")
        }
        XCTAssertTrue(button("Sources").exists)
        XCTAssertTrue(button("Rescan").exists)
    }

    func testTheaterHeroOpensDetails() {
        launch("theater")
        let hero = app.buttons.matching(NSPredicate(format: "label ENDSWITH 'View Details'")).firstMatch
        XCTAssertTrue(hero.waitForExistence(timeout: 20))
        let title = hero.label.components(separatedBy: ",").first ?? ""
        hero.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Play' OR label CONTAINS[c] 'Resume'")).firstMatch.waitForExistence(timeout: 20),
                      "detail page for \(title) has no play control")
        XCTAssertTrue(text(title).exists)
    }

    func testTheaterOpensFromTheHomeCard() {
        launch()
        tab("Home")
        button("Theater").waitToAppear().tap()
        XCTAssertTrue(app.navigationBars["Theater"].waitForExistence(timeout: 30))
        app.navigationBars["Theater"].buttons["Done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Theater"].waitToDisappear())
    }

    func testPhotosTimelineShowsDaysAndZoomLevels() {
        launch("photos")
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 20))
        XCTAssertTrue(text("Monday, Jun 15, 2026").waitForExistence(timeout: 30))
        XCTAssertTrue(text("Sunday, Jun 14, 2026").exists)
        for b in ["Years", "Months", "Days"] { XCTAssertTrue(button(b).exists, "\(b) zoom missing") }
        XCTAssertTrue(app.searchFields["Places, dates, kinds, albums"].exists)
        button("Years").tap()
        XCTAssertTrue(text("2024").waitForExistence(timeout: 10))
    }

    func testPhotosSidebarListsMediaTypesAndAlbums() {
        launch("photos")
        // iPhone: a stack with a back button; iPad: a split view sidebar.
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 20))
        let sidebar = app.navigationBars["Library"].buttons["Show Sidebar"]
        if ESUITestApp.isPad && sidebar.exists {
            sidebar.tap()
        } else {
            app.navigationBars["Library"].buttons["BackButton"].tap()
            XCTAssertTrue(app.navigationBars["Photos"].waitForExistence(timeout: 20))
        }
        for t in ["Timeline", "Places", "Favorites", "Videos", "Live Photos", "Screenshots", "Albums"] {
            XCTAssertTrue(text(t).waitForExistence(timeout: 10), "sidebar entry \(t) missing")
        }
        text("Videos").tap()
        XCTAssertTrue(app.navigationBars["Videos"].waitForExistence(timeout: 20))
    }

    func testGalleryOpensOnTheDemoPhotoAndSwipesToTheNext() {
        launch("gallery")
        let slide = app.descendants(matching: .any).matching(NSPredicate(format: "identifier CONTAINS 'Orbital Aurora.jpg'")).firstMatch
        XCTAssertTrue(slide.waitForExistence(timeout: 25), "gallery did not open on Orbital Aurora.jpg")
        app.swipeLeft()
        let next = app.descendants(matching: .any).matching(NSPredicate(format: "identifier CONTAINS 'sca.slideshow' AND NOT (identifier CONTAINS 'Orbital Aurora')")).firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 20), "swiping did not advance to another photo")
    }
}
#endif
