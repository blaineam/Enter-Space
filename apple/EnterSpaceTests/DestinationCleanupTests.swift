//
//  DestinationCleanupTests.swift
//  EnterSpaceTests
//
//  The cleanup pass deletes user data from a backup. These tests are split accordingly:
//  what it must FIND (the two incidents, which are the reason it exists) and what it must
//  REFUSE (everything else, which is the reason it is safe to ship).
//
//  The refusal half matters more. A cleanup that misses some junk costs storage; a cleanup that
//  deletes one real file costs the file, and you find out when you need it back.
//
//  Hermetic: a fake remote, injected measurements, no rclone daemon, no filesystem.
//

import XCTest
@testable import EnterSpace

// MARK: - Fake remote

/// Records every call. Deletion is the thing under test, so what was NOT deleted is an assertion
/// as much as what was.
private actor FakeCleanupRemote: DestinationCleanupRemote {
    private let objects: [DestinationObject]
    private(set) var deleteCalls: [(fs: String, remote: String)] = []
    private(set) var listCalls: [String] = []
    /// Paths (fs + "/" + remote) the fake should fail rather than delete.
    private var failing: Set<String> = []

    init(objects: [DestinationObject]) { self.objects = objects }

    func setFailing(_ paths: Set<String>) { failing = paths }

    func listObjects(fs: String) async throws -> [DestinationObject] {
        listCalls.append(fs)
        return objects
    }

    func deleteObject(fs: String, remote: String) async throws {
        deleteCalls.append((fs, remote))
        if failing.contains("\(fs)/\(remote)") {
            throw NSError(domain: "FakeCleanupRemote", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "remote said no"])
        }
    }
}

final class DestinationCleanupTests: XCTestCase {

    // MARK: - Fixtures

    private func makeSync(
        name: String = "Home backup",
        sourcePath: String = "/Users/me",
        sourceRemote: String? = nil,
        destinationPath: String = "Backup/Home",
        destinationRemote: String? = "Stronghold",
        syncType: ScheduledSync.SyncType = .sync
    ) -> ScheduledSync {
        ScheduledSync(
            name: name,
            sourcePath: sourcePath,
            sourceRemote: sourceRemote,
            destinationPath: destinationPath,
            destinationRemote: destinationRemote,
            syncType: syncType,
            triggers: []
        )
    }

    /// The `Docker.raw` numbers, exactly: 3.6 TiB claimed, 4.5 GiB held.
    private var dockerMeasurement: SparseFileGuard.Measurement {
        SparseFileGuard.Measurement(apparentBytes: 3_958_241_161_216,
                                    allocatedBytes: 4_831_838_208)
    }

    private let dockerApparentBytes: Int64 = 3_958_241_161_216

    // MARK: - What it must FIND

    /// 2026-08-13. The exact path from the rclone log, now sitting at a destination.
    func testFindsTheStagingJunkFromTheFirstIncident() {
        let culprit = "Library/Containers/com.blaineam.Ari/Data/tmp/TemporaryItems/"
            + ".com.apple.Foundation.NSItemProvider.TJuHh6/Apps/Haven/apple/HavenFFI.xcframework/x.h"
        let plan = DestinationCleanup.classify(
            objects: [DestinationObject(relativePath: culprit, size: 4_096)])

        XCTAssertEqual(plan.candidates.count, 1)
        guard let candidate = plan.candidates.first,
              case .defaultExclude(let pattern) = candidate.reason else {
            return XCTFail("the 411 GB staging path must be found by name, not by size")
        }
        XCTAssertTrue(DefaultSyncExcludes.all.contains(pattern))
        XCTAssertTrue(candidate.isConfident)
    }

    /// 2026-08-14. `Docker.raw` is name-excluded, so it is found without any measurement at all —
    /// which matters, because the destination reports only the inflated 3.6 TiB.
    func testFindsDockerRawByNameAtItsInflatedSize() {
        let path = "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
        let plan = DestinationCleanup.classify(
            objects: [DestinationObject(relativePath: path, size: dockerApparentBytes)])

        XCTAssertEqual(plan.candidates.count, 1)
        XCTAssertEqual(plan.confidentBytes, dockerApparentBytes,
                       "the reclaim figure is what the destination is STORING, not what the file holds")
    }

