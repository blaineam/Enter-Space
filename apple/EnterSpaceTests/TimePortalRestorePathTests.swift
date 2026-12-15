//
//  TimePortalRestorePathTests.swift
//  EnterSpaceTests
//
//  Restore-path computation for Time Portal versions.
//
//  This is the one piece of Time Portal where being wrong writes a file to the
//  wrong place on the user's disk, so it gets pinned down here rather than
//  discovered during a restore. The cases that matter:
//
//    - the "(Current)" snapshot (the live destination, no dated component) —
//      the reason these tests exist. The old date-scanning implementation found
//      nothing to strip, fell back to the bare filename, and would have
//      restored "Documents/report.pdf" to the SOURCE ROOT as "report.pdf".
//    - a destination path that merely CONTAINS a date-shaped segment, which the
//      old scan matched and truncated on.
//    - ordinary dated snapshots, which must keep working exactly as before.
//

import XCTest
@testable import EnterSpace

final class TimePortalRestorePathTests: XCTestCase {

    private let syncId = UUID()

    /// Source of a "(Current)" snapshot: backup base == the sync's destination.
    private func currentSnapshotSource(destination: String) -> BackupSource {
        .scheduledSync(
            syncId: syncId,
            syncName: "iCloud Drive (Current)",
            restoreBasePath: "/Users/test/Library/Mobile Documents/com~apple~CloudDocs",
            restoreRemote: nil,
            backupRelativeToDestination: destination
        )
    }

    /// Source of a dated snapshot: backup base == the `.previous-versions` dir.
    private func versionedSnapshotSource(backupBase: String) -> BackupSource {
        .scheduledSync(
            syncId: syncId,
            syncName: "iCloud Drive",
            restoreBasePath: "/Users/test/Library/Mobile Documents/com~apple~CloudDocs",
            restoreRemote: nil,
            backupRelativeToDestination: backupBase
        )
    }

    private func version(backupPath: String, source: BackupSource) -> FileVersion {
        FileVersion(
            originalPath: backupPath,
            backupPath: backupPath,
            timestamp: Date(),
            size: 1024,
            source: source
        )
    }

    // MARK: - Current-state snapshot

    /// The regression this file was written for: a nested file restored from the
    /// live destination must keep its full relative path.
    func testCurrentSnapshotPreservesNestedRelativePath() {
        let v = version(
            backupPath: "Backup/iCloud Drive/Documents/Reports/report.pdf",
            source: currentSnapshotSource(destination: "Backup/iCloud Drive")
        )

        let restore = v.computeRestorePath()

        XCTAssertEqual(
            restore?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/Reports/report.pdf"
        )
        XCTAssertNil(restore?.remote)
    }

    /// Two files with the same name in different folders must not collapse onto
    /// each other — the filename-only fallback made them collide.
    func testCurrentSnapshotDistinguishesSameNamedFilesInDifferentFolders() {
        let source = currentSnapshotSource(destination: "Backup/iCloud Drive")
        let a = version(backupPath: "Backup/iCloud Drive/Documents/notes.txt", source: source)
        let b = version(backupPath: "Backup/iCloud Drive/Archive/notes.txt", source: source)

        XCTAssertNotEqual(a.computeRestorePath()?.path, b.computeRestorePath()?.path)
        XCTAssertEqual(
            a.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/notes.txt"
        )
        XCTAssertEqual(
            b.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Archive/notes.txt"
        )
    }

    func testCurrentSnapshotFileAtRootOfDestination() {
        let v = version(
            backupPath: "Backup/iCloud Drive/report.pdf",
            source: currentSnapshotSource(destination: "Backup/iCloud Drive")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/report.pdf"
        )
    }

    /// A destination at the remote root leaves the whole path relative already.
    func testCurrentSnapshotAtRemoteRoot() {
        let v = version(
            backupPath: "Documents/Reports/report.pdf",
            source: currentSnapshotSource(destination: "")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/Reports/report.pdf"
        )
    }

    /// The app names container jobs "<destination>/Apps/<container>" — the extra
    /// segment is part of the prefix, not part of the file's relative path.
    func testCurrentSnapshotForAppContainerJob() {
        let v = version(
            backupPath: "Backup/iCloud Drive/Apps/iCloud~com~blainemiller~Ari/Chats/log.json",
            source: currentSnapshotSource(destination: "Backup/iCloud Drive/Apps/iCloud~com~blainemiller~Ari")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Chats/log.json"
        )
    }

    // MARK: - Dated snapshots (must be unchanged)

    func testDatedSnapshotStripsTimestampDirectory() {
        let v = version(
            backupPath: ".previous-versions/iCloudDrive/2026-01-15_14-30-00/Documents/Reports/report.pdf",
            source: versionedSnapshotSource(backupBase: ".previous-versions/iCloudDrive")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/Reports/report.pdf"
        )
    }

    func testDatedSnapshotWithDateOnlyDirectory() {
        let v = version(
            backupPath: ".previous-versions/Home/2026-01-15/Library/Preferences/x.plist",
            source: versionedSnapshotSource(backupBase: ".previous-versions/Home")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Library/Preferences/x.plist"
        )
    }

    /// A date-shaped segment in the DESTINATION used to be mistaken for the
    /// snapshot timestamp, truncating everything before it away.
    func testDateShapedDestinationSegmentIsNotMistakenForTimestamp() {
        let v = version(
            backupPath: "Backups/2026-01-01-migration/iCloud/Documents/report.pdf",
            source: currentSnapshotSource(destination: "Backups/2026-01-01-migration/iCloud")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/report.pdf"
        )
    }

