//
//  PhotosBackupStoreTests.swift
//  EnterSpaceTests
//
//  `.pbsdb` is Photos Backup's record of what has already reached the
//  destination. If a lookup misses, the asset is re-uploaded; if it falsely
//  hits, a photo is silently never backed up. These cover the dedupe keys
//  (identifier, case-insensitive path, the synthesized date-path alias used
//  across devices), deletion, the destination-scan table, persistence across
//  reopen, and the one-shot migration from the legacy `.pbson` JSON.
//

import XCTest
@testable import EnterSpace

final class PhotosBackupStoreTests: XCTestCase {

    private var dir: URL!
    private var dbURL: URL { dir.appendingPathComponent(PhotosBackupSQLiteStore.filename) }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    func testIdentifierAndPathLookupsAreCaseInsensitiveOnPath() async throws {
        let store = try PhotosBackupSQLiteStore(at: dbURL)
        await store.addEntry(identifier: "ABC/L0/001", path: "2025/07/04/IMG_0001.HEIC",
                             fileSize: 2_000_000, originalFilename: "IMG_0001.HEIC", mediaType: "photo")

        let hasId = await store.hasIdentifier("ABC/L0/001")
        let hasOtherId = await store.hasIdentifier("ABC/L0/002")
        let hasPath = await store.hasPath("2025/07/04/img_0001.heic")
        let hasOtherPath = await store.hasPath("2025/07/04/IMG_0002.HEIC")
        XCTAssertTrue(hasId)
        XCTAssertFalse(hasOtherId)
        XCTAssertTrue(hasPath)
        XCTAssertFalse(hasOtherPath)
        let c = await store.count()
        XCTAssertEqual(c, 1)
    }

    /// A device that exported "IMG_0001 (1).HEIC" must still match another
    /// device's "IMG_0001.HEIC" for the same day via the date-path alias.
    func testSynthesizedDatePathAliasMatchesAcrossDevices() async throws {
        let store = try PhotosBackupSQLiteStore(at: dbURL)
        await store.addEntry(identifier: "id1", path: "Backup/2024/12/25/IMG_0001 (1).HEIC",
                             fileSize: 1, originalFilename: "IMG_0001.HEIC", mediaType: "photo")
        let synthesized = await store.hasPath("2024/12/25/img_0001.heic")
        XCTAssertTrue(synthesized)
        let wrongDay = await store.hasPath("2024/12/26/img_0001.heic")
        XCTAssertFalse(wrongDay)
    }

