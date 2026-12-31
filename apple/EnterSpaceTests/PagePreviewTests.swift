//
//  PagePreviewTests.swift
//  EnterSpaceTests
//
//  Web pages in your storage open separately from the rest of the app.
//

import XCTest
@testable import EnterSpace

final class PagePreviewTests: XCTestCase {
    private let rc = URL(string: "https://127.0.0.1:9985/")!

    func testSignInGoesToTheRCServersOwnPages() {
        XCTAssertTrue(RCSignIn.answers(host: "127.0.0.1", port: 9985, page: rc, rc: rc))
        XCTAssertTrue(RCSignIn.answers(host: "127.0.0.1", port: 9985,
                                       page: URL(string: "https://127.0.0.1:9985/%5Bdrive:%5D/folder/"), rc: rc))
        XCTAssertTrue(RCSignIn.isRC(rc, rc: rc))
    }

    func testSignInGoesNowhereElse() {
        let preview = URL(string: "https://127.0.0.1:50123/0123/site/page.html")
        XCTAssertFalse(RCSignIn.answers(host: "127.0.0.1", port: 9985, page: preview, rc: rc))
        XCTAssertFalse(RCSignIn.answers(host: "127.0.0.1", port: 9985, page: URL(string: "https://example.com/"), rc: rc))
        XCTAssertFalse(RCSignIn.answers(host: "127.0.0.1", port: 9985, page: URL(string: "file:///tmp/x.html"), rc: rc))
        XCTAssertFalse(RCSignIn.answers(host: "127.0.0.1", port: 9985, page: nil, rc: rc))
        XCTAssertFalse(RCSignIn.answers(host: "127.0.0.1", port: 50123, page: preview, rc: rc))
        XCTAssertFalse(RCSignIn.answers(host: "example.com", port: 9985, page: rc, rc: rc))
        XCTAssertFalse(RCSignIn.isRC(preview, rc: rc))
        XCTAssertFalse(RCSignIn.isRC(URL(string: "http://127.0.0.1:9985/"), rc: rc))
        XCTAssertFalse(RCSignIn.isRC(URL(string: "https://127.0.0.1/"), rc: rc))
        XCTAssertFalse(RCSignIn.isRC(nil, rc: rc))
    }
}

/// Against the hermetic RC server the other tests use.
final class PagePreviewServerTests: HermeticRCTestCase {
    func testPageOpensSeparately() async throws {
        let rcURL = await Rclone.getInstance().getRcUrl()
        let opened = await PagePreview.url(remote: "previewtest", filePath: "/site/a page.html")
        let page = try XCTUnwrap(opened)
        XCTAssertTrue(RCSignIn.isLoopback(page.host))
        XCTAssertNotNil(page.port)
        XCTAssertNotEqual(page.port, rcURL.port)
        XCTAssertTrue(page.path.hasSuffix("/site/a page.html"), page.path)
        let outside = await PagePreview.url(remote: "previewtest", filePath: "../page.html")
        XCTAssertNil(outside)
    }
}
