//
//  IPadLayoutUITests.swift
//  EnterSpaceUITests
//
//  iPad-only layout checks (regular size class, landscape). They skip on an
//  iPhone destination; ui-ipad runs them.
//

#if os(iOS)
import XCTest

final class IPadLayoutUITests: ESUITestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ESUITestApp.isPad, "iPad-only layout test")
    }

    override func tearDownWithError() throws {
        XCUIDevice.shared.orientation = .portrait
        try super.tearDownWithError()
    }

    func testLandscapeStorageListShowsEveryRemoteFullWidth() {
        XCUIDevice.shared.orientation = .landscapeLeft
        launch()
        openStorageTab()
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(window.width, window.height, "expected a landscape window")
        for r in ESUITestApp.demoRemotes {
            let row = app.buttons["storage.row.\(r)"]
            XCTAssertTrue(row.exists, "\(r) missing in landscape")
            XCTAssertTrue(row.isHittable)
        }
        // Rows use the regular-width layout, not a phone-width column.
        XCTAssertGreaterThan(app.buttons["storage.row.Home NAS"].frame.width, window.width * 0.5)
    }

    func testLandscapeFileBrowserListsFoldersAndDrillsIn() {
        XCUIDevice.shared.orientation = .landscapeLeft
        launch("files")
        XCTAssertTrue(app.navigationBars["Home NAS"].waitForExistence(timeout: 20))
        for f in ESUITestApp.demoRootFolders { XCTAssertTrue(text(f).waitForExistence(timeout: 20), "\(f) missing") }
        text("Photos").tap()
        XCTAssertTrue(text("Orbital Aurora.jpg").waitForExistence(timeout: 20))
        XCTAssertTrue(text("Wildflower Hill.jpg").isHittable, "the whole Photos listing should fit a landscape iPad")
    }

    func testSettingsPresentsAsAFormSheetOverTheRoot() {
        launch()
        app.buttons["header.settings"].waitToAppear(20).tap()
        let bar = app.navigationBars["Settings"]
        XCTAssertTrue(bar.waitForExistence(timeout: 20))
        let window = app.windows.firstMatch.frame
        XCTAssertLessThan(bar.frame.width, window.width, "Settings should be a centered sheet on iPad, not full width")
        bar.buttons["Done"].tap()
        XCTAssertTrue(bar.waitToDisappear())
    }
}
#endif
