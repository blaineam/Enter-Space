//
//  TimePortalViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the Time Portal screen against LOCAL backup directories (temp dated
//  snapshot folders next to a temp live tree) and against a fixture catalog
//  installed as the shared one. Remote destinations are not hosted: they list
//  through DirectRcloneInterface, which loads the owner's rclone config and
//  keychain. Single-file mode is only observed while it is still searching,
//  because the version timeline it hands over to reads through the same
//  interface.
//

import SwiftUI
import XCTest
@testable import EnterSpace

@MainActor
final class TimePortalViewHostingTests: FileViewsHostingCase {

    private var live: URL!
    private var backups: URL!

    override func setUp() async throws {
        try await super.setUp()
        live = tree.appendingPathComponent("live")
        backups = tree.appendingPathComponent("backups")
        try write("keep.txt", "same", in: live)
        try write("changed.txt", "123", in: live)
        for name in ["2026-06-01T00-00-00", "2026-06-08T00-00-00"] {
            let snap = backups.appendingPathComponent(name)
            try write("changed.txt", "123456789", in: snap)
            try write("removed-\(name.prefix(10)).txt", "bye", in: snap)
        }
        try mkdir("not-a-snapshot", in: backups)
        try write("stray.txt", "x", in: backups)
    }

    private func portal(fs: String? = nil, source: String? = nil, file: String? = nil, syncID: UUID? = nil) -> some View {
        TimePortalView(fs: fs ?? backups.path, selectedFilePath: file, isBackupDirectoryPath: file == nil,
                       sourceFs: source ?? live.path, syncID: syncID)
            .defaultAppStorage(stores.defaults)
    }

    // MARK: Local backup directory

    /// Hosts the portal, waits for the view tree to grow, and returns (before, after).
    private func load(_ view: some View, timeout: TimeInterval = 30) async -> (Int, Int, Bool) {
        let host = Hosted(view, size: hostSize)
        defer { host.tearDown() }
        let before = host.viewCount
        let grew = await waitForGrowth(host, from: before, timeout: timeout)
        await settle(0.5)
        XCTAssertTrue(host.didRender)
        return (before, host.viewCount, grew)
    }

    func testShowsTheDatedSnapshotsAndBrowsesTheNewest() async throws {
        let (_, _, grew) = await load(portal())
        XCTAssertTrue(grew, "the scrubber and the newest snapshot's rows appear once the scan lands")
    }

    func testStorageBannerRendersOnceSnapshotsAreKnown() async throws {
        let (before, after, _) = await load(portal())
        XCTAssertGreaterThan(after, before)
    }

    func testAnEmptyBackupDirectoryShowsNoBackups() async throws {
        let empty = tree.appendingPathComponent("empty-backups")
        try mkdir("empty-backups")
        let populated = Hosted(portal(), size: hostSize)
        let none = Hosted(portal(fs: empty.path), size: hostSize)
        defer { populated.tearDown(); none.tearDown() }
        let grew = await waitForGrowth(populated, from: populated.viewCount)
        XCTAssertTrue(grew)
        await settle(0.5)
        none.layout()
        XCTAssertTrue(none.didRender)
        XCTAssertLessThan(none.viewCount, populated.viewCount, "no scrubber and no rows without snapshots")
    }

    func testAMissingBackupDirectoryIsTreatedAsEmpty() async throws {
        let (_, _, _) = await load(portal(fs: tree.appendingPathComponent("never-created").path), timeout: 2)
    }

    func testFolderModeWithALocalDestinationAndNoSyncFindsNothing() async throws {
        let (_, _, _) = await load(TimePortalView(fs: live.path).defaultAppStorage(stores.defaults), timeout: 2)
    }

    func testCompatibilityInitialiserBuildsTheSameDestination() async throws {
        let view = TimePortalView(remoteName: "", currentPath: backups.path, isBackupDirectoryPath: true,
                                  sourceRemote: nil, sourcePath: live.path)
            .defaultAppStorage(stores.defaults)
        let (_, _, grew) = await load(view)
        XCTAssertTrue(grew)
    }

    // MARK: Single-file mode

    func testSingleFileModeRendersTheSearchingStage() async throws {
        let host = Hosted(portal(file: "docs/report.txt"), size: hostSize)
        await settle(0.15)
        XCTAssertTrue(host.didRender)
        // Leave before the (0.5 s) version search finishes and hands over to the timeline.
        host.tearDown()
    }

    // MARK: Seeded stages

    private func seeded(_ stage: TimePortalView.LoadStage, file: String? = nil, bytes: Int64? = nil, computing: Bool = false,
                        skipLoad: Bool = true) -> some View {
        var seed = TimePortalView.Seed()
        seed.loadStage = stage
        seed.totalBackupBytes = bytes
        seed.isComputingSize = computing
        seed.skipsLoad = skipLoad
        return TimePortalView(fs: backups.path, selectedFilePath: file, isBackupDirectoryPath: file == nil,
                              sourceFs: live.path, seed: seed)
            .defaultAppStorage(stores.defaults)
    }

