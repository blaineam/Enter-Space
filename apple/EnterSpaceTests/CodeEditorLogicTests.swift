//
//  CodeEditorLogicTests.swift
//  EnterSpaceTests
//
//  The code editor's non-UI logic: the window target value, the Markdown
//  preview renderer, rclone alias resolution for HTML preview, the JSON
//  language guard, and DraftManager's file naming and save/find/load/delete
//  cycle. Draft files are written under unique temp-file identities and
//  removed again; the shared drafts folder is never swept or re-encrypted.
//

import XCTest
import CryptoKit
import Keystone
@testable import EnterSpace

// MARK: - Target

@MainActor
final class CodeEditorTargetTests: XCTestCase {

    func testLocalAndRemoteFactories() {
        let url = URL(fileURLWithPath: "/tmp/a.swift")
        let local = CodeEditorTarget.local(url)
        XCTAssertFalse(local.isRemote)
        XCTAssertEqual(local.fileURL, url)
        XCTAssertNil(local.remoteName)
        XCTAssertNil(local.remotePath)
        let remote = CodeEditorTarget.remote(name: "nas", path: "/etc/conf")
        XCTAssertTrue(remote.isRemote)
        XCTAssertNil(remote.fileURL)
        XCTAssertEqual(remote.remoteName, "nas")
        XCTAssertEqual(remote.remotePath, "/etc/conf")
        XCTAssertNotEqual(local, remote)
    }

    func testTargetsAreHashableAndCodable() throws {
        let t = CodeEditorTarget.remote(name: "nas", path: "/a/b.txt")
        let back = try JSONDecoder().decode(CodeEditorTarget.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(back, t)
        XCTAssertEqual(Set([t, back, .local(URL(fileURLWithPath: "/x"))]).count, 2)
    }
}

// MARK: - Remote-or-mirror routing

@MainActor
final class CodeEditorRoutingTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("route-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "<html/>".write(to: root.appendingPathComponent("sub/a.html"), atomically: true, encoding: .utf8)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testAliasRemotesOpenAsLocalFilesWhenThePathExists() {
        let hit = CodeEditorTarget.remoteOrMirror(name: "site", path: "/sub/a.html",
                                                  aliasRoot: { $0 == "site" ? self.root.path : nil }, mirrorFor: { _, _ in nil })
        XCTAssertEqual(hit, .local(root.appendingPathComponent("sub/a.html")))
        let trailing = CodeEditorTarget.remoteOrMirror(name: "site", path: "sub/a.html",
                                                       aliasRoot: { _ in self.root.path + "/" }, mirrorFor: { _, _ in nil })
        XCTAssertEqual(trailing, hit)
        let prefixed = CodeEditorTarget.remoteOrMirror(name: "site", path: "/site/sub/a.html",
                                                       aliasRoot: { _ in self.root.path }, mirrorFor: { _, _ in nil })
        XCTAssertEqual(prefixed, hit, "an alias name prepended by a path builder is stripped")
        let atRoot = CodeEditorTarget.remoteOrMirror(name: "site", path: "/",
                                                     aliasRoot: { _ in self.root.path }, mirrorFor: { _, _ in nil })
        XCTAssertEqual(atRoot, .local(root))
    }

    func testAliasWithAMissingFileFallsThroughToTheRemote() {
        let target = CodeEditorTarget.remoteOrMirror(name: "site", path: "/sub/missing.html",
                                                     aliasRoot: { _ in self.root.path }, mirrorFor: { _, _ in nil })
        XCTAssertEqual(target, .remote(name: "site", path: "/sub/missing.html"))
        let unknown = CodeEditorTarget.remoteOrMirror(name: "other", path: "/x.txt", aliasRoot: { _ in nil }, mirrorFor: { _, _ in nil })
        XCTAssertEqual(unknown, .remote(name: "other", path: "/x.txt"))
    }

