//
//  ScheduledSyncTests.swift
//  EnterSpaceTests
//
//  Unit tests for ScheduledSync model and related types
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
    }

    // MARK: - ScheduledSync Initialization Tests

    func testScheduledSyncInitialization() {
        let sync = createTestSync()

        XCTAssertEqual(sync.name, "Test Sync")
        XCTAssertEqual(sync.sourcePath, "/source")
        XCTAssertEqual(sync.sourceRemote, "source_remote")
        XCTAssertEqual(sync.destinationPath, "/dest")
        XCTAssertEqual(sync.destinationRemote, "dest_remote")
        XCTAssertEqual(sync.syncType, .copy)
        XCTAssertTrue(sync.isEnabled)
    }

    func testScheduledSyncDefaultValues() {
        let sync = ScheduledSync(
            name: "Test",
            sourcePath: "/src",
            sourceRemote: nil,
            destinationPath: "/dst",
            destinationRemote: nil,
            syncType: .sync,
            triggers: [.manual]
        )

        XCTAssertTrue(sync.isEnabled)
        XCTAssertTrue(sync.notifyOnSuccess)
        XCTAssertTrue(sync.notifyOnFailure)
        XCTAssertNil(sync.lastRunDate)
        XCTAssertNil(sync.lastRunStatus)
        XCTAssertFalse(sync.backupDirEnabled)
    }

    // MARK: - SyncType Tests

    func testSyncTypeRcloneCommand() {
        XCTAssertEqual(ScheduledSync.SyncType.copy.rcloneCommand, "copy")
        XCTAssertEqual(ScheduledSync.SyncType.sync.rcloneCommand, "sync")
        XCTAssertEqual(ScheduledSync.SyncType.move.rcloneCommand, "move")
    }

    func testSyncTypeDescription() {
        XCTAssertTrue(ScheduledSync.SyncType.copy.description.contains("Copy"))
        XCTAssertTrue(ScheduledSync.SyncType.sync.description.contains("Sync"))
        XCTAssertTrue(ScheduledSync.SyncType.move.description.contains("Move"))
    }

    func testSyncTypeAllCases() {
        let allCases = ScheduledSync.SyncType.allCases
        XCTAssertEqual(allCases.count, 5)
        XCTAssertTrue(allCases.contains(.copy))
        XCTAssertTrue(allCases.contains(.sync))
        XCTAssertTrue(allCases.contains(.move))
        XCTAssertTrue(allCases.contains(.bisync))
        XCTAssertTrue(allCases.contains(.photosBackup))
    }

    // MARK: - SyncStatus Tests

    func testSyncStatusRawValues() {
        XCTAssertEqual(ScheduledSync.SyncStatus.pending.rawValue, "Pending")
        XCTAssertEqual(ScheduledSync.SyncStatus.running.rawValue, "Running")
        XCTAssertEqual(ScheduledSync.SyncStatus.completed.rawValue, "Completed")
        XCTAssertEqual(ScheduledSync.SyncStatus.failed.rawValue, "Failed")
        XCTAssertEqual(ScheduledSync.SyncStatus.cancelled.rawValue, "Cancelled")
    }

    // MARK: - Description Tests

    func testSourceDescriptionRemote() {
        let sync = createTestSync()
        XCTAssertEqual(sync.sourceDescription, "source_remote:/source")
    }

    func testSourceDescriptionLocal() {
        let sync = ScheduledSync(
            name: "Test",
            sourcePath: "/local/path",
            sourceRemote: nil,
            destinationPath: "/dest",
            destinationRemote: "remote",
            syncType: .copy,
            triggers: [.manual]
        )
        XCTAssertEqual(sync.sourceDescription, "Local: /local/path")
    }

    func testDestinationDescriptionRemote() {
        let sync = createTestSync()
        XCTAssertEqual(sync.destinationDescription, "dest_remote:/dest")
    }

    func testDestinationDescriptionLocal() {
        let sync = ScheduledSync(
            name: "Test",
            sourcePath: "/src",
            sourceRemote: "remote",
            destinationPath: "/local/dest",
            destinationRemote: nil,
            syncType: .copy,
            triggers: [.manual]
        )
        XCTAssertEqual(sync.destinationDescription, "Local: /local/dest")
    }

    // MARK: - Age Filter Validation Tests

    func testValidateAgeFilterValid() {
        let validFormats = [
            "1h", "30m", "1.5h", "7d", "2w", "1M", "1y",
            "100ms", "30s", "24h", "365d"
        ]

        for format in validFormats {
            XCTAssertTrue(ScheduledSync.validateAgeFilter(format), "Should accept valid format: \(format)")
        }
    }

    func testValidateAgeFilterInvalid() {
        let invalidFormats = [
            "invalid", "1", "h", "1.5", "1 hour", "1hr",
            "-1h", "1x", ""
        ]

        for format in invalidFormats {
            XCTAssertFalse(ScheduledSync.validateAgeFilter(format), "Should reject invalid format: '\(format)'")
        }
    }

    // MARK: - Size Filter Validation Tests

    func testValidateSizeFilterValid() {
        let validFormats = [
            "1B", "100K", "50M", "1G", "2T", "1P",
            "1.5G", "2.5M", "100.5K"
        ]

        for format in validFormats {
            XCTAssertTrue(ScheduledSync.validateSizeFilter(format), "Should accept valid format: \(format)")
        }
    }

    func testValidateSizeFilterInvalid() {
        let invalidFormats = [
            "invalid", "1", "G", "1.5", "1 GB", "1gb",
            "-1G", "1X", ""
        ]

        for format in invalidFormats {
            XCTAssertFalse(ScheduledSync.validateSizeFilter(format), "Should reject invalid format: '\(format)'")
        }
    }

    // MARK: - Size Parsing Tests

    func testParseSizeToBytes() {
        XCTAssertEqual(ScheduledSync.parseSizeToBytes("1B"), 1)
        XCTAssertEqual(ScheduledSync.parseSizeToBytes("1K"), 1024)
        XCTAssertEqual(ScheduledSync.parseSizeToBytes("1M"), 1024 * 1024)
        XCTAssertEqual(ScheduledSync.parseSizeToBytes("1G"), 1024 * 1024 * 1024)
        XCTAssertEqual(ScheduledSync.parseSizeToBytes("1T"), 1024 * 1024 * 1024 * 1024)
    }

    func testParseSizeToBytesWithDecimals() {
        XCTAssertEqual(ScheduledSync.parseSizeToBytes("1.5G"), Int64(1.5 * 1024 * 1024 * 1024))
        XCTAssertEqual(ScheduledSync.parseSizeToBytes("2.5M"), Int64(2.5 * 1024 * 1024))
    }

    func testParseSizeToBytesInvalid() {
        XCTAssertNil(ScheduledSync.parseSizeToBytes("invalid"))
        XCTAssertNil(ScheduledSync.parseSizeToBytes("1"))
        XCTAssertNil(ScheduledSync.parseSizeToBytes(""))
    }

    // MARK: - Backup Directory Tests

    func testGetFullBackupDirPathDisabled() {
        var sync = createTestSync()
        sync.backupDirEnabled = false
        sync.backupDirPath = ".backups"

        XCTAssertNil(sync.getFullBackupDirPath())
    }

    func testGetFullBackupDirPathWithoutDateSuffix() {
        var sync = createTestSync()
        sync.backupDirEnabled = true
        sync.backupDirPath = ".backups"
        sync.backupDirUseDateSuffix = false

        XCTAssertEqual(sync.getFullBackupDirPath(), ".backups")
    }

    func testGetFullBackupDirPathWithDateSuffix() {
        var sync = createTestSync()
        sync.backupDirEnabled = true
        sync.backupDirPath = ".backups"
        sync.backupDirUseDateSuffix = true
        sync.backupDirDateFormat = "yyyy-MM-dd"

        let testDate = Date()
        let result = sync.getFullBackupDirPath(forDate: testDate)

        XCTAssertNotNil(result)
        XCTAssertTrue(result!.hasPrefix(".backups/"))

        // Check date format
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let expectedSuffix = formatter.string(from: testDate)
        XCTAssertTrue(result!.contains(expectedSuffix))
    }

    func testGetBackupDirBasePath() {
        var sync = createTestSync()
        sync.backupDirEnabled = true
        sync.backupDirPath = ".backups"

        XCTAssertEqual(sync.getBackupDirBasePath(), ".backups")
    }

    // MARK: - Filter Tests

    func testGetRcloneFilterDictEmpty() {
        let sync = createTestSync()
        let filterDict = sync.getRcloneFilterDict()

        // Never nil any more: Enter Space's own `.enterspace/` state is
        // protected on every run, with or without user filters.
        XCTAssertEqual(filterDict?["FilterRule"] as? [String], [ScheduledSync.appStateRule])
        XCTAssertEqual(filterDict?.count, 1, "no other filter options for a sync without any")
    }

    /// The bug: nothing excluded `.enterspace/`, so every `sync` deleted the
    /// destination's run manifests (into that run's backup dir) and a catalog
    /// rebuilt from the destination held one run. The rule must come FIRST —
    /// rclone takes the first match, so a user's `+ **` must not reach it — and
    /// must not depend on the built-in excludes being switched on.
    func testOwnStateIsProtectedFirstAheadOfUserIncludes() {
        var sync = createTestSync()
        sync.filters = [SyncFilter(type: .include, pattern: "**")]
        sync.applyDefaultExcludes = false
        let rules = sync.filterRules()
        XCTAssertEqual(rules.first, "- .enterspace/**")
        XCTAssertEqual(rules, ["- .enterspace/**", "+ **"])
        // Unanchored, so rclone matches the root AND any depth; `**/.enterspace/**`
        // would miss a top-level `.enterspace` (rclone requires a slash before it).
        XCTAssertFalse(ScheduledSync.appStateRule.contains("/.enterspace") || ScheduledSync.appStateRule.hasPrefix("- /"))
        XCTAssertTrue(ScheduledSync.isAppState(".enterspace/manifests/X/run.json.deflate"))
        XCTAssertTrue(ScheduledSync.isAppState("Music/.enterspace/music/plays/a.json"))
        XCTAssertFalse(ScheduledSync.isAppState("enterspace/photo.jpg"))
        XCTAssertFalse(ScheduledSync.isAppState("Docs/.enterspace-backup/x"))
        XCTAssertTrue(sync.generateRcloneCommand().contains("--filter='- .enterspace/**'"), sync.generateRcloneCommand())
    }

    func testGetRcloneFilterDictWithAgeFilters() {
        var sync = createTestSync()
        sync.maxAge = "7d"
        sync.minAge = "1h"

        let filterDict = sync.getRcloneFilterDict()

        XCTAssertNotNil(filterDict)
        XCTAssertEqual(filterDict?["MaxAge"] as? String, "7d")
        XCTAssertEqual(filterDict?["MinAge"] as? String, "1h")
    }

    func testGetRcloneFilterDictWithSizeFilters() {
        var sync = createTestSync()
        sync.maxSize = "100M"
        sync.minSize = "1K"

        let filterDict = sync.getRcloneFilterDict()

        XCTAssertNotNil(filterDict)
        XCTAssertEqual(filterDict?["MaxSize"] as? String, "100M")
        XCTAssertEqual(filterDict?["MinSize"] as? String, "1K")
    }

    // MARK: - SyncTrigger Tests

    func testSyncTriggerTimeIntervalDisplay() {
        let trigger1 = SyncTrigger.timeInterval(hours: 1, minutes: 0, name: "test")
        XCTAssertEqual(trigger1.displayName, "Every 1 hour")

        let trigger2 = SyncTrigger.timeInterval(hours: 2, minutes: 0, name: "test")
        XCTAssertEqual(trigger2.displayName, "Every 2 hours")

        let trigger3 = SyncTrigger.timeInterval(hours: 0, minutes: 30, name: "test")
        XCTAssertEqual(trigger3.displayName, "Every 30 minutes")

        let trigger4 = SyncTrigger.timeInterval(hours: 1, minutes: 30, name: "test")
        XCTAssertEqual(trigger4.displayName, "Every 1h 30m")
    }

    func testSyncTriggerManualDisplay() {
        let trigger = SyncTrigger.manual
        XCTAssertEqual(trigger.displayName, "Manual Only")
    }

    func testSyncTriggerAppIntentDisplay() {
        let trigger = SyncTrigger.appIntent
        XCTAssertEqual(trigger.displayName, "App Intent")
    }

    func testSyncTriggerVolumeMountDisplay() {
        let trigger = SyncTrigger.volumeMount
        XCTAssertEqual(trigger.displayName, "When Volume Mounts")
    }

    func testSyncTriggerIconNames() {
        XCTAssertEqual(SyncTrigger.manual.iconName, "hand.tap.fill")
        XCTAssertEqual(SyncTrigger.appIntent.iconName, "bolt.fill")
        XCTAssertEqual(SyncTrigger.volumeMount.iconName, "externaldrive.fill")

        let intervalTrigger = SyncTrigger.timeInterval(hours: 1, minutes: 0, name: "test")
        XCTAssertEqual(intervalTrigger.iconName, "clock.fill")
    }

    func testSyncTriggerIntervalInSeconds() {
        let trigger1 = SyncTrigger.timeInterval(hours: 1, minutes: 0, name: "test")
        XCTAssertEqual(trigger1.intervalInSeconds, 3600)

        let trigger2 = SyncTrigger.timeInterval(hours: 0, minutes: 30, name: "test")
        XCTAssertEqual(trigger2.intervalInSeconds, 1800)

        let trigger3 = SyncTrigger.timeInterval(hours: 2, minutes: 30, name: "test")
        XCTAssertEqual(trigger3.intervalInSeconds, 9000) // 2.5 hours

        XCTAssertNil(SyncTrigger.manual.intervalInSeconds)
        XCTAssertNil(SyncTrigger.appIntent.intervalInSeconds)
        XCTAssertNil(SyncTrigger.volumeMount.intervalInSeconds)
    }

    // MARK: - SyncFilter Tests

    func testSyncFilterRcloneRule() {
        let includeFilter = SyncFilter(type: .include, pattern: "*.jpg")
        XCTAssertEqual(includeFilter.rcloneRule, "+ *.jpg")

        let excludeFilter = SyncFilter(type: .exclude, pattern: "*.tmp")
        XCTAssertEqual(excludeFilter.rcloneRule, "- *.tmp")
    }

    func testSyncFilterTypeRawValues() {
        XCTAssertEqual(SyncFilter.FilterType.include.rawValue, "+")
        XCTAssertEqual(SyncFilter.FilterType.exclude.rawValue, "-")
    }

    // MARK: - DefaultFilterAction Tests

    /// `**`, not `**/*`. rclone compiles a non-rooted glob to `(^|/)…$`, so
    /// `**/*` becomes a pattern requiring a slash — it never matches a file at
    /// the top of the sync root, and "exclude all other files" copied the whole
    /// top level anyway.
    func testDefaultFilterActionRcloneRule() {
        XCTAssertEqual(DefaultFilterAction.excludeAll.rcloneRule, "- **")
        XCTAssertEqual(DefaultFilterAction.includeAll.rcloneRule, "+ **")
    }

    /// An INCLUDE ending in `/` is a directory-only rule to rclone: it lets the
    /// walk descend and admits no file inside. `/**` makes it both.
    func testIncludeDirectoryPatternGetsDoubleStar() {
        XCTAssertEqual(SyncFilter(type: .include, pattern: "Documents/").rcloneRule, "+ Documents/**")
        // Excludes need no rewrite — rclone expands `- dir/` to `- dir/**`.
        XCTAssertEqual(SyncFilter(type: .exclude, pattern: "Caches/").rcloneRule, "- Caches/")
        // Anything not naming a bare directory is passed through untouched.
        XCTAssertEqual(SyncFilter(type: .include, pattern: "*.jpg").rcloneRule, "+ *.jpg")
    }

    func testBrowsedPathBecomesRootRelativePattern() {
        // A file under the source root anchors to the root.
        XCTAssertEqual(
            SyncFilter.pattern(forBrowsedPath: "/Users/me/Docs/tax.pdf", sourceRoot: "/Users/me/Docs", isDirectory: false),
            "/tax.pdf"
        )
        // A directory gets the `/**` that covers its contents.
        XCTAssertEqual(
            SyncFilter.pattern(forBrowsedPath: "/Users/me/Docs/Receipts", sourceRoot: "/Users/me/Docs/", isDirectory: true),
            "/Receipts/**"
        )
        // Nested paths keep their intermediate components.
        XCTAssertEqual(
            SyncFilter.pattern(forBrowsedPath: "photos/2024/img.heic", sourceRoot: "photos", isDirectory: false),
            "/2024/img.heic"
        )
        // The root itself means everything.
        XCTAssertEqual(
            SyncFilter.pattern(forBrowsedPath: "/Users/me/Docs", sourceRoot: "/Users/me/Docs", isDirectory: true),
            "/**"
        )
        // Outside the source tree: handed back untouched rather than mangled
        // into a pattern that matches nothing.
        XCTAssertEqual(
            SyncFilter.pattern(forBrowsedPath: "/Volumes/Other/thing.txt", sourceRoot: "/Users/me/Docs", isDirectory: false),
            "/Volumes/Other/thing.txt"
        )
    }

    // MARK: - Single-file syncs

    func testSingleFileOnlyAppliesToCopyAndMove() {
        for type in [ScheduledSync.SyncType.copy, .move] {
            var sync = Self.makeSync(type: type)
            sync.sourceIsFile = true
            XCTAssertTrue(sync.effectiveSingleFile, "\(type) should support a single-file source")
        }
        // A mirror cannot be narrowed to one file: it would mean "delete
        // everything else at the destination".
        for type in [ScheduledSync.SyncType.sync, .bisync] {
            var sync = Self.makeSync(type: type)
            sync.sourceIsFile = true
            XCTAssertFalse(sync.effectiveSingleFile, "\(type) must ignore the single-file flag")
        }
    }

    func testSingleFileSplitsSourceIntoDirectoryAndName() {
        var sync = Self.makeSync(type: .copy)
        sync.sourceRemote = nil
        sync.sourcePath = "/Users/me/Docs/tax.pdf"
        sync.sourceIsFile = true
        XCTAssertEqual(sync.singleFileSourceDirectoryFs, "/Users/me/Docs")
        XCTAssertEqual(sync.singleFileName, "tax.pdf")

        sync.sourceRemote = "drive"
        sync.sourcePath = "Papers/tax.pdf"
        XCTAssertEqual(sync.singleFileSourceDirectoryFs, "drive:Papers")
        XCTAssertEqual(sync.singleFileName, "tax.pdf")

        // A file at the remote's root has an empty containing path.
        sync.sourcePath = "tax.pdf"
        XCTAssertEqual(sync.singleFileSourceDirectoryFs, "drive:")
        XCTAssertEqual(sync.singleFileName, "tax.pdf")
    }

    func testSplitParentHandlesFilesystemRoot() {
        XCTAssertEqual(ScheduledSync.splitParent("/tax.pdf").directory, "/")
        XCTAssertEqual(ScheduledSync.splitParent("/tax.pdf").name, "tax.pdf")
        XCTAssertEqual(ScheduledSync.splitParent("/Users/me/Docs/").name, "Docs")
    }

    func testSaveAsRenamesTheDestinationFileOnly() {
        var sync = Self.makeSync(type: .copy)
        sync.sourceRemote = nil
        sync.sourcePath = "/Users/me/Docs/tax.pdf"
        sync.sourceIsFile = true

        // Empty "Save as" keeps the source name — the pre-rename behaviour.
        XCTAssertEqual(sync.singleFileDestinationFileName, "tax.pdf")
        sync.singleFileDestinationName = "   "
        XCTAssertEqual(sync.singleFileDestinationFileName, "tax.pdf")

        sync.singleFileDestinationName = "2026-taxes.pdf"
        XCTAssertEqual(sync.singleFileDestinationFileName, "2026-taxes.pdf")
        // The SOURCE half is untouched: only dstRemote changes.
        XCTAssertEqual(sync.singleFileName, "tax.pdf")
    }

    /// A separator would aim the write at a directory the destination bookmark
    /// never granted, so only the last component survives.
    func testSaveAsRejectsPathSeparators() {
        XCTAssertEqual(ScheduledSync.sanitizedFileName("../../etc/passwd"), "passwd")
        XCTAssertEqual(ScheduledSync.sanitizedFileName("/Users/me/other.pdf"), "other.pdf")
        XCTAssertEqual(ScheduledSync.sanitizedFileName("  spaced.txt  "), "spaced.txt")
        XCTAssertNil(ScheduledSync.sanitizedFileName(""))
        XCTAssertNil(ScheduledSync.sanitizedFileName("   "))
        XCTAssertNil(ScheduledSync.sanitizedFileName(".."))
        XCTAssertNil(ScheduledSync.sanitizedFileName(nil))
    }

    func testSaveAsIsIgnoredWhenTheSyncIsNotSingleFile() {
        var sync = Self.makeSync(type: .sync)
        sync.sourcePath = "/Users/me/Docs/tax.pdf"
        sync.sourceIsFile = true            // ignored: .sync is a mirror
        sync.singleFileDestinationName = "renamed.pdf"
        XCTAssertNil(sync.singleFileDestinationFileName)
        XCTAssertFalse(sync.generateRcloneCommand().contains("renamed.pdf"))
    }

    // MARK: - Generated rclone command

    func testGeneratedCommandUsesValidFlagForms() {
        var sync = Self.makeSync(type: .copy)
        sync.sourceRemote = nil
        sync.sourcePath = "/Users/me/Docs"
        sync.destinationRemote = "drive"
        sync.destinationPath = "Backup"
        sync.useFastList = false

        let command = sync.generateRcloneCommand(transfers: 3, checkers: 6)

        // `--no-fast-list` is not an rclone flag in any version.
        XCTAssertFalse(command.contains("--no-fast-list"))
        XCTAssertTrue(command.contains("--fast-list=false"))
        // Every flag takes its value with `=`, so nothing depends on how the
        // next token is parsed.
        XCTAssertTrue(command.contains("--config="))
        XCTAssertFalse(command.contains("--config '"))
        XCTAssertTrue(command.contains("--transfers=3"))
        XCTAssertTrue(command.contains("--checkers=6"))
        // Values invented by the old builder and sent by nothing.
        XCTAssertFalse(command.contains("--retries"))
        XCTAssertFalse(command.contains("--multi-thread-streams=1"))
        // Subcommand and operands lead: rclone only parses a command-local
        // flag after it knows the command.
        XCTAssertTrue(command.hasPrefix("rclone copy '/Users/me/Docs' 'drive:Backup' "), command)
    }

    func testGeneratedCommandForSingleFileUsesCopyto() {
        var sync = Self.makeSync(type: .copy)
        sync.sourceRemote = nil
        sync.sourcePath = "/Users/me/Docs/tax.pdf"
        sync.sourceIsFile = true
        sync.destinationRemote = "drive"
        sync.destinationPath = "Backup"
        // Filters are meaningless for a single file and must not be printed.
        sync.filters = [SyncFilter(type: .exclude, pattern: "*.tmp")]
        sync.defaultFilterAction = .excludeAll

        let command = sync.generateRcloneCommand()
        XCTAssertTrue(command.hasPrefix("rclone copyto '/Users/me/Docs/tax.pdf' 'drive:Backup/tax.pdf' "), command)
        XCTAssertFalse(command.contains("--filter="))

        sync.syncType = .move
        XCTAssertTrue(sync.generateRcloneCommand().hasPrefix("rclone moveto "))

        // "Save as" is the second operand of copyto — the whole point of it.
        sync.syncType = .copy
        sync.singleFileDestinationName = "2026-taxes.pdf"
        XCTAssertTrue(
            sync.generateRcloneCommand().hasPrefix("rclone copyto '/Users/me/Docs/tax.pdf' 'drive:Backup/2026-taxes.pdf' "),
            sync.generateRcloneCommand()
        )
    }

    func testGeneratedCommandCarriesBuiltInExcludesAndCatchAllLast() {
        var sync = Self.makeSync(type: .sync)
        sync.filters = [SyncFilter(type: .include, pattern: "/Keep/**")]
        sync.defaultFilterAction = .excludeAll

        let rules = sync.filterRules(defaultExcludePatterns: ["**/.cache/**"])
        XCTAssertEqual(rules, [ScheduledSync.appStateRule, "+ /Keep/**", "- **/.cache/**", "- **"])

        // A sync with no rules of its own gets no catch-all either — an
        // unconditional `- **` would exclude everything. Only our own-state
        // guard, which excludes nothing of the user's.
        var bare = Self.makeSync(type: .sync)
        bare.defaultFilterAction = .excludeAll
        XCTAssertEqual(bare.filterRules(), [ScheduledSync.appStateRule])
    }

    /// bisync declares `--resync` / `--conflict-resolve` itself, so they only
    /// parse once cobra has matched the `bisync` command.
    func testBisyncFlagsFollowTheSubcommand() {
        var sync = Self.makeSync(type: .bisync)
        sync.bisyncInitialized = false
        let command = sync.generateRcloneCommand()
        let bisyncIndex = command.range(of: "rclone bisync ")
        XCTAssertNotNil(bisyncIndex, command)
        guard let resync = command.range(of: "--resync") else {
            return XCTFail("expected --resync in \(command)")
        }
        XCTAssertTrue(resync.lowerBound > (bisyncIndex?.upperBound ?? command.startIndex))
        XCTAssertTrue(command.contains("--conflict-resolve=newer"), command)
    }

    func testShellQuotingSurvivesAwkwardPaths() {
        XCTAssertEqual(ScheduledSync.shellQuoted("/tmp/it's here"), "'/tmp/it'\\''s here'")
        XCTAssertEqual(ScheduledSync.shellQuoted("- **"), "'- **'")
    }

    /// Minimal sync for the tests above.
    private static func makeSync(type: ScheduledSync.SyncType) -> ScheduledSync {
        ScheduledSync(
            name: "Test",
            sourcePath: "/src",
            sourceRemote: nil,
            destinationPath: "/dst",
            destinationRemote: nil,
            syncType: type,
            triggers: [.manual]
        )
    }

    // MARK: - SyncExecution Tests

    func testSyncExecutionInitialization() {
        let execution = SyncExecution(
            syncId: UUID(),
            triggeredBy: .manual
        )

        XCTAssertEqual(execution.status, .pending)
        XCTAssertEqual(execution.progress, 0.0)
        XCTAssertEqual(execution.bytesTransferred, 0)
        XCTAssertNil(execution.endDate)
        XCTAssertNil(execution.errorMessage)
    }

    func testSyncExecutionDuration() {
        var execution = SyncExecution(
            syncId: UUID(),
            startDate: Date(),
            triggeredBy: .manual
        )

        XCTAssertNil(execution.duration, "Duration should be nil while running")

        execution.endDate = execution.startDate.addingTimeInterval(65) // 1 min 5 sec

        XCTAssertEqual(execution.duration, 65)
        XCTAssertEqual(execution.durationString, "1m 5s")
    }

    func testSyncExecutionDurationStringRunning() {
        let execution = SyncExecution(
            syncId: UUID(),
            triggeredBy: .manual
        )

        XCTAssertEqual(execution.durationString, "Running...")
    }

    // MARK: - SyncLogEntry Tests

    func testSyncLogEntryFormattedLog() {
        let entry = SyncLogEntry(
            timestamp: Date(),
            fileName: "test.txt",
            fileSize: 1024,
            bytesTransferred: 1024,
            operation: "transferring"
        )

        XCTAssertTrue(entry.formattedLog.contains("test.txt"))
    }

    func testSyncLogEntrySfSymbol() {
        let transferring = SyncLogEntry(
            timestamp: Date(),
            fileName: "test.txt",
            fileSize: 1024,
            bytesTransferred: 0,
            operation: "transferring",
            isInProgress: true
        )
        XCTAssertEqual(transferring.sfSymbol, "arrow.down.circle.fill")

        let completed = SyncLogEntry(
            timestamp: Date(),
            fileName: "test.txt",
            fileSize: 1024,
            bytesTransferred: 1024,
            operation: "transferring",
            isInProgress: false
        )
        XCTAssertEqual(completed.sfSymbol, "checkmark.circle.fill")

        let withError = SyncLogEntry(
            timestamp: Date(),
            fileName: "test.txt",
            fileSize: 1024,
            bytesTransferred: 0,
            operation: "transferring",
            error: "Connection failed",
            isInProgress: false
        )
        XCTAssertEqual(withError.sfSymbol, "xmark.circle.fill")
    }

    func testSyncLogEntryStatusColor() {
        let inProgress = SyncLogEntry(
            timestamp: Date(),
            fileName: "test.txt",
            fileSize: 1024,
            bytesTransferred: 0,
            operation: "transferring",
            isInProgress: true
        )
        XCTAssertEqual(inProgress.statusColor, "blue")

        let completed = SyncLogEntry(
            timestamp: Date(),
            fileName: "test.txt",
            fileSize: 1024,
            bytesTransferred: 1024,
            operation: "transferring",
            isInProgress: false
        )
        XCTAssertEqual(completed.statusColor, "green")

        let withError = SyncLogEntry(
            timestamp: Date(),
            fileName: "test.txt",
            fileSize: 0,
            bytesTransferred: 0,
            operation: "transferring",
            error: "Error",
            isInProgress: false
        )
        XCTAssertEqual(withError.statusColor, "red")
    }

    // MARK: - Codable Tests

    func testScheduledSyncEncodeDecode() throws {
        let original = createTestSync()

        let encoder = JSONEncoder()
        let data = try encoder.encode(original)

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(ScheduledSync.self, from: data)

        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.name, original.name)
        XCTAssertEqual(decoded.sourcePath, original.sourcePath)
        XCTAssertEqual(decoded.destinationPath, original.destinationPath)
        XCTAssertEqual(decoded.syncType, original.syncType)
    }

    func testSyncTriggerEncodeDecode() throws {
        let triggers: [SyncTrigger] = [
            .manual,
            .appIntent,
            .volumeMount,
            .timeInterval(hours: 1, minutes: 30, name: "test")
        ]

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for trigger in triggers {
            let data = try encoder.encode(trigger)
            let decoded = try decoder.decode(SyncTrigger.self, from: data)
            XCTAssertEqual(decoded, trigger)
        }
    }

    // MARK: - Helper Methods

    // MARK: - Detail-route regression tests
    //
    // The Scheduled Syncs window used to drive its execution-detail sheet with
    // a Bool plus a separate optional id. When the presentation began in the
    // same update as the id assignment, SwiftUI read the id as nil, took the
    // `if let`'s empty branch and presented an EmptyView — a 100x80 blank sheet
    // with no content and no way out, blocking the whole window. These pin the
    // rule that replaced it: a request only ever resolves to a route that has
    // something to show, and an id we can't resolve resolves to nothing.

    func testDetailRoutePrefersRunningExecution() {
        let sync = createTestSync()
        let running = makeExecution(syncId: sync.id, daysAgo: 0)
        let older = makeExecution(syncId: sync.id, daysAgo: 1)

        let route = ScheduledSyncDetailRoute.resolve(
            syncID: sync.id,
            scheduledSyncs: [sync],
            activeExecutions: [running],
            recentExecutions: [older]
        )

        XCTAssertEqual(route, .execution(running.id))
    }

    func testDetailRouteFallsBackToMostRecentRun() {
        let sync = createTestSync()
        let oldest = makeExecution(syncId: sync.id, daysAgo: 5)
        let newest = makeExecution(syncId: sync.id, daysAgo: 1)

        let route = ScheduledSyncDetailRoute.resolve(
            syncID: sync.id,
            scheduledSyncs: [sync],
            activeExecutions: [],
            recentExecutions: [oldest, newest]
        )

        XCTAssertEqual(route, .execution(newest.id))
    }

    func testDetailRouteIgnoresOtherSyncsExecutions() {
        let sync = createTestSync()
        let otherSyncRun = makeExecution(syncId: UUID(), daysAgo: 0)

        let route = ScheduledSyncDetailRoute.resolve(
            syncID: sync.id,
            scheduledSyncs: [sync],
            activeExecutions: [otherSyncRun],
            recentExecutions: [otherSyncRun]
        )

        XCTAssertEqual(route, .noRuns(name: sync.name))
    }

    func testDetailRouteForConfiguredSyncThatNeverRan() {
        let sync = createTestSync()

        let route = ScheduledSyncDetailRoute.resolve(
            syncID: sync.id,
            scheduledSyncs: [sync],
            activeExecutions: [],
            recentExecutions: []
        )

        XCTAssertEqual(route, .noRuns(name: sync.name))
    }

    /// The deep link's core guarantee: an id that matches no configured sync
    /// never reaches a presentation state, however many executions are lying
    /// around that happen to carry it.
    func testDetailRouteForUnknownSyncIsUnknown() {
        let known = createTestSync()
        let strayID = UUID()
        let strayExecution = makeExecution(syncId: strayID, daysAgo: 0)

        let route = ScheduledSyncDetailRoute.resolve(
            syncID: strayID,
            scheduledSyncs: [known],
            activeExecutions: [strayExecution],
            recentExecutions: [strayExecution]
        )

        XCTAssertEqual(route, .unknown)
    }

    /// A deep link that cold-starts the app arrives before the manager has read
    /// its store. That must read as "ask again", not as "no such sync" — and
    /// certainly not as a presentation.
    func testDetailRouteBeforeSyncsLoadAsksToRetry() {
        let route = ScheduledSyncDetailRoute.resolve(
            syncID: UUID(),
            scheduledSyncs: [],
            activeExecutions: [],
            recentExecutions: []
        )

        XCTAssertEqual(route, .notLoaded)
    }

    /// Every route that presents carries the value the sheet needs, so the
    /// sheet body can never take an empty branch. This is the property that
    /// made the blank sheet possible; it is now unrepresentable.
    func testEveryPresentingRouteCarriesItsContent() {
        let sync = createTestSync()
        let execution = makeExecution(syncId: sync.id, daysAgo: 0)

        let cases: [ScheduledSyncDetailRoute] = [
            .resolve(syncID: sync.id, scheduledSyncs: [sync],
                     activeExecutions: [execution], recentExecutions: []),
            .resolve(syncID: sync.id, scheduledSyncs: [sync],
                     activeExecutions: [], recentExecutions: [execution]),
            .resolve(syncID: sync.id, scheduledSyncs: [sync],
                     activeExecutions: [], recentExecutions: [])
        ]

        for route in cases {
            switch route {
            case .execution(let id):
                XCTAssertEqual(id, execution.id)
            case .noRuns(let name):
                XCTAssertFalse(name.isEmpty, "a presented sheet must have a title to show")
            case .notLoaded, .unknown:
                XCTFail("resolvable sync produced a non-presenting route: \(route)")
            }
        }
    }

    private func makeExecution(syncId: UUID, daysAgo: Int) -> SyncExecution {
        SyncExecution(
            syncId: syncId,
            startDate: Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date(),
            triggeredBy: .manual
        )
    }

    private func createTestSync() -> ScheduledSync {
        return ScheduledSync(
            name: "Test Sync",
            sourcePath: "/source",
            sourceRemote: "source_remote",
            destinationPath: "/dest",
            destinationRemote: "dest_remote",
            syncType: .copy,
            triggers: [.manual],
            isEnabled: true
        )
    }
}
