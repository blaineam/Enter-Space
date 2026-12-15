//
//  PhotosBackupRunPreambleTests.swift
//  EnterSpaceTests
//
//  The part of a Photos backup that does not need a Photos library: the
//  authorization gate, the destination lock, the backup-database download or
//  fresh start, the force / verify / repair destination scans, the phase and
//  progress reporting, and the scheduled-sync wrapper around it all.
//
//  SAFETY: the library is never enumerated. Every run is restricted with
//  `onlyLocalIdentifiers` to an identifier that cannot exist, so PhotoKit has
//  nothing to return even in a host that holds Photos access (an empty identifier
//  list would mean "the whole library", so it is never passed). The authorization
//  status is forced to `.authorized` for the duration of a test so that nothing
//  ever prompts, and restored afterwards.
//

import XCTest
import Photos
@testable import EnterSpace

@MainActor
class PhotosRunCase: XCTestCase {

    nonisolated static let noSuchAsset: Set<String> = ["00000000-0000-0000-0000-00000000DEAD/L0/001"]
    var manager: PhotosBackupManager { PhotosBackupManager.shared }
    private var savedStatus: PHAuthorizationStatus = .notDetermined
    var tempDirs: [URL] = []

    override func setUp() async throws {
        try await super.setUp()
        savedStatus = manager.authorizationStatus
        manager.authorizationStatus = .authorized
    }

    override func tearDown() async throws {
        manager.authorizationStatus = savedStatus
        for url in tempDirs { try? FileManager.default.removeItem(at: url) }
        try await super.tearDown()
    }

    func tempDir(_ hint: String = "pb") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-\(hint)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirs.append(url)
        return url
    }

    func photosSync(remote: String? = nil, path: String, configure: (inout ScheduledSync) -> Void = { _ in }) -> ScheduledSync {
        var sync = ScheduledSync(
            name: "Photos \(UUID().uuidString.prefix(6))", sourcePath: "", sourceRemote: nil,
            destinationPath: path, destinationRemote: remote, syncType: .photosBackup, triggers: [.manual],
            isEnabled: false, notifyOnSuccess: false, notifyOnFailure: false)
        configure(&sync)
        // The working copy of the backup database lives in the temp directory, keyed by sync id.
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotosBackupDB-\(sync.id.uuidString)").appendingPathExtension("pbsdb")
        addTeardownBlock { try? FileManager.default.removeItem(at: work) }
        return sync
    }

    /// Collects what the run reports about itself.
    final class Observed: @unchecked Sendable {
        private let lock = NSLock()
        private var _phases: [String] = []
        private var _counts: [Int] = []
        private var _progress: [PhotosBackupResult] = []
        func phase(_ p: String) { lock.lock(); _phases.append(p); lock.unlock() }
        func count(_ c: Int) { lock.lock(); _counts.append(c); lock.unlock() }
        func progress(_ r: PhotosBackupResult) { lock.lock(); _progress.append(r); lock.unlock() }
        var phases: [String] { lock.lock(); defer { lock.unlock() }; return _phases }
        var counts: [Int] { lock.lock(); defer { lock.unlock() }; return _counts }
        var progresses: [PhotosBackupResult] { lock.lock(); defer { lock.unlock() }; return _progress }
    }

    func execute(_ sync: ScheduledSync, local: URL? = nil, force: Bool = false, verifyOnly: Bool = false,
                 repairPlan: PhotosRepairPlan? = nil, observed: Observed = Observed()) async throws -> PhotosBackupResult {
        try await manager.executePhotosBackup(
            sync: sync, destinationURL: local, destinationRemote: sync.destinationRemote,
            destinationPath: sync.destinationPath, forceBackup: force,
            onlyLocalIdentifiers: Self.noSuchAsset, verifyOnly: verifyOnly, repairPlan: repairPlan,
            assetCountHandler: { observed.count($0) }, phaseHandler: { observed.phase($0) },
            progressCallback: { observed.progress($0) })
    }

    func settled() async throws {
        for _ in 0..<200 where manager.isExporting { try await Task.sleep(nanoseconds: 10_000_000) }
    }
}

final class PhotosBackupRunPreambleTests: PhotosRunCase {

