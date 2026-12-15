//
//  MarkdownRendererTests.swift
//  EnterSpaceTests
//
//  The Markdown preview renders README-style files to a self-contained HTML
//  page. Pins every block form (headings, lists, quotes, rules, fenced code,
//  GFM tables with alignment) and the inline forms, and that text from the
//  file can never inject markup into the page.
//

import XCTest
@testable import EnterSpace

final class MarkdownRendererTests: XCTestCase {

    private func body(_ md: String, title: String = "Doc") -> String {
        let html = MarkdownRenderer.renderToHTML(md, title: title)
        guard let start = html.range(of: "<body>\n"), let end = html.range(of: "\n</body>") else {
            XCTFail("no body in rendered page"); return ""
        }
        return String(html[start.upperBound..<end.lowerBound])
    }

    func testRecognisesMarkdownExtensionsCaseInsensitively() {
        for name in ["README.md", "notes.MARKDOWN", "a.mdown", "b.mkd"] {
            XCTAssertTrue(MarkdownRenderer.isMarkdown(name), name)
        }
        for name in ["README", "notes.txt", "md", "a.md.zip"] {
            XCTAssertFalse(MarkdownRenderer.isMarkdown(name), name)
        }
    }

    func testHeadingsAllSixLevels() {
        let out = body("# One\n## Two\n### Three\n#### Four\n##### Five\n###### Six")
        for level in 1...6 {
            XCTAssertTrue(out.contains("<h\(level)>"), "missing h\(level) in \(out)")
        }
        XCTAssertTrue(out.contains("<h1>One</h1>"))
        XCTAssertTrue(out.contains("<h6>Six</h6>"))
    }

    func testParagraphLinesJoinAndBlankLineSplits() {
        let out = body("first line\nsecond line\n\nnew para")
        XCTAssertTrue(out.contains("<p>first line second line</p>"))
        XCTAssertTrue(out.contains("<p>new para</p>"))
    }

    func testUnorderedAndOrderedListsSwitchCleanly() {
        let out = body("- apple\n* banana\n+ cherry\n1. one\n2. two\n\ntext")
        XCTAssertTrue(out.contains("<ul>\n<li>apple</li>\n<li>banana</li>\n<li>cherry</li>\n</ul>"), out)
        XCTAssertTrue(out.contains("<ol>\n<li>one</li>\n<li>two</li>\n</ol>"), out)
        XCTAssertTrue(out.contains("<p>text</p>"))
    }

    func testQuotesAndRules() {
        let out = body("> quoted *word*\n---\n***\n___")
        XCTAssertTrue(out.contains("<blockquote><p>quoted <em>word</em></p></blockquote>"))
        XCTAssertEqual(out.components(separatedBy: "<hr/>").count - 1, 3)
    }

    func testFencedCodeIsEscapedAndKeepsLanguage() {
        let out = body("```swift\nlet a = 1 < 2 && b > c\n```")
        XCTAssertTrue(out.contains("<pre><code class=\"lang-swift\">let a = 1 &lt; 2 &amp;&amp; b &gt; c</code></pre>"), out)
    }

    func testUnterminatedFenceStillRendersEscapedCode() {
        let out = body("```\n<b>bold</b> & more")
        XCTAssertTrue(out.contains("<pre><code>"), out)
        XCTAssertFalse(out.contains("<b>bold</b>"), "raw markup must not survive an unterminated fence")
        XCTAssertTrue(out.contains("&lt;b&gt;bold&lt;/b&gt; &amp; more"), out)
    }

    func testInlineFormatting() {
        let out = body("**bold** and *em* and `code <x>` and [site](https://example.com) and ![pic](a.png)")
        XCTAssertTrue(out.contains("<strong>bold</strong>"))
        XCTAssertTrue(out.contains("<em>em</em>"))
        XCTAssertTrue(out.contains("<code>code &lt;x&gt;</code>"))
        XCTAssertTrue(out.contains("<a href=\"https://example.com\">site</a>"))
        XCTAssertTrue(out.contains("<img src=\"a.png\" alt=\"pic\"/>"))
    }

    func testBadgeWrappedInLink() {
        let out = body("[![CI](https://img.example/badge.svg)](https://ci.example)")
        XCTAssertTrue(out.contains("<a href=\"https://ci.example\"><img src=\"https://img.example/badge.svg\" alt=\"CI\"/></a>"), out)
    }

    func testTablesWithAlignment() {
        let md = """
        | Name | Size | Kind |
        |:-----|-----:|:----:|
        | a.txt | 1 KB | text |
        | b.png | 2 MB | image |
        after
        """
        let out = body(md)
        XCTAssertTrue(out.contains("<th style=\"text-align:left\">Name</th>"), out)
        XCTAssertTrue(out.contains("<th style=\"text-align:right\">Size</th>"))
        XCTAssertTrue(out.contains("<th style=\"text-align:center\">Kind</th>"))
        XCTAssertTrue(out.contains("<td style=\"text-align:right\">2 MB</td>"))
        XCTAssertEqual(out.components(separatedBy: "<tr>").count - 1, 3, "header + two body rows")
        XCTAssertTrue(out.contains("</tbody></table>\n<p>after</p>"))
    }

    func testPipeWithoutSeparatorIsJustText() {
        let out = body("a | b\nnot a separator")
        XCTAssertFalse(out.contains("<table>"))
        XCTAssertTrue(out.contains("<p>a | b not a separator</p>"))
    }

    func testBodyTextCannotInjectMarkup() {
        let out = body("<script>alert(1)</script> & stuff")
        XCTAssertFalse(out.contains("<script>"))
        XCTAssertTrue(out.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; stuff"))
    }

    /// The title is the FILE NAME, which on most remotes may contain `<`, `>`
    /// and `&`. It must be escaped like any other text from the file.
    func testTitleFromAFileNameIsEscaped() {
        let html = MarkdownRenderer.renderToHTML("x", title: "</title><script>alert(1)</script> & notes.md")
        XCTAssertTrue(html.contains("<title>&lt;/title&gt;&lt;script&gt;alert(1)&lt;/script&gt; &amp; notes.md</title>"), html)
        XCTAssertFalse(html.contains("<script>"))
    }

    func testPageShellIsSelfContained() {
        let html = MarkdownRenderer.renderToHTML("# Hi", title: "README.md")
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE html>"))
        XCTAssertTrue(html.contains("<title>README.md</title>"))
        XCTAssertTrue(html.contains("prefers-color-scheme: dark"))
        XCTAssertFalse(html.contains("<link "), "no external stylesheets")
        XCTAssertFalse(html.contains("<script"), "no scripts")
    }
}
