//
//  BackupDeleteGuardTests.swift
//  EnterSpaceTests
//
//  The guard's job is to stop exactly one thing — a backup mirroring a mass
//  deletion into the destination — and to be invisible the rest of the time.
//
//  The FALSE-POSITIVE cases below matter at least as much as the true
//  positives. A guard that stops a healthy backup gets switched off by the
//  user within a week, and a switched-off guard protects nothing. So every
//  "must NOT trip" case is asserted as hard as every "must trip" case: unknown
//  counts, small destinations, sync shapes that never delete, and an explicitly
//  disabled policy all have to sail straight through.
//

import XCTest
@testable import EnterSpace

final class BackupDeleteGuardTests: XCTestCase {

    // MARK: - Fixtures

    /// A destination big enough for the ratio brake to be armed at all.
    private let bigDestination = 1000

    // MARK: - Sync shapes that never delete at the far end

    func testPreflightIgnoresSyncTypesThatCannotDeleteAtDestination() {
        // Every one of these is fed the most alarming possible inputs:
        // unreachable source, zero files at the source, a full destination.
        // None of them can delete at the destination, so none may abort.
        for syncType in [ScheduledSync.SyncType.copy, .move, .photosBackup] {
            let verdict = BackupDeleteGuard.preflight(
                policy: .default,
                syncType: syncType,
                sourceIsReachable: false,
                sourceFileCount: 0,
                destinationFileCount: bigDestination
            )
            XCTAssertEqual(verdict, .proceed, "\(syncType) must never be guarded")
        }
    }

    func testPreflightGuardsSyncAndBisync() {
        for syncType in [ScheduledSync.SyncType.sync, .bisync] {
            let verdict = BackupDeleteGuard.preflight(
                policy: .default,
                syncType: syncType,
                sourceIsReachable: false,
                sourceFileCount: nil,
                destinationFileCount: nil
            )
            XCTAssertTrue(verdict.isAbort, "\(syncType) can delete at the far end and must be guarded")
        }
    }

    // MARK: - Disabled policy

    func testDisabledPolicyNeverAborts() {
        let verdict = BackupDeleteGuard.preflight(
            policy: .disabled,
            syncType: .sync,
            sourceIsReachable: false,
            sourceFileCount: 0,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(verdict, .proceed, "An opted-out sync must behave like a pre-guard build")
    }

    func testDisabledPolicyEmitsNoRcloneOverrides() {
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: .disabled,
            syncType: .sync,
            destinationFileCount: bigDestination
        )
        XCTAssertTrue(overrides.isEmpty)
    }

    // MARK: - Unknown counts must not trip anything

    func testUnknownSourceCountDoesNotAbort() {
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: nil,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(verdict, .proceed, "nil means unknown, not zero")
    }