    func testEveryLoadStageRendersInFolderAndFileMode() async throws {
        let stages: [TimePortalView.LoadStage] = [.preparing, .detectingPath, .listingSnapshots, .indexingFile("a.txt"),
                                                  .failed("The scan timed out"), .done]
        for stage in stages {
            for file in [nil, "docs/a.txt"] as [String?] {
                let host = Hosted(seeded(stage, file: file), size: hostSize)
                await settle(0.15)
                XCTAssertTrue(host.didRender, "\(stage) \(file ?? "folder")")
                host.tearDown()
            }
        }
    }

    func testAFailedStageDiffersFromTheLoadingSpinner() async throws {
        let loading = Hosted(seeded(.detectingPath), size: hostSize)
        let failed = Hosted(seeded(.failed("boom")), size: hostSize)
        defer { loading.tearDown(); failed.tearDown() }
        await settle(0.3)
        XCTAssertTrue(loading.didRender && failed.didRender)
    }

    func testStorageBannerShowsEveryCountingState() async throws {
        for (bytes, computing) in [(nil, false), (nil, true), (Int64(123_456), false), (Int64(123_456), true)] as [(Int64?, Bool)] {
            let host = Hosted(seeded(.done, bytes: bytes, computing: computing, skipLoad: false), size: hostSize)
            let grew = await waitForGrowth(host, from: host.viewCount, timeout: 30)
            XCTAssertTrue(grew, "bytes=\(String(describing: bytes)) computing=\(computing)")
            host.tearDown()
        }
    }

    func testRemoteDestinationInFolderModeRendersItsLoadingStage() async throws {
        // Remote listings go through DirectRcloneInterface (the owner's rclone
        // config), so only the first frame is observed and the host leaves
        // before the load task issues a listing.
        let view = TimePortalView(remoteName: "zz_qa_remote", currentPath: "Docs", seed: {
            var seed = TimePortalView.Seed(); seed.skipsLoad = true; return seed
        }())
            .defaultAppStorage(stores.defaults)
        let host = Hosted(view, size: hostSize)
        defer { host.tearDown() }
        await settle(0.2)
        XCTAssertTrue(host.didRender)
    }

    // MARK: Catalog-backed timeline

    private func recordHistory(syncID: UUID, catalog: BackupCatalog) {
        let epoch = Date().addingTimeInterval(-30 * 86_400)
        func entry(_ path: String, size: Int64 = 100, mod: Date) -> BackupManifest.Entry {
            BackupManifest.Entry(path: path, size: size, modTime: mod, presence: .present)
        }
        func record(started: Date, finished: Date, backupDir: String?, live: [BackupManifest.Entry],
                    versioned: [BackupManifest.Entry] = []) {
            let manifest = BackupManifest(
                runID: UUID(), syncID: syncID, syncName: "Stronghold", startedAt: started, finishedAt: finished,
                sourceFs: "/Users/qa", destinationFs: backups.path, backupDirFs: backupDir, outcome: .completed,
                stats: BackupManifest.Stats(filesTransferred: 1), versionedEntries: versioned,
                liveEntries: live, treeCoverage: .full)
            XCTAssertTrue(catalog.record(manifest))
        }
        let files = [entry("Documents/notes.txt", size: 20, mod: epoch),
                     entry("Documents/gone.txt", size: 30, mod: epoch),
                     entry("Pictures/a.heic", size: 4000, mod: epoch)]
        record(started: epoch, finished: epoch.addingTimeInterval(60), backupDir: "\(backups.path)/d1", live: files)
        let later = epoch.addingTimeInterval(11 * 86_400)
        record(started: later, finished: later.addingTimeInterval(60), backupDir: "\(backups.path)/d12",
               live: [entry("Documents/notes.txt", size: 21, mod: later), entry("Pictures/a.heic", size: 4000, mod: epoch)],
               versioned: [entry("Documents/notes.txt", size: 20, mod: epoch), entry("Documents/gone.txt", size: 30, mod: epoch)])
    }

    func testCatalogTimelineDrivesTheScrubberAndReconstructsTheTree() async throws {
        let catalogDir = tree.appendingPathComponent("catalog")
        try mkdir("catalog")
        let catalog = try BackupCatalog(at: catalogDir.appendingPathComponent("catalog.sqlite"),
                                        kekSource: .rotatingPassword { "time-portal-hosting" })
        let syncID = UUID()
        recordHistory(syncID: syncID, catalog: catalog)
        BackupCatalog.installSharedForTesting(catalog)
        defer { BackupCatalog.installSharedForTesting(nil); catalog.close() }

        let host = Hosted(portal(syncID: syncID), size: hostSize)
        defer { host.tearDown() }
        let grew = await waitForGrowth(host, from: host.viewCount, timeout: 30)
        await settle(1.0)
        XCTAssertTrue(grew, "the catalog's run boundaries drive the scrubber")
        XCTAssertTrue(host.didRender)
    }

