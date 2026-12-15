//
//  EditorBufferStoreTests.swift
//  EnterSpaceTests
//
//  EditorBufferStore mirrors every open editor tab so drafts can be written
//  on tab switch / background. It bounds memory at 50 MB by evicting the
//  least-recently-used CLEAN tabs first; a tab with unsaved edits must never
//  be the first thing thrown away. These tests only exercise clean-tab
//  eviction (dirty eviction writes encrypted drafts into the app container)
//  and always remove the sessions they create from the shared store.
//

import XCTest
@testable import EnterSpace

@MainActor
final class EditorBufferStoreTests: XCTestCase {

    private var ids: [UUID] = []
    private let store = EditorBufferStore.shared

    override func tearDown() async throws {
        await MainActor.run { for id in ids { store.remove(id) } }
    }

    private func snapshot(_ text: String, dirty: Bool, original: String = "",
                          target: CodeEditorTarget = .remote(name: "r", path: "a.txt")) -> EditorBufferSnapshot {
        let id = UUID()
        ids.append(id)
        return EditorBufferSnapshot(sessionID: id, target: target, textContent: text,
                                    originalContent: original, hasUnsavedChanges: dirty, loadedAt: Date())
    }

    func testUpdateTextKeepsSnapshotAndTracksDirtiness() {
        let s = snapshot("v1", dirty: false, original: "v1")
        store.update(s)
        store.updateText(s.sessionID, textContent: "v2", hasUnsavedChanges: true)
        XCTAssertEqual(store.snapshot(for: s.sessionID)?.textContent, "v2")
        XCTAssertEqual(store.snapshot(for: s.sessionID)?.originalContent, "v1", "baseline is untouched")
        XCTAssertTrue(store.dirtySnapshots().contains { $0.sessionID == s.sessionID })

        store.updateText(s.sessionID, textContent: "v1", hasUnsavedChanges: false)
        XCTAssertFalse(store.dirtySnapshots().contains { $0.sessionID == s.sessionID })
    }

    func testUpdateTextForUnknownSessionIsIgnored() {
        let ghost = UUID()
        store.updateText(ghost, textContent: "x", hasUnsavedChanges: true)
        XCTAssertNil(store.snapshot(for: ghost))
    }

    func testRemoveForgetsTheSession() {
        let s = snapshot("x", dirty: true)
        store.update(s)
        store.remove(s.sessionID)
        XCTAssertNil(store.snapshot(for: s.sessionID))
        XCTAssertFalse(store.dirtySnapshots().contains { $0.sessionID == s.sessionID })
    }

    func testOverBudgetEvictsLeastRecentlyUsedCleanTabAndKeepsDirtyOnes() {
        let twentyMB = String(repeating: "a", count: 20 * 1024 * 1024)
        let dirty = snapshot("unsaved edit", dirty: true)
        let oldClean = snapshot(twentyMB, dirty: false)
        let newClean = snapshot(twentyMB, dirty: false)
        store.update(dirty)
        store.update(oldClean)
        store.update(newClean)
        // Touch the dirty tab so it is NOT the oldest — clean tabs still go first.
        _ = store.snapshot(for: dirty.sessionID)
        _ = store.snapshot(for: newClean.sessionID)

        // A third 20 MB tab pushes the total to ~60 MB (> 50 MB budget).
        let newest = snapshot(twentyMB, dirty: false)
        store.update(newest)

        XCTAssertNil(store.snapshot(for: oldClean.sessionID), "LRU clean tab is evicted")
        XCTAssertNotNil(store.snapshot(for: newClean.sessionID))
        XCTAssertNotNil(store.snapshot(for: newest.sessionID))
        XCTAssertEqual(store.snapshot(for: dirty.sessionID)?.textContent, "unsaved edit",
                       "unsaved edits are never evicted while clean tabs can go")
    }

    func testDraftURLForRemoteAndLocalTargets() {
        let local = URL(fileURLWithPath: "/tmp/notes.md")
        XCTAssertEqual(CodeEditorTarget.local(local).draftURL, local)
        let remote = CodeEditorTarget.remote(name: "gdrive", path: "Docs/todo.txt").draftURL
        XCTAssertNotNil(remote)
        XCTAssertTrue(remote!.absoluteString.contains("gdrive"), "\(remote!)")
        XCTAssertTrue(remote!.absoluteString.contains("todo.txt"))
        XCTAssertNotEqual(remote, CodeEditorTarget.remote(name: "other", path: "Docs/todo.txt").draftURL,
                          "drafts of the same path on different remotes must not collide")
    }
}
