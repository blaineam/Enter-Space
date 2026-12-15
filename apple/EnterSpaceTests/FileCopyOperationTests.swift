//
//  FileCopyOperationTests.swift
//  EnterSpaceTests
//
//  Unit tests for FileCopyManager and CopyOperation
//

import XCTest
@testable import EnterSpace

final class FileCopyOperationTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
    }

    // MARK: - CopyOperation Tests

    func testCopyOperationInitialization() {
        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/source/file.txt",
            sourceRemote: "remote1",
            destinationPath: "/dest",
            destinationRemote: "remote2",
            fileName: "file.txt",
            isDirectory: false,
            totalBytes: 1024
        )

        XCTAssertEqual(operation.sourcePath, "/source/file.txt")
        XCTAssertEqual(operation.sourceRemote, "remote1")
        XCTAssertEqual(operation.destinationPath, "/dest")
        XCTAssertEqual(operation.destinationRemote, "remote2")
        XCTAssertEqual(operation.fileName, "file.txt")
        XCTAssertFalse(operation.isDirectory)
        XCTAssertEqual(operation.totalBytes, 1024)
        XCTAssertEqual(operation.status, .pending)
        XCTAssertEqual(operation.progress, 0.0)
        XCTAssertEqual(operation.bytesTransferred, 0)
        XCTAssertNil(operation.error)
    }

    func testCopyOperationLocalToLocal() {
        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/local/source/file.txt",
            sourceRemote: nil,
            destinationPath: "/local/dest",
            destinationRemote: nil,
            fileName: "file.txt",
            isDirectory: false,
            totalBytes: 2048
        )

        XCTAssertNil(operation.sourceRemote)
        XCTAssertNil(operation.destinationRemote)
    }

    func testCopyOperationDirectory() {
        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/source/folder",
            sourceRemote: "remote",
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "folder",
            isDirectory: true,
            totalBytes: 0
        )

        XCTAssertTrue(operation.isDirectory)
    }

    func testCopyOperationIdentifiable() {
        let operation1 = CopyOperation(
            contextId: "test-context",
            sourcePath: "/path1",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "file1.txt",
            isDirectory: false,
            totalBytes: 100
        )

        let operation2 = CopyOperation(
            contextId: "test-context",
            sourcePath: "/path2",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "file2.txt",
            isDirectory: false,
            totalBytes: 200
        )

        XCTAssertNotEqual(operation1.id, operation2.id, "Each operation should have unique ID")
    }

    // MARK: - CopyStatus Tests

    func testCopyStatusValues() {
        let statuses: [CopyOperation.CopyStatus] = [.pending, .copying, .completed, .failed]

        XCTAssertEqual(statuses.count, 4)

        // Verify they're all distinct
        let uniqueStatuses = Set(statuses.map { "\($0)" })
        XCTAssertEqual(uniqueStatuses.count, 4)
    }

    // MARK: - FileCopyManager Tests (MainActor)

    @MainActor
    func testFileCopyManagerSharedInstance() {
        let manager = FileCopyManager.shared
        XCTAssertNotNil(manager)
    }

    @MainActor
    func testFileCopyManagerInitialState() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        XCTAssertTrue(manager.operations.isEmpty)
        XCTAssertFalse(manager.isExpanded)
        XCTAssertEqual(manager.activeOperationsCount, 0)
        XCTAssertEqual(manager.completedOperationsCount, 0)
        XCTAssertEqual(manager.failedOperationsCount, 0)
    }

    @MainActor
    func testFileCopyManagerUpdateProgress() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        // Create an operation manually for testing
        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test.txt",
            isDirectory: false,
            totalBytes: 1000
        )

        // Add to operations array directly for testing
        manager.operations.append(operation)

        // Update progress
        manager.updateProgress(operationId: operation.id, bytesTransferred: 500, totalBytes: 1000)

        XCTAssertEqual(manager.operations.first?.bytesTransferred, 500)
        XCTAssertEqual(manager.operations.first?.progress, 0.5)
        XCTAssertEqual(manager.operations.first?.status, .copying)

        manager.clearAll()
    }

    @MainActor
    func testFileCopyManagerCompleteOperation() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test.txt",
            isDirectory: false,
            totalBytes: 1000
        )

        manager.operations.append(operation)
        manager.completeOperation(operationId: operation.id)

        XCTAssertEqual(manager.operations.first?.status, .completed)
        XCTAssertEqual(manager.operations.first?.progress, 1.0)

        manager.clearAll()
    }

    @MainActor
    func testFileCopyManagerFailOperation() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test.txt",
            isDirectory: false,
            totalBytes: 1000
        )

        manager.operations.append(operation)
        manager.failOperation(operationId: operation.id, error: "Connection failed")

        XCTAssertEqual(manager.operations.first?.status, .failed)
        XCTAssertEqual(manager.operations.first?.error, "Connection failed")

        manager.clearAll()
    }

    @MainActor
    func testFileCopyManagerRemoveCompletedOperations() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        // Add multiple operations with different statuses
        var operation1 = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test1",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test1.txt",
            isDirectory: false,
            totalBytes: 100
        )
        operation1.status = .completed

        var operation2 = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test2",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test2.txt",
            isDirectory: false,
            totalBytes: 200
        )
        operation2.status = .copying

        var operation3 = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test3",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test3.txt",
            isDirectory: false,
            totalBytes: 300
        )
        operation3.status = .failed

        manager.operations = [operation1, operation2, operation3]

        manager.removeCompletedOperations()

        XCTAssertEqual(manager.operations.count, 2)
        XCTAssertFalse(manager.operations.contains { $0.status == .completed })

        manager.clearAll()
    }

    @MainActor
    func testFileCopyManagerRemoveFailedOperations() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        var operation1 = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test1",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test1.txt",
            isDirectory: false,
            totalBytes: 100
        )
        operation1.status = .completed

        var operation2 = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test2",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test2.txt",
            isDirectory: false,
            totalBytes: 200
        )
        operation2.status = .failed

        manager.operations = [operation1, operation2]

        manager.removeFailedOperations()

        XCTAssertEqual(manager.operations.count, 1)
        XCTAssertFalse(manager.operations.contains { $0.status == .failed })

        manager.clearAll()
    }

    @MainActor
    func testFileCopyManagerClearAll() {
        let manager = FileCopyManager.shared

        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test.txt",
            isDirectory: false,
            totalBytes: 1000
        )

        manager.operations.append(operation)
        manager.isExpanded = true

        manager.clearAll()

        XCTAssertTrue(manager.operations.isEmpty)
        XCTAssertFalse(manager.isExpanded)
    }

    @MainActor
    func testFileCopyManagerCountProperties() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        var pending = CopyOperation(
            contextId: "test-context",
            sourcePath: "/pending",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "pending.txt",
            isDirectory: false,
            totalBytes: 100
        )
        pending.status = .pending

        var copying = CopyOperation(
            contextId: "test-context",
            sourcePath: "/copying",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "copying.txt",
            isDirectory: false,
            totalBytes: 200
        )
        copying.status = .copying

        var completed = CopyOperation(
            contextId: "test-context",
            sourcePath: "/completed",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "completed.txt",
            isDirectory: false,
            totalBytes: 300
        )
        completed.status = .completed

        var failed = CopyOperation(
            contextId: "test-context",
            sourcePath: "/failed",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "failed.txt",
            isDirectory: false,
            totalBytes: 400
        )
        failed.status = .failed

        manager.operations = [pending, copying, completed, failed]

        XCTAssertEqual(manager.activeOperationsCount, 2) // pending + copying
        XCTAssertEqual(manager.completedOperationsCount, 1)
        XCTAssertEqual(manager.failedOperationsCount, 1)

        manager.clearAll()
    }

    @MainActor
    func testFileCopyManagerProgressCalculation() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test.txt",
            isDirectory: false,
            totalBytes: 1000
        )

        manager.operations.append(operation)

        // Test various progress updates
        manager.updateProgress(operationId: operation.id, bytesTransferred: 0, totalBytes: 1000)
        XCTAssertEqual(manager.operations.first?.progress, 0.0)

        manager.updateProgress(operationId: operation.id, bytesTransferred: 250, totalBytes: 1000)
        XCTAssertEqual(manager.operations.first?.progress, 0.25)

        manager.updateProgress(operationId: operation.id, bytesTransferred: 750, totalBytes: 1000)
        XCTAssertEqual(manager.operations.first?.progress, 0.75)

        manager.updateProgress(operationId: operation.id, bytesTransferred: 1000, totalBytes: 1000)
        XCTAssertEqual(manager.operations.first?.progress, 1.0)

        manager.clearAll()
    }

    @MainActor
    func testFileCopyManagerZeroTotalBytes() {
        let manager = FileCopyManager.shared
        manager.clearAll()

        let operation = CopyOperation(
            contextId: "test-context",
            sourcePath: "/test",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: nil,
            fileName: "test.txt",
            isDirectory: false,
            totalBytes: 0
        )

        manager.operations.append(operation)

        // Updating with zero total bytes should result in 0 progress (avoid division by zero)
        manager.updateProgress(operationId: operation.id, bytesTransferred: 0, totalBytes: 0)
        XCTAssertEqual(manager.operations.first?.progress, 0.0)

        manager.clearAll()
    }
}
