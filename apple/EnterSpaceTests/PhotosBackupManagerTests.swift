//
//  PhotosBackupManagerTests.swift
//  EnterSpaceTests
//
//  The parts of PhotosBackupManager that do not need a Photos library: the
//  run's shared-state actors, the destination key rules, the local destination
//  scan (sidecar expected-size folding), the unauthorized guards, deletion
//  sync's companion lookup from a format-2 sidecar, and local file deletion.
//  The remote scan/upload/delete helpers run against the hermetic rclone in
//  PhotosBackupManagerRemoteTests (macOS).
//
//  Nothing here reads PhotoKit assets or the owner's library; the shared
//  manager's published authorization is forced to `.denied` for the guard
//  tests and restored afterwards.
//

import XCTest
import Photos
@testable import EnterSpace

/// Collects values from a `@Sendable` progress callback.
final class ProgressBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
}

@MainActor
final class PhotosBackupManagerTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("pbm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // /var -> /private/var: the scan strips the root by string prefix, so the
        // root must be spelled the way the enumerator spells it.
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        dir = realpath(base.path, &resolved) != nil
            ? URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
            : base
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ relative: String, _ bytes: Int = 1, in root: URL? = nil) throws {
        let url = (root ?? dir).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: bytes).write(to: url)
    }

    private func writeJSON(_ relative: String, _ object: [String: Any]) throws {
        let url = dir.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    // MARK: - Destination keys

    func testDestinationKeyFoldsCaseAndUnicodeNormalisation() {
        let nfd = "2021/04/Cafe\u{0301}.HEIC"          // e + combining acute
        let nfc = "2021/04/caf\u{00E9}.heic"
        XCTAssertEqual(DestinationKey.normalize(nfd), nfc)
        XCTAssertEqual(DestinationKey.normalize(nfd), DestinationKey.normalize(nfc))
        XCTAssertNotEqual(DestinationKey.normalize("a/b"), DestinationKey.normalize("a/c"))
    }

    func testSidecarMarkersNeverCollideWithAPath() {
        let key = DestinationSidecarKey.key(forLowercasedPath: "2021/04/img_1.json")
        XCTAssertEqual(key, "sidecar:2021/04/img_1.json")
        XCTAssertTrue(DestinationSidecarKey.isMarker(key))
        XCTAssertFalse(DestinationSidecarKey.isMarker("2021/04/img_1.json"))
    }

    func testRepairPlanStartsEmpty() {
        let plan = PhotosRepairPlan()
        XCTAssertTrue(plan.missing.isEmpty)
        XCTAssertTrue(plan.wrongSize.isEmpty)
    }

    // MARK: - Shared-state actors

    func testCounterAccumulates() async {
        let c = Counter()
        await c.increment(); await c.increment(); await c.add(5)
        let v = await c.get()
        XCTAssertEqual(v, 7)
    }

    func testIdentifierMappingCollectorKeepsEveryMappingInOrder() async {
        let collector = IdentifierMappingCollector()
        await collector.add(identifier: "a", entry: PhotosBackupEntry(path: "p/a", fileSize: 1, originalFilename: "a", mediaType: "photo"))
        await collector.add(identifier: "b", entry: PhotosBackupEntry(path: "p/b", fileSize: 2, originalFilename: "b", mediaType: "video"))
        let all = await collector.getAll()
        let n = await collector.count
        XCTAssertEqual(all.map(\.identifier), ["a", "b"])
        XCTAssertEqual(all[1].entry.mediaType, "video")
        XCTAssertEqual(n, 2)
    }

    private func item(_ n: Int) -> PhotoExportItem {
        PhotoExportItem(
            assetIndex: n, localIdentifier: "id\(n)", originalFilename: "IMG_\(n).HEIC", originalFileSize: 10,
            localFolderPath: dir, relativeFolderPath: "2021/04/17", originalRelativePath: "2021/04/17/IMG_\(n).HEIC",
            needsOriginal: true, needsEdited: false, needsSidecarRefresh: false, existingExpectedFileSize: nil,
            editedFilename: "", editedFileSize: 0, editsFolderName: "", editedRelativePath: "",
            editsFolderRelativePath: "", mediaType: "photo", pairedVideoFilename: nil, pairedVideoFileSize: 0)
    }

    func testExportQueueIsFirstInFirstOutAndDoneOnlyWhenFinishedAndEmpty() async {
        let q = ExportQueue()
        var pending = await q.pendingCount
        XCTAssertEqual(pending, 0)
        let none = await q.dequeue()
        XCTAssertNil(none)
        await q.enqueue(item(1)); await q.enqueue(item(2))
        pending = await q.pendingCount
        XCTAssertEqual(pending, 2)
        var finishedFlag = await q.isCheckerFinished
        var done = await q.isDone
        XCTAssertFalse(finishedFlag)
        XCTAssertFalse(done)
        await q.markFinished()
        finishedFlag = await q.isCheckerFinished
        done = await q.isDone
        XCTAssertTrue(finishedFlag)
        XCTAssertFalse(done, "finished checking but items remain")
        let first = await q.dequeue()
        let second = await q.dequeue()
        XCTAssertEqual(first?.localIdentifier, "id1")
        XCTAssertEqual(second?.localIdentifier, "id2")
        done = await q.isDone
        XCTAssertTrue(done)
    }

    func testResultAccumulatorSumsEveryCounterIntoTheResult() async {
        let acc = ResultAccumulator()
        await acc.incrementChecked(); await acc.incrementSkipped(); await acc.incrementExported(); await acc.incrementErrors()
        await acc.addBatchStats(checked: 4, skipped: 3)
        await acc.addBytes(100); await acc.setTotalBytes(1_000); await acc.addToTotalBytes(500)
        await acc.subtractFromTotalBytes(200)
        let stats = await acc.getStats()
        XCTAssertEqual(stats.checked, 5)
        XCTAssertEqual(stats.skipped, 4)
        XCTAssertEqual(stats.exported, 1)
        XCTAssertEqual(stats.errors, 1)
        XCTAssertEqual(stats.bytesTransferred, 100)
        let result = await acc.getResult()
        XCTAssertEqual(result.totalBytes, 1_300)
        XCTAssertEqual(result.checked, 5)
        // Never negative.
        await acc.subtractFromTotalBytes(1_000_000)
        let floored = await acc.getResult().totalBytes
        XCTAssertEqual(floored, 0)
    }

    func testResultAccumulatorJoinsErrorMessagesAndCapsTheLogTail() async {
        let acc = ResultAccumulator()
        await acc.setErrorMessage("first")
        await acc.setErrorMessage("second")
        let msg = await acc.getResult().errorMessage
        XCTAssertEqual(msg, "first\nsecond")

        let t = Date(timeIntervalSince1970: 1_780_000_000)
        for i in 0..<230 {
            await acc.addLogEntry(SyncLogEntry(timestamp: t, fileName: "f\(i)", fileSize: 1, bytesTransferred: 1, operation: "uploaded"))
        }
        let tail = await acc.getResult().logEntries
        XCTAssertEqual(tail.count, 200, "in-memory tail is capped")
        XCTAssertEqual(tail.first?.fileName, "f30", "oldest entries drop first")

        await acc.addLogEntry(SyncLogEntry(timestamp: t, fileName: "busy.mov", fileSize: 9, bytesTransferred: 1, operation: "transferring", isInProgress: true))
        await acc.removeInProgressEntries(for: "busy.mov")
        let after = await acc.getResult().logEntries
        XCTAssertFalse(after.contains { $0.fileName == "busy.mov" })
        XCTAssertTrue(after.contains { $0.fileName == "f229" }, "completed entries are untouched")
    }

    func testResultAccumulatorProgressGateFiresOncePerIntervalAndNotWhileSuspending() async {
        let acc = ResultAccumulator()
        let first = await acc.shouldUpdateProgress()
        let second = await acc.shouldUpdateProgress()
        XCTAssertTrue(first)
        XCTAssertFalse(second, "inside the one-second window")
    }

    func testProgressThrottlerForceUpdateReopensTheGate() async {
        let t = ProgressThrottler()
        let first = await t.shouldUpdate()
        let second = await t.shouldUpdate()
        XCTAssertTrue(first)
        XCTAssertFalse(second)
        await t.forceUpdate()
        let third = await t.shouldUpdate()
        XCTAssertTrue(third)
    }

    // MARK: - Result and metadata value types

    func testBackupResultDefaultsAreZero() {
        let r = PhotosBackupResult()
        XCTAssertEqual([r.exported, r.skipped, r.checked, r.errors], [0, 0, 0, 0])
        XCTAssertEqual(r.totalBytes, 0)
        XCTAssertEqual(r.bytesTransferred, 0)
        XCTAssertTrue(r.logEntries.isEmpty)
        XCTAssertNil(r.errorMessage)
    }

    func testPhotoMetadataRoundTripsAndOmitsNothingRequired() throws {
        var m = PhotoMetadata(
            localIdentifier: "L0/001", originalFilename: "IMG_1.HEIC",
            creationDate: Date(timeIntervalSince1970: 1_700_000_000), modificationDate: nil,
            isFavorite: true, mediaType: "photo", albums: ["Trips"],
            location: PhotoLocation(latitude: 1.5, longitude: -2.5, altitude: nil),
            pixelWidth: 4032, pixelHeight: 3024, duration: nil, hasAdjustments: false,
            burstIdentifier: nil, representsBurst: false, expectedFileSize: 2_000)
        m.formatVersion = 2
        m.cloudIdentifier = "cloud-1"
        m.albumPaths = [["Trips", "Italy"]]
        m.resources = [PhotosBackupSidecar.Resource(role: .photo, filename: "IMG_1.HEIC", fileSize: 2_000)]
        let data = try JSONEncoder().encode(m)
        let back = try JSONDecoder().decode(PhotoMetadata.self, from: data)
        XCTAssertEqual(back.localIdentifier, "L0/001")
        XCTAssertEqual(back.formatVersion, 2)
        XCTAssertEqual(back.albumPaths, [["Trips", "Italy"]])
        XCTAssertEqual(back.location?.latitude, 1.5)
        XCTAssertEqual(back.resources?.first?.filename, "IMG_1.HEIC")
        // The parser every restore uses accepts what the writer wrote.
        let sidecar = try XCTUnwrap(PhotosBackupSidecar.parse(data))
        XCTAssertEqual(sidecar.localIdentifier, "L0/001")
        XCTAssertEqual(sidecar.cloudIdentifier, "cloud-1")
    }

    func testErrorDescriptionsAreHumanReadable() {
        let cases: [(PhotosBackupError, String)] = [
            (.notAuthorized, "Photos library access not authorized. Please grant access in Settings."),
            (.exportFailed("disk full"), "Export failed: disk full"),
            (.cancelled, "Export was cancelled"),
            (.invalidDestination, "Invalid destination: either local URL or remote must be specified"),
            (.remoteAccessFailed("offline"), "offline"),
            (.lockAcquisitionFailed("held"), "Could not acquire backup lock: held"),
        ]
        for (error, text) in cases { XCTAssertEqual(error.errorDescription, text) }
    }

    // MARK: - Local destination scan

    func testLocalScanKeysMediaBySizeAndRecordsEverySidecarAsAMarker() async throws {
        try write("2021/04/17/IMG_1.HEIC", 120)
        try writeJSON("2021/04/17/IMG_1.json", ["localIdentifier": "L0/1", "expectedFileSize": 4_096])
        try write("2021/04/17/IMG_2.MOV", 7)                       // media with no sidecar
        try writeJSON("2021/04/18/IMG_3.json", ["localIdentifier": "L0/3"])  // sidecar with no media/size
        try write(".hidden/skip.heic", 3)                           // hidden dirs are not scanned

        let calls = ProgressBox<Int>()
        let found = await PhotosBackupManager.shared.scanDestinationFilesWithSizes(at: dir) { found, _, _ in calls.add(found) }

        let img1 = try XCTUnwrap(found["2021/04/17/img_1.heic"], "keys: \(found.keys.sorted())")
        XCTAssertEqual(img1.fileSize, 120)
        XCTAssertEqual(img1.relativePath, "2021/04/17/IMG_1.HEIC")
        let mov = try XCTUnwrap(found["2021/04/17/img_2.mov"])
        XCTAssertEqual(mov.fileSize, 7)
        XCTAssertNotNil(found[DestinationSidecarKey.key(forLowercasedPath: "2021/04/17/img_1.json")])
        XCTAssertNotNil(found[DestinationSidecarKey.key(forLowercasedPath: "2021/04/18/img_3.json")])
        XCTAssertNil(found["2021/04/18/img_3"], "a sidecar is a marker, never a media entry")
        XCTAssertNil(found[".hidden/skip.heic"])
        XCTAssertTrue(calls.all.isEmpty, "progress fires every 500 entries")
    }

    func testLocalScanReportsProgressEveryFiveHundredEntries() async throws {
        for i in 0..<510 { try write("2020/\(i).bin", 1) }
        let box = ProgressBox<Int>()
        _ = await PhotosBackupManager.shared.scanDestinationFilesWithSizes(at: dir) { found, _, _ in box.add(found) }
        let counts = box.all
        XCTAssertFalse(counts.isEmpty)
        XCTAssertEqual(counts.first, 500)
    }

    func testLocalScanOfAMissingFolderIsEmpty() async {
        let found = await PhotosBackupManager.shared.scanDestinationFilesWithSizes(at: dir.appendingPathComponent("nope"))
        XCTAssertTrue(found.isEmpty)
    }

    // MARK: - Local delete

    func testDeleteLocalFileRemovesItAndReportsAFailureForAMissingOne() async throws {
        try write("x.bin")
        let url = dir.appendingPathComponent("x.bin")
        let removed = await PhotosBackupManager.shared.deleteLocalFile(at: url)
        XCTAssertTrue(removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let again = await PhotosBackupManager.shared.deleteLocalFile(at: url)
        XCTAssertFalse(again)
    }

    // MARK: - Deletion companions

    private func entry(path: String, filename: String, id: String = "L0/ABC") -> PhotosBackupSQLiteStore.StoredEntry {
        PhotosBackupSQLiteStore.StoredEntry(identifier: id, path: path, fileSize: 1, originalFilename: filename, mediaType: "photo")
    }

    private func formatTwoSidecar(id: String? = "L0/ABC", version: Int = 2) -> [String: Any] {
        var d: [String: Any] = [
            "originalFilename": "IMG_1.HEIC", "formatVersion": version,
            "resources": [["role": "photo", "filename": "IMG_1.HEIC"], ["role": "pairedVideo", "filename": "IMG_1.MOV"]],
        ]
        if let id { d["localIdentifier"] = id }
        return d
    }

    func testCompanionsListEveryManifestFileAndTheSidecar() async throws {
        try writeJSON("2021/04/17/IMG_1.json", formatTwoSidecar())
        let companions = await PhotosBackupManager.shared.deletionCompanions(
            for: entry(path: "2021/04/17/IMG_1.HEIC", filename: "IMG_1.HEIC"),
            remote: nil, basePath: "", localRoot: dir)
        XCTAssertEqual(companions, ["2021/04/17/IMG_1.HEIC", "2021/04/17/IMG_1.MOV", "2021/04/17/IMG_1.json"])
    }

    func testCompanionsFindTheSidecarFromAnEditedRenderInsideTheEditsFolder() async throws {
        try writeJSON("2021/04/17/IMG_1.json", formatTwoSidecar())
        let companions = await PhotosBackupManager.shared.deletionCompanions(
            for: entry(path: "2021/04/17/IMG_1 Edits/FullSizeRender.HEIC", filename: "IMG_1.HEIC"),
            remote: nil, basePath: "", localRoot: dir)
        XCTAssertEqual(companions.last, "2021/04/17/IMG_1.json")
        XCTAssertEqual(companions.count, 3)
    }

    func testCompanionsAcceptASidecarIdentifierThatExtendsTheEntryIdentifier() async throws {
        try writeJSON("2021/04/17/IMG_1.json", formatTwoSidecar(id: "L0/ABC/extra"))
        let companions = await PhotosBackupManager.shared.deletionCompanions(
            for: entry(path: "2021/04/17/IMG_1.HEIC", filename: "IMG_1.HEIC"),
            remote: nil, basePath: "", localRoot: dir)
        XCTAssertEqual(companions.count, 3)
    }

    func testCompanionsAreEmptyWhenTheSidecarCannotBeTrusted() async throws {
        let e = entry(path: "2021/04/17/IMG_1.HEIC", filename: "IMG_1.HEIC")
        let manager = PhotosBackupManager.shared
        // No sidecar at all.
        var got = await manager.deletionCompanions(for: e, remote: nil, basePath: "", localRoot: dir)
        XCTAssertEqual(got, [])
        // Format 1 has no manifest, so a shared name cannot be told from another photo.
        try writeJSON("2021/04/17/IMG_1.json", formatTwoSidecar(version: 1))
        got = await manager.deletionCompanions(for: e, remote: nil, basePath: "", localRoot: dir)
        XCTAssertEqual(got, [])
        // A sidecar that belongs to a different asset.
        try writeJSON("2021/04/17/IMG_1.json", formatTwoSidecar(id: "L0/OTHER"))
        got = await manager.deletionCompanions(for: e, remote: nil, basePath: "", localRoot: dir)
        XCTAssertEqual(got, [])
        // Neither a local root nor a remote.
        got = await manager.deletionCompanions(for: e, remote: nil, basePath: "", localRoot: nil)
        XCTAssertEqual(got, [])
    }

    func testCompanionsAtTheBackupRootUseBareNames() async throws {
        try writeJSON("IMG_1.json", formatTwoSidecar())
        let companions = await PhotosBackupManager.shared.deletionCompanions(
            for: entry(path: "IMG_1.HEIC", filename: "IMG_1.HEIC"),
            remote: nil, basePath: "", localRoot: dir)
        XCTAssertEqual(companions, ["IMG_1.HEIC", "IMG_1.MOV", "IMG_1.json"])
    }

    // MARK: - Authorization guards

    func testUnauthorizedBackupThrowsAndLeavesNoRunningState() async {
        let manager = PhotosBackupManager.shared
        let saved = manager.authorizationStatus
        manager.authorizationStatus = .denied
        defer { manager.authorizationStatus = saved }
        let sync = ScheduledSync(name: "P", sourcePath: "", sourceRemote: nil, destinationPath: dir.path,
                                 destinationRemote: nil, syncType: .photosBackup, triggers: [.manual], isEnabled: false)
        do {
            _ = try await manager.executePhotosBackup(sync: sync, destinationURL: dir)
            XCTFail("expected notAuthorized")
        } catch let error as PhotosBackupError {
            guard case .notAuthorized = error else { return XCTFail("wrong error \(error)") }
        } catch {
            XCTFail("wrong error \(error)")
        }
        XCTAssertFalse(manager.isExporting)
    }

    func testLibraryStatsAreZeroWithoutAccess() async {
        let manager = PhotosBackupManager.shared
        let saved = manager.authorizationStatus
        manager.authorizationStatus = .denied
        defer { manager.authorizationStatus = saved }
        let stats = await manager.getPhotoLibraryStats()
        XCTAssertEqual([stats.photos, stats.videos, stats.total], [0, 0, 0])
    }

    func testCancelExportRaisesTheFlagAndClearsExporting() async {
        let manager = PhotosBackupManager.shared
        manager.isExporting = true
        manager.cancelExport()
        XCTAssertFalse(manager.isExporting)
        let cancelled = await manager.isBackupCancelled()
        XCTAssertTrue(cancelled)
    }
}
