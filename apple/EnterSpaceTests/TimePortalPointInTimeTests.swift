//
//  TimePortalPointInTimeTests.swift
//  EnterSpaceTests
//
//  The two architectural failures Time Portal shipped with, pinned down.
//
//  (A) IT BROWSED CHURN, NOT HISTORY.
//      `--backup-dir` is a reverse-delta store: the live destination holds the
//      current state and each dated directory holds only the versions THAT RUN
//      displaced. Browsing one dated directory answers "what changed on
//      Tuesday", never "what did my tree look like on Tuesday". A file copied
//      once and never modified is in no dated directory at all, which read as
//      "my backup is missing Library and every dotfile". A file deleted last
//      month is in exactly one dated directory, so you had to already know the
//      date to find it — and finding a deleted file is the single most common
//      reason anyone opens this screen.
//
//  (B) LOCAL AND EXTERNAL-DRIVE DESTINATIONS PRODUCED NOTHING.
//      Discovery bailed out with "Local backups not yet supported", the
//      relevance filter compared `String? == String` (so nil never matched ""),
//      the menu item that opens the portal wasn't even drawn, and the whole UI
//      was keyed on a bare `remoteName: String` that cannot express a USB stick.
//      Four independent gates, all of them silent.
//
//  These tests deliberately do NOT touch `PointInTimeResolver`, `BackupCatalog`,
//  or rclone. They exercise the boundary this rework owns — the destination
//  value type and the listing view model — with fixtures, so they stay green and
//  meaningful regardless of how the resolver behind them is implemented.
//

import XCTest
@testable import EnterSpace

final class TimePortalPointInTimeTests: XCTestCase {

    private let syncID = UUID()
    private let asOf = Date(timeIntervalSince1970: 1_780_000_000)

    private func source(restoreBase: String = "/Users/test/Home", remote: String? = nil) -> BackupSource {
        .scheduledSync(
            syncId: syncID,
            syncName: "Home",
            restoreBasePath: restoreBase,
            restoreRemote: remote,
            backupRelativeToDestination: ".previous-versions/Home"
        )
    }

    private func row(
        _ path: String,
        state: PointInTimeState,
        confidence: PointInTimeConfidence = .authoritative,
        contentFs: String? = "b2:.previous-versions/Home/2026-06-01/x",
        isDirectory: Bool = false,
        size: Int64 = 1024
    ) -> TimePortalListingViewState.Row {
        TimePortalListingViewState.Row(
            path: path,
            name: (path as NSString).lastPathComponent,
            isDirectory: isDirectory,
            size: size,
            modTime: asOf,
            state: state,
            confidence: confidence,
            contentFs: contentFs
        )
    }

    // MARK: - (B) Local destinations are first-class

    /// The regression that made an external-drive backup invisible: the old
    /// plumbing had nowhere to put a destination without a remote name.
    func testLocalDestinationIsExpressible() {
        let local = TimePortalDestination(remoteName: "", currentPath: "/Volumes/Archive/Home")

        XCTAssertTrue(local.isLocal)
        XCTAssertNil(local.remote)
        XCTAssertEqual(local.path, "/Volumes/Archive/Home")
        XCTAssertEqual(local.fs, "/Volumes/Archive/Home")
        XCTAssertEqual(local.legacyRemoteName, "")
    }

    func testRemoteDestinationRoundTripsThroughItsFsString() {
        let remote = TimePortalDestination(remoteName: "b2crypt", currentPath: "Backup/Home")

        XCTAssertFalse(remote.isLocal)
        XCTAssertEqual(remote.fs, "b2crypt:Backup/Home")
        XCTAssertEqual(TimePortalDestination(fs: remote.fs), remote)
    }

    /// A local destination and a remote destination with the same path are NOT
    /// the same place. The old `destinationRemote == remote` filter conflated
    /// nil and "" and dropped local syncs on the floor.
    func testLocalAndRemoteDestinationsAreNotEqual() {
        XCTAssertNotEqual(
            TimePortalDestination(remoteName: "", currentPath: "/Backup/Home"),
            TimePortalDestination(remoteName: "b2", currentPath: "/Backup/Home")
        )
    }

    func testLocalDestinationAppendsAbsolutePaths() {
        let local = TimePortalDestination(remoteName: "", currentPath: "/Volumes/Archive")
        XCTAssertEqual(local.appending("Documents/report.pdf"), "/Volumes/Archive/Documents/report.pdf")
        XCTAssertEqual(local.child("Documents").path, "/Volumes/Archive/Documents")
    }

    func testRemoteDestinationAtRemoteRootAppendsWithoutADoubleSlash() {
        let remote = TimePortalDestination(remoteName: "b2", currentPath: "")
        XCTAssertEqual(remote.fs, "b2:")
        XCTAssertEqual(remote.appending("Documents/report.pdf"), "b2:Documents/report.pdf")
    }

