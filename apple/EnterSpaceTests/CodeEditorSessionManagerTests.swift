//
//  CodeEditorSessionManagerTests.swift
//  EnterSpaceTests
//
//  The multi-tab editor's session list: opening the same file twice focuses
//  the existing tab, closing re-targets the active tab, dirty flags and
//  drag-to-reorder. Uses the shared manager and closes everything it opens.
//

import XCTest
@testable import EnterSpace

@MainActor
final class CodeEditorSessionManagerTests: XCTestCase {

    private let manager = CodeEditorSessionManager.shared
    private var opened: [UUID] = []

    override func tearDown() async throws {
        for id in opened { manager.close(id) }
        opened.removeAll()
    }

    private func open(_ target: CodeEditorTarget) -> CodeEditorSession {
        let s = manager.open(target)
        if !opened.contains(s.id) { opened.append(s.id) }
        return s
    }

    func testDisplayNames() {
        XCTAssertEqual(CodeEditorSession.displayName(for: .remote(name: "Home NAS", path: "/Documents/UsageBar.swift")),
                       "UsageBar.swift")
        XCTAssertEqual(CodeEditorSession.displayName(for: .local(URL(fileURLWithPath: "/tmp/notes.md"))), "notes.md")
        XCTAssertEqual(CodeEditorSession.displayName(for: CodeEditorTarget(fileURL: nil, isRemote: false,
                                                                           remoteName: nil, remotePath: nil)),
                       "Untitled")
    }

    func testOpeningTheSameTargetFocusesTheExistingTab() {
        let a = open(.remote(name: "nas", path: "/a.swift"))
        let b = open(.remote(name: "nas", path: "/b.swift"))
        XCTAssertEqual(manager.activeSessionID, b.id)
        let again = open(.remote(name: "nas", path: "/a.swift"))
        XCTAssertEqual(again.id, a.id, "no duplicate tab for the same file")
        XCTAssertEqual(manager.activeSessionID, a.id)
        XCTAssertEqual(manager.sessions.filter { $0.target == a.target }.count, 1)
        XCTAssertEqual(a.displayName, "a.swift")
        XCTAssertFalse(a.isDirty)
    }

    func testClosingTheActiveTabActivatesTheLastRemaining() {
        let a = open(.remote(name: "nas", path: "/one.txt"))
        let b = open(.remote(name: "nas", path: "/two.txt"))
        let c = open(.remote(name: "nas", path: "/three.txt"))
        manager.close(c.id)
        opened.removeAll { $0 == c.id }
        XCTAssertFalse(manager.sessions.contains { $0.id == c.id })
        XCTAssertEqual(manager.activeSessionID, manager.sessions.last?.id)
        manager.activeSessionID = a.id
        manager.close(b.id)
        opened.removeAll { $0 == b.id }
        XCTAssertEqual(manager.activeSessionID, a.id, "closing a background tab keeps the active one")
        manager.close(UUID()) // unknown: no-op
        XCTAssertTrue(manager.sessions.contains { $0.id == a.id })
    }

    func testDirtyFlagAndReorder() {
        let a = open(.remote(name: "nas", path: "/r1.txt"))
        let b = open(.remote(name: "nas", path: "/r2.txt"))
        manager.setDirty(a.id, true)
        XCTAssertEqual(manager.sessions.first { $0.id == a.id }?.isDirty, true)
        manager.setDirty(a.id, false)
        XCTAssertEqual(manager.sessions.first { $0.id == a.id }?.isDirty, false)
        manager.setDirty(UUID(), true) // unknown: ignored

        let ia = manager.sessions.firstIndex { $0.id == a.id }!
        let ib = manager.sessions.firstIndex { $0.id == b.id }!
        manager.move(fromIndex: ib, toIndex: ia)
        XCTAssertLessThan(manager.sessions.firstIndex { $0.id == b.id }!, manager.sessions.firstIndex { $0.id == a.id }!)
        let snapshot = manager.sessions.map(\.id)
        manager.move(fromIndex: 0, toIndex: 0)
        manager.move(fromIndex: 99, toIndex: 0)
        manager.move(fromIndex: 0, toIndex: 99)
        XCTAssertEqual(manager.sessions.map(\.id), snapshot, "out-of-range or no-op moves are ignored")
    }

    func testAutoSaveIsANoOpWithoutADirtyBuffer() {
        let a = open(.remote(name: "nas", path: "/clean.txt"))
        XCTAssertFalse(manager.autoSaveDirty(sessionID: a.id))
        XCTAssertFalse(manager.autoSaveDirty(sessionID: UUID()))
        manager.autoSaveAllDirty()
        XCTAssertNil(manager.sessions.first { $0.id == a.id }?.lastDraftSavedAt)
    }
}
