//
//  TimePortalLogicTests.swift
//  EnterSpaceTests
//
//  Where a destination's backups live (base-path rules for remote and local
//  destinations, with and without a per-remote versioning config) and the
//  running backup-size total. The size walk is run against a closed RC port
//  everywhere (every read fails, nothing is counted) and, on macOS, against the
//  hermetic in-process rclone over real temp directories.
//

import XCTest
@testable import EnterSpace

@MainActor
final class TimePortalLogicTests: FileViewsHostingCase {

    private func dest(_ remote: String?, _ path: String) -> TimePortalDestination {
        TimePortalDestination(remote: remote, path: path)
    }

    // MARK: Base path

    func testBackupDirectoryModeIsTheDestinationItself() {
        XCTAssertEqual(TimePortalLogic.backupBaseFs(destination: dest("b2", "Backup/Home"), isBackupDirectoryPath: true,
                                                    currentPath: "Backup/Home", versioningConfig: nil), "b2:Backup/Home")
        XCTAssertEqual(TimePortalLogic.backupBaseFs(destination: dest(nil, "/Volumes/Archive/Home"), isBackupDirectoryPath: true,
                                                    currentPath: "/Volumes/Archive/Home", versioningConfig: nil), "/Volumes/Archive/Home")
    }

    func testPerFolderVersioningUsesTheTopLevelFolder() {
        let d = dest("b2", "Documents/Taxes/2024")
        XCTAssertEqual(TimePortalLogic.backupBaseFs(destination: d, isBackupDirectoryPath: false,
                                                    currentPath: "Documents/Taxes/2024", versioningConfig: nil),
                       "b2:Documents/.Documents-versioning")
        XCTAssertEqual(TimePortalLogic.backupBaseFs(destination: d, isBackupDirectoryPath: false,
                                                    currentPath: "/Documents/", versioningConfig: nil),
                       "b2:Documents/.Documents-versioning")
    }

    func testAConfiguredVersioningPatternWins() {
        let config = RemoteVersioningConfig(remoteName: "b2", enabled: true, backupDirPattern: ".history-<folder>")
        let fs = TimePortalLogic.backupBaseFs(destination: dest("b2", "Docs/x"), isBackupDirectoryPath: false,
                                              currentPath: "Docs/x", versioningConfig: config)
        XCTAssertEqual(fs, "b2:Docs/\(config.backupDirName(for: "Docs"))")
        XCTAssertNotEqual(fs, "b2:Docs/.Docs-versioning")
    }

    func testNoBaseForLocalDestinationsOrTheRemoteRoot() {
        XCTAssertNil(TimePortalLogic.backupBaseFs(destination: dest(nil, "/Volumes/A"), isBackupDirectoryPath: false,
                                                  currentPath: "/Volumes/A", versioningConfig: nil))
        XCTAssertNil(TimePortalLogic.backupBaseFs(destination: dest("b2", ""), isBackupDirectoryPath: false,
                                                  currentPath: "", versioningConfig: nil))
        XCTAssertNil(TimePortalLogic.backupBaseFs(destination: dest("b2", "/"), isBackupDirectoryPath: false,
                                                  currentPath: "///", versioningConfig: nil))
    }

    // MARK: Size walk

    private func snapshot(_ path: String) -> BackupSnapshot {
        BackupSnapshot(path: path, timestamp: Date(timeIntervalSince1970: 1_780_000_000), source: .remoteVersioning(remoteName: "local"))
    }

    func testSizeOfAnUnreachableServerIsNil() async {
        let size = await TimePortalLogic.sizeOf(fs: tree.path, timeout: 5)
        XCTAssertNil(size)
    }

    func testTheWalkSkipsSnapshotsItCannotMeasure() async {
        var seen: [Int64?] = []
        let total = await TimePortalLogic.totalBackupBytes(
            snapshots: [snapshot(tree.appendingPathComponent("a").path), snapshot(tree.appendingPathComponent("b").path)],
            destination: dest(nil, tree.path), baseFs: tree.path) { seen.append($0) }
        XCTAssertEqual(total, 0)
        XCTAssertTrue(seen.isEmpty, "nothing measured, nothing reported")
    }

    func testWithNoSnapshotsTheBasePathIsMeasuredOnce() async {
        var seen: [Int64?] = []
        let total = await TimePortalLogic.totalBackupBytes(snapshots: [], destination: dest(nil, tree.path), baseFs: tree.path) { seen.append($0) }
        XCTAssertNil(total)
        XCTAssertEqual(seen.count, 1)
        XCTAssertNil(seen[0])
        let none = await TimePortalLogic.totalBackupBytes(snapshots: [], destination: dest(nil, tree.path), baseFs: nil) { _ in XCTFail("no base, no report") }
        XCTAssertNil(none)
    }

    #if os(macOS)
    func testRunningTotalGrowsSnapshotBySnapshotOnTheHermeticRclone() async throws {
        let harness = HermeticRclone.shared
        try harness.requireRC()
        harness.reloadConfig()
        Rclone.qaRcUrlOverride = harness.rcURL
        try write("snap1/a.bin", String(repeating: "a", count: 1_000))
        try write("snap1/b.bin", String(repeating: "b", count: 500))
        try write("snap2/c.bin", String(repeating: "c", count: 2_000))
        var seen: [Int64?] = []
        let total = await TimePortalLogic.totalBackupBytes(
            snapshots: [snapshot(tree.appendingPathComponent("snap1").path), snapshot(tree.appendingPathComponent("snap2").path)],
            destination: dest(nil, tree.path), baseFs: tree.path) { seen.append($0) }
        XCTAssertEqual(total, 3_500)
        XCTAssertEqual(seen, [1_500, 3_500])
        // With no snapshots known the whole base is measured in one call.
        var single: [Int64?] = []
        let base = await TimePortalLogic.totalBackupBytes(snapshots: [], destination: dest(nil, tree.path), baseFs: tree.path) { single.append($0) }
        XCTAssertEqual(base, 3_500)
        XCTAssertEqual(single, [3_500])
    }
    #endif
}