    // MARK: - The compatibility initialiser must not drift

    /// Five call sites outside this rework still construct Time Portal with a
    /// bare remote name. The compatibility overload has to resolve to the SAME
    /// view state as the fs initialiser, or the two entry points quietly
    /// disagree about where the backup is.
    func testCompatibilityInitialiserMatchesTheFsInitialiser() {
        let cases: [(remote: String, path: String, fs: String)] = [
            ("b2", "Backup/Home", "b2:Backup/Home"),
            ("b2crypt", "", "b2crypt:"),
            ("", "/Volumes/Archive/Home", "/Volumes/Archive/Home"),
            ("", "/", "/"),
        ]

        for testCase in cases {
            let compat = TimePortalDestination(remoteName: testCase.remote, currentPath: testCase.path)
            let viaFs = TimePortalDestination(fs: testCase.fs)

            XCTAssertEqual(compat, viaFs, "mismatch for \(testCase)")
            XCTAssertEqual(compat.fs, viaFs.fs, "fs mismatch for \(testCase)")
            XCTAssertEqual(compat.isLocal, viaFs.isLocal, "locality mismatch for \(testCase)")
            XCTAssertEqual(compat.legacyRemoteName, viaFs.legacyRemoteName, "remote mismatch for \(testCase)")
        }
    }

    /// Slash noise from a hand-typed path must not create two "different"
    /// destinations that are the same directory.
    func testDestinationNormalisationIsStable() {
        XCTAssertEqual(
            TimePortalDestination(remoteName: "b2", currentPath: "/Backup/Home/"),
            TimePortalDestination(fs: "b2:Backup/Home")
        )
        XCTAssertEqual(
            TimePortalDestination(remoteName: "", currentPath: "/Volumes/Archive/"),
            TimePortalDestination(fs: "/Volumes/Archive")
        )
    }

    // MARK: - (A) Deleted-since items survive into the presented listing

    /// THE headline behaviour. A file that was deleted after the chosen instant
    /// exists in no live tree; if it doesn't survive reconstruction into the
    /// presented rows, the user simply cannot find it.
    func testDeletedSinceItemsAppearInThePresentedListing() {
        let state = TimePortalListingViewState.make(
            rows: [
                row("Documents/keep.txt", state: .unchangedSince),
                row("Documents/gone.txt", state: .deletedSince),
                row("Documents/edited.txt", state: .modifiedSince),
            ],
            coverage: .complete,
            snapshotSource: source()
        )

        XCTAssertEqual(state.items.count, 3)

        let deleted = state.items.first { $0.name == "gone.txt" }
        XCTAssertNotNil(deleted, "a file deleted since the chosen instant must still be listed")
        XCTAssertEqual(deleted?.status, .deleted)
        XCTAssertEqual(deleted?.resolvedState, .deletedSince)
        XCTAssertEqual(deleted?.statusDescription, "Deleted since")
        XCTAssertTrue(deleted?.isRecoverable == true, "it has bytes behind it, so it must be restorable")
        XCTAssertNotNil(deleted?.backupVersion)
    }

    /// A row whose bytes retention removed is SHOWN — "this existed and it's
    /// gone" is a real answer — but must never be offered as restorable.
    func testPrunedItemsAreListedButNotRestorable() throws {
        let state = TimePortalListingViewState.make(
            rows: [row("Documents/pruned.txt", state: .prunedUnavailable, contentFs: nil)],
            coverage: .complete,
            snapshotSource: source()
        )

        let pruned = try XCTUnwrap(state.items.first)
        XCTAssertEqual(pruned.status, .unavailable)
        XCTAssertEqual(pruned.statusDescription, "Pruned — bytes gone")
        XCTAssertFalse(pruned.isRecoverable)
        XCTAssertNil(pruned.backupVersion, "no bytes means no restore offer")
    }

    /// Restorable rows carry the catalog's authoritative relative path, so the
    /// restore destination is a lookup rather than the date-shaped-directory
    /// guess documented in TimePortalRestorePathTests.
    func testRestorableRowsCarryTheCatalogRelativePath() {
        let state = TimePortalListingViewState.make(
            rows: [row("Documents/Reports/q4.pdf", state: .modifiedSince, contentFs: "b2:.pv/Home/2026-06-01/Documents/Reports/q4.pdf")],
            coverage: .complete,
            snapshotSource: source()
        )

        let version = state.items.first?.backupVersion
        XCTAssertEqual(version?.catalogRelativePath, "Documents/Reports/q4.pdf")
        XCTAssertEqual(version?.contentFs, "b2:.pv/Home/2026-06-01/Documents/Reports/q4.pdf")
        XCTAssertEqual(
            version?.computeRestorePath()?.path,
            "/Users/test/Home/Documents/Reports/q4.pdf"
        )
    }

