//
//  SpaceInspectorSelectionTests.swift
//  EnterSpaceTests
//
//  Space Inspector's multi-select drives a bulk DELETE (folders are purged
//  recursively). The selection store decides exactly which paths are sent
//  and the byte total shown before the user confirms, so it must:
//    - select a folder's whole subtree, but issue ONE delete for it,
//    - let the user carve a file out of a selected folder (the folder must
//      then NOT be purged, only its other children deleted),
//    - never let a sibling whose name merely starts with the folder's name
//      ("Photos" vs "Photos 2024") break the parent/child suppression.
//

import XCTest
@testable import EnterSpace

@MainActor
final class SpaceInspectorSelectionTests: XCTestCase {

    /// root(Docs) ─ Photos ─ a.jpg (10), b.jpg (20)
    ///            ├ Photos 2024 ─ c.jpg (40)
    ///            └ notes.txt (5)
    private func tree() -> (root: SpaceNode, photos: SpaceNode, a: SpaceNode, b: SpaceNode,
                            photos2024: SpaceNode, c: SpaceNode, notes: SpaceNode) {
        let root = SpaceNode(path: "Docs", name: "Docs", isDirectory: true)
        let photos = SpaceNode(path: "Docs/Photos", name: "Photos", isDirectory: true, parent: root)
        let a = SpaceNode(path: "Docs/Photos/a.jpg", name: "a.jpg", isDirectory: false, selfBytes: 10, parent: photos)
        let b = SpaceNode(path: "Docs/Photos/b.jpg", name: "b.jpg", isDirectory: false, selfBytes: 20, parent: photos)
        photos.children = [a, b]; photos.cumulativeBytes = 30
        let p24 = SpaceNode(path: "Docs/Photos 2024", name: "Photos 2024", isDirectory: true, parent: root)
        let c = SpaceNode(path: "Docs/Photos 2024/c.jpg", name: "c.jpg", isDirectory: false, selfBytes: 40, parent: p24)
        p24.children = [c]; p24.cumulativeBytes = 40
        let notes = SpaceNode(path: "Docs/notes.txt", name: "notes.txt", isDirectory: false, selfBytes: 5, parent: root)
        root.children = [photos, p24, notes]; root.cumulativeBytes = 75
        return (root, photos, a, b, p24, c, notes)
    }

    func testSelectingAFolderIssuesOneDeleteForTheWholeSubtree() {
        let t = tree()
        let s = SpaceSelectionStore()
        s.toggle(t.photos)
        XCTAssertTrue(s.isSelected(t.a) && s.isSelected(t.b), "descendants are stamped individually")
        XCTAssertEqual(s.topLevelSelections, ["Docs/Photos": 30])
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.totalBytes, 30)
    }

    func testCarvingAFileOutOfASelectedFolderKeepsTheFolder() {
        let t = tree()
        let s = SpaceSelectionStore()
        s.toggle(t.photos)
        s.toggle(t.a) // keep a.jpg
        XCTAssertFalse(s.isSelected(t.photos), "the folder can no longer be purged")
        XCTAssertFalse(s.isSelected(t.a))
        XCTAssertEqual(s.topLevelSelections, ["Docs/Photos/b.jpg": 20], "only the other child is deleted")
        XCTAssertEqual(s.totalBytes, 20)
    }

    func testDeselectingAFolderClearsItsSubtreeAndAncestors() {
        let t = tree()
        let s = SpaceSelectionStore()
        s.toggle(t.root)
        XCTAssertEqual(s.topLevelSelections, ["Docs": 75])
        s.toggle(t.photos2024)
        XCTAssertFalse(s.isSelected(t.root))
        XCTAssertFalse(s.isSelected(t.c))
        XCTAssertEqual(s.topLevelSelections, ["Docs/Photos": 30, "Docs/notes.txt": 5])
        XCTAssertEqual(s.totalBytes, 35)
    }

    /// "Docs/Photos 2024" sorts BETWEEN "Docs/Photos" and "Docs/Photos/a.jpg"
    /// (space < "/"), so a single "last top-level prefix" walk loses track of
    /// the selected "Docs/Photos" and reports its children as separate
    /// top-level deletes — inflating the confirmed count and byte total.
    func testSiblingWithSharedNamePrefixDoesNotLeakChildrenToTopLevel() {
        let t = tree()
        let s = SpaceSelectionStore()
        s.toggle(t.photos)
        s.toggle(t.photos2024)
        XCTAssertEqual(s.topLevelSelections, ["Docs/Photos": 30, "Docs/Photos 2024": 40])
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s.totalBytes, 70)
    }

    func testClearAndDeselectPath() {
        let t = tree()
        let s = SpaceSelectionStore()
        s.toggle(t.notes)
        s.toggle(t.c)
        s.deselect(path: "Docs/notes.txt")
        XCTAssertEqual(Array(s.topLevelSelections.keys), ["Docs/Photos 2024/c.jpg"])
        s.clear()
        XCTAssertTrue(s.topLevelSelections.isEmpty)
        XCTAssertEqual(s.totalBytes, 0)
    }

    func testNormalizedPathStripsSlashes() {
        XCTAssertEqual(SpaceScanner.normalizedPath("/Docs/Photos/"), "Docs/Photos")
        XCTAssertEqual(SpaceScanner.normalizedPath("///"), "")
        XCTAssertEqual(SpaceScanner.normalizedPath(""), "")
        XCTAssertEqual(SpaceScanner.normalizedPath("a"), "a")
    }

    func testRemovingADeletedNodeRollsItsBytesUpTheTree() {
        let scanner = SpaceScanner(remote: "r", rootPath: "/Docs/")
        XCTAssertEqual(scanner.root.path, "Docs")
        let photos = SpaceNode(path: "Docs/Photos", name: "Photos", isDirectory: true, parent: scanner.root)
        let a = SpaceNode(path: "Docs/Photos/a.jpg", name: "a.jpg", isDirectory: false, selfBytes: 10, parent: photos)
        photos.children = [a]; photos.cumulativeBytes = 10
        let notes = SpaceNode(path: "Docs/notes.txt", name: "notes.txt", isDirectory: false, selfBytes: 5, parent: scanner.root)
        scanner.root.children = [photos, notes]; scanner.root.cumulativeBytes = 15

        scanner.removeNode(a)
        XCTAssertTrue(photos.children.isEmpty)
        XCTAssertEqual(photos.cumulativeBytes, 0)
        XCTAssertEqual(scanner.root.cumulativeBytes, 5)

        scanner.removeNode(photos)
        XCTAssertEqual(scanner.root.children.map(\.name), ["notes.txt"])
        XCTAssertEqual(scanner.root.cumulativeBytes, 5)
        scanner.removeNode(scanner.root) // no parent: no-op
        XCTAssertEqual(scanner.root.cumulativeBytes, 5)
    }
}
