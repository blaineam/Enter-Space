//
//  SyncPreScanScanRootTests.swift
//  EnterSpaceTests
//
//  Which directory the pre-scan actually walks.
//
//  performSync resolves `sourceURL` purely from the sync's security-scoped
//  bookmark, which is NOT necessarily the sync's source. The iCloud
//  app-containers job carries the HOME bookmark on purpose (a bookmark scoped to
//  com~apple~CloudDocs grants nothing on its siblings) while its source is
//  ~/Library/Mobile Documents. Walking the bookmark root enumerated the whole
//  home folder: 1.23M entries observed against a ~9,000-entry source.
//
//  Cost was the visible symptom; correctness was the real damage. The walk
//  produces (a) the dataless-iCloud eviction set and (b) transient exclude
//  patterns as paths RELATIVE to the walk root. Rooted at $HOME, that means
//  eviction candidates drawn from anywhere in the home folder, and exclude
//  patterns relative to $HOME handed to an rclone run rooted at Mobile
//  Documents — excluding the wrong files, silently.
//

import XCTest
@testable import EnterSpace

final class SyncPreScanScanRootTests: XCTestCase {

    private let home = URL(fileURLWithPath: "/Users/test")

    // MARK: - The regression

    /// The exact shape of the app-containers job: HOME bookmark, source below it.
    func testNarrowsToDeclaredSourceWhenBookmarkIsBroader() {
        let root = SyncPreScan.scanRoot(
            grantedURL: home,
            declaredSourcePath: "/Users/test/Library/Mobile Documents"
        )
        XCTAssertEqual(root.path, "/Users/test/Library/Mobile Documents")
    }

    /// The ordinary case — bookmark and source are the same folder.
    func testLeavesRootAloneWhenBookmarkMatchesSource() {
        let root = SyncPreScan.scanRoot(grantedURL: home, declaredSourcePath: "/Users/test")
        XCTAssertEqual(root.path, "/Users/test")
    }

    // MARK: - Never widen

    /// A declared path OUTSIDE the granted scope must be ignored — honouring it
    /// would walk somewhere the bookmark doesn't cover.
    func testIgnoresDeclaredPathOutsideGrantedScope() {
        let root = SyncPreScan.scanRoot(
            grantedURL: home.appendingPathComponent("Library/Mobile Documents"),
            declaredSourcePath: "/Users/test"
        )
        XCTAssertEqual(root.path, "/Users/test/Library/Mobile Documents")
    }

    func testIgnoresUnrelatedDeclaredPath() {
        let root = SyncPreScan.scanRoot(grantedURL: home, declaredSourcePath: "/Volumes/External/Stuff")
        XCTAssertEqual(root.path, "/Users/test")
    }

    /// A sibling that merely shares a name prefix is not inside the scope.
    /// "/Users/test2" must not be treated as living under "/Users/test".
    func testSiblingWithSharedNamePrefixIsNotInsideScope() {
        let root = SyncPreScan.scanRoot(grantedURL: home, declaredSourcePath: "/Users/test2/Documents")
        XCTAssertEqual(root.path, "/Users/test")
    }

    // MARK: - Degenerate input

    func testEmptyDeclaredPathFallsBackToGrantedURL() {
        XCTAssertEqual(SyncPreScan.scanRoot(grantedURL: home, declaredSourcePath: "").path, "/Users/test")
    }

    func testTrailingSlashesAreTolerated() {
        let root = SyncPreScan.scanRoot(
            grantedURL: URL(fileURLWithPath: "/Users/test/"),
            declaredSourcePath: "/Users/test/Library/Mobile Documents/"
        )
        XCTAssertEqual(root.path, "/Users/test/Library/Mobile Documents")
    }

    func testRelativeSegmentsAreStandardizedBeforeComparison() {
        let root = SyncPreScan.scanRoot(
            grantedURL: home,
            declaredSourcePath: "/Users/test/Library/../Library/Mobile Documents"
        )
        XCTAssertEqual(root.path, "/Users/test/Library/Mobile Documents")
    }

    /// Standardization must not become an escape hatch: ".." that climbs OUT of
    /// the granted scope still has to be rejected.
    func testRelativeSegmentsCannotEscapeGrantedScope() {
        let root = SyncPreScan.scanRoot(
            grantedURL: home,
            declaredSourcePath: "/Users/test/../other/Documents"
        )
        XCTAssertEqual(root.path, "/Users/test")
    }
}

// MARK: - Unreadable files must not fail the run

/// From the field: a 41-minute, 2.77 GB "Home" backup failed on ONE 80-byte
/// file — `Library/Preferences/ByHost/com.apple.MobileSMS.<uuid>.plist` —
/// with "operation not permitted". The pre-scan missed it because its only
/// permission detection is the enumerator's `errorHandler`, which fires when a
/// DIRECTORY cannot be listed; that plist stats fine and merely cannot be
/// opened. rclone then attempted it and one error failed the whole run.
final class SyncPreScanUnreadableFileTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("prescan-unreadable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func options() -> SyncPreScan.Options {
        SyncPreScan.Options(
            detectMountBoundaries: false,
            honorExcludeFromBackupAttr: false,
            collectExternalSymlinks: false,
            otherSyncSources: [])
    }

    func testUnreadableFileIsExcludedAndReported() throws {
        let readable = root.appendingPathComponent("keep.txt")
        let blocked = root.appendingPathComponent("blocked.plist")
        try "keep".write(to: readable, atomically: true, encoding: .utf8)
        try "secret".write(to: blocked, atomically: true, encoding: .utf8)
        // 0o000 — the closest local stand-in for a file the sandbox refuses to
        // open. Both look identical to `access(R_OK)`, which is what the probe uses.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)

        let result = SyncPreScan.run(sourceURL: root, options: options())

        XCTAssertTrue(result.transientExcludePatterns.contains("blocked.plist"),
                      "an unreadable file must be excluded so it cannot fail the run")
        XCTAssertTrue(result.permissionDeniedPaths.contains { $0.lastPathComponent == "blocked.plist" },
                      "and it must be REPORTED — a silent omission is the failure that matters")
        XCTAssertFalse(result.transientExcludePatterns.contains("keep.txt"),
                       "a readable file must never be excluded")
    }

    /// The probe must not fire on anything it can actually read. Excluding a
    /// readable file would be a silent backup gap, which is worse than the
    /// failure being fixed.
    func testReadableTreeProducesNoExclusions() throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try "a".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "b".write(to: root.appendingPathComponent("sub/b.txt"), atomically: true, encoding: .utf8)

        let result = SyncPreScan.run(sourceURL: root, options: options())

        XCTAssertTrue(result.permissionDeniedPaths.isEmpty)
        XCTAssertTrue(result.transientExcludePatterns.isEmpty)
    }
}