    /// A user folder that happens to be named like a date is content, not a
    /// snapshot dir, once the recorded prefix has been stripped.
    func testDateNamedUserFolderBelowPrefixSurvives() {
        let v = version(
            backupPath: "Backup/iCloud Drive/Documents/2026-01-15/receipt.pdf",
            source: currentSnapshotSource(destination: "Backup/iCloud Drive")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/2026-01-15/receipt.pdf"
        )
    }

    // MARK: - Non-scheduled-sync sources

    /// Remote-versioning snapshots have no recorded prefix and keep the legacy
    /// date scan; they also aren't scheduled syncs, so there's no restore path.
    func testRemoteVersioningSourceHasNoScheduledSyncRestorePath() {
        let v = version(
            backupPath: "lestone/.lestone-versioning/2026-01-15_14-30-00/Documents/x.txt",
            source: .remoteVersioning(remoteName: "lestone")
        )

        XCTAssertNil(v.computeRestorePath())
    }

    // MARK: - Leading/trailing slash tolerance

    func testLeadingSlashesAreTolerated() {
        let v = version(
            backupPath: "/Backup/iCloud Drive/Documents/report.pdf",
            source: currentSnapshotSource(destination: "/Backup/iCloud Drive/")
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/report.pdf"
        )
    }

    // MARK: - Catalog takes precedence over the heuristic
    //
    // The path archaeology above is now a FALLBACK. When a version came from a
    // catalog row it carries the tree-relative path the run itself recorded, and
    // that must win — the whole point is that we stop guessing when we know.

    func testCatalogRelativePathWinsOverTheDateScan() {
        let v = FileVersion(
            originalPath: "whatever",
            // A backup path the heuristic would mangle: the date-shaped segment
            // is part of the DESTINATION, and there's no recorded prefix that
            // matches it.
            backupPath: "Backups/2026-01-01-migration/Documents/report.pdf",
            timestamp: Date(),
            size: 10,
            source: versionedSnapshotSource(backupBase: ".previous-versions/Elsewhere"),
            catalogRelativePath: "Documents/Reports/report.pdf"
        )

        XCTAssertEqual(
            v.computeRestorePath()?.path,
            "/Users/test/Library/Mobile Documents/com~apple~CloudDocs/Documents/Reports/report.pdf"
        )
        XCTAssertEqual(v.treeRelativePath, "Documents/Reports/report.pdf")
    }

    /// No catalog row ⇒ the documented heuristic still runs, unchanged.
    func testHeuristicStillRunsWhenCatalogHasNoRow() {
        let v = version(
            backupPath: ".previous-versions/iCloudDrive/2026-01-15_14-30-00/Documents/report.pdf",
            source: versionedSnapshotSource(backupBase: ".previous-versions/iCloudDrive")
        )

        XCTAssertNil(v.catalogRelativePath)
        XCTAssertEqual(v.treeRelativePath, "Documents/report.pdf")
    }

    /// An empty catalog path is not an answer — fall through rather than
    /// restoring everything to the root of the destination.
    func testEmptyCatalogRelativePathFallsBackToHeuristic() {
        let v = FileVersion(
            originalPath: "x",
            backupPath: ".previous-versions/Home/2026-01-15/Library/Preferences/x.plist",
            timestamp: Date(),
            size: 1,
            source: versionedSnapshotSource(backupBase: ".previous-versions/Home"),
            catalogRelativePath: ""
        )

        XCTAssertEqual(v.treeRelativePath, "Library/Preferences/x.plist")
    }

    // MARK: - Where the bytes live

    func testSourceFsForRemoteDestinationJoinsRemoteAndBackupPath() {
        let v = version(
            backupPath: ".previous-versions/Home/2026-01-15/a/b.txt",
            source: versionedSnapshotSource(backupBase: ".previous-versions/Home")
        )

        XCTAssertEqual(
            v.sourceFs(destination: TimePortalDestination(remoteName: "b2", currentPath: "Backup")),
            "b2:.previous-versions/Home/2026-01-15/a/b.txt"
        )
    }

    /// Local destinations record ABSOLUTE snapshot paths, so the join is a
    /// pass-through — this is what makes an external-drive backup restorable.
    func testSourceFsForLocalDestinationPassesTheAbsolutePathThrough() {
        let v = version(
            backupPath: "/Volumes/Archive/.previous-versions/2026-01-15/a/b.txt",
            source: versionedSnapshotSource(backupBase: "/Volumes/Archive/.previous-versions")
        )

        XCTAssertEqual(
            v.sourceFs(destination: TimePortalDestination(remoteName: "", currentPath: "/Volumes/Archive")),
            "/Volumes/Archive/.previous-versions/2026-01-15/a/b.txt"
        )
    }

    /// The catalog's precomputed content fs beats any reconstruction.
    func testContentFsWinsOverTheDerivedSourceFs() {
        let v = FileVersion(
            originalPath: "x",
            backupPath: "ignored/path.txt",
            timestamp: Date(),
            size: 1,
            source: .remoteVersioning(remoteName: "b2"),
            contentFs: "b2:.previous-versions/Home/2026-06-01/a/b.txt"
        )

        XCTAssertEqual(
            v.sourceFs(destination: TimePortalDestination(remoteName: "other", currentPath: "")),
            "b2:.previous-versions/Home/2026-06-01/a/b.txt"
        )
    }
}
