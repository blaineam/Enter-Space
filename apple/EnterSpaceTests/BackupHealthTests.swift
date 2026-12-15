//
//  BackupHealthTests.swift
//  EnterSpaceTests
//
//  `BackupHealth.compute` — the dashboard's "complete your backup setup"
//  banner — over hand-built sync and remote lists. It is pure by contract
//  (no I/O, no RC), so every rule is asserted directly:
//
//    encryption (crypt, and alias chains through to a crypt — capped so a
//    cycle can't hang the banner), iCloud coverage (unified vs narrow, and
//    the legacy "(App Data)" companion that completes a narrow job), Photos,
//    the home folder and its safe-defaults upgrade, 3-2-1, version history,
//    stale schedules (7 days internal, 30 days for external drives), and the
//    critical > warning > info ordering.
//
//  The snooze store is deliberately not exercised: it lives in
//  UserDefaults.standard, which in the macos-unit host is the owner's.
//

import XCTest
@testable import EnterSpace

final class BackupHealthTests: XCTestCase {

    private func sync(
        _ name: String = "Docs",
        source: String = "/Users/someone/Documents",
        sourceRemote: String? = nil,
        destination: String = "Backup",
        remote: String? = "vault",
        type: ScheduledSync.SyncType = .sync,
        triggers: [SyncTrigger] = [.timeInterval(hours: 1, minutes: 0, name: "Hourly")],
        enabled: Bool = true,
        versioned: Bool = false,
        status: ScheduledSync.SyncStatus? = .completed,
        lastRun: Date? = Date(),
        filters: [SyncFilter] = []
    ) -> ScheduledSync {
        var s = ScheduledSync(name: name, sourcePath: source, sourceRemote: sourceRemote,
                              destinationPath: destination, destinationRemote: remote,
                              syncType: type, triggers: triggers, isEnabled: enabled,
                              lastRunDate: lastRun, lastRunStatus: status, filters: filters,
                              backupDirEnabled: versioned, backupDirPath: versioned ? ".previous-versions" : nil)
        s.isEnabled = enabled
        return s
    }

    private func remote(_ name: String, _ type: String, target: String? = nil) -> Remote {
        Remote(name: name, type: type, underlyingTarget: target)
    }

    private func recs(_ syncs: [ScheduledSync], _ remotes: [Remote] = []) -> [BackupHealthRecommendation] {
        BackupHealth.compute(syncs: syncs, remotes: remotes).allRecommendations
    }

    private let mobileDocuments = "/Users/someone/Library/Mobile Documents"
    private var cloudDocs: String { mobileDocuments + "/com~apple~CloudDocs" }

    // MARK: - No backup at all

    func testNoEnabledSyncPreemptsEverythingElse() {
        let expected: [BackupHealthRecommendation] = [
            .noBackupAtAll(wizardPreviouslyCompleted: BackupWizardStorage.lastCompletedAt != nil)
        ]
        XCTAssertEqual(recs([]), expected)
        XCTAssertEqual(recs([sync(enabled: false)]), expected, "a disabled sync is not a backup")
        let health = BackupHealth.compute(syncs: [], remotes: [])
        XCTAssertTrue(health.promotedAlertIDs.isEmpty)
        XCTAssertTrue(health.alertIDsByRecommendation.isEmpty)
    }

    // MARK: - Encryption

    func testACryptDestinationSatisfiesEncryption() {
        XCTAssertFalse(recs([sync(remote: "vault")], [remote("vault", "crypt", target: "b2:bucket")])
            .contains(.destinationNotEncrypted))
        XCTAssertTrue(recs([sync(remote: "vault")], [remote("vault", "s3")])
            .contains(.destinationNotEncrypted))
        XCTAssertTrue(recs([sync(destination: "/Volumes/Backup", remote: nil)], [])
            .contains(.destinationNotEncrypted), "a plain local destination is not encrypted")
    }

    func testAnAliasChainThroughToACryptCountsAsEncrypted() {
        let remotes = [
            remote("front", "alias", target: "middle:sub/dir"),
            remote("middle", "alias", target: "vault"),
            remote("vault", "crypt", target: "nas:enc"),
        ]
        XCTAssertFalse(recs([sync(remote: "front")], remotes).contains(.destinationNotEncrypted))
    }