    func testGitMirrorsRouteToTheirLocalFolder() {
        let local = root.appendingPathComponent("mirror", isDirectory: true)
        let mirror = GitMirror(remoteName: "nas", remoteFolder: "/Docs/proj/", localFolderURL: local)
        var asked: [(String, String)] = []
        let target = CodeEditorTarget.remoteOrMirror(name: "nas", path: "/Docs/proj/src/main.swift",
                                                     aliasRoot: { _ in nil },
                                                     mirrorFor: { asked.append(($0, $1)); return mirror })
        XCTAssertEqual(target, .local(local.appendingPathComponent("src/main.swift")))
        XCTAssertEqual(asked.first?.0, "nas")
        XCTAssertEqual(asked.first?.1, "Docs/proj/src", "the lookup is by the file's parent folder")

        let whole = GitMirror(remoteName: "nas", remoteFolder: "", localFolderURL: local)
        let rootFile = CodeEditorTarget.remoteOrMirror(name: "nas", path: "/todo.txt", aliasRoot: { _ in nil }, mirrorFor: { _, _ in whole })
        XCTAssertEqual(rootFile, .local(local.appendingPathComponent("todo.txt")))
    }
}

// MARK: - Markdown preview

@MainActor
final class MarkdownPreviewRenderTests: XCTestCase {

    private func html(_ markdown: String, title: String = "doc.md") -> String {
        CodeEditorView.renderMarkdownToHTML(markdown, title: title)
    }

    func testShellCarriesTitleDarkModeCSSAndBody() {
        let page = html("hello")
        XCTAssertTrue(page.hasPrefix("<!DOCTYPE html>"))
        XCTAssertTrue(page.contains("<title>doc.md</title>"))
        XCTAssertTrue(page.contains("prefers-color-scheme: dark"))
        XCTAssertTrue(page.contains("<p>hello</p>"))
        XCTAssertTrue(page.contains("</body>"))
    }

    func testHeadingsUpToLevelSixAndSevenHashesAreText() {
        for level in 1...6 {
            let hashes = String(repeating: "#", count: level)
            XCTAssertTrue(html("\(hashes) Title \(level)").contains("<h\(level)>Title \(level)</h\(level)>"), "h\(level)")
        }
        let seven = html("####### nope")
        XCTAssertFalse(seven.contains("<h7>"))
        XCTAssertTrue(seven.contains("<p>####### nope</p>"))
    }

    func testInlineStylesLinksImagesAndEscaping() {
        let out = CodeEditorView.applyInlineMarkdown("a **b** *i* `c<d>` & [t](http://u) ![alt](s.png)")
        XCTAssertTrue(out.contains("<strong>b</strong>"), out)
        XCTAssertTrue(out.contains("<em>i</em>"), out)
        XCTAssertTrue(out.contains("<code>c&lt;d&gt;</code>"), out)
        XCTAssertTrue(out.contains("&amp;"), out)
        XCTAssertTrue(out.contains("<a href=\"http://u\">t</a>"), out)
        XCTAssertTrue(out.contains("<img src=\"s.png\" alt=\"alt\"/>"), out)
        let badge = CodeEditorView.applyInlineMarkdown("[![build](https://x/s.svg)](https://x/ci)")
        XCTAssertEqual(badge, "<a href=\"https://x/ci\"><img src=\"https://x/s.svg\" alt=\"build\"/></a>")
        XCTAssertEqual(CodeEditorView.applyInlineMarkdown("<script>alert(1)</script>"),
                       "&lt;script&gt;alert(1)&lt;/script&gt;", "raw HTML in markdown is escaped, never passed through")
    }

    func testParagraphsJoinConsecutiveLinesAndBlankLinesSplit() {
        let out = html("line one\nline two\n\nsecond para")
        XCTAssertTrue(out.contains("<p>line one line two</p>"), out)
        XCTAssertTrue(out.contains("<p>second para</p>"), out)
    }

    func testListsSwitchKindAndCloseOnBlankLines() {
        let out = html("- a\n* b\n+ c\n1. one\n2. two\n\nafter")
        XCTAssertTrue(out.contains("<ul>\n<li>a</li>\n<li>b</li>\n<li>c</li>\n</ul>\n<ol>\n<li>one</li>\n<li>two</li>\n</ol>\n"), out)
        XCTAssertTrue(out.contains("<p>after</p>"))
    }

