//
//  DraftIdentityTests.swift
//  EnterSpaceTests
//
//  Drafts are keyed by an identifier derived from the file's path. Two files
//  deep in the same directory tree must never see each other's drafts: a
//  silent restore of the wrong file's draft would overwrite the buffer.
//

import XCTest
@testable import EnterSpace

@MainActor
final class DraftIdentityTests: XCTestCase {

    private let drafts = DraftManager.shared
    private var cleanup: [URL] = []

    override func tearDown() async throws {
        for url in cleanup { drafts.deleteAllDrafts(for: url) }
        cleanup.removeAll()
    }

    func testDraftsOfDifferentFilesNeverCrossOver() throws {
        // Same long directory prefix, different leaf directories and names.
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("a-very-long-common-directory-prefix-\(UUID().uuidString)", isDirectory: true)
        let first = base.appendingPathComponent("project-one/notes.txt")
        let second = base.appendingPathComponent("project-two/notes.txt")
        let third = base.appendingPathComponent("project-two/todo.txt")
        cleanup = [first, second, third]

        let saved = try XCTUnwrap(drafts.saveDraft(content: "ONLY FOR PROJECT ONE", for: first))
        XCTAssertEqual(drafts.findDrafts(for: first).count, 1)
        XCTAssertTrue(drafts.findDrafts(for: second).isEmpty,
                      "a same-named file in another folder must not be offered project one's draft")
        XCTAssertTrue(drafts.findDrafts(for: third).isEmpty,
                      "a different file under the same prefix must not be offered it either")
        XCTAssertEqual(drafts.loadDraft(at: saved), "ONLY FOR PROJECT ONE")
    }

    func testDeleteAllDraftsForAFileLeavesOtherFilesAlone() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("draft-\(UUID().uuidString)", isDirectory: true)
        let a = base.appendingPathComponent("a.txt")
        let b = base.appendingPathComponent("b.txt")
        cleanup = [a, b]
        let da = try XCTUnwrap(drafts.saveDraft(content: "A", for: a))
        let db = try XCTUnwrap(drafts.saveDraft(content: "B", for: b))
        drafts.deleteAllDrafts(for: a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: da.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: db.path), "deleting one file's drafts must not delete another's")
        XCTAssertEqual(drafts.findDrafts(for: b).count, 1)
    }

    func testDraftsWrittenByOlderBuildsAreFoundOnlyForTheSameFileName() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-prefix-directory-\(UUID().uuidString)", isDirectory: true)
        let file = base.appendingPathComponent("a/report.txt")
        let sibling = base.appendingPathComponent("b/other.txt")
        cleanup = [file, sibling]

        // The pre-fix key: base64 of the path, "/"->"_", "+"->"-", first 32 chars.
        let legacyID = String(Data(file.path.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .prefix(32))
        let dir = try XCTUnwrap(drafts.draftDirectories.first)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let legacy = dir.appendingPathComponent("\(legacyID)_report-draft-\(fmt.string(from: Date())).txt")
        try "from an older build".write(to: legacy, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: legacy) }

        let found = drafts.findDrafts(for: file)
        XCTAssertEqual(found.map(\.url.lastPathComponent), [legacy.lastPathComponent])
        XCTAssertEqual(drafts.loadDraft(at: try XCTUnwrap(found.first).url), "from an older build")
        XCTAssertTrue(drafts.findDrafts(for: sibling).isEmpty, "a different file name is never matched through the legacy key")
    }
}
