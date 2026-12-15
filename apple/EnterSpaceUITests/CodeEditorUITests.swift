//
//  CodeEditorUITests.swift
//  EnterSpaceUITests
//
//  Keystone multi-session editor on the demo Swift file.
//

#if os(iOS)
import XCTest

final class CodeEditorUITests: ESUITestCase {

    func testDemoFileOpensWithLineCountAndCursor() {
        launch("codeeditor")
        XCTAssertTrue(app.navigationBars["UsageBar.swift"].waitForExistence(timeout: 20))
        XCTAssertTrue(text("Lines: 44").waitForExistence(timeout: 20))
        XCTAssertTrue(text("Ln 1, Col 1").exists)
        XCTAssertTrue(button("Swift").exists, "language picker should show Swift")
        XCTAssertFalse(button("Save").isEnabled, "an unmodified file has nothing to save")
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }

    func testTypingMarksTheBufferDirty() {
        launch("codeeditor")
        XCTAssertTrue(text("Lines: 44").waitForExistence(timeout: 20))
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("// edited\n")
        XCTAssertTrue(button("Save").waitUntilHittable(5) && button("Save").isEnabled, "Save should enable after an edit")
        XCTAssertTrue(app.buttons["Undo"].isEnabled)
        XCTAssertTrue(text("Lines: 45").waitForExistence(timeout: 10))
    }

    func testToolbarSearchOpensFindBar() {
        launch("codeeditor")
        XCTAssertTrue(text("Lines: 44").waitForExistence(timeout: 20))
        app.buttons["Search"].firstMatch.tap()
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "placeholderValue CONTAINS[c] 'find' OR placeholderValue CONTAINS[c] 'search'")).firstMatch.waitForExistence(timeout: 10))
    }
}
#endif
