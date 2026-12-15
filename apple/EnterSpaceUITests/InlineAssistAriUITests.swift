//
//  InlineAssistAriUITests.swift
//  EnterSpaceUITests
//
//  ⌘I in the code editor, end to end through a real Ari: select a line, press
//  ⌘I, describe the change, wait for the proposal, Accept, and read the buffer.
//  The model behind Ari is the Soren ari-assist stub (uppercases the selection),
//  so the expected text is exact.
//
//  Runs only in the Soren `ari-assist` suite (macOS QA VM), which starts Ari +
//  the stub and passes ES_ARI_QA_ENDPOINT / ES_ARI_QA_TOKEN / ES_ARI_QA_MODEL
//  to the runner; skips everywhere else. The app receives Ari's token through
//  ES_UITEST_ARI_TOKEN (a DEBUG, -UITestMode-only seam in EditorAssistSettings).
//

#if os(macOS)
import XCTest

final class InlineAssistAriUITests: MacUITestCase {

    private struct QA { let endpoint: String; let token: String; let model: String }

    private func qa() throws -> QA {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["ES_ARI_QA_ENDPOINT"], !endpoint.isEmpty,
              let token = env["ES_ARI_QA_TOKEN"], !token.isEmpty else {
            throw XCTSkip("Ari QA endpoint not configured (ES_ARI_QA_ENDPOINT / ES_ARI_QA_TOKEN) — run the Soren ari-assist suite")
        }
        return QA(endpoint: endpoint, token: token, model: env["ES_ARI_QA_MODEL"] ?? "")
    }

    func testCommandIRewritesTheSelectionThroughAri() throws {
        let qa = try qa()
        // The demo file is served by a demo remote, so remote files must be allowed.
        launch("codeeditor", [
            "-editorAssist.provider", "ari",
            "-editorAssist.ariEndpoint", qa.endpoint,
            "-editorAssist.ariModel", qa.model,
            "-editorAssist.allowRemoteFiles", "YES",
        ], env: ["ES_UITEST_ARI_TOKEN": qa.token])

        let win = window("text-editor-window")
        XCTAssertTrue(win.waitForExistence(timeout: 45), "editor window never opened")
        XCTAssertTrue(mtext("Lines: 44").waitForExistence(timeout: 20), "demo file not loaded")
        let editor = win.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10), "no text view in the editor window")
        XCTAssertTrue((editor.value as? String)?.contains("//  UsageBar.swift") == true, "buffer should hold the demo file")

        // Select line 2 ("//  UsageBar.swift"): document start, down one line, shift-select to the end of the line.
        editor.click()
        editor.typeKey(.upArrow, modifierFlags: .command)
        editor.typeKey(.downArrow, modifierFlags: [])
        editor.typeKey(.rightArrow, modifierFlags: [.command, .shift])

        // ⌘I → the prompt bar under the toolbar.
        editor.typeKey("i", modifierFlags: .command)
        let prompt = win.textFields.matching(NSPredicate(format: "placeholderValue CONTAINS[c] 'Describe the change'")).firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 10), "⌘I did not open the Inline Assist bar")
        prompt.click()
        prompt.typeText("shout this line")
        let go = win.buttons["Go"].firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: 5))
        go.click()

        // Enter Space → Ari → stub → Ari → Enter Space; Keystone shows the proposal with Accept / Reject / Try Again.
        let accept = win.buttons["Accept"].firstMatch
        let failed = win.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'did not answer' OR value CONTAINS[c] 'did not answer' OR label CONTAINS[c] 'Paste Ari' OR value CONTAINS[c] 'Paste Ari'")).firstMatch
        let outcome = XCTWaiter().wait(for: [
            XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true"), object: accept),
        ], timeout: 90)
        if outcome != .completed {
            XCTFail("no proposal within 90s; error shown: \(failed.exists ? (failed.label.isEmpty ? String(describing: failed.value) : failed.label) : "none")")
            return
        }
        XCTAssertTrue(mtext("Review the proposed change").exists)
        var text = (editor.value as? String) ?? ""
        XCTAssertTrue(text.contains("//  USAGEBAR.SWIFT"), "proposal not in the buffer: \(text.prefix(120))")
        XCTAssertFalse(text.contains("//  UsageBar.swift"), "the original line should have been replaced")

        accept.click()
        XCTAssertTrue(accept.waitToDisappear(10), "the review bar should close on Accept")
        text = (editor.value as? String) ?? ""
        XCTAssertTrue(text.contains("//  USAGEBAR.SWIFT"), "accepted text did not survive: \(text.prefix(120))")
        XCTAssertTrue(text.contains("//  Enter Space"), "the rest of the file must be untouched")
        XCTAssertTrue(mtext("Lines: 44").exists, "line count must not change")
        XCTAssertTrue(win.buttons["Undo"].isEnabled, "an accepted proposal is an undoable edit")
    }
}
#endif
