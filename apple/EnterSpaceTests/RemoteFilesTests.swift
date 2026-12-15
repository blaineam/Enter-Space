//
//  RemoteFilesTests.swift
//  EnterSpaceTests
//
//  Created by Claude on 8/24/25.
//

import XCTest
import Foundation
@testable import EnterSpace

final class RemoteFilesTests: XCTestCase {
    private var stores: TestSharedStores!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Throwaway stores: the test host runs under the production identity,
        // and the App Group's enabled list is the user's live File Provider
        // membership — this suite used to write it and restore it after.
        stores = TestSharedStores()
        SharedData.enabledRemotes = ["test_remote"]
    }

    override func tearDownWithError() throws {
        stores.uninstall()
        try super.tearDownWithError()
    }

    // MARK: - Pagination Tests
    
    func testPaginatedRemoteFilesInitialization() throws {
        let testFiles = createTestFiles(count: 100)
        
        let paginatedResult = PaginatedRemoteFiles(
            files: testFiles,
            pageSize: 25,
            cursor: nil
        )
        
        XCTAssertEqual(paginatedResult.files.count, 25, "Should return first 25 files")
        XCTAssertTrue(paginatedResult.hasMore, "Should indicate more files available")
        XCTAssertNotNil(paginatedResult.nextCursor, "Should provide next cursor")
    }
    
    func testPaginatedRemoteFilesWithCursor() throws {
        let testFiles = createTestFiles(count: 100)

        // Get first page
        let firstPage = PaginatedRemoteFiles(
            files: testFiles,
            pageSize: 25,
            cursor: nil
        )
        
        XCTAssertTrue(firstPage.hasMore)
        XCTAssertNotNil(firstPage.nextCursor)
        
        // Get second page using cursor
        let secondPage = PaginatedRemoteFiles(
            files: testFiles,
            pageSize: 25,
            cursor: firstPage.nextCursor
        )
        
        XCTAssertEqual(secondPage.files.count, 25, "Second page should have 25 files")
        XCTAssertTrue(secondPage.hasMore, "Should still have more files")
        
        // Verify no overlap between pages
        let firstPagePaths = Set(firstPage.files.map(\.path))
        let secondPagePaths = Set(secondPage.files.map(\.path))
        XCTAssertTrue(firstPagePaths.isDisjoint(with: secondPagePaths), "Pages should not overlap")
    }
    
    func testPaginatedRemoteFilesLastPage() throws {
        let testFiles = createTestFiles(count: 30)
        
        let paginatedResult = PaginatedRemoteFiles(
            files: testFiles,
            pageSize: 25,
            cursor: nil
        )
        
        XCTAssertEqual(paginatedResult.files.count, 25, "Should return 25 files on first page")
        XCTAssertTrue(paginatedResult.hasMore, "Should indicate more files")
        
        // Get second page (last page)
        let lastPage = PaginatedRemoteFiles(
            files: testFiles,
            pageSize: 25,
            cursor: paginatedResult.nextCursor
        )
        
        XCTAssertEqual(lastPage.files.count, 5, "Last page should have remaining 5 files")
        XCTAssertFalse(lastPage.hasMore, "Should indicate no more files")
        XCTAssertNil(lastPage.nextCursor, "Should not provide next cursor")
    }
    
    func testEmptyFileList() throws {
        let paginatedResult = PaginatedRemoteFiles(
            files: [],
            pageSize: 25,
            cursor: nil
        )
        
        XCTAssertEqual(paginatedResult.files.count, 0, "Should return empty array")
        XCTAssertFalse(paginatedResult.hasMore, "Should indicate no more files")
        XCTAssertNil(paginatedResult.nextCursor, "Should not provide cursor")
    }
    
    // MARK: - Remote File Tests
    
    func testRemoteFileDecoding() throws {
        let jsonData = """
        {
            "Path": "/test/file.txt",
            "Name": "file.txt",
            "Size": 1024,
            "MimeType": "text/plain",
            "ModTime": "2025-08-24T12:00:00Z",
            "IsDir": false
        }
        """.data(using: .utf8)!
        
        let decoder = JSONDecoder()
        let remoteFile = try decoder.decode(RemoteFile.self, from: jsonData)
        
        XCTAssertEqual(remoteFile.path, "/test/file.txt")
        XCTAssertEqual(remoteFile.name, "file.txt")
        XCTAssertEqual(remoteFile.size, 1024)
        XCTAssertEqual(remoteFile.mimeType, "text/plain")
        XCTAssertEqual(remoteFile.modTime, "2025-08-24T12:00:00Z")
        XCTAssertFalse(remoteFile.isDir)
        XCTAssertEqual(remoteFile.fileType, .document) // text/plain is a document
    }
    
    func testRemoteFileDirectoryDecoding() throws {
        let jsonData = """
        {
            "Path": "/test/folder",
            "Name": "folder",
            "Size": 0,
            "MimeType": "",
            "ModTime": "2025-08-24T12:00:00Z",
            "IsDir": true
        }
        """.data(using: .utf8)!
        
        let decoder = JSONDecoder()
        let remoteFile = try decoder.decode(RemoteFile.self, from: jsonData)
        
        XCTAssertTrue(remoteFile.isDir)
        XCTAssertEqual(remoteFile.fileType, .directory)
    }
    
    func testRemoteFileImageDecoding() throws {
        let jsonData = """
        {
            "Path": "/test/image.jpg",
            "Name": "image.jpg",
            "Size": 2048,
            "MimeType": "image/jpeg",
            "ModTime": "2025-08-24T12:00:00Z",
            "IsDir": false
        }
        """.data(using: .utf8)!
        
        let decoder = JSONDecoder()
        let remoteFile = try decoder.decode(RemoteFile.self, from: jsonData)
        
        XCTAssertEqual(remoteFile.fileType, .image)
    }
    
    // MARK: - Extension Tests
    
    func testModTimeParsingExtension() throws {
        let validISO8601 = "2025-08-24T12:00:00Z"
        let validDate = validISO8601.parseRcloneModTime()
        
        XCTAssertNotNil(validDate, "Valid ISO8601 string should parse")
        
        let invalidDate = "invalid-date"
        let invalidResult = invalidDate.parseRcloneModTime()
        
        XCTAssertNil(invalidResult, "Invalid date string should return nil")
    }
    
    func testRemotePathExtraction() throws {
        let validRemotePath = "test_remote/folder/file.txt"
        let remote = validRemotePath.remote
        let path = validRemotePath.path
        
        XCTAssertEqual(remote, "test_remote", "Should extract remote name correctly")
        XCTAssertEqual(path, "folder/file.txt", "Should extract path correctly")
        
        let rootPath = "test_remote"
        let rootRemote = rootPath.remote
        let rootPathExtracted = rootPath.path
        
        XCTAssertEqual(rootRemote, "test_remote", "Should handle root remote")
        XCTAssertEqual(rootPathExtracted, "/", "Should return root path for remote only")
    }
    
    // MARK: - Performance Tests
    
    func testPaginationPerformance() throws {
        let largeFileList = createTestFiles(count: 10000)
        
        measure {
            let _ = PaginatedRemoteFiles(
                files: largeFileList,
                pageSize: 50,
                cursor: nil
            )
        }
    }
    
    func testFileSortingPerformance() throws {
        let largeFileList = createTestFiles(count: 10000)

        // Parse-once-then-sort (decorate-sort-undecorate), mirroring how
        // PaginatedRemoteFiles sorts. Parsing inside the comparator costs
        // O(n log n) parses and made this test take minutes per iteration.
        measure {
            let _ = largeFileList
                .map { (file: $0, date: $0.modTime.parseRcloneModTime()) }
                .sorted { first, second in
                    guard let firstDate = first.date, let secondDate = second.date else {
                        return first.file.modTime > second.file.modTime
                    }
                    return firstDate > secondDate
                }
                .map(\.file)
        }
    }
    
    // MARK: - Helper Methods
    
    private func createTestFiles(count: Int) -> [RemoteFile] {
        return (1...count).map { i in
            let hour = (i % 24)
            let minute = (i % 60)
            let modTime = String(format: "2025-08-24T%02d:%02d:00Z", hour, minute)
            
            return RemoteFile(
                path: "/test/file_\(i).txt",
                name: "file_\(i).txt",
                size: Int64(i * 1024),
                mimeType: "text/plain",
                modTime: modTime,
                isDir: false
            )
        }
    }
}