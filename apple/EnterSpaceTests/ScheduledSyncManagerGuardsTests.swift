//
//  ScheduledSyncManagerGuardsTests.swift
//  EnterSpaceTests
//
//  Four decisions the sync engine makes before/after a run that protect the
//  owner's data and keep the Activity Log honest: which symlink targets
//  follow-once refuses to back up, which transfer errors are "ordinary" (not
//  orange/red), how a run's counters map onto the manifest, and whether a
//  local source is actually readable (unplugged drive vs. genuinely empty).
//  All pure/static or temp-dir based; no manager instance is touched.
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncManagerGuardsTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ES-guards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - isSystemSoftwarePath

    func testSystemSoftwareRootsAndTheirChildrenAreRefused() {
        for p in ["/System", "/System/Library/Frameworks", "/Applications/Xcode.app/Contents",
                  "/usr/local/bin", "/opt/homebrew/Cellar", "/private/var/db", "/Library/Developer",
                  "/etc", "/var/log", "/tmp/x", "/nix/store", "/cores", "/dev/null", "/bin/sh", "/sbin"] {
            XCTAssertTrue(ScheduledSyncManager.isSystemSoftwarePath(p), "\(p) is reinstallable system software")
        }
    }

    /// A prefix match without a path separator must not catch the owner's
    /// own folders (`/Applications Backup`, `/usr2`, `/Users/x/Library`).
    func testLookalikeAndUserPathsAreAllowed() {
        for p in ["/Users/me/Library/Mail", "/Users/me/Applications", "/Volumes/Archive/System",
                  "/Applications Backup/x", "/usr2/data", "/tmpfiles", "/", "relative/path", ""] {
            XCTAssertFalse(ScheduledSyncManager.isSystemSoftwarePath(p), "\(p) must not be refused")
        }
    }

    // MARK: - isUnactionableTransferError

    func testUnactionableErrorsAreTheOrdinaryOnes() {
        let ordinary = [
            "Documents/a.txt: Failed to copy: open /Users/x/Documents/a.txt: no such file or directory",
            "object not found",
            "Library/Mail/x: Failed to copy: open /Users/x/Library/Mail/x: operation not permitted",
            "open /Users/x/Library/Safari/History.db: Permission denied",
            "Notes/log.txt: corrupted on transfer: sizes differ src(Local file system at /Users/x) 100 vs dst(webdav root '') 150",
        ]
        for e in ordinary {
            XCTAssertTrue(ScheduledSyncManager.isUnactionableTransferError(e), e)
        }
    }

    func testRealFailuresStayActionable() {
        let real = [
            "Documents/a.txt: Failed to copy: write tcp 10.0.0.2:5000->10.0.0.9:443: broken pipe",
            "couldn't connect to server: dial tcp: lookup nas.local: i/o timeout",
            "Failed to copy: 507 Insufficient Storage",
            // Shrinking is NOT growth: the destination is smaller than the source.
            "a.bin: corrupted on transfer: sizes differ src(Local file system at /Users/x) 200 vs dst(webdav root '') 100",
            "",
        ]
        for e in real {
            XCTAssertFalse(ScheduledSyncManager.isUnactionableTransferError(e), e)
        }
    }

    // MARK: - manifestStats

    func testManifestStatsMapsCountersAndDefaultsMissingOnesToZero() {
        let exec = SyncExecution(syncId: UUID(), bytesTransferred: 4096, filesTransferred: 7, triggeredBy: .manual)
        let bare = ScheduledSyncManager.manifestStats(from: exec, abortReason: nil)
        XCTAssertEqual(bare.filesTransferred, 7)
        XCTAssertEqual(bare.bytesTransferred, 4096)
        XCTAssertEqual(bare.filesDeleted, 0, "rclone never reported deletes: nothing observed")
        XCTAssertEqual(bare.filesChecked, 0)
        XCTAssertEqual(bare.errors, 0)
        XCTAssertNil(bare.abortReason)

        let full = SyncExecution(syncId: UUID(), bytesTransferred: 1, filesTransferred: 2,
                                 triggeredBy: .manual, checks: 30, deletes: 4, errors: 5)
        let stats = ScheduledSyncManager.manifestStats(from: full, abortReason: "max-delete tripped")
        XCTAssertEqual(stats.filesChecked, 30)
        XCTAssertEqual(stats.filesDeleted, 4)
        XCTAssertEqual(stats.errors, 5)
        XCTAssertEqual(stats.abortReason, "max-delete tripped")
    }

    // MARK: - sourceReachability

    private func localSync(source: String, remote: String? = nil, type: ScheduledSync.SyncType = .copy,
                           isFile: Bool = false) -> ScheduledSync {
        var s = ScheduledSync(name: "Reach", sourcePath: source, sourceRemote: remote,
                              destinationPath: "dst", destinationRemote: "R", syncType: type,
                              triggers: [.manual])
        s.sourceIsFile = isFile
        return s
    }

    func testRemoteAndEmptySourcesAreAlwaysReachable() {
        let remote = ScheduledSyncManager.sourceReachability(for: localSync(source: "/nope", remote: "NAS"))
        XCTAssertTrue(remote.reachable)
        XCTAssertNil(remote.shallowEntryCount)
        XCTAssertTrue(ScheduledSyncManager.sourceReachability(for: localSync(source: "")).reachable)
    }

    /// `/Volumes/Archive` stops existing when the drive is unplugged: that is
    /// "unreachable", which must stop a mirror, not "empty".
    func testMissingSourceIsUnreachable() {
        let r = ScheduledSyncManager.sourceReachability(for: localSync(source: tempDir.appendingPathComponent("gone").path))
        XCTAssertFalse(r.reachable)
        XCTAssertNil(r.shallowEntryCount)
    }

    func testEmptyDirectoryReportsZeroEntriesAndDSStoreIsIgnored() throws {
        var r = ScheduledSyncManager.sourceReachability(for: localSync(source: tempDir.path))
        XCTAssertTrue(r.reachable)
        XCTAssertEqual(r.shallowEntryCount, 0)

        try Data().write(to: tempDir.appendingPathComponent(".DS_Store"))
        r = ScheduledSyncManager.sourceReachability(for: localSync(source: tempDir.path))
        XCTAssertEqual(r.shallowEntryCount, 0, "Finder's .DS_Store is not content")
    }

    /// A shallow listing can't count a tree, so a non-empty folder stays
    /// "unknown" instead of passing a misleading count to the ratio brake.
    func testNonEmptyDirectoryHasUnknownCount() throws {
        try Data("x".utf8).write(to: tempDir.appendingPathComponent("a.txt"))
        let r = ScheduledSyncManager.sourceReachability(for: localSync(source: tempDir.path))
        XCTAssertTrue(r.reachable)
        XCTAssertNil(r.shallowEntryCount)
    }

    func testSingleFileSourceMustBeAFile() throws {
        let file = tempDir.appendingPathComponent("one.txt")
        try Data("x".utf8).write(to: file)
        let ok = ScheduledSyncManager.sourceReachability(for: localSync(source: file.path, isFile: true))
        XCTAssertTrue(ok.reachable)
        XCTAssertNil(ok.shallowEntryCount, "1 is not a tree size")

        // A single-file job pointed at a directory is a broken source.
        XCTAssertFalse(ScheduledSyncManager.sourceReachability(for: localSync(source: tempDir.path, isFile: true)).reachable)
        // A directory job pointed at a plain file is also unreachable.
        XCTAssertFalse(ScheduledSyncManager.sourceReachability(for: localSync(source: file.path)).reachable)
    }

    // MARK: - iOS upload chunk size

    /// Google Drive refuses a chunk size that is not a power of two
    /// ("chunk size: 10Mi isn't a power of two") and failed every iOS sync to it.
    func testIOSUploadChunkSizeIsAPowerOfTwoEveryBackendAccepts() throws {
        let text = ScheduledSyncManager.iOSUploadChunkSize
        XCTAssertTrue(text.hasSuffix("M"), "unit is MiB")
        let mib = try XCTUnwrap(Int(text.dropLast()))
        XCTAssertGreaterThan(mib, 0)
        XCTAssertEqual(mib & (mib - 1), 0, "\(text) must be a power of two")
        XCTAssertGreaterThanOrEqual(mib, 5, "S3/B2 minimum part size is 5 MiB")
    }
}