    func testReAddingSameIdentifierReplacesNotDuplicates() async throws {
        let store = try PhotosBackupSQLiteStore(at: dbURL)
        await store.addEntry(identifier: "id1", path: "a/2025/01/01/x.jpg", fileSize: 1, originalFilename: "x.jpg", mediaType: "photo")
        await store.addEntry(identifier: "id1", path: "a/2025/01/01/x.jpg", fileSize: 99, originalFilename: "x.jpg", mediaType: "photo")
        let entries = await store.allEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.fileSize, 99)
    }

    func testRemoveEntryDropsItsAliasesButKeepsOthers() async throws {
        let store = try PhotosBackupSQLiteStore(at: dbURL)
        await store.addEntry(identifier: "gone", path: "2025/01/01/a.jpg", fileSize: 1, originalFilename: "a.jpg", mediaType: "photo")
        await store.addEntry(identifier: "kept", path: "2025/01/01/b.jpg", fileSize: 1, originalFilename: "b.jpg", mediaType: "photo")
        await store.addPathAlias("Other/Device/c.jpg")

        await store.removeEntry(identifier: "gone")

        let goneId = await store.hasIdentifier("gone")
        let gonePath = await store.hasPath("2025/01/01/a.jpg")
        let keptPath = await store.hasPath("2025/01/01/b.jpg")
        let alias = await store.hasPath("other/device/C.JPG")
        XCTAssertFalse(goneId)
        XCTAssertFalse(gonePath, "a deleted asset must be eligible for re-upload")
        XCTAssertTrue(keptPath)
        XCTAssertTrue(alias, "identifier-less destination aliases must not be swept with it")
    }

    func testBatchInsertAndPersistenceAcrossReopen() async throws {
        do {
            let store = try PhotosBackupSQLiteStore(at: dbURL)
            let batch = (0..<250).map {
                PhotosBackupSQLiteStore.BatchEntry(identifier: "id\($0)", path: "2025/02/03/IMG_\($0).JPG",
                                                   fileSize: Int64($0), originalFilename: "IMG_\($0).JPG",
                                                   mediaType: $0.isMultiple(of: 2) ? "photo" : "video",
                                                   exportedAt: Date(timeIntervalSince1970: 1))
            }
            await store.addEntriesBatch(batch)
            await store.addPathAliasesBatch(["Dest/Only/Z.MOV"])
            await store.checkpoint()
        }
        let reopened = try PhotosBackupSQLiteStore(at: dbURL)
        let count = await reopened.count()
        let id = await reopened.hasIdentifier("id249")
        let alias = await reopened.hasPath("dest/only/z.mov")
        XCTAssertEqual(count, 250)
        XCTAssertTrue(id)
        XCTAssertTrue(alias)
    }

    func testDestScanSizesAndClear() async throws {
        let store = try PhotosBackupSQLiteStore(at: dbURL)
        await store.addDestScanBatch([(path: "2025/01/01/A.JPG", fileSize: 123), (path: "2025/01/01/b.mov", fileSize: 0)])
        let a = await store.destScanFileSize(forPath: "2025/01/01/a.jpg")
        let b = await store.destScanFileSize(forPath: "2025/01/01/B.MOV")
        let missing = await store.destScanFileSize(forPath: "2025/01/01/c.jpg")
        XCTAssertEqual(a, 123)
        XCTAssertEqual(b, 0, "a zero-byte destination file is present (and wrong), not missing")
        XCTAssertNil(missing)
        await store.clearDestScan()
        let afterClear = await store.destScanFileSize(forPath: "2025/01/01/a.jpg")
        XCTAssertNil(afterClear, "a previous scan must not leak into the next run")
    }

    func testClearAllEmptiesEverything() async throws {
        let store = try PhotosBackupSQLiteStore(at: dbURL)
        await store.addEntry(identifier: "x", path: "2025/01/01/x.jpg", fileSize: 1, originalFilename: "x.jpg", mediaType: "photo")
        await store.addPathAlias("y.jpg")
        await store.clearAll()
        let c = await store.count()
        let p = await store.hasPath("y.jpg")
        XCTAssertEqual(c, 0)
        XCTAssertFalse(p)
    }

    func testImportsLegacyPBSONIncludingCrossDevicePaths() async throws {
        var legacy = PhotosBackupDatabase(syncId: UUID())
        legacy.entries = [
            "L1": PhotosBackupEntry(path: "2023/05/06/IMG_1.HEIC", exportedDate: Date(timeIntervalSince1970: 100),
                                    fileSize: 10, originalFilename: "IMG_1.HEIC", mediaType: "photo"),
            "L2": PhotosBackupEntry(path: "2023/05/06/VID_2.MOV", exportedDate: Date(timeIntervalSince1970: 200),
                                    fileSize: 20, originalFilename: "VID_2.MOV", mediaType: "video"),
        ]
        legacy.allPaths = ["2023/05/07/from_ipad.heic"]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let jsonURL = dir.appendingPathComponent(PhotosBackupDatabase.legacyFilename)
        try encoder.encode(legacy).write(to: jsonURL)

        let store = try PhotosBackupSQLiteStore(at: dbURL)
        let imported = try await store.importFromJSON(at: jsonURL)
        XCTAssertEqual(imported, 2)
        let l2 = await store.hasIdentifier("L2")
        let ipad = await store.hasPath("2023/05/07/FROM_IPAD.HEIC")
        XCTAssertTrue(l2)
        XCTAssertTrue(ipad)
        let types = await store.allEntries().reduce(into: [String: String]()) { $0[$1.identifier] = $1.mediaType }
        XCTAssertEqual(types, ["L1": "photo", "L2": "video"])
    }

    func testCorruptLegacyJSONThrowsAndLeavesStoreUsable() async throws {
        let jsonURL = dir.appendingPathComponent(".pbson")
        try Data("{not json".utf8).write(to: jsonURL)
        let store = try PhotosBackupSQLiteStore(at: dbURL)
        do {
            _ = try await store.importFromJSON(at: jsonURL)
            XCTFail("corrupt .pbson must throw")
        } catch {}
        await store.addEntry(identifier: "ok", path: "p", fileSize: 1, originalFilename: "p", mediaType: "photo")
        let ok = await store.hasIdentifier("ok")
        XCTAssertTrue(ok)
    }

    func testTemplateBuildsSafeDailyPhotosBackup() {
        let sync = PhotosBackupTemplate.make(destinationRemote: "vault", destinationPath: "Backup/Photos")
        XCTAssertEqual(sync.syncType, .photosBackup)
        XCTAssertEqual(sync.name, "Photos — vault")
        XCTAssertEqual(sync.destinationRemote, "vault")
        XCTAssertEqual(sync.destinationPath, "Backup/Photos")
        XCTAssertEqual(sync.photosSyncDeletions, false, "never delete from the destination by default")
        XCTAssertEqual(sync.backupDirEnabled, false)
        XCTAssertEqual(sync.triggers.count, 1)
        XCTAssertEqual(PhotosBackupTemplate.make(destinationRemote: nil, destinationPath: "/x").name, "Photos Backup")
    }
}