    /// The case no name catches: a hand-built VM. The destination knows only the size; the verdict
    /// comes from measuring the local counterpart.
    func testFindsUserAuthoredSparseImageByMeasuringTheLocalCopy() {
        let path = "Documents/VMs/Windows 11.utm/Images/disk-0.qcow2"
        let sparse = dockerMeasurement
        let plan = DestinationCleanup.classify(
            objects: [DestinationObject(relativePath: path, size: dockerApparentBytes)],
            measureLocal: { $0 == path ? sparse : nil })

        XCTAssertEqual(plan.candidates.count, 1)
        guard case .sparseAtSource(let m)? = plan.candidates.first?.reason else {
            return XCTFail("a measured-sparse local counterpart is the evidence for this candidate")
        }
        XCTAssertEqual(m, sparse)
        XCTAssertTrue(plan.candidates.first?.isConfident == true)
        XCTAssertEqual(plan.defaultSelection, [path], "measured evidence is pre-selected")
    }

    /// Largest first, so the reclaim that matters is at the top of the list and is deleted first.
    func testCandidatesAreOrderedLargestFirst() {
        let plan = DestinationCleanup.classify(objects: [
            DestinationObject(relativePath: "Library/Caches/small", size: 10),
            DestinationObject(relativePath: "Library/Containers/com.docker.docker/Data/vms/0/Docker.raw",
                              size: dockerApparentBytes),
            DestinationObject(relativePath: "Library/Caches/medium", size: 5_000),
        ])
        XCTAssertEqual(plan.candidates.map(\.size), [dockerApparentBytes, 5_000, 10])
    }

    // MARK: - What it must REFUSE to propose