    func testIndeterminateAliasesAreNeverReportedAsEncrypted() {
        // A cycle, a dangling target, an empty target, and a chain longer than the cap.
        let cycle = [remote("a", "alias", target: "b:"), remote("b", "alias", target: "a:")]
        XCTAssertTrue(recs([sync(remote: "a")], cycle).contains(.destinationNotEncrypted))

        XCTAssertTrue(recs([sync(remote: "d")], [remote("d", "alias", target: "missing:x")])
            .contains(.destinationNotEncrypted))
        XCTAssertTrue(recs([sync(remote: "e")], [remote("e", "alias", target: "")])
            .contains(.destinationNotEncrypted))
        XCTAssertTrue(recs([sync(remote: "f")], [remote("f", "alias", target: ":x")])
            .contains(.destinationNotEncrypted))

        let long = [
            remote("h0", "alias", target: "h1:"), remote("h1", "alias", target: "h2:"),
            remote("h2", "alias", target: "h3:"), remote("h3", "alias", target: "h4"),
            remote("h4", "crypt", target: "nas:x"),
        ]
        XCTAssertTrue(recs([sync(remote: "h0")], long).contains(.destinationNotEncrypted),
                      "four hops is past the cap: unknown counts as unencrypted")
        XCTAssertFalse(recs([sync(remote: "h1")], long).contains(.destinationNotEncrypted),
                       "three hops resolves")
    }

    // MARK: - iCloud

    func testUnifiedICloudBackupCoversDriveAndAppData() {
        let r = recs([sync(source: mobileDocuments)])
        XCTAssertFalse(r.contains(.iCloudDriveNotCovered))
        XCTAssertFalse(r.contains { if case .iCloudAppDataNeedsAccess = $0 { return true }; return false })
    }

    func testNoICloudSyncAtAllAsksForOne() {
        XCTAssertTrue(recs([sync()]).contains(.iCloudDriveNotCovered))
    }

    func testANarrowJobAloneAsksForAppDataAccess() {
        let narrow = sync("iCloud Drive", source: cloudDocs, destination: "iCloud")
        let r = recs([narrow])
        XCTAssertFalse(r.contains(.iCloudDriveNotCovered))
        XCTAssertTrue(r.contains(.iCloudAppDataNeedsAccess(syncIds: [narrow.id])))
    }

    func testANarrowJobWithItsLegacyCompanionIsComplete() {
        let narrow = sync("iCloud Drive", source: cloudDocs, destination: "iCloud")
        let companion = sync("iCloud Drive (App Data)", source: mobileDocuments, destination: "iCloud/Apps",
                             filters: [SyncFilter(type: .exclude, pattern: ICloudDriveBackupTemplate.cloudDocsExcludePattern)])
        let r = recs([narrow, companion])
        XCTAssertFalse(r.contains(.iCloudDriveNotCovered))
        XCTAssertFalse(r.contains { if case .iCloudAppDataNeedsAccess = $0 { return true }; return false },
                       "the old two-job shape is complete; nagging about it trains the banner away")
    }

    func testACompanionAtTheWrongDestinationDoesNotCount() {
        let narrow = sync("iCloud Drive", source: cloudDocs, destination: "iCloud")
        let companion = sync("Stray", source: mobileDocuments, destination: "Elsewhere/Apps",
                             filters: [SyncFilter(type: .exclude, pattern: ICloudDriveBackupTemplate.cloudDocsExcludePattern)])
        XCTAssertTrue(recs([narrow, companion]).contains(.iCloudAppDataNeedsAccess(syncIds: [narrow.id])))
    }

    func testASubfolderOfICloudDriveIsNotAskedAboutAppData() {
        let project = sync("Project", source: cloudDocs + "/Projects/Thesis")
        let r = recs([project])
        XCTAssertFalse(r.contains(.iCloudDriveNotCovered))
        XCTAssertFalse(r.contains { if case .iCloudAppDataNeedsAccess = $0 { return true }; return false })
    }

