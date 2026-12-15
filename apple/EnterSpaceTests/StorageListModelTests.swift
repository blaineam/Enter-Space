//
//  StorageListModelTests.swift
//  EnterSpaceTests
//
//  The identity and sort keys behind the unified Storage list, and the
//  NavigationManager that hands a pending folder to a remote window. A wrong
//  id re-creates rows (losing scroll and swipe state); a wrong sort key puts
//  rows in the wrong order.
//

import XCTest
@testable import EnterSpace

@MainActor
final class StorageListModelTests: XCTestCase {

    private func remote(_ name: String?, type: String = "s3") -> Remote {
        Remote(name: name, type: type)
    }

    func testStorageItemIdsAreStableAndKindScoped() {
        let bm = FolderBookmark(name: "Projects", bookmarkData: Data())
        XCTAssertEqual(StorageItem.appDocuments.id, "__app_documents__")
        XCTAssertEqual(StorageItem.localFolder(bm).id, "bm:\(bm.id.uuidString)")
        XCTAssertEqual(StorageItem.remote(remote("B2")).id, "rm:B2")
        // The same remote asked twice has the same id even though Remote.id is a fresh UUID each time.
        let r = remote("B2")
        XCTAssertEqual(StorageItem.remote(r).id, StorageItem.remote(r).id)
        XCTAssertNotEqual(StorageItem.remote(remote("B2")).id, StorageItem.remote(remote("B3")).id)
    }

    func testStorageItemSortNames() {
        let bm = FolderBookmark(name: "Projects", bookmarkData: Data())
        XCTAssertEqual(StorageItem.appDocuments.sortName, "App Documents")
        XCTAssertEqual(StorageItem.localFolder(bm).sortName, "Projects")
        XCTAssertEqual(StorageItem.remote(remote("Archive")).sortName, "Archive")
        XCTAssertEqual(StorageItem.remote(remote(nil)).sortName, "", "an unnamed remote sorts first rather than crashing")
    }

    func testRemoteSheetTargetKeysOnNameNotOnTheRemotesUnstableId() {
        let a = RemoteSheetTarget(remote("NAS", type: "sftp"))
        let b = RemoteSheetTarget(remote("NAS", type: "sftp"))
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.id, "NAS")
        XCTAssertEqual(a.type, "sftp")
        XCTAssertEqual(RemoteSheetTarget(remote(nil)).id, "")
    }

    func testStorageSortModes() {
        XCTAssertEqual(StorageSortMode.allCases, [.alphabetical, .recentlyUsed])
        XCTAssertEqual(StorageSortMode.alphabetical.id, "alphabetical")
        XCTAssertEqual(StorageSortMode(rawValue: "recentlyUsed"), .recentlyUsed)
        XCTAssertNil(StorageSortMode(rawValue: "bogus"))
        XCTAssertEqual(StorageSortMode.alphabetical.label, "Name (A–Z)")
        XCTAssertEqual(StorageSortMode.recentlyUsed.label, "Recently Used")
        XCTAssertNotEqual(StorageSortMode.alphabetical.systemImage, StorageSortMode.recentlyUsed.systemImage)
    }

    func testFilesystemNoticesAreDistinctEvenWhenTheTextMatches() {
        let a = FilesystemNotice(remote: "r", message: "m", isRefusal: false)
        let b = FilesystemNotice(remote: "r", message: "m", isRefusal: false)
        XCTAssertNotEqual(a, b, "each notice has its own id so an older timer cannot clear a newer notice")
        XCTAssertEqual(a, a)
    }

    func testNavigationManagerHandsOutAPendingPathExactlyOnce() {
        let nav = NavigationManager.shared
        let remoteName = "nav-test-\(UUID().uuidString)"
        let url = URL(fileURLWithPath: "/Movies")
        XCTAssertNil(nav.getAndClearPath(for: remoteName))
        nav.setPendingPath(url, for: remoteName)
        XCTAssertEqual(nav.getAndClearPath(for: remoteName), url)
        XCTAssertNil(nav.getAndClearPath(for: remoteName), "consumed on first read")
    }

    func testNavigationManagerKeepsRemotesSeparate() {
        let nav = NavigationManager.shared
        let a = "nav-a-\(UUID().uuidString)", b = "nav-b-\(UUID().uuidString)"
        nav.setPendingPath(URL(fileURLWithPath: "/A"), for: a)
        nav.setPendingPath(URL(fileURLWithPath: "/B"), for: b)
        XCTAssertEqual(nav.getAndClearPath(for: b)?.path, "/B")
        XCTAssertEqual(nav.getAndClearPath(for: a)?.path, "/A")
        nav.setPendingPath(URL(fileURLWithPath: "/old"), for: a)
        nav.setPendingPath(URL(fileURLWithPath: "/new"), for: a)
        XCTAssertEqual(nav.getAndClearPath(for: a)?.path, "/new", "latest request wins")
    }
}