    func testOrdinaryFilesAreNeverCandidates() {
        let plan = DestinationCleanup.classify(objects: [
            DestinationObject(relativePath: "Documents/Taxes/2024.pdf", size: 2_000_000),
            DestinationObject(relativePath: "Pictures/Photos Library.photoslibrary/originals/0/IMG_0001.HEIC",
                              size: 4_000_000),
            DestinationObject(relativePath: "Library/Application Support/MyApp/data.db", size: 900_000),
        ])
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.objectsScanned, 3, "an empty plan must still report what it looked at")
    }

    /// A big file that MEASURES as real data is a big file. Measuring exists precisely so this
    /// case produces silence rather than a scary entry the user has to reason about.
    func testLargeButFullyAllocatedFileIsNotReported() {
        let path = "Movies/Wedding.mov"
        let real = SparseFileGuard.Measurement(apparentBytes: 60 << 30, allocatedBytes: 60 << 30)
        let plan = DestinationCleanup.classify(
            objects: [DestinationObject(relativePath: path, size: 60 << 30)],
            measureLocal: { $0 == path ? real : nil })
        XCTAssertTrue(plan.isEmpty)
    }

    /// With nothing local to measure, size alone gets an entry the user can look at — and nothing
    /// more. It is not confident, and it is not pre-selected.
    func testUnmeasurableLargeObjectIsReportedButNotPreSelected() {
        let path = "Archive/bigblob.img"
        let plan = DestinationCleanup.classify(
            objects: [DestinationObject(relativePath: path, size: 40 << 30)])

        XCTAssertEqual(plan.candidates.first?.reason, .largeUnexplainedObject)
        XCTAssertFalse(plan.candidates.first?.isConfident == true)
        XCTAssertTrue(plan.defaultSelection.isEmpty,
                      "size alone must never be pre-ticked for deletion")
        XCTAssertEqual(plan.confidentBytes, 0)
    }

    /// Below the floor, a file with no local counterpart is just a file. Otherwise every 1 GB
    /// video on a remote-to-remote sync would be listed for review.
    func testSmallUnexplainedObjectsAreNotListed() {
        let plan = DestinationCleanup.classify(
            objects: [DestinationObject(relativePath: "Movies/clip.mov", size: 2 << 30)])
        XCTAssertTrue(plan.isEmpty)
    }

    /// rclone takes the first matching rule and the built-in excludes are appended AFTER the
    /// user's own, so a user include rule beats them. Someone who deliberately backs up a cache
    /// directory must not have it deleted by a pass acting on the default they overrode.
    func testUserIncludeFilterVetoesADefaultExcludeMatch() {
        let kept = "Library/Caches/Important/keep.db"
        let plan = DestinationCleanup.classify(
            objects: [
                DestinationObject(relativePath: kept, size: 1_000),
                DestinationObject(relativePath: "Library/Caches/Other/junk.bin", size: 1_000),
            ],
            userFilters: [SyncFilter(type: .include, pattern: "Library/Caches/Important/**")])

        XCTAssertEqual(plan.candidates.map(\.relativePath), ["Library/Caches/Other/junk.bin"])
    }

    /// A user EXCLUDE rule is not licence to delete. It says the sync never sent those files,
    /// which says nothing about whatever is already sitting at the destination.
    func testUserExcludeFilterDoesNotCreateCandidates() {
        let plan = DestinationCleanup.classify(
            objects: [DestinationObject(relativePath: "Documents/drafts/old.txt", size: 1_000)],
            userFilters: [SyncFilter(type: .exclude, pattern: "Documents/drafts/**")])
        XCTAssertTrue(plan.isEmpty)
    }

    // MARK: - Syncs that are not scanned at all

    func testRefusesASyncThatCarriesTheseFilesOnPurpose() async {
        var sync = makeSync()
        sync.applyDefaultExcludes = false
        XCTAssertEqual(DestinationCleanup.refusal(for: sync), .defaultExcludesDisabled)

        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/x", size: 1)])
        do {
            _ = try await DestinationCleanupRunner(remote: remote).scan(sync: sync)
            XCTFail("scan must refuse an opted-out sync")
        } catch {
            XCTAssertEqual(error as? DestinationCleanupRefusal, .defaultExcludesDisabled)
        }
        let listCalls = await remote.listCalls
        XCTAssertTrue(listCalls.isEmpty, "a refused sync is not even listed")
    }

    func testRefusesPhotosBackups() {
        let sync = makeSync(syncType: .photosBackup)
        XCTAssertEqual(DestinationCleanup.refusal(for: sync), .unsupportedSyncType)
    }

    /// A version store is a REVERSE DELTA. Removing an object from it does not reclaim junk, it
    /// destroys the point-in-time restore that object belongs to.
    func testRefusesADestinationInsideAVersionStore() {
        var sync = makeSync(destinationPath: "previous-versions/Home")
        sync.backupDirEnabled = true
        sync.backupDirPath = "previous-versions"
        XCTAssertTrue(DestinationCleanup.destinationIsVersionStore(sync))
        XCTAssertEqual(DestinationCleanup.refusal(for: sync), .destinationIsVersionStore)
    }

    /// The normal arrangement — backup dir alongside, not containing — is scannable.
    func testAllowsANormalDestinationWithAVersionStoreElsewhere() {
        var sync = makeSync(destinationPath: "Backup/Home")
        sync.backupDirEnabled = true
        sync.backupDirPath = "previous-versions"
        XCTAssertFalse(DestinationCleanup.destinationIsVersionStore(sync))
        XCTAssertNil(DestinationCleanup.refusal(for: sync))
    }

    // MARK: - Scanning deletes nothing

    func testScanNeverDeletes() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/a", size: 100),
            DestinationObject(relativePath: "Library/Caches/b", size: 200),
        ])
        let plan = try await DestinationCleanupRunner(remote: remote).scan(sync: makeSync())

        XCTAssertEqual(plan.candidates.count, 2)
        let deleteCalls = await remote.deleteCalls
        XCTAssertTrue(deleteCalls.isEmpty, "a scan is read-only, always")
        let listCalls = await remote.listCalls
        XCTAssertEqual(listCalls, ["Stronghold:Backup/Home"])
    }

    // MARK: - Deletion

    func testDeletesOnlyWhatWasApproved() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/a", size: 100),
            DestinationObject(relativePath: "Library/Caches/b", size: 200),
        ])
        let runner = DestinationCleanupRunner(remote: remote)
        let sync = makeSync()
        let plan = try await runner.scan(sync: sync)

        let outcome = await runner.delete(plan: plan, approving: ["Library/Caches/b"], sync: sync)

        XCTAssertEqual(outcome.deletedPaths, ["Library/Caches/b"])
        XCTAssertEqual(outcome.deletedBytes, 200)
        let deleteCalls = await remote.deleteCalls
        XCTAssertEqual(deleteCalls.count, 1)
        XCTAssertEqual(deleteCalls.first?.fs, "Stronghold:Backup/Home/Library/Caches")
        XCTAssertEqual(deleteCalls.first?.remote, "b")
    }

    /// Every deletion addresses exactly one object by name. Nothing this pass issues can remove a
    /// subtree, which is what makes a wrong path cost one file instead of a directory.
    func testEveryDeletionAddressesASingleFileByName() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/deep/nested/file.bin", size: 10),
            DestinationObject(relativePath: "Library/Caches/top.bin", size: 20),
        ])
        let runner = DestinationCleanupRunner(remote: remote)
        let sync = makeSync()
        let plan = try await runner.scan(sync: sync)
        _ = await runner.delete(plan: plan, approving: plan.defaultSelection, sync: sync)

        let deleteCalls = await remote.deleteCalls
        XCTAssertEqual(deleteCalls.count, 2)
        for call in deleteCalls {
            XCTAssertFalse(call.remote.contains("/"),
                           "the object name must be a single component, never a path or a subtree")
            XCTAssertTrue(call.fs.hasPrefix("Stronghold:Backup/Home"),
                          "every deletion stays inside the sync's own destination")
        }
    }

    /// A destination at the root of a remote has no path to join onto, and neither does a
    /// top-level object, so the fs must not grow a stray separator at either seam.
    func testDeletionAtARemoteRootComposesTheFsCorrectly() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/x", size: 1),
            DestinationObject(relativePath: "bigblob.img", size: 40 << 30),
        ])
        let runner = DestinationCleanupRunner(remote: remote)
        let sync = makeSync(destinationPath: "")
        let plan = try await runner.scan(sync: sync)
        _ = await runner.delete(plan: plan, approving: Set(plan.candidates.map(\.relativePath)),
                                sync: sync, allowUnexplained: true)

        let calls = await Dictionary(uniqueKeysWithValues: remote.deleteCalls.map { ($0.remote, $0.fs) })
        XCTAssertEqual(calls["x"], "Stronghold:Library/Caches")
        XCTAssertEqual(calls["bigblob.img"], "Stronghold:",
                       "a top-level object addresses the destination root itself")
    }

    /// The approved set is a filter over the plan, never an independent instruction.
    func testRefusesAPathThatIsNotInThePlan() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/a", size: 100)])
        let runner = DestinationCleanupRunner(remote: remote)
        let sync = makeSync()
        let plan = try await runner.scan(sync: sync)

        let outcome = await runner.delete(
            plan: plan, approving: ["Documents/Taxes/2024.pdf"], sync: sync)

        XCTAssertTrue(outcome.deletedPaths.isEmpty)
        let deleteCalls = await remote.deleteCalls
        XCTAssertTrue(deleteCalls.isEmpty)
        XCTAssertEqual(outcome.refusedPaths.map(\.path), ["Documents/Taxes/2024.pdf"])
    }

    /// An unexplained large object needs a second, separate gesture. Ticking it is not enough.
    func testUnexplainedObjectNeedsAnExplicitOptIn() async throws {
        let path = "Archive/bigblob.img"
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: path, size: 40 << 30)])
        let runner = DestinationCleanupRunner(remote: remote)
        let sync = makeSync()
        let plan = try await runner.scan(sync: sync)

        let refused = await runner.delete(plan: plan, approving: [path], sync: sync)
        XCTAssertTrue(refused.deletedPaths.isEmpty)
        XCTAssertEqual(refused.refusedPaths.map(\.path), [path])
        let afterRefusal = await remote.deleteCalls
        XCTAssertTrue(afterRefusal.isEmpty)

        let allowed = await runner.delete(plan: plan, approving: [path], sync: sync,
                                          allowUnexplained: true)
        XCTAssertEqual(allowed.deletedPaths, [path])
    }

    /// A sync edited between scan and confirm — excludes turned off — must not have the plan it
    /// produced act on the old configuration.
    func testDeletionRechecksTheSyncsRefusalState() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/a", size: 100)])
        let runner = DestinationCleanupRunner(remote: remote)
        var sync = makeSync()
        let plan = try await runner.scan(sync: sync)

        sync.applyDefaultExcludes = false
        let outcome = await runner.delete(plan: plan, approving: plan.defaultSelection, sync: sync)

        XCTAssertTrue(outcome.deletedPaths.isEmpty)
        let deleteCalls = await remote.deleteCalls
        XCTAssertTrue(deleteCalls.isEmpty)
        XCTAssertEqual(outcome.refusedPaths.count, 1)
    }

    /// A remote that says no is reported, not counted as reclaimed.
    func testAFailedDeletionIsReportedAndNotCountedAsReclaimed() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/a", size: 100),
            DestinationObject(relativePath: "Library/Caches/b", size: 200),
        ])
        await remote.setFailing(["Stronghold:Backup/Home/Library/Caches/a"])
        let runner = DestinationCleanupRunner(remote: remote)
        let sync = makeSync()
        let plan = try await runner.scan(sync: sync)

        let outcome = await runner.delete(plan: plan, approving: plan.defaultSelection, sync: sync)

        XCTAssertEqual(outcome.deletedPaths, ["Library/Caches/b"])
        XCTAssertEqual(outcome.deletedBytes, 200)
        XCTAssertEqual(outcome.failedPaths.map(\.path), ["Library/Caches/a"])
    }

    // MARK: - Re-verification

    /// The plan is a snapshot. If the rule that justified a candidate is gone by the time the user
    /// confirms, so is the justification.
    func testReverifyRefusesWhenTheMatchingRuleNoLongerExists() {
        let candidate = DestinationCleanupCandidate(
            relativePath: "Library/Caches/x", size: 1,
            reason: .defaultExclude(pattern: "Library/Caches/**"))

        XCTAssertNil(DestinationCleanup.reverify(candidate))
        XCTAssertNotNil(DestinationCleanup.reverify(candidate, patterns: ["**/.DS_Store"]),
                        "a rule that no longer ships must not still authorise a deletion")
    }

    func testReverifyRefusesWhenThePathNoLongerMatchesItsRule() {
        let candidate = DestinationCleanupCandidate(
            relativePath: "Documents/keep.txt", size: 1,
            reason: .defaultExclude(pattern: "Library/Caches/**"))
        XCTAssertNotNil(DestinationCleanup.reverify(candidate))
    }

    /// The sparse verdict lives on the LOCAL disk, which can change without the destination
    /// changing at all. No local file means no evidence means no deletion.
    func testReverifyRefusesASparseCandidateWithNoLocalCopyLeft() {
        let sparse = dockerMeasurement
        let candidate = DestinationCleanupCandidate(
            relativePath: "Documents/VMs/disk.qcow2", size: dockerApparentBytes,
            reason: .sparseAtSource(sparse))

        XCTAssertNil(DestinationCleanup.reverify(candidate, measureLocal: { _ in sparse }))
        XCTAssertNotNil(DestinationCleanup.reverify(candidate, measureLocal: { _ in nil }))
    }

    /// The local file was replaced by a real one between scan and confirm.
    func testReverifyRefusesWhenTheLocalCopyIsNowRealData() {
        let candidate = DestinationCleanupCandidate(
            relativePath: "Documents/VMs/disk.qcow2", size: dockerApparentBytes,
            reason: .sparseAtSource(dockerMeasurement))
        let nowReal = SparseFileGuard.Measurement(apparentBytes: dockerApparentBytes,
                                                  allocatedBytes: dockerApparentBytes)
        XCTAssertNotNil(DestinationCleanup.reverify(candidate, measureLocal: { _ in nowReal }))
    }

    /// A listing entry is remote-controlled input, and it is the only such string this pass hands
    /// to the local filesystem and to a delete call. It must not be able to address a parent.
    func testReverifyRefusesAPathThatEscapesTheDestination() {
        let candidate = DestinationCleanupCandidate(
            relativePath: "Library/Caches/../../../../etc/passwd", size: 1,
            reason: .defaultExclude(pattern: "Library/Caches/**"))
        XCTAssertNotNil(DestinationCleanup.reverify(candidate))
    }

    // MARK: - Warnings

    /// Deleting a sparse upload while the guard that let it through is still off just buys a
    /// repeat performance on the next run.
    func testWarnsWhenTheSparseGuardIsStillDisabled() async throws {
        let path = "Documents/VMs/disk.qcow2"
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: path, size: dockerApparentBytes)])
        var sync = makeSync()
        sync.skipSparseFiles = false

        let sparse = dockerMeasurement
        let runner = DestinationCleanupRunner(remote: remote, measure: { _ in sparse })
        let plan = try await runner.scan(sync: sync)

        XCTAssertEqual(plan.candidates.first?.reason, .sparseAtSource(dockerMeasurement))
        XCTAssertEqual(plan.warnings.count, 1)
        XCTAssertTrue(plan.warnings[0].contains("uploaded again"))
    }

    func testWarnsOnATwoWaySync() {
        let sync = makeSync(syncType: .bisync)
        let warnings = DestinationCleanup.warnings(for: sync, plan: DestinationCleanupPlan())
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("two-way"))
    }

    // MARK: - Remote sources

    /// With a remote source there is nothing to measure, so the sparse half correctly finds
    /// nothing rather than inferring from size — and the name-matched half still works.
    func testARemoteSourceStillFindsNamedJunkButMeasuresNothing() async throws {
        let remote = FakeCleanupRemote(objects: [
            DestinationObject(relativePath: "Library/Caches/x", size: 100),
            DestinationObject(relativePath: "Documents/VMs/disk.qcow2", size: dockerApparentBytes),
        ])
        let sync = makeSync(sourcePath: "Home", sourceRemote: "Fastmail")
        // The measurer must never be consulted for a remote source; if it is, this returns a
        // sparse verdict for everything and the assertion below fails loudly.
        let sparse = dockerMeasurement
        let runner = DestinationCleanupRunner(remote: remote, measure: { _ in sparse })
        let plan = try await runner.scan(sync: sync)

        let reasons = Dictionary(uniqueKeysWithValues: plan.candidates.map { ($0.relativePath, $0.reason) })
        XCTAssertEqual(reasons["Library/Caches/x"], .defaultExclude(pattern: "Library/Caches/**"))
        XCTAssertEqual(reasons["Documents/VMs/disk.qcow2"], .largeUnexplainedObject)
    }

    // MARK: - Reporting

    func testPlanReportsSelectionTotals() {
        let plan = DestinationCleanup.classify(objects: [
            DestinationObject(relativePath: "Library/Caches/a", size: 100),
            DestinationObject(relativePath: "Library/Caches/b", size: 200),
            DestinationObject(relativePath: "Documents/keep.pdf", size: 999),
        ])
        XCTAssertEqual(plan.objectsScanned, 3)
        XCTAssertEqual(plan.bytesScanned, 1_299)
        XCTAssertEqual(plan.confidentBytes, 300)
        XCTAssertEqual(plan.bytes(for: ["Library/Caches/b"]), 200)
        XCTAssertEqual(plan.bytes(for: ["Documents/keep.pdf"]), 0,
                       "a path that is not a candidate contributes nothing to the total")
    }
}