    func testWithoutPhotosAccessTheRunStopsBeforeTouchingAnything() async throws {
        manager.authorizationStatus = .denied
        let dest = try tempDir()
        let sync = photosSync(path: dest.path)
        do {
            _ = try await execute(sync, local: dest)
            XCTFail("a denied library must not run")
        } catch let error as PhotosBackupError {
            guard case .notAuthorized = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dest.path), [], "nothing was written")
    }

    func testAnEmptyLibraryPassReportsItsPhasesAndReturnsAnEmptyResult() async throws {
        let dest = try tempDir()
        let observed = Observed()
        let result = try await execute(photosSync(path: dest.path), local: dest, observed: observed)

        XCTAssertEqual(result.exported, 0)
        XCTAssertEqual(result.errors, 0)
        XCTAssertEqual(result.totalBytes, 0)
        XCTAssertEqual(observed.counts, [0])
        XCTAssertTrue(observed.phases.first?.hasPrefix("starting") == true, "\(observed.phases)")
        XCTAssertTrue(observed.phases.contains("Reading your Photos library"))
        XCTAssertTrue(observed.phases.contains("Library read: 0 items"))
        XCTAssertTrue(result.logEntries.contains { $0.fileName.contains("Found 0 items in Photos library") })
        XCTAssertTrue(observed.progresses.last?.logEntries.contains { $0.fileName.contains("Found 0 items") } == true,
                      "the caller is told what the library pass found")
        try await settled()
        XCTAssertFalse(manager.isExporting)
        XCTAssertNil(manager.errorMessage)
    }

    func testAVerifyPassIsAForcePassThatNeverTouchesTheBackupDatabase() async throws {
        let dest = try tempDir()
        let observed = Observed()
        let result = try await execute(photosSync(path: dest.path), local: dest, verifyOnly: true, observed: observed)
        XCTAssertEqual(result.exported, 0)
        XCTAssertTrue(observed.phases.first?.contains("verifyOnly true") == true, "\(observed.phases)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathComponent(PhotosBackupSQLiteStore.filename).path),
                       "a check must not leave a database at the destination")
    }

    func testARepairStartsFromTheChecksFindingsWithoutRescanningTheDestination() async throws {
        let dest = try tempDir()
        let file = dest.appendingPathComponent("2021/04/17/IMG_1.HEIC")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("12345".utf8).write(to: file)
        let plan = PhotosRepairPlan(missing: ["2021/04/17/img_1.heic"], wrongSize: [])
        let result = try await execute(photosSync(path: dest.path), local: dest, force: true, repairPlan: plan)
        XCTAssertTrue(result.logEntries.contains { $0.fileName == "Force mode: found 0 files, will verify all photos" },
                      "a repair trusts the check's findings: the destination is not read again (\(result.logEntries.map(\.fileName)))")
    }

    func testAnExistingDatabaseAtALocalDestinationIsLoaded() async throws {
        let dest = try tempDir()
        _ = try PhotosBackupSQLiteStore(at: dest.appendingPathComponent(PhotosBackupSQLiteStore.filename))
        let result = try await execute(photosSync(path: dest.path), local: dest)
        XCTAssertTrue(result.logEntries.contains { $0.fileName.hasPrefix("Database loaded:") }, "\(result.logEntries.map(\.fileName))")
    }
}

/// The wrapper the schedule uses for a library change: same run, bookkeeping around it.
final class PhotosTargetedSyncTests: StubJobRunCase {

    private var savedStatus: PHAuthorizationStatus = .notDetermined
    override func setUp() async throws {
        try await super.setUp()
        savedStatus = PhotosBackupManager.shared.authorizationStatus
        PhotosBackupManager.shared.authorizationStatus = .authorized
    }
    override func tearDown() async throws {
        PhotosBackupManager.shared.authorizationStatus = savedStatus
        try await super.tearDown()
    }