    // MARK: - Photos, home, 3-2-1, versions

    func testAPhotosBackupCoversThePhotosLibrary() {
        XCTAssertTrue(recs([sync()]).contains(.photosLibraryNotCovered))
        XCTAssertFalse(recs([sync(), sync("Photos", source: "", type: .photosBackup)]).contains(.photosLibraryNotCovered))
    }

    #if os(macOS)
    func testHomeFolderCoverageAndTheSafeDefaultsUpgrade() throws {
        let home = try XCTUnwrap(BackupHealth.realUserHomeDirectory())
        XCTAssertFalse(home.contains("/Library/Containers/"), "the REAL home, not the sandbox container")

        XCTAssertTrue(recs([sync()]).contains(.homeFolderNotCovered))

        let legacy = sync("Home", source: home + "/")
        XCTAssertTrue(recs([legacy]).contains(.upgradeHomeBackupSafety(syncIds: [legacy.id])))
        XCTAssertFalse(recs([legacy]).contains(.homeFolderNotCovered))

        var safe = sync("Home", source: home)
        safe.oneFileSystem = true
        safe.honorExcludeFromBackupAttr = true
        safe.linksMode = .skip
        let r = recs([safe])
        XCTAssertFalse(r.contains(.homeFolderNotCovered))
        XCTAssertFalse(r.contains { if case .upgradeHomeBackupSafety = $0 { return true }; return false })

        var remoteHome = sync("Remote home", source: home, sourceRemote: "nas")
        remoteHome.oneFileSystem = true
        XCTAssertTrue(recs([remoteHome]).contains(.homeFolderNotCovered), "a remote path that happens to match is not this Mac's home")
    }
    #endif

    func testThreeTwoOneCountsDistinctMedia() {
        XCTAssertTrue(recs([sync(remote: "a"), sync(remote: "a")]).contains(.noOffsiteCopy))
        XCTAssertFalse(recs([sync(remote: "a"), sync(remote: "b")]).contains(.noOffsiteCopy))
        XCTAssertFalse(recs([sync(destination: "/Volumes/One/bk", remote: nil),
                             sync(destination: "/Volumes/Two/bk", remote: nil)]).contains(.noOffsiteCopy),
                       "two external drives are two media")
        XCTAssertTrue(recs([sync(destination: "/Volumes/One/a", remote: nil),
                            sync(destination: "/Volumes/One/b", remote: nil)]).contains(.noOffsiteCopy),
                      "two folders on one drive are one medium")
        XCTAssertTrue(recs([sync(destination: "/Users/x/BackupA", remote: nil),
                            sync(destination: "/Users/x/BackupB", remote: nil)]).contains(.noOffsiteCopy))
    }

    func testVersionHistoryNeedsAVersionedNonPhotosSync() {
        XCTAssertTrue(recs([sync()]).contains(.noVersionHistory))
        XCTAssertFalse(recs([sync(versioned: true)]).contains(.noVersionHistory))
        XCTAssertTrue(recs([sync("Photos", source: "", type: .photosBackup, versioned: true)]).contains(.noVersionHistory),
                      "Photos Backup has its own model; backup-dir on it isn't version history")
    }

    // MARK: - Stale schedules

    func testStaleScheduleThresholdsInternalAndExternal() {
        let eightDays = Date().addingTimeInterval(-8 * 86_400)
        let fortyDays = Date().addingTimeInterval(-40 * 86_400)
        let fresh = sync("Fresh", lastRun: Date())
        let staleInternal = sync("Old internal", lastRun: eightDays)
        let externalQuiet = sync("Drive", destination: "/Volumes/Archive/bk", remote: nil, lastRun: eightDays)
        let externalStale = sync("Old drive", destination: "/Volumes/Archive/bk2", remote: nil, lastRun: fortyDays)
        let neverRan = sync("Never", status: nil, lastRun: nil)
        let failedRecently = sync("Failing", status: .failed, lastRun: Date())
        let manualOnly = sync("Manual", triggers: [.manual], status: nil, lastRun: nil)

        let all = [fresh, staleInternal, externalQuiet, externalStale, neverRan, failedRecently, manualOnly]
        let stale = recs(all).compactMap { rec -> [String]? in
            if case .staleOrFailingSyncs(let names) = rec { return names }
            return nil
        }.first
        XCTAssertEqual(stale, ["Old internal", "Old drive", "Never", "Failing"])
    }

