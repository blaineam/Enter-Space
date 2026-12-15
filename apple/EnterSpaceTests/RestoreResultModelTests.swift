//
//  RestoreResultModelTests.swift
//  EnterSpaceTests
//
//  RestoreExecutionResult must never report success when files were skipped or
//  failed verification; RestoreOperation helpers drive Undo and the duration
//  label; FileVersion comparison and BackupSource accessors back the Time Portal.
//

import XCTest
@testable import EnterSpace

final class RestoreResultModelTests: XCTestCase {

    // MARK: RestoreExecutionResult

    func testEmptyResultIsSuccessfulWithZeroSummary() {
        let r = RestoreExecutionResult()
        XCTAssertTrue(r.isFullySuccessful)
        XCTAssertEqual(r.summary, "0 restored")
    }

    func testAnyFailureUnavailableOrVerificationFailureBlocksSuccess() {
        var failed = RestoreExecutionResult()
        failed.failed = [("a", "boom")]
        XCTAssertFalse(failed.isFullySuccessful)

        var unavailable = RestoreExecutionResult()
        unavailable.unavailable = [("b", "bytes gone")]
        XCTAssertFalse(unavailable.isFullySuccessful, "a silently skipped file is not a success")

        var badVerify = RestoreExecutionResult()
        badVerify.completed = ["c"]
        badVerify.verificationFailures = [("c", "size differs")]
        XCTAssertFalse(badVerify.isFullySuccessful)
    }

    func testUnverifiableAloneDoesNotBlockSuccess() {
        var r = RestoreExecutionResult()
        r.completed = ["a"]
        r.unverifiable = ["a"]
        XCTAssertTrue(r.isFullySuccessful)
        XCTAssertEqual(r.summary, "1 restored")
    }

    func testSummaryListsEveryNonZeroBucket() {
        var r = RestoreExecutionResult()
        r.completed = ["a", "b", "c"]
        r.failed = [("x", "r")]
        r.unavailable = [("y", "r"), ("z", "r")]
        r.verified = ["a", "b"]
        XCTAssertEqual(r.summary, "3 restored, 1 failed, 2 unavailable, 2 verified")
    }

    func testSummaryPrefersVerificationFailuresOverVerifiedCount() {
        var r = RestoreExecutionResult()
        r.completed = ["a", "b"]
        r.verified = ["a"]
        r.verificationFailures = [("b", "hash")]
        XCTAssertEqual(r.summary, "2 restored, 1 failed verification")
    }

    // MARK: RestoreError

    func testRestoreErrorDescriptions() {
        XCTAssertEqual(RestoreError.noSafetyBackup.errorDescription, "No safety backup available for undo")
        XCTAssertEqual(RestoreError.cannotUndo.errorDescription, "This operation cannot be undone")
        XCTAssertEqual(RestoreError.operationInProgress.errorDescription, "Another restore operation is in progress")
        XCTAssertEqual(RestoreError.versionNotFound.errorDescription, "The version to restore was not found")
    }

    // MARK: RestoreOperation

    private func version(_ t: TimeInterval = 1000, size: Int64 = 5,
                         source: BackupSource = .remoteVersioning(remoteName: "r")) -> FileVersion {
        FileVersion(originalPath: "a.txt", backupPath: ".b/a.txt",
                    timestamp: Date(timeIntervalSince1970: t), size: size, source: source)
    }

    private func op(mode: RestoreOperation.RestoreMode = .inPlace,
                    safety: String? = "/tmp/safe",
                    status: RestoreOperation.RestoreStatus = .completed,
                    start: TimeInterval = 100, end: TimeInterval? = 101) -> RestoreOperation {
        RestoreOperation(version: version(), restoreMode: mode, safetyBackupPath: safety,
                         startTime: Date(timeIntervalSince1970: start),
                         endTime: end.map { Date(timeIntervalSince1970: $0) }, status: status)
    }

    func testCanUndoRequiresCompletedInPlaceWithSafetyCopy() {
        XCTAssertTrue(op().canUndo)
        XCTAssertFalse(op(mode: .toNewLocation).canUndo)
        XCTAssertFalse(op(mode: .entireFolder).canUndo)
        XCTAssertFalse(op(safety: nil).canUndo)
        XCTAssertFalse(op(status: .failed).canUndo)
        XCTAssertFalse(op(status: .inProgress).canUndo)
    }

    func testDurationAndFormatting() {
        XCTAssertNil(op(end: nil).duration)
        XCTAssertNil(op(end: nil).formattedDuration)
        XCTAssertEqual(op(end: 100.4).formattedDuration, "< 1s")
        XCTAssertEqual(op(end: 112).formattedDuration, "12s")
        XCTAssertEqual(op(end: 100 + 125).formattedDuration, "2m 5s")
        XCTAssertEqual(op(end: 100 + 60).formattedDuration, "1m 0s")
    }

    func testRestoreOperationCodableRoundTrip() throws {
        var o = op()
        o.error = "x"
        let data = try JSONEncoder().encode(o)
        let back = try JSONDecoder().decode(RestoreOperation.self, from: data)
        XCTAssertEqual(back.id, o.id)
        XCTAssertEqual(back.restoreMode, .inPlace)
        XCTAssertEqual(back.safetyBackupPath, "/tmp/safe")
        XCTAssertEqual(back.error, "x")
        XCTAssertEqual(back.version.size, 5)
    }

    // MARK: FileVersion comparison

    func testSameAsUsesSizeAndOneSecondWindow() {
        let a = version(1000, size: 5)
        XCTAssertTrue(a.isSameAs(version(1000.9, size: 5)))
        XCTAssertFalse(a.isSameAs(version(1002, size: 5)))
        XCTAssertFalse(a.isSameAs(version(1000, size: 6)))
    }

    func testNewerOlder() {
        let old = version(1000), new = version(2000)
        XCTAssertTrue(new.isNewerThan(old))
        XCTAssertFalse(old.isNewerThan(new))
        XCTAssertTrue(old.isOlderThan(new))
        XCTAssertFalse(old.isOlderThan(old))
        XCTAssertFalse(old.isNewerThan(old))
    }

    // MARK: BackupSource

    func testBackupSourceAccessors() {
        let id = UUID()
        let sync = BackupSource.scheduledSync(syncId: id, syncName: "Nightly", restoreBasePath: "/docs",
                                              restoreRemote: "nas", backupRelativeToDestination: ".bak")
        let versioning = BackupSource.remoteVersioning(remoteName: "gdrive")
        XCTAssertEqual(sync.displayName, "Nightly")
        XCTAssertEqual(versioning.displayName, "gdrive Versioning")
        XCTAssertEqual(sync.iconName, "clock.arrow.circlepath")
        XCTAssertEqual(versioning.iconName, "externaldrive.badge.timemachine")
        XCTAssertEqual(sync.scheduledSyncRestoreInfo?.basePath, "/docs")
        XCTAssertEqual(sync.scheduledSyncRestoreInfo?.remote, "nas")
        XCTAssertNil(versioning.scheduledSyncRestoreInfo)
        XCTAssertNil(sync.remoteName, "a sync source needs a lookup to find its remote")
        XCTAssertEqual(versioning.remoteName, "gdrive")
        XCTAssertNotEqual(sync, versioning)
    }

    func testBackupSourceCodableRoundTrip() throws {
        let s = BackupSource.scheduledSync(syncId: UUID(), syncName: "N", restoreBasePath: "/p",
                                           restoreRemote: nil, backupRelativeToDestination: "b")
        let back = try JSONDecoder().decode(BackupSource.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
    }
}