    func testALibraryChangeRunsThePhotosBackupForJustTheChangedItemsAndRecordsIt() async throws {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-photos-target-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dest) }
        let sync = makeSync(.photosBackup) {
            $0.sourcePath = ""
            $0.sourceRemote = nil
            $0.destinationRemote = nil
            $0.destinationPath = dest.path
            $0.triggers = [.fileChange]
        }
        let seen = executionIDs(of: sync)

        await manager.executeTargetedPhotosSync(sync, changedIdentifiers: PhotosRunCase.noSuchAsset)

        let execution = try XCTUnwrap(lastExecution(of: sync, excluding: seen))
        XCTAssertEqual(execution.status, .completed, execution.errorMessage ?? "")
        XCTAssertEqual(execution.triggeredBy, .fileChange)
        XCTAssertEqual(stored(sync)?.lastRunStatus, .completed)
        XCTAssertFalse(manager.isScheduledSyncInFlight(sync.id))
        XCTAssertFalse(manager.activeExecutions.contains { $0.syncId == sync.id })
    }

    func testARunAlreadyInFlightIsNotStartedASecondTime() async throws {
        let sync = makeSync(.photosBackup) { $0.sourcePath = ""; $0.sourceRemote = nil; $0.destinationRemote = nil }
        manager.markScheduledSyncInFlight(sync.id)
        defer { manager.clearScheduledSyncInFlight(sync.id) }
        let seen = executionIDs(of: sync)
        await manager.executeTargetedPhotosSync(sync, changedIdentifiers: PhotosRunCase.noSuchAsset)
        XCTAssertNil(lastExecution(of: sync, excluding: seen))
    }
}

#if os(macOS)
/// The remote-destination halves, against the hermetic rclone (lock, database probe, scans).
final class PhotosBackupRemoteRunTests: HermeticRCTestCase {

    private var folder = ""
    private var savedStatus: PHAuthorizationStatus = .notDetermined
    @MainActor private var manager: PhotosBackupManager { PhotosBackupManager.shared }

    @MainActor override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("pbrun")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent(folder), withIntermediateDirectories: true)
        savedStatus = manager.authorizationStatus
        manager.authorizationStatus = .authorized
    }

    @MainActor override func tearDown() async throws {
        manager.authorizationStatus = savedStatus
        try? FileManager.default.removeItem(at: harness.localDir.appendingPathComponent(folder))
        try await super.tearDown()
    }

    @MainActor private func run(remote: String = "qa_local", force: Bool = false, verifyOnly: Bool = false,
                                ids: Set<String> = PhotosRunCase.noSuchAsset) async throws -> PhotosBackupResult {
        let sync = ScheduledSync(name: "Photos remote \(UUID().uuidString.prefix(6))", sourcePath: "", sourceRemote: nil,
                                 destinationPath: folder, destinationRemote: remote, syncType: .photosBackup, triggers: [.manual],
                                 isEnabled: false, notifyOnSuccess: false, notifyOnFailure: false)
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotosBackupDB-\(sync.id.uuidString)").appendingPathExtension("pbsdb")
        defer { try? FileManager.default.removeItem(at: work) }
        return try await manager.executePhotosBackup(
            sync: sync, destinationURL: nil, destinationRemote: remote, destinationPath: folder,
            forceBackup: force, onlyLocalIdentifiers: ids, verifyOnly: verifyOnly)
    }

    @MainActor func testARemotePassTakesAndReleasesTheDestinationLock() async throws {
        let result = try await run()
        XCTAssertEqual(result.exported, 0)
        // The release runs in a Task started as the pass unwinds; wait (bounded) for it.
        var names: [String] = []
        for _ in 0..<100 {
            names = try await harness.names("qa_local:", folder)
            if names.isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(names, [], "no lock file is left behind: \(names)")
    }

    @MainActor func testARemoteForcePassScansTheDestinationYearByYear() async throws {
        try harness.writeLocal("\(folder)/2021/04/17/IMG_1.HEIC", "12345")
        try harness.writeLocal("\(folder)/2022/01/02/Clip.MOV", "1234567")
        let result = try await run(force: true)
        XCTAssertTrue(result.logEntries.contains { $0.fileName == "Force mode: found 2 files, will verify all photos" },
                      "\(result.logEntries.map(\.fileName))")
    }

    @MainActor func testARemoteRecheckOfSpecificItemsReadsOnlyTheirMonths() async throws {
        try harness.writeLocal("\(folder)/2021/04/17/IMG_1.HEIC", "12345")
        let result = try await run(verifyOnly: true)
        XCTAssertEqual(result.errors, 0)
    }

    @MainActor func testAnUnknownRemoteFailsAtTheLockBeforeAnythingIsRead() async throws {
        do {
            _ = try await run(remote: "qa_no_such_remote")
            XCTFail("an unreachable destination must not run")
        } catch let error as PhotosBackupError {
            guard case .lockAcquisitionFailed = error else { return XCTFail("\(error)") }
        }
    }
}
#endif
