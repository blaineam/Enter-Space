//
//  RcloneConfigHistoryTests.swift
//  EnterSpaceTests
//
//  Remotes dropped from the config in use are kept and can be offered back:
//  a write that drops remotes keeps the config it replaced, and remotes an
//  older copy holds that the config in use doesn't are found.
//

import XCTest
@testable import EnterSpace

final class RcloneConfigHistoryTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("conf-history-\(UUID().uuidString)", isDirectory: true)
        RcloneConfigHistory.directoryOverride = directory
    }

    override func tearDown() {
        RcloneConfigHistory.directoryOverride = nil
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private let full = """
        [pcloud]
        type = pcloud
        token = abc

        [b2]
        type = b2
        account = 1

        [nas]
        type = sftp
        host = nas.local
        """

    func testAWriteThatDropsRemotesKeepsWhatItReplaced() throws {
        RcloneConfigHistory.keepIfLosing(previous: full, replacement: "[pcloud]\ntype = pcloud\n")
        let kept = RcloneConfigHistory.snapshots()
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept.first?.conf, full)
    }

    func testAWriteThatKeepsEveryRemoteKeepsNothing() {
        RcloneConfigHistory.keepIfLosing(previous: full, replacement: full + "\n[new]\ntype = s3\n")
        RcloneConfigHistory.keepIfLosing(previous: "", replacement: full)
        RcloneConfigHistory.keepIfLosing(previous: "RCLONE_ENCRYPT_V0:abc", replacement: "")
        XCTAssertTrue(RcloneConfigHistory.snapshots().isEmpty)
    }

    func testOnlyTheNewestCopiesAreKept() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<(RcloneConfigHistory.keep + 5) {
            RcloneConfigHistory.keepIfLosing(previous: full + "\n[r\(i)]\ntype = s3\n", replacement: "",
                                              now: start.addingTimeInterval(Double(i)))
        }
        let urls = RcloneConfigHistory.snapshotURLs()
        XCTAssertEqual(urls.count, RcloneConfigHistory.keep)
        let newest = try? String(contentsOf: urls[0], encoding: .utf8)
        XCTAssertTrue(newest?.contains("[r\(RcloneConfigHistory.keep + 4)]") == true, "newest first")
    }

    func testMissingRemotesAreFoundInOlderCopies() {
        let current = "[pcloud]\ntype = pcloud\n"
        let found = RcloneConfigHistory.missing(
            from: current,
            in: [("a copy saved today", full),
                 ("an older copy", "[nas]\ntype = sftp\nhost = old\n\n[gone]\ntype = s3\n"),
                 ("an encrypted copy", "RCLONE_ENCRYPT_V0:xyz")],
            dismissed: ["gone"], belongsHere: { _ in true })
        XCTAssertEqual(found.map(\.name), ["b2", "nas"])
        let nas = try? XCTUnwrap(found.first { $0.name == "nas" })
        XCTAssertEqual(nas?.type, "sftp")
        XCTAssertEqual(nas?.source, "a copy saved today", "the first (newest) source wins")
        XCTAssertTrue(nas?.body.contains("host = nas.local") == true)
    }

    func testInternalAndOtherDevicesRemotesAreNotOffered() {
        let found = RcloneConfigHistory.missing(
            from: "",
            in: [("copy", """
                [.enter-space-serve-123]
                type = alias
                [x.flash-previewer]
                type = local
                [__device_OTHER__Folder]
                type = alias
                [mine]
                type = s3
                """)],
            dismissed: [], belongsHere: { !$0.hasPrefix("__device_") })
        XCTAssertEqual(found.map(\.name), ["mine"])
    }
}