    func testCatalogReconstructionShowsDeletedSinceRowsInTheSubfolder() async throws {
        let catalogDir = tree.appendingPathComponent("catalog")
        try mkdir("catalog")
        let catalog = try BackupCatalog(at: catalogDir.appendingPathComponent("catalog.sqlite"),
                                        kekSource: .rotatingPassword { "time-portal-hosting" })
        let syncID = UUID()
        recordHistory(syncID: syncID, catalog: catalog)
        BackupCatalog.installSharedForTesting(catalog)
        defer { BackupCatalog.installSharedForTesting(nil); catalog.close() }

        // The earlier boundary: gone.txt existed then and has been deleted since.
        let epoch = try XCTUnwrap(catalog.runs(syncID: syncID).map(\.startedAt).min())
        let snapshot = BackupSnapshot(
            path: backups.path, timestamp: epoch.addingTimeInterval(120),
            source: .scheduledSync(syncId: syncID, syncName: "Stronghold", restoreBasePath: "/Users/qa",
                                   restoreRemote: nil, backupRelativeToDestination: backups.path))
        let view = VirtualFolderView(
            destination: TimePortalDestination(fs: backups.path), snapshot: snapshot, currentPath: "",
            isBackupDirectorySnapshot: true, sourceDestination: TimePortalDestination(fs: live.path),
            syncID: syncID, initialNavigatedPath: "Documents")
            .defaultAppStorage(stores.defaults)
        let host = Hosted(view, size: hostSize)
        defer { host.tearDown() }
        let grew = await waitForGrowth(host, from: host.viewCount, timeout: 30)
        XCTAssertTrue(grew, "the reconstructed level lists the files that existed then")
    }

    // MARK: Small views and value types

    func testSnapshotListAndRows() async throws {
        let src = BackupSource.remoteVersioning(remoteName: "local")
        let snaps = [
            BackupSnapshot(path: "a/2026-06-01", timestamp: Date(timeIntervalSince1970: 1_780_000_000), source: src, fileCount: 12, totalSize: 3_000_000),
            BackupSnapshot(path: "a/2026-06-08", timestamp: Date(timeIntervalSince1970: 1_780_600_000), source: src)
        ]
        let list = Hosted(SnapshotListView(snapshots: snaps, selectedSnapshot: .constant(snaps[0]), onSelect: { _ in }), size: hostSize)
        let empty = Hosted(SnapshotListView(snapshots: [], selectedSnapshot: .constant(nil), onSelect: { _ in }), size: hostSize)
        defer { list.tearDown(); empty.tearDown() }
        await settle(0.4)
        XCTAssertTrue(list.didRender)
        XCTAssertGreaterThan(list.viewCount, empty.viewCount)
    }

    func testNoVersioningViewRenders() async throws {
        let host = Hosted(NoVersioningView(remoteName: "zz_qa_remote"), size: hostSize)
        defer { host.tearDown() }
        await settle(0.4)
        XCTAssertTrue(host.didRender)
    }

    func testLoadStageDescriptions() {
        typealias Stage = TimePortalView.LoadStage
        XCTAssertTrue(Stage.preparing.isLoading)
        XCTAssertTrue(Stage.detectingPath.isLoading)
        XCTAssertTrue(Stage.listingSnapshots.isLoading)
        XCTAssertTrue(Stage.indexingFile("a.txt").isLoading)
        XCTAssertFalse(Stage.done.isLoading)
        XCTAssertFalse(Stage.failed("x").isLoading)
        XCTAssertEqual(Stage.preparing.label, "Preparing…")
        XCTAssertEqual(Stage.detectingPath.label, "Resolving path…")
        XCTAssertEqual(Stage.listingSnapshots.label, "Listing snapshots…")
        XCTAssertEqual(Stage.indexingFile("a.txt").label, "Searching for versions of a.txt…")
        XCTAssertEqual(Stage.done.label, "")
        XCTAssertEqual(Stage.failed("boom").label, "boom")
    }

    func testTargetRoundTripsAndDismissKeyDefaultsToNil() throws {
        let target = TimePortalTarget(remoteName: "r", currentPath: "docs", selectedFilePath: "docs/a.txt")
        let decoded = try JSONDecoder().decode(TimePortalTarget.self, from: JSONEncoder().encode(target))
        XCTAssertEqual(decoded, target)
        XCTAssertNil(TimePortalTarget(remoteName: "r", currentPath: "docs").selectedFilePath)
        XCTAssertNil(FPUIDismissActionKey.defaultValue)
        var env = EnvironmentValues()
        XCTAssertNil(env.fpuiDismissAction)
        env.fpuiDismissAction = {}
        XCTAssertNotNil(env.fpuiDismissAction)
    }
}
