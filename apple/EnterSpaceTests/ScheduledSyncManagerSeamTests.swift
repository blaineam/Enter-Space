//
//  ScheduledSyncManagerSeamTests.swift
//  EnterSpaceTests
//
//  The pure, static seams of ScheduledSyncManager that the sync-failure and
//  scheduled-sync suites don't reach: where an rclone error points (the
//  Activity Log's file column), the grew-during-copy rule, the rate-limit
//  strike counter, the retention-tightening trigger, the snapshot-name test
//  that decides what a size sweep may purge, and the small naming helpers.
//
//  Every error string below is rclone's own wording (from this Mac's
//  EnterSpace.log / rclone-debug.log or rclone's source), not a paraphrase.
//  No manager instance is touched: `ScheduledSyncManager.shared` persists to
//  the App Group, which in the macos-unit host is the production one.
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncManagerSeamTests: XCTestCase {

    // MARK: - pathInError

    /// The Activity Log's file column, for every error shape rclone emits.
    func testPathInErrorTable() {
        let cases: [(error: String, path: String, why: String)] = [
            ("failed to open directory \"Library/Group Containers/243LU875E5.groups.com.apple.podcasts\": open /Users/x/Library/Group Containers/243LU875E5.groups.com.apple.podcasts: operation not permitted",
             "Library/Group Containers/243LU875E5.groups.com.apple.podcasts", "a quoted path wins"),
            ("Photos/IMG_0001.HEIC: Failed to copy: write: broken pipe",
             "Photos/IMG_0001.HEIC", "rclone's relative-path prefix"),
            ("Documents/report.pdf: corrupted on transfer: sizes differ src(Local file system at /Users/x) 10 vs dst(webdav root '') 12",
             "Documents/report.pdf", "prefix before the first colon-space"),
            ("Failed to copy: open /Users/x/Library/Mail/V10/MailData/Envelope Index: operation not permitted",
             "/Users/x/Library/Mail/V10/MailData/Envelope Index", "job-level error: the open target"),
            ("error reading source root directory: open /Volumes/Archive: no such file or directory",
             "/Volumes/Archive", "an 'error' prefix is not a path"),
            ("couldn't list directory: open /tmp/es", "/tmp/es", "open target with no trailing colon"),
            ("directory not found", "directory not found", "nothing to extract: the text itself"),
        ]
        for c in cases {
            XCTAssertEqual(ScheduledSyncManager.pathInError(c.error), c.path, c.why)
        }
    }

    /// An empty quoted string is not a path; the extractor moves on to the
    /// next rule instead of reporting "" as the file.
    func testPathInErrorIgnoresAnEmptyQuote() {
        XCTAssertEqual(ScheduledSyncManager.pathInError("Notes/a.txt: name \"\" is invalid"), "Notes/a.txt")
    }

    /// A multi-line prefix is a message, not a path.
    func testPathInErrorRejectsAMultiLinePrefix() {
        let text = "two\nlines: of message"
        XCTAssertEqual(ScheduledSyncManager.pathInError(text), text)
    }

    // MARK: - Grew during copy

    /// rclone's "corrupted on transfer: sizes differ" with dst LARGER than src
    /// is a file that was appended to while it was read — not damage.
    func testSourceGrowthIsOnlyTheDstLargerDirection() {
        let grew = "VMs/disk.img: corrupted on transfer: sizes differ src(Local file system at /Users/x) 3300000000 vs dst(sftp://nas/backup) 3303067904"
        let shrank = "VMs/disk.img: corrupted on transfer: sizes differ src(Local file system at /Users/x) 3303067904 vs dst(sftp://nas/backup) 3300000000"
        let equal = "a: corrupted on transfer: sizes differ src(x) 5 vs dst(y) 5"
        let hashes = "a.bin: corrupted on transfer: md5 hashes differ src(x) \"aa\" vs dst(y) \"bb\""

        XCTAssertTrue(ScheduledSyncManager.sourceGrewDuringCopy(errorText: grew))
        XCTAssertEqual(ScheduledSyncManager.sourceGrowthBytes(errorText: grew), 3_067_904)

        for notGrowth in [shrank, equal, hashes, "", "sizes differ but unparseable"] {
            XCTAssertFalse(ScheduledSyncManager.sourceGrewDuringCopy(errorText: notGrowth), notGrowth)
            XCTAssertNil(ScheduledSyncManager.sourceGrowthBytes(errorText: notGrowth), notGrowth)
            XCTAssertNil(ScheduledSyncManager.grewDuringCopyExplanation(errorText: notGrowth), notGrowth)
        }
    }

    func testGrewDuringCopyExplanationQuotesTheGrowthInMegabytes() throws {
        let grew = "Library/Logs/app.log: corrupted on transfer: sizes differ src(a) 1048576 vs dst(b) 3670016"   // +2.5 MiB
        let text = try XCTUnwrap(ScheduledSyncManager.grewDuringCopyExplanation(errorText: grew))
        XCTAssertTrue(text.contains("2.5 MB"), text)
        XCTAssertTrue(text.contains("Nothing is corrupted"), "the explanation must not repeat rclone's alarming word as a verdict: \(text)")
    }

    /// A grown file is skipped (the next run copies it), a shrunken one is a
    /// real failure — the classifier and the Activity Log agree on that.
    func testGrowthIsSkippedButAShortWriteIsReal() {
        let grew = "db.sqlite-wal: corrupted on transfer: sizes differ src(a) 100 vs dst(b) 4096"
        let short = "db.sqlite: corrupted on transfer: sizes differ src(a) 4096 vs dst(b) 100"
        let classified = ScheduledSyncManager.classifyErrors([grew, short])
        XCTAssertEqual(classified.skipped, [grew])
        XCTAssertEqual(classified.real, [short])

        let entries = ScheduledSyncManager.errorEntries(from: [grew, short][...], at: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(entries.map(\.operation), ["skipped", "failed"])
        XCTAssertNil(entries[0].error)
        XCTAssertEqual(entries[1].error, short)
        XCTAssertEqual(entries.map(\.fileName), ["db.sqlite-wal", "db.sqlite"])
        XCTAssertEqual(entries[0].timestamp, Date(timeIntervalSince1970: 0))
    }

    // MARK: - Access denied

    func testAccessDeniedRecognisesEveryRefusalSpelling() {
        let refusals = [
            "open /Users/x/Library/Safari: operation not permitted",
            "open /Users/x/Library/Mail: Permission denied",
            "lstat /Users/x/Library/Biome: EPERM",
            "open /Users/x/.Trash: EACCES",
        ]
        for r in refusals { XCTAssertTrue(ScheduledSyncManager.isAccessDenied(r), r) }
        for other in ["broken pipe", "no such file or directory", "epermanent failure"] {
            XCTAssertFalse(ScheduledSyncManager.isAccessDenied(other), other)
        }
    }

    /// "not found" (a file that vanished between listing and copy) is skipped;
    /// a refusal on a `._` sidecar is skipped before it is ever a refusal.
    func testClassificationOrderSidecarThenRefusalThenSkip() {
        let sidecarRefused = "Music/._song.m4a: Failed to copy: operation not permitted"
        let vanished = "Downloads/x.crdownload: Failed to copy: object not found"
        let refused = "Library/Safari/History.db: Failed to copy: open /Users/x/Library/Safari/History.db: operation not permitted"
        let real = "Pictures/a.jpg: Failed to copy: 507 Insufficient Storage"
        let c = ScheduledSyncManager.classifyErrors([sidecarRefused, vanished, refused, real])
        XCTAssertEqual(c.skipped, [sidecarRefused, vanished])
        XCTAssertEqual(c.accessDenied, [refused])
        XCTAssertEqual(c.real, [real])
        XCTAssertEqual(ScheduledSyncManager.runVerdict(errors: c, checks: 0, transfers: 0), .failed(real: 1),
                       "a real error fails the run even when nothing else was readable")
        let noReal = ScheduledSyncManager.ClassifiedErrors(real: [], accessDenied: [], skipped: [vanished])
        XCTAssertEqual(ScheduledSyncManager.runVerdict(errors: noReal, checks: 3, transfers: 0),
                       .warningsOnly(accessDenied: 0, skipped: 1))
    }

    // MARK: - Rate limiting

    /// Every wording a backend has throttled this app with.
    func testRateLimitWordings() {
        let throttled = [
            "HTTP error 429 (429 Too Many Requests)",
            "too many requests, please slow down",
            "pcloud: Rate limit exceeded",
            "rate-limit hit", "ratelimit", "error: RATE_LIMITED", "you are being rate limited",
            "SlowDown: Please reduce your request rate.", "slow down",
        ]
        for t in throttled {
            XCTAssertTrue(ScheduledSyncManager.RateLimitMonitor.isRateLimit(t), t)
        }
        for other in ["507 Insufficient Storage", "connection reset by peer", "401 Unauthorized"] {
            XCTAssertFalse(ScheduledSyncManager.RateLimitMonitor.isRateLimit(other), other)
        }
    }

    /// Strikes rise only on cycles with NEW rate-limit errors, hold on new
    /// non-rate-limit errors, and decay on calm cycles — so only sustained
    /// limiting accumulates toward the abort threshold.
    func testRateLimitStrikesRiseHoldAndDecay() {
        var m = ScheduledSyncManager.RateLimitMonitor()
        m.observe(errorCount: 1, lastError: "429 Too Many Requests")
        m.observe(errorCount: 3, lastError: "429 Too Many Requests")
        XCTAssertEqual(m.strikes, 2)

        m.observe(errorCount: 4, lastError: "broken pipe")
        XCTAssertEqual(m.strikes, 2, "a new non-rate-limit error neither adds nor forgives")

        m.observe(errorCount: 4, lastError: "429 Too Many Requests")
        XCTAssertEqual(m.strikes, 1, "no NEW errors this cycle: decay, even though lastError still says 429")

        m.observe(errorCount: 5, lastError: nil)
        XCTAssertEqual(m.strikes, 1, "new errors with no text: unchanged")

        m.observe(errorCount: 5, lastError: nil)
        m.observe(errorCount: 5, lastError: nil)
        XCTAssertEqual(m.strikes, 0, "decay floors at zero")
    }

    // MARK: - Retention tightening

    private func versioned(_ days: Int? = nil, limit: String? = nil, path: String? = ".previous-versions",
                           enabled: Bool = true) -> ScheduledSync {
        ScheduledSync(name: "S", sourcePath: "/src", sourceRemote: nil,
                      destinationPath: "Backup", destinationRemote: "nas",
                      syncType: .sync, triggers: [],
                      backupDirEnabled: enabled, backupDirPath: path,
                      backupDirSizeLimit: limit, backupDirRetentionDays: days)
    }

    func testRetentionTighteningTriggersAnImmediateCleanup() {
        let tight = ScheduledSyncManager.retentionSettingsTightened
        // Newly enabled, or moved.
        XCTAssertTrue(tight(versioned(enabled: false), versioned()))
        XCTAssertTrue(tight(versioned(), versioned(path: ".versions")))
        // Days: newly set, or lowered.
        XCTAssertTrue(tight(versioned(), versioned(30)))
        XCTAssertTrue(tight(versioned(30), versioned(7)))
        // Size: newly set, or shrunk.
        XCTAssertTrue(tight(versioned(), versioned(limit: "10G")))
        XCTAssertTrue(tight(versioned(limit: "10G"), versioned(limit: "500M")))
    }

    func testLoosenedOrUnchangedRetentionDoesNotTriggerCleanup() {
        let tight = ScheduledSyncManager.retentionSettingsTightened
        XCTAssertFalse(tight(versioned(7), versioned(30)), "a longer window keeps more, deletes nothing")
        XCTAssertFalse(tight(versioned(7), versioned(7)))
        XCTAssertFalse(tight(versioned(7), versioned(nil)), "turning retention off deletes nothing")
        XCTAssertFalse(tight(versioned(nil), versioned(0)), "zero days means 'off', not 'delete everything'")
        XCTAssertFalse(tight(versioned(limit: "500M"), versioned(limit: "10G")))
        XCTAssertFalse(tight(versioned(limit: "10G"), versioned(limit: "")), "an empty limit is no limit")
        XCTAssertFalse(tight(versioned(limit: "10G"), versioned(limit: "lots")),
                       "an unparseable limit is treated as unlimited, never as zero")
        XCTAssertFalse(tight(versioned(enabled: true), versioned(enabled: false)))
    }

    // MARK: - What a size sweep may purge

    /// Only directories named like a snapshot timestamp are a size sweep's to
    /// delete. Another sync's namespaced folder under the same base must
    /// never match, whatever it is called.
    func testOnlyTimestampNamedDirectoriesAreSnapshots() {
        let snapshot = ScheduledSyncManager.isTimestampDirName
        let primary = "yyyy-MM-dd_HH-mm-ss"
        for name in ["2026-08-03_02-00-00", "20260803-020000", "2026-08-03", "08-03-2026_02-00", "03-08-2026_02-00"] {
            XCTAssertTrue(snapshot(name, primary), name)
        }
        for name in ["Backup", "Home - Offsite", "2026-13-45_99-99-99", "2026-08-03 02:00", "2026-08-03-other-sync", ".DS_Store"] {
            XCTAssertFalse(snapshot(name, primary), name)
        }
    }

    func testTheSyncsOwnDateFormatIsHonouredFirst() {
        XCTAssertTrue(ScheduledSyncManager.isTimestampDirName("2026.08.03-0200", primaryFormat: "yyyy.MM.dd-HHmm"))
        XCTAssertFalse(ScheduledSyncManager.isTimestampDirName("2026.08.03-0200", primaryFormat: ""))
    }

    // MARK: - Naming + small helpers

    func testAppDataCompanionIsNamedAfterItsParent() {
        XCTAssertEqual(ScheduledSyncManager.appDataCompanionName(forParent: "iCloud Drive — Fortified"),
                       "iCloud Drive — Fortified (App Data)")
    }

    func testLocalFsStringForwardsToTheModelsDefinition() {
        for mode in ScheduledSync.LinksMode.allCases {
            XCTAssertEqual(ScheduledSyncManager.localFsString(path: "/Users/x/Documents", linksMode: mode),
                           ScheduledSync.localFsString(path: "/Users/x/Documents", linksMode: mode))
        }
        XCTAssertEqual(ScheduledSyncManager.localFsString(path: "/Users/x", linksMode: .rcloneDefault), "/Users/x",
                       "the default mode leaves the path bare so existing backups keep their contents")
    }

    func testStaleReasonExplanationsNameTheRule() {
        XCTAssertEqual(ScheduledSyncManager.StaleReason.silent(46 * 60).explanation,
                       "has shown no sign of life for 46m while holding the in-flight gate")
        XCTAssertEqual(ScheduledSyncManager.StaleReason.heldTooLong(80 * 3600).explanation,
                       "has held the in-flight gate for 80h without finishing")
    }

    func testAbortedRunCarriesItsOwnClassification() {
        let aborted = ScheduledSyncManager.SyncRunAborted(kind: .rateLimited, message: "Destination kept throttling")
        XCTAssertEqual(aborted.errorDescription, "Destination kept throttling")
        XCTAssertEqual(aborted.localizedDescription, "Destination kept throttling")
        XCTAssertEqual(aborted.kind, .rateLimited)
    }

    func testFileChangeRunOutcomeWithErrorsKeepsThePreviousReason() {
        var sync = versioned()
        sync.lastRunError = "Sign-in needed"
        let at = Date(timeIntervalSince1970: 1_780_000_000)
        let failed = ScheduledSyncManager.applyingFileChangeOutcome(to: sync, errors: 2, at: at)
        XCTAssertEqual(failed.lastRunStatus, .failed)
        XCTAssertEqual(failed.lastRunDate, at)
        XCTAssertEqual(failed.lastRunError, "Sign-in needed")

        let clean = ScheduledSyncManager.applyingFileChangeOutcome(to: sync, errors: 0, at: at)
        XCTAssertEqual(clean.lastRunStatus, .completed)
        XCTAssertNil(clean.lastRunError)
    }

    func testReconcileLeavesAMissingDateAtNow() throws {
        var sync = versioned()
        sync.lastRunStatus = .running
        sync.lastRunDate = nil
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let repaired = try XCTUnwrap(ScheduledSyncManager.reconcilingInterruptedStatus(of: sync, now: now))
        XCTAssertEqual(repaired.lastRunStatus, .interrupted)
        XCTAssertEqual(repaired.lastRunDate, now)
        XCTAssertNotNil(repaired.lastRunError)
        XCTAssertLessThanOrEqual(repaired.lastRunError?.count ?? .max, ScheduledSync.maxLastRunErrorLength + 1)
    }
}
