//
//  ClipboardManagerTests.swift
//  EnterSpaceTests
//
//  Unit tests for ClipboardManager
//

import XCTest
@testable import EnterSpace

final class ClipboardManagerTests: XCTestCase {

    var clipboardManager: ClipboardManager!

    override func setUpWithError() throws {
        try super.setUpWithError()
        clipboardManager = ClipboardManager.shared
        clipboardManager.clear()
    }

    override func tearDownWithError() throws {
        clipboardManager.clear()
        try super.tearDownWithError()
    }

    // MARK: - Initialization Tests

    func testSharedInstanceExists() {
        XCTAssertNotNil(ClipboardManager.shared)
    }

    func testInitialStateIsEmpty() {
        XCTAssertTrue(clipboardManager.isEmpty)
        XCTAssertEqual(clipboardManager.count, 0)
        XCTAssertEqual(clipboardManager.operation, .none)
    }

    // MARK: - Add Items Tests

    func testAddItemsCopy() {
        let testFile = createTestRemoteFile(name: "test.txt")

        clipboardManager.addItems([testFile], from: "test_remote", operation: .copy)

        XCTAssertFalse(clipboardManager.isEmpty)
        XCTAssertEqual(clipboardManager.count, 1)
        XCTAssertEqual(clipboardManager.operation, .copy)
        XCTAssertEqual(clipboardManager.items.first?.sourceRemote, "test_remote")
        XCTAssertFalse(clipboardManager.items.first?.isTemporaryImport ?? true)
    }

    func testAddItemsCut() {
        let testFile = createTestRemoteFile(name: "test.txt")

        clipboardManager.addItems([testFile], from: "test_remote", operation: .cut)

        XCTAssertEqual(clipboardManager.operation, .cut)
    }

    func testAddMultipleItems() {
        let files = [
            createTestRemoteFile(name: "file1.txt"),
            createTestRemoteFile(name: "file2.txt"),
            createTestRemoteFile(name: "file3.txt")
        ]

        clipboardManager.addItems(files, from: "test_remote", operation: .copy)

        XCTAssertEqual(clipboardManager.count, 3)
    }

    func testAddItemsWithTemporaryImport() {
        let testFile = createTestRemoteFile(name: "test.txt")

        clipboardManager.addItems([testFile], from: "test_remote", operation: .copy, isTemporaryImport: true)

        XCTAssertTrue(clipboardManager.items.first?.isTemporaryImport ?? false)
    }

    func testAddItemsReplacesExisting() {
        let file1 = createTestRemoteFile(name: "file1.txt")
        let file2 = createTestRemoteFile(name: "file2.txt")

        clipboardManager.addItems([file1], from: "remote1", operation: .copy)
        clipboardManager.addItems([file2], from: "remote2", operation: .cut)

        XCTAssertEqual(clipboardManager.count, 1)
        XCTAssertEqual(clipboardManager.items.first?.file.name, "file2.txt")
        XCTAssertEqual(clipboardManager.operation, .cut)
    }

    // MARK: - Clear Tests

    func testClear() {
        let testFile = createTestRemoteFile(name: "test.txt")
        clipboardManager.addItems([testFile], from: "test_remote", operation: .copy)

        clipboardManager.clear()

        XCTAssertTrue(clipboardManager.isEmpty)
        XCTAssertEqual(clipboardManager.operation, .none)
    }

    func testClearItemsOnly() {
        let testFile = createTestRemoteFile(name: "test.txt")
        clipboardManager.addItems([testFile], from: "test_remote", operation: .copy)

        clipboardManager.clearItemsOnly()

        XCTAssertTrue(clipboardManager.isEmpty)
        XCTAssertEqual(clipboardManager.operation, .none)
    }

    // MARK: - Source Remotes Tests

    func testSourceRemotesSingleRemote() {
        let files = [
            createTestRemoteFile(name: "file1.txt"),
            createTestRemoteFile(name: "file2.txt")
        ]

        clipboardManager.addItems(files, from: "test_remote", operation: .copy)

        XCTAssertEqual(clipboardManager.sourceRemotes.count, 1)
        XCTAssertTrue(clipboardManager.sourceRemotes.contains("test_remote"))
    }

    // MARK: - Display Text Tests

    func testDisplayTextEmpty() {
        XCTAssertEqual(clipboardManager.displayText, "")
    }

    func testDisplayTextCopySingleItem() {
        let testFile = createTestRemoteFile(name: "test.txt")
        clipboardManager.addItems([testFile], from: "my_drive", operation: .copy)

        XCTAssertEqual(clipboardManager.displayText, "Copied 1 item(s) from my_drive")
    }

    func testDisplayTextCutMultipleItems() {
        let files = [
            createTestRemoteFile(name: "file1.txt"),
            createTestRemoteFile(name: "file2.txt"),
            createTestRemoteFile(name: "file3.txt")
        ]
        clipboardManager.addItems(files, from: "my_drive", operation: .cut)

        XCTAssertEqual(clipboardManager.displayText, "Cut 3 item(s) from my_drive")
    }

    // MARK: - Clipboard Operation Tests

    func testClipboardOperationEnum() {
        XCTAssertNotEqual(ClipboardOperation.none, ClipboardOperation.copy)
        XCTAssertNotEqual(ClipboardOperation.copy, ClipboardOperation.cut)
        XCTAssertNotEqual(ClipboardOperation.cut, ClipboardOperation.none)
    }

    // MARK: - ClipboardItem Tests

    func testClipboardItemCreation() {
        let testFile = createTestRemoteFile(name: "test.txt")
        let item = ClipboardItem(file: testFile, sourceRemote: "remote", isTemporaryImport: false)

        XCTAssertEqual(item.file.name, "test.txt")
        XCTAssertEqual(item.sourceRemote, "remote")
        XCTAssertFalse(item.isTemporaryImport)
    }

    // MARK: - Helper Methods

    private func createTestRemoteFile(name: String, isDir: Bool = false) -> RemoteFile {
        return RemoteFile(
            path: "/test/\(name)",
            name: name,
            size: 1024,
            mimeType: isDir ? "" : "text/plain",
            modTime: "2025-01-01T12:00:00Z",
            isDir: isDir
        )
    }
}