    func testBlockquoteAndHorizontalRules() {
        let out = html("> quoted *text*\n\n---\n***\n___")
        XCTAssertTrue(out.contains("<blockquote><p>quoted <em>text</em></p></blockquote>"), out)
        XCTAssertEqual(out.components(separatedBy: "<hr/>").count - 1, 3)
    }

    func testFencedCodeIsEscapedAndNotInterpreted() {
        let out = html("before\n```swift\nlet a = 1 < 2 && **x**\n```\nafter")
        XCTAssertTrue(out.contains("<pre><code class=\"lang-swift\">let a = 1 &lt; 2 &amp;&amp; **x**</code></pre>"), out)
        XCTAssertTrue(out.contains("<p>before</p>"))
        XCTAssertTrue(out.contains("<p>after</p>"))
    }

    func testUnterminatedFenceIsStillEmitted() {
        let out = html("```\nunfinished <b>")
        XCTAssertTrue(out.contains("<pre><code>unfinished &lt;b></code></pre>"), out)
    }

    func testTablesHonorAlignmentAndEndAtANonPipeLine() {
        let out = html("| A | B | C |\n|:--|:-:|--:|\n| 1 | 2 | 3 |\n| x | y | z |\n\nafter")
        XCTAssertTrue(out.contains("<th style=\"text-align:left\">A</th>"), out)
        XCTAssertTrue(out.contains("<th style=\"text-align:center\">B</th>"), out)
        XCTAssertTrue(out.contains("<th style=\"text-align:right\">C</th>"), out)
        XCTAssertTrue(out.contains("<td style=\"text-align:right\">3</td>"), out)
        XCTAssertEqual(out.components(separatedBy: "<tr>").count - 1, 3, "header + two body rows")
        XCTAssertTrue(out.contains("<p>after</p>"))
        let plain = html("A | B\n--|--\n1 | 2")
        XCTAssertTrue(plain.contains("<th>A</th><th>B</th>"), plain)
    }

    func testAPipeWithoutASeparatorIsJustText() {
        let out = html("a | b\nnot a separator")
        XCTAssertFalse(out.contains("<table>"))
        XCTAssertTrue(out.contains("<p>a | b not a separator</p>"), out)
    }
}

// MARK: - Alias resolution

@MainActor
final class EditorAliasResolutionTests: XCTestCase {

