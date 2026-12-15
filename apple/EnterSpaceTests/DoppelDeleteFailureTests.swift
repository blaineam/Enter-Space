//
//  DoppelDeleteFailureTests.swift
//  EnterSpaceTests
//
//  A bulk delete that fails must not make the files disappear from Doppel's
//  results: the view model used to drop every non-kept member after the sweep
//  whether or not the delete succeeded, so a failed delete (server down,
//  permission refused) read as "done" while the duplicates were still there.
//

import XCTest
@testable import EnterSpace

@MainActor
final class DoppelDeleteFailureTests: FileViewsHostingCase {

    private func member(_ name: String, keep: Bool) -> DoppelFile {
        DoppelFile(path: "/Photos/\(name)", name: name, size: 1_000, modTime: nil, extension: "jpg",
                   mediaType: .image, keep: keep)
    }

    func testFailedDeletesStayInTheResults() async throws {
        let s = DoppelViewState()
        s.groups = [DoppelGroup(hash: "h", hashType: "md5", size: 1_000,
                                members: [member("keep.jpg", keep: true), member("dup1.jpg", keep: false), member("dup2.jpg", keep: false)])]
        // The RC port is closed, so every delete fails.
        await s.deleteNonKept(remote: "zz_qa_remote")
        XCTAssertFalse(s.isDeleting)
        XCTAssertEqual(s.lastDeleteResult?.failed, 2)
        XCTAssertEqual(s.lastDeleteResult?.deleted, 0)
        XCTAssertEqual(s.groups.first?.members.map(\.name).sorted(), ["dup1.jpg", "dup2.jpg", "keep.jpg"],
                       "files that could not be deleted are still duplicates")
    }

    func testNothingToDeleteLeavesTheGroupsAlone() async throws {
        let s = DoppelViewState()
        s.groups = [DoppelGroup(hash: "h", hashType: "md5", size: 1_000,
                                members: [member("a.jpg", keep: true), member("b.jpg", keep: true)])]
        await s.deleteNonKept(remote: "zz_qa_remote")
        XCTAssertEqual(s.lastDeleteResult?.failed, 0)
        XCTAssertEqual(s.groups.first?.members.count, 2)
    }
}