    // MARK: - Ordering + copy

    func testRecommendationsAreOrderedCriticalWarningInfo() {
        let r = recs([sync()], [remote("vault", "s3")])
        let ranks = r.map { rec -> Int in
            switch rec.severity { case .critical: return 0; case .warning: return 1; case .info: return 2 }
        }
        XCTAssertEqual(ranks, ranks.sorted(), "\(r.map(\.id))")
        XCTAssertEqual(r.first, .destinationNotEncrypted)
        XCTAssertEqual(r.last, .noVersionHistory)
    }

    /// Every card has a stable id and real copy, singular and plural.
    func testEveryRecommendationHasCopy() {
        let one = ["Home"], many = ["A", "B", "C", "D"]
        let all: [BackupHealthRecommendation] = [
            .noBackupAtAll(wizardPreviouslyCompleted: true), .noBackupAtAll(wizardPreviouslyCompleted: false),
            .backupNeverRan(syncNames: one), .backupNeverRan(syncNames: many),
            .backupStoppedRunning(syncNames: one), .backupStoppedRunning(syncNames: many),
            .backupRepeatedlyFailing(syncNames: one), .backupRepeatedlyFailing(syncNames: many),
            .backupBlockedBySafetyGuard(syncNames: one), .backupBlockedBySafetyGuard(syncNames: many),
            .restoreTestFailed(syncNames: one), .restoreTestFailed(syncNames: many),
            .backupTransferringNothing(syncNames: one), .backupTransferringNothing(syncNames: many),
            .destinationNotEncrypted, .iCloudDriveNotCovered, .photosLibraryNotCovered,
            .homeFolderNotCovered, .noOffsiteCopy, .noVersionHistory,
            .staleOrFailingSyncs(syncNames: one), .staleOrFailingSyncs(syncNames: many),
            .upgradeHomeBackupSafety(syncIds: [UUID()]), .upgradeHomeBackupSafety(syncIds: [UUID(), UUID()]),
            .iCloudAppDataNeedsAccess(syncIds: [UUID()]),
        ]
        for rec in all {
            XCTAssertTrue(rec.id.hasPrefix("backup.health."), rec.id)
            XCTAssertFalse(rec.title.isEmpty, rec.id)
            XCTAssertFalse(rec.detail.isEmpty, rec.id)
            XCTAssertFalse(rec.ctaLabel.isEmpty, rec.id)
            XCTAssertFalse(rec.iconName.isEmpty, rec.id)
        }
        XCTAssertTrue(BackupHealthRecommendation.backupNeverRan(syncNames: one).title.contains("Home"))
        XCTAssertTrue(BackupHealthRecommendation.backupNeverRan(syncNames: many).title.contains("4"))
        XCTAssertTrue(BackupHealthRecommendation.backupNeverRan(syncNames: many).detail.contains("and 1 more"),
                      "name lists stop at three")
        XCTAssertTrue(BackupHealthRecommendation.staleOrFailingSyncs(syncNames: many).detail.contains("and 1 more"))
        XCTAssertNotEqual(BackupHealthRecommendation.noBackupAtAll(wizardPreviouslyCompleted: true).ctaLabel,
                          BackupHealthRecommendation.noBackupAtAll(wizardPreviouslyCompleted: false).ctaLabel)
        XCTAssertEqual(Set(all.map(\.id)).count, 16, "one stable id per case, independent of payload")
    }

    func testUsesExternalVolumeForwardsToTheModel() {
        XCTAssertTrue(BackupHealth.usesExternalVolume(sync(destination: "/Volumes/X/y", remote: nil)))
        XCTAssertTrue(BackupHealth.usesExternalVolume(sync(source: "/Volumes/Card/DCIM")))
        XCTAssertFalse(BackupHealth.usesExternalVolume(sync()))
    }
}