    func testUnknownDestinationCountDoesNotAbort() {
        // The empty-source rule needs to know the destination is non-empty.
        // Without that, an empty source is just an empty source.
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 0,
            destinationFileCount: nil
        )
        XCTAssertEqual(verdict, .proceed)
    }

    func testBothCountsUnknownDoesNotAbort() {
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: nil,
            destinationFileCount: nil
        )
        XCTAssertEqual(verdict, .proceed, "This is the FIRST RUN of every new sync")
    }

    // MARK: - Empty source

    func testEmptySourceWithPopulatedDestinationAborts() {
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 0,
            destinationFileCount: bigDestination
        )
        XCTAssertTrue(verdict.isAbort)
        XCTAssertFalse(verdict.abortReason?.isEmpty ?? true, "The reason is user-facing copy, not a placeholder")
    }

    func testEmptySourceWithEmptyDestinationDoesNotAbort() {
        // Nothing to lose. A brand-new sync whose source hasn't been populated
        // yet is a legitimate, if pointless, run — and not our business.
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 0,
            destinationFileCount: 0
        )
        XCTAssertEqual(verdict, .proceed)
    }

    func testEmptySourceIgnoredWhenThatBrakeIsOff() {
        var policy = BackupDeleteGuardPolicy.default
        policy.abortOnEmptySource = false
        let verdict = BackupDeleteGuard.preflight(
            policy: policy,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 0,
            destinationFileCount: bigDestination
        )
        // The ratio brake still fires here — 100% of the destination would go —
        // which is the point: turning off one brake doesn't disarm the other.
        XCTAssertTrue(verdict.isAbort)
    }

    // MARK: - Unreachable source

    func testUnreachableSourceAbortsEvenWithoutCounts() {
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: false,
            sourceFileCount: nil,
            destinationFileCount: nil
        )
        XCTAssertTrue(verdict.isAbort, "An unreadable source is the unmounted-volume signature")
    }

    func testReachableSourceWithHealthyCountsProceeds() {
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 1010,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(verdict, .proceed)
    }

    // MARK: - Ratio brake

    func testRatioBrakeAbortsOnCatastrophicShortfall() {
        // 900 of 1000 files missing from the source: 90% ≫ 25%.
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 100,
            destinationFileCount: bigDestination
        )
        XCTAssertTrue(verdict.isAbort)
    }

    func testRatioBrakeIgnoresNormalChurn() {
        // 5% of the destination missing — a routine cleanup, and by far the
        // most common shape of a healthy run. Must be silent.
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 950,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(verdict, .proceed)
    }

    func testRatioBrakeIsExclusiveAtTheThreshold() {
        // Exactly 25% is "not MORE than 25%". The boundary belongs to the user.
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 750,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(verdict, .proceed)
    }

    func testRatioBrakeSkippedForSmallDestinations() {
        // Deleting 2 of 3 files is 66% and completely routine. This is the
        // single most likely source of nuisance aborts.
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 1,
            destinationFileCount: 3
        )
        XCTAssertEqual(verdict, .proceed)
    }

    func testRatioBrakeSkippedJustBelowTheMinimum() {
        let policy = BackupDeleteGuardPolicy.default
        let verdict = BackupDeleteGuard.preflight(
            policy: policy,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 0,
            destinationFileCount: policy.minimumFilesForRatioCheck - 1
        )
        // Note the empty-source brake DOES still fire here — that rule has no
        // size floor, deliberately, because zero is not a ratio.
        XCTAssertTrue(verdict.isAbort)

        var noEmptyCheck = policy
        noEmptyCheck.abortOnEmptySource = false
        let ratioOnly = BackupDeleteGuard.preflight(
            policy: noEmptyCheck,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 0,
            destinationFileCount: policy.minimumFilesForRatioCheck - 1
        )
        XCTAssertEqual(ratioOnly, .proceed, "Below the floor the ratio brake must not arm")
    }

    func testSourceLargerThanDestinationProceeds() {
        // The normal growing-backup case: nothing is being deleted at all.
        let verdict = BackupDeleteGuard.preflight(
            policy: .default,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 5000,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(verdict, .proceed)
    }

    func testZeroFractionDisablesRatioBrakeOnly() {
        var policy = BackupDeleteGuardPolicy.default
        policy.maxDeleteFraction = 0
        let verdict = BackupDeleteGuard.preflight(
            policy: policy,
            syncType: .sync,
            sourceIsReachable: true,
            sourceFileCount: 1,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(verdict, .proceed, "999 of 1000 missing, but the ratio brake is off")
    }

    // MARK: - rclone config overrides

    func testOverridesOnlyAppliedToOneWaySync() {
        for syncType in [ScheduledSync.SyncType.copy, .move, .photosBackup, .bisync] {
            let overrides = BackupDeleteGuard.rcloneConfigOverrides(
                policy: .default,
                syncType: syncType,
                destinationFileCount: bigDestination
            )
            XCTAssertTrue(overrides.isEmpty, "\(syncType) must not carry --max-delete")
        }
    }

    func testRatioConvertsToAnAbsoluteMaxDelete() {
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: .default,
            syncType: .sync,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(overrides["MaxDelete"] as? Int, 250)
        XCTAssertNil(overrides["MaxDeleteSize"])
    }

    func testNoOverridesWithoutAKnownDestinationSize() {
        // There is no ratio to convert. Inventing a cap here would be a brake
        // whose threshold nobody could explain.
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: .default,
            syncType: .sync,
            destinationFileCount: nil
        )
        XCTAssertTrue(overrides.isEmpty)
    }

    func testNoRatioOverrideBelowTheMinimumDestinationSize() {
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: .default,
            syncType: .sync,
            destinationFileCount: 50
        )
        XCTAssertNil(overrides["MaxDelete"])
    }

    func testStrictestBrakeWins() {
        var policy = BackupDeleteGuardPolicy.default
        policy.maxDeletedFiles = 10   // stricter than the 250 the ratio implies
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: policy,
            syncType: .sync,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(overrides["MaxDelete"] as? Int, 10)
    }

    func testAbsoluteCapAppliesWithoutADestinationCount() {
        var policy = BackupDeleteGuardPolicy.disabled
        policy.maxDeletedFiles = 500
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: policy,
            syncType: .sync,
            destinationFileCount: nil
        )
        XCTAssertEqual(overrides["MaxDelete"] as? Int, 500)
    }

    func testMaxDeleteNeverCollapsesToZero() {
        // floor(100 * 0.005) == 0, and --max-delete 0 fails any run that
        // deletes a single file. That's the false-positive machine.
        var policy = BackupDeleteGuardPolicy.default
        policy.maxDeleteFraction = 0.005
        policy.minimumFilesForRatioCheck = 1
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: policy,
            syncType: .sync,
            destinationFileCount: 100
        )
        XCTAssertEqual(overrides["MaxDelete"] as? Int, 1)
    }

    func testMaxDeleteSizePassesThroughAsAnRcloneSizeString() {
        var policy = BackupDeleteGuardPolicy.default
        policy.maxDeletedSize = "50G"
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: policy,
            syncType: .sync,
            destinationFileCount: bigDestination
        )
        XCTAssertEqual(overrides["MaxDeleteSize"] as? String, "50G")
    }

    func testEmptyMaxDeleteSizeIsIgnored() {
        var policy = BackupDeleteGuardPolicy.default
        policy.maxDeletedSize = ""
        let overrides = BackupDeleteGuard.rcloneConfigOverrides(
            policy: policy,
            syncType: .sync,
            destinationFileCount: bigDestination
        )
        XCTAssertNil(overrides["MaxDeleteSize"])
    }

    // MARK: - Recognising a tripped brake

    func testRecognisesRcloneMaxDeleteErrors() {
        let samples = [
            "--max-delete threshold reached",
            "--max-delete-size threshold reached",
            "Fatal error: --max-delete threshold reached",
            "Max delete limit exceeded"
        ]
        for sample in samples {
            XCTAssertTrue(
                BackupDeleteGuard.isMaxDeleteTripped(errorText: sample),
                "Should recognise: \(sample)"
            )
        }
    }

    func testDoesNotMistakeOtherFailuresForAMaxDeleteTrip() {
        let samples = [
            "",
            "failed to make remote \"b2crypt:\": stat failed: connection lost",
            "operation not permitted",
            "can't use -l/--links with -L/--copy-links",
            "directory not found",
            "the destination hit its rate limit too many times in a row"
        ]
        for sample in samples {
            XCTAssertFalse(
                BackupDeleteGuard.isMaxDeleteTripped(errorText: sample),
                "Should NOT recognise: \(sample)"
            )
        }
    }

    func testAbortReasonIsUsefulCopy() {
        let reason = BackupDeleteGuard.maxDeleteAbortReason(
            syncName: "Home Backup",
            destinationFileCount: 4200
        )
        XCTAssertTrue(reason.contains("Home Backup"))
        XCTAssertTrue(reason.contains("4200"), "The user needs the scale, not just the verdict")

        let withoutCount = BackupDeleteGuard.maxDeleteAbortReason(
            syncName: "Home Backup",
            destinationFileCount: nil
        )
        XCTAssertFalse(withoutCount.isEmpty)
        XCTAssertTrue(withoutCount.contains("Home Backup"))
    }

    // MARK: - Policy shape

    func testPolicyEnabledFlag() {
        XCTAssertTrue(BackupDeleteGuardPolicy.default.isEnabled)
        XCTAssertFalse(BackupDeleteGuardPolicy.disabled.isEnabled)

        var sizeOnly = BackupDeleteGuardPolicy.disabled
        sizeOnly.maxDeletedSize = "1G"
        XCTAssertTrue(sizeOnly.isEnabled)

        var emptyString = BackupDeleteGuardPolicy.disabled
        emptyString.maxDeletedSize = ""
        XCTAssertFalse(emptyString.isEnabled, "An empty size string is not a brake")
    }

    func testPolicyRoundTripsThroughCodable() throws {
        var policy = BackupDeleteGuardPolicy.default
        policy.maxDeleteFraction = 0.5
        policy.maxDeletedSize = "20G"

        let data = try JSONEncoder().encode(policy)
        let decoded = try JSONDecoder().decode(BackupDeleteGuardPolicy.self, from: data)
        XCTAssertEqual(decoded, policy)
    }

    // MARK: - ScheduledSync persistence

    /// A sync shaped like the ones the backup templates create.
    private func makeSync() -> ScheduledSync {
        ScheduledSync(
            name: "Home Backup",
            sourcePath: "/Users/test",
            sourceRemote: nil,
            destinationPath: "Backup/Home",
            destinationRemote: "b2crypt",
            syncType: .sync,
            triggers: [.manual]
        )
    }

    func testNewSyncsGetTheArmedDefaultPolicy() {
        XCTAssertEqual(makeSync().deleteGuardPolicy, .default)
    }

    func testDeleteGuardPolicySurvivesAnEncodeDecodeCycle() throws {
        var sync = makeSync()
        sync.deleteGuardPolicy = .disabled

        let data = try JSONEncoder().encode(sync)
        let decoded = try JSONDecoder().decode(ScheduledSync.self, from: data)
        XCTAssertEqual(decoded.deleteGuardPolicy, .disabled)
    }

    /// Every sync already on disk predates both new fields. Loading one must
    /// not throw, and it must come back with the guard ARMED — those are the
    /// syncs with the most to lose.
    func testSyncsPersistedBeforeTheseFieldsExistedStillLoad() throws {
        let data = try JSONEncoder().encode(makeSync())
        var json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        json.removeValue(forKey: "deleteGuardPolicy")
        json.removeValue(forKey: "lastRunError")
        let legacy = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(ScheduledSync.self, from: legacy)
        XCTAssertEqual(decoded.deleteGuardPolicy, .default)
        XCTAssertNil(decoded.lastRunError)
        XCTAssertEqual(decoded.name, "Home Backup")
    }

    // MARK: - lastRunError

    func testLastRunErrorRoundTrips() throws {
        var sync = makeSync()
        sync.lastRunStatus = .failed
        sync.lastRunError = "Backup stopped: the source folder could not be read."

        let data = try JSONEncoder().encode(sync)
        let decoded = try JSONDecoder().decode(ScheduledSync.self, from: data)
        XCTAssertEqual(decoded.lastRunStatus, .failed)
        XCTAssertEqual(decoded.lastRunError, sync.lastRunError)
    }

    func testLastRunErrorIsLengthCapped() throws {
        // The whole syncs array is one UserDefaults blob; rclone's detailed
        // error text is one line per failed file and would bloat it without
        // bound.
        let huge = String(repeating: "x", count: 5000)
        let capped = try XCTUnwrap(ScheduledSync.truncatedRunError(huge))
        XCTAssertLessThanOrEqual(
            capped.count,
            ScheduledSync.maxLastRunErrorLength + 1  // +1 for the ellipsis
        )
        XCTAssertTrue(capped.hasSuffix("…"))

        // Short text is left completely alone — no ellipsis, no rewriting.
        XCTAssertEqual(ScheduledSync.truncatedRunError("short"), "short")
    }

    func testBlankRunErrorNormalisesToNil() {
        XCTAssertNil(ScheduledSync.truncatedRunError(nil))
        XCTAssertNil(ScheduledSync.truncatedRunError(""))
        XCTAssertNil(ScheduledSync.truncatedRunError("   \n  "))
        XCTAssertEqual(ScheduledSync.truncatedRunError("  boom  "), "boom")
    }
}