    /// Directories are containers, not objects — they get no FileVersion, but a
    /// deleted directory is still listed so it can be navigated into.
    func testDeletedDirectoriesAreListedAndNavigable() {
        let state = TimePortalListingViewState.make(
            rows: [row("Documents/OldProject", state: .deletedSince, contentFs: nil, isDirectory: true, size: 0)],
            coverage: .complete,
            snapshotSource: source()
        )

        let dir = state.items.first
        XCTAssertEqual(dir?.isDirectory, true)
        XCTAssertEqual(dir?.status, .deleted)
        XCTAssertNil(dir?.backupVersion)
        XCTAssertTrue(dir?.isRecoverable == true, "a deleted folder can be restored by walking into it")
    }

    // MARK: - Coverage is surfaced, never swallowed

    func testCompleteCoverageShowsNoBanner() {
        let state = TimePortalListingViewState.make(
            rows: [row("a.txt", state: .unchangedSince)],
            coverage: .complete,
            snapshotSource: source()
        )

        XCTAssertNil(state.coverageMessage)
        XCTAssertFalse(state.isDegraded)
        XCTAssertTrue(state.hasCatalogData)
    }

    /// A partial answer must LOOK partial. Showing a confident list built from
    /// incomplete manifests is how a user concludes a file was never backed up
    /// when in fact we just don't know.
    func testDegradedCoverageIsCarriedToTheBanner() {
        let reason = "No manifest covers 12 May – 3 June; files changed in that window may be missing."
        let state = TimePortalListingViewState.make(
            rows: [row("a.txt", state: .unchangedSince, confidence: .uncertain)],
            coverage: .degraded(reason: reason),
            snapshotSource: source()
        )

        XCTAssertTrue(state.isDegraded)
        XCTAssertEqual(state.coverageMessage, reason)
        XCTAssertTrue(state.hasCatalogData)
        XCTAssertEqual(state.items.first?.confidenceNote, "uncertain")
    }

    /// `.noData` is NOT "the folder was empty". The caller must fall back to a
    /// live listing; a confident empty screen is the exact lie being removed.
    func testNoCatalogDataSignalsFallbackRatherThanEmptiness() {
        let state = TimePortalListingViewState.make(
            rows: [],
            coverage: .noData,
            snapshotSource: source()
        )

        XCTAssertFalse(state.hasCatalogData, "caller must degrade to live listings")
        XCTAssertFalse(state.isDegraded)
        XCTAssertNil(state.coverageMessage)
    }

    /// An authoritative row says nothing extra; an inferred one says so.
    func testConfidenceNoteOnlyAppearsWhenSomethingWasInferred() {
        let state = TimePortalListingViewState.make(
            rows: [
                row("sure.txt", state: .unchangedSince, confidence: .authoritative),
                row("guess.txt", state: .unchangedSince, confidence: .inferred),
            ],
            coverage: .complete,
            snapshotSource: source()
        )

        XCTAssertNil(state.items.first { $0.name == "sure.txt" }?.confidenceNote)
        XCTAssertEqual(state.items.first { $0.name == "guess.txt" }?.confidenceNote, "inferred")
    }

    // MARK: - Timestamp parsing covers both destination kinds

    /// Local snapshot discovery reads directory names off disk instead of
    /// through rclone; it has to accept every name the remote path accepts or a
    /// snapshot would appear on one destination kind and not the other.
    func testSnapshotTimestampParserAcceptsEveryConfiguredFormat() {
        let names = [
            "2026-01-15_14-30-00",
            "2026-01-15T14-30-00",
            "20260115T143000",
            "20260115143000",
            "2026-01-15",
            "20260115",
        ]
        for name in names {
            XCTAssertNotNil(SnapshotTimestampParser.parse(name), "failed to parse '\(name)'")
        }
    }

    func testSnapshotTimestampParserRejectsOrdinaryFolderNames() {
        XCTAssertNil(SnapshotTimestampParser.parse("Documents"))
        XCTAssertNil(SnapshotTimestampParser.parse("Reports 2026"))
        XCTAssertNil(SnapshotTimestampParser.parse(".previous-versions"))
    }

    /// The sync's own configured format wins, so an ambiguous name is read the
    /// way the run that wrote it meant it.
    func testPreferredFormatWinsOverTheGenericList() {
        let euStyle = SnapshotTimestampParser.parse("03-08-2026", preferredFormat: "dd-MM-yyyy")
        let usStyle = SnapshotTimestampParser.parse("03-08-2026", preferredFormat: "MM-dd-yyyy")

        XCTAssertNotNil(euStyle)
        XCTAssertNotNil(usStyle)
        XCTAssertNotEqual(euStyle, usStyle, "the configured format must actually be honoured")
    }
}
