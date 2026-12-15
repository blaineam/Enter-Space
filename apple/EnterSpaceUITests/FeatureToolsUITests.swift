//
//  FeatureToolsUITests.swift
//  EnterSpaceUITests
//
//  Space Inspector, Doppel and Time Portal over the demo tree.
//

#if os(iOS)
import XCTest

final class FeatureToolsUITests: ESUITestCase {

    func testSpaceInspectorRanksFoldersBySize() {
        launch("spaceinspector")
        XCTAssertTrue(text("59.46 GB total").waitForExistence(timeout: 45), "Space Inspector total missing")
        let rows: [(String, String, String)] = [("Movies", "53.76 GB", "90.4%"), ("TV Shows", "5.26 GB", "8.8%"),
                                                ("Downloads", "215 MB", "0.4%"), ("Documents", "22.9 MB", "0.0%")]
        for (name, size, pct) in rows {
            XCTAssertTrue(text(size).exists, "\(name) size \(size) missing")
            XCTAssertTrue(text(pct).exists, "\(name) share \(pct) missing")
        }
        // Largest first.
        XCTAssertLessThan(text("53.76 GB").frame.minY, text("5.26 GB").frame.minY)
        XCTAssertLessThan(text("5.26 GB").frame.minY, text("22.9 MB").frame.minY)
        XCTAssertTrue(button("Select").exists)
        button("Done").tap()
        XCTAssertTrue(text("59.46 GB total").waitToDisappear())
    }

    func testDoppelReportsDuplicateGroups() {
        launch("doppel")
        XCTAssertTrue(text("3 groups · 7 files").waitForExistence(timeout: 45))
        XCTAssertTrue(text("3.66 GB recoverable").exists)
        XCTAssertTrue(text("Duplicate Groups (3)").exists)
        XCTAssertTrue(text("Tidewater (2021).mkv +1 variant").exists)
        XCTAssertTrue(text("Sea Stack.jpg +1 variant").exists)
        XCTAssertTrue(text("Roadmap.pdf +1 variant").exists)
        XCTAssertTrue(button("Exact").isSelected)
        XCTAssertTrue(button("Visual").exists)
        XCTAssertTrue(button("Audio").exists)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'EXACT, Sea Stack.jpg'")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Sea Stack'")).count >= 2,
                      "group detail should list the duplicate copies")
    }

    func testTimePortalShowsSnapshotsAndDeletedFiles() {
        launch("timeportal")
        XCTAssertTrue(app.navigationBars["Time Portal"].waitForExistence(timeout: 45))
        XCTAssertTrue(text("5 snapshots").waitForExistence(timeout: 30))
        XCTAssertTrue(text("5 runs").exists)
        for f in ["Budget.xlsx", "Notes.txt", "notes.md", "readme.txt", "Roadmap.pdf"] {
            XCTAssertTrue(text(f).exists, "\(f) missing from the Time Portal listing")
        }
        XCTAssertGreaterThanOrEqual(app.staticTexts.matching(NSPredicate(format: "label == 'Deleted'")).count, 2)
        XCTAssertGreaterThanOrEqual(app.staticTexts.matching(NSPredicate(format: "label == 'Unchanged'")).count, 4)
        button("Done").tap()
        XCTAssertTrue(app.navigationBars["Time Portal"].waitToDisappear())
        XCTAssertTrue(text("Budget.xlsx").exists, "should land back in the /Documents listing")
    }

    func testSpaceInspectorFromTheMoreMenu() {
        launch("files")
        XCTAssertTrue(text("Movies").waitForExistence(timeout: 20))
        button("More").tap()
        button("Inspect Space Usage").waitToAppear().tap()
        XCTAssertTrue(text("59.46 GB total").waitForExistence(timeout: 45))
    }
}
#endif