    func testPathInsideAnAliasResolvesToTheRemoteRelativePath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("alias-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = """
        [site]
        type = alias
        remote = \(root.path)

        [inner]
        type = alias
        remote = "\(root.appendingPathComponent("sub").path)"

        [cloud]
        type = s3
        remote = bucket:path

        [colon]
        type = alias
        remote = other:thing
        """
        let page = root.appendingPathComponent("index.html").path
        try "<html></html>".write(toFile: page, atomically: true, encoding: .utf8)
        try "body{}".write(to: root.appendingPathComponent("sub/deeper/x.css"), atomically: true, encoding: .utf8)
        let hit = CodeEditorView.aliasRemoteForLocalPath(page, config: config)
        XCTAssertEqual(hit?.alias, "site")
        XCTAssertEqual(hit?.relativePath, "index.html")
        let deep = CodeEditorView.aliasRemoteForLocalPath(root.appendingPathComponent("sub/deeper/x.css").path, config: config)
        XCTAssertEqual(deep?.alias, "inner", "the alias with the longest matching root wins")
        XCTAssertEqual(deep?.relativePath, "deeper/x.css")
        let atRoot = CodeEditorView.aliasRemoteForLocalPath(root.path, config: config)
        XCTAssertEqual(atRoot?.alias, "site")
        XCTAssertEqual(atRoot?.relativePath, "")
        XCTAssertNil(CodeEditorView.aliasRemoteForLocalPath("/definitely/elsewhere/file.html", config: config))
    }

    func testTildeRootsAndEmptyConfigs() {
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #else
        let home = NSHomeDirectory()
        #endif
        let config = "[mine]\ntype = alias\nremote = ~/Sites/blog\n"
        let hit = CodeEditorView.aliasRemoteForLocalPath(home + "/Sites/blog/posts/a.html", config: config)
        XCTAssertEqual(hit?.alias, "mine")
        XCTAssertEqual(hit?.relativePath, "posts/a.html")
        XCTAssertNil(CodeEditorView.aliasRemoteForLocalPath(home + "/Sites/blogger/a.html", config: config),
                     "a sibling that merely shares the prefix is not inside the alias")
        XCTAssertNil(CodeEditorView.aliasRemoteForLocalPath("/tmp/x", config: ""))
        XCTAssertNil(CodeEditorView.aliasRemoteForLocalPath("/tmp/x", config: "type = alias\nremote = /tmp\n"),
                     "keys before any [section] are ignored")
    }
}

// MARK: - JSON language guard

@MainActor
final class EditorLanguageGuardTests: XCTestCase {

    private func check(_ lang: KeystoneLanguage, _ content: String) -> KeystoneLanguage {
        CodeEditorView.languageAfterValidating(lang, content: content)
    }

    func testOnlyJSONIsValidated() {
        XCTAssertEqual(check(.swift, "not json at all"), .swift)
        XCTAssertEqual(check(.plainText, "{"), .plainText)
    }

    func testJSONThatDoesNotLookLikeJSONFallsBackToPlainText() {
        XCTAssertEqual(check(.json, "{\"a\": 1}"), .json)
        XCTAssertEqual(check(.json, "  \n[1, 2]"), .json)
        XCTAssertEqual(check(.json, ""), .json, "empty keeps the detected language")
        XCTAssertEqual(check(.json, "   \n"), .json)
        XCTAssertEqual(check(.json, "SGVsbG8gd29ybGQ="), .plainText)
        XCTAssertEqual(check(.json, "// comment"), .plainText)
    }

    func testHugeBlobsThatAreNotJSONAreRejectedBeforeParsing() {
        let base64ish = "{" + String(repeating: "A", count: 1_100_000)
        XCTAssertEqual(check(.json, base64ish), .plainText, "long alphanumeric run with almost no structure")
        let unbalanced = "[[[[" + String(repeating: "x y ", count: 300_000)
        XCTAssertEqual(check(.json, unbalanced), .plainText, "many openers, no closers")
        let record = "{\"k\":[1,2,3],\"s\":\"v\"},"
        let realistic = "[" + String(repeating: record, count: 60_000) + "{}]"
        XCTAssertGreaterThan(realistic.count, 1_000_000)
        XCTAssertEqual(check(.json, realistic), .json)
    }
}

// MARK: - DraftManager

@MainActor
final class DraftManagerTests: XCTestCase {

    private let drafts = DraftManager.shared
    private var cleanup: [URL] = []

    override func tearDown() async throws {
        for url in cleanup { drafts.deleteAllDrafts(for: url) }
        cleanup.removeAll()
    }

    private func uniqueFile(_ name: String = "notes.txt") -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
        cleanup.append(url)
        return url
    }

    func testDraftFilenameEmbedsIdentifierTimestampAndExtension() {
        let date = Date(timeIntervalSince1970: 1_714_557_600)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: date)
        XCTAssertEqual(drafts.draftFilename(for: "main.swift", identifier: "ID", at: date), "ID_main-draft-\(stamp).swift")
        XCTAssertEqual(drafts.draftFilename(for: "Makefile", identifier: "ID", at: date), "ID_Makefile-draft-\(stamp)")
        XCTAssertEqual(drafts.draftFilename(for: "a.b.c", identifier: "X", at: date), "X_a.b-draft-\(stamp).c")
    }

    func testSaveFindLoadAndDeleteRoundTrip() throws {
        let file = uniqueFile()
        XCTAssertTrue(drafts.findDrafts(for: file).isEmpty)
        let saved = try XCTUnwrap(drafts.saveDraft(content: "unsaved \u{1F680} edits", for: file))
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertTrue(drafts.draftDirectories.contains(saved.deletingLastPathComponent()))
        XCTAssertEqual(drafts.loadDraft(at: saved), "unsaved \u{1F680} edits")

        let found = drafts.findDrafts(for: file)
        XCTAssertEqual(found.count, 1)
        let info = try XCTUnwrap(found.first)
        XCTAssertEqual(info.url.lastPathComponent, saved.lastPathComponent)
        XCTAssertTrue(info.displayName.hasPrefix("Draft from "), info.displayName)
        XCTAssertFalse(info.formattedDate.isEmpty)
        XCTAssertLessThan(abs(info.timestamp.timeIntervalSinceNow), 120)

        drafts.deleteDraft(at: saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertNil(drafts.loadDraft(at: saved))
    }

    func testUnreadableDraftsLoadAsNil() throws {
        let junk = FileManager.default.temporaryDirectory.appendingPathComponent("junk-\(UUID().uuidString).enc")
        try Data([1, 2, 3, 4]).write(to: junk)
        defer { try? FileManager.default.removeItem(at: junk) }
        XCTAssertNil(drafts.loadDraft(at: junk), "ciphertext that does not authenticate is not shown as text")
        XCTAssertNil(drafts.loadDraft(at: FileManager.default.temporaryDirectory.appendingPathComponent("absent-\(UUID().uuidString).txt")))
    }

    func testSaveDraftSurvivesLargeContentAndLongNames() throws {
        let file = uniqueFile(String(repeating: "n", count: 80) + ".md")
        let body = String(repeating: "line of text\n", count: 20_000)
        let saved = try XCTUnwrap(drafts.saveDraft(content: body, for: file))
        XCTAssertEqual(drafts.loadDraft(at: saved)?.count, body.count)
    }
}

#if os(iOS)
// MARK: - Draft re-encryption (simulator only: sweeps the whole drafts folder)

@MainActor
final class DraftReencryptionTests: XCTestCase {

    private func key(_ password: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data((password + "enter-space-drafts-cache-v1").utf8)))
    }

    func testPasswordRollRekeysReadableDraftsAndDropsUnreadableOnes() async throws {
        let drafts = DraftManager.shared
        let dir = try XCTUnwrap(drafts.draftDirectories.first)
        // The sweep touches every .enc file in the folder; only run it when the
        // (disposable, simulator) folder holds nothing but our fixtures.
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        try XCTSkipIf(existing.contains { $0.hasSuffix(".enc") }, "drafts folder already holds encrypted drafts")

        let good = dir.appendingPathComponent("zz\(UUID().uuidString.prefix(6))_good-draft-20240101-000000.txt.enc")
        let broken = dir.appendingPathComponent("zz\(UUID().uuidString.prefix(6))_broken-draft-20240101-000000.txt.enc")
        let plain = dir.appendingPathComponent("zz\(UUID().uuidString.prefix(6))_plain-draft-20240101-000000.txt")
        defer { for u in [good, broken, plain] { try? FileManager.default.removeItem(at: u) } }
        try AES.GCM.seal(Data("secret draft".utf8), using: key("old-pw")).combined!.write(to: good)
        try Data([9, 9, 9]).write(to: broken)
        try "legacy plaintext".write(to: plain, atomically: true, encoding: .utf8)

        await drafts.reencryptAllDrafts(oldPassword: "", newPassword: "new-pw")
        XCTAssertTrue(FileManager.default.fileExists(atPath: good.path), "an empty password aborts the sweep untouched")

        await drafts.reencryptAllDrafts(oldPassword: "old-pw", newPassword: "new-pw")
        let rekeyed = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: good)), using: key("new-pw"))
        XCTAssertEqual(String(decoding: rekeyed, as: UTF8.self), "secret draft")
        XCTAssertFalse(FileManager.default.fileExists(atPath: broken.path), "ciphertext that cannot be re-keyed is removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: plain.path), "non-.enc drafts are left alone")
    }
}
#endif
