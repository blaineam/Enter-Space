//
//  ContentViewTypesTests.swift
//  EnterSpaceTests
//
//  The small value types ContentView is built from: Storage sort modes,
//  Storage list identity, sheet targets and the transient filesystem notice.
//

import XCTest
@testable import EnterSpace

@MainActor
final class ContentViewTypesTests: XCTestCase {

    private var stores: TestSharedStores!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
    }

    override func tearDown() async throws {
        stores.uninstall()
        stores = nil
        try await super.tearDown()
    }

    // MARK: StorageSortMode

    func testSortModeRawValuesAndIdentityAreStable() {
        XCTAssertEqual(StorageSortMode.allCases, [.alphabetical, .recentlyUsed])
        XCTAssertEqual(StorageSortMode.alphabetical.id, "alphabetical")
        XCTAssertEqual(StorageSortMode.recentlyUsed.id, "recentlyUsed")
    }

    func testSortModeLabelsAndIconsDifferPerMode() {
        XCTAssertEqual(StorageSortMode.alphabetical.label, "Name (A–Z)")
        XCTAssertEqual(StorageSortMode.recentlyUsed.label, "Recently Used")
        XCTAssertEqual(StorageSortMode.alphabetical.systemImage, "textformat.abc")
        // The Scheduled Syncs icon must never be reused for the sort toggle.
        XCTAssertEqual(StorageSortMode.recentlyUsed.systemImage, "hourglass")
    }

    func testCurrentSortModeFollowsThePersistedRawValue() {
        SharedData.storageSortModeRaw = "recentlyUsed"
        XCTAssertEqual(StorageSortMode.current, .recentlyUsed)
        SharedData.storageSortModeRaw = "alphabetical"
        XCTAssertEqual(StorageSortMode.current, .alphabetical)
    }

    func testCurrentSortModeFallsBackToAlphabeticalForUnknownValues() {
        SharedData.storageSortModeRaw = "bogus-from-a-newer-build"
        XCTAssertEqual(StorageSortMode.current, .alphabetical)
    }

    func testDefaultSortModeIsAlphabetical() {
        XCTAssertEqual(StorageSortMode.current, .alphabetical)
    }

    // MARK: StorageItem

    func testStorageItemIdentityDistinguishesKindsAndNames() {
        let bookmark = FolderBookmark(name: "Photos", bookmarkData: Data())
        let a = StorageItem.remote(Remote(name: "nas", type: "sftp"))
        let b = StorageItem.remote(Remote(name: "cloud", type: "s3"))
        XCTAssertEqual(StorageItem.appDocuments.id, "__app_documents__")
        XCTAssertEqual(StorageItem.localFolder(bookmark).id, "bm:\(bookmark.id.uuidString)")
        XCTAssertEqual(a.id, "rm:nas")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(Set([StorageItem.appDocuments.id, a.id, b.id, StorageItem.localFolder(bookmark).id]).count, 4)
    }

    func testStorageItemSortNameUsesDisplayNames() {
        XCTAssertEqual(StorageItem.appDocuments.sortName, "App Documents")
        XCTAssertEqual(StorageItem.localFolder(FolderBookmark(name: "Scans", bookmarkData: Data())).sortName, "Scans")
        XCTAssertEqual(StorageItem.remote(Remote(name: "nas", type: "sftp")).sortName, "nas")
        // A nameless remote sorts as empty rather than crashing.
        XCTAssertEqual(StorageItem.remote(Remote(name: nil, type: "sftp")).sortName, "")
    }

    func testStorageItemsSortAlphabeticallyByDisplayName() {
        let items: [StorageItem] = [
            .remote(Remote(name: "zeta", type: "s3")),
            .appDocuments,
            .localFolder(FolderBookmark(name: "Beta", bookmarkData: Data())),
        ]
        let sorted = items.sorted { $0.sortName.localizedCaseInsensitiveCompare($1.sortName) == .orderedAscending }
        XCTAssertEqual(sorted.map(\.sortName), ["App Documents", "Beta", "zeta"])
    }

    // MARK: RemoteSheetTarget

    func testRemoteSheetTargetKeysOnTheRemoteNameNotTheFreshUUID() {
        let remote = Remote(name: "nas", type: "sftp")
        let first = RemoteSheetTarget(remote)
        let second = RemoteSheetTarget(remote)
        XCTAssertNotEqual(remote.id, remote.id, "Remote.id is a new UUID per access - why the target exists")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.id, "nas")
        XCTAssertEqual(first.type, "sftp")
    }

    func testRemoteSheetTargetForNamelessRemoteIsEmptyNamed() {
        let target = RemoteSheetTarget(Remote(name: nil, type: "s3"))
        XCTAssertEqual(target.name, "")
        XCTAssertEqual(target.id, "")
    }

    // MARK: FilesystemNotice

    func testFilesystemNoticesWithTheSameTextStillDifferByIdentity() {
        let a = FilesystemNotice(remote: "nas", message: "Moved to FSKit", isRefusal: false)
        let b = FilesystemNotice(remote: "nas", message: "Moved to FSKit", isRefusal: false)
        XCTAssertNotEqual(a, b, "the older notice's timer must not clear the newer one")
        XCTAssertEqual(a, a)
        XCTAssertNotEqual(a.id, b.id)
    }
}
