//
//  MarkdownPreviewTitleEscapeTests.swift
//  EnterSpaceTests
//
//  The Markdown preview page embeds the file name in its <title>. A file name
//  is attacker-controllable (a synced remote can hold any name), and the
//  preview WebView runs scripts, so the title must be HTML-escaped.
//

import XCTest
@testable import EnterSpace

@MainActor
final class MarkdownPreviewTitleEscapeTests: XCTestCase {

    func testTitleIsHTMLEscaped() {
        let html = CodeEditorView.renderMarkdownToHTML("# hi", title: "</title><script>alert(1)</script>.md")
        XCTAssertFalse(html.contains("<script>alert(1)</script>"), "a hostile file name must not inject markup")
        XCTAssertTrue(html.contains("<title>&lt;/title&gt;&lt;script&gt;alert(1)&lt;/script&gt;.md</title>"))
        let amp = CodeEditorView.renderMarkdownToHTML("x", title: "R&D notes.md")
        XCTAssertTrue(amp.contains("<title>R&amp;D notes.md</title>"))
    }
}
