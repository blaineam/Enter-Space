//
//  SparseFileGuardTests.swift
//  EnterSpaceTests
//
//  Guards the sparse-file thresholds against the incident that produced them, and — more
//  importantly — against the two ways this check can go wrong in the other direction.
//
//  2026-08-14: a home backup carried Docker Desktop's `Docker.raw` at 3.6 TiB. The file held
//  4.5 GiB. Sparse files report a size they do not occupy and their holes read back as zeros, so
//  the backup would have moved ~4 TB of nothing.
//
//  The failure mode that matters more than the incident is the inverse: skipping a file that is
//  real. Two things look like a sparse file and are not — an APFS-compressed file (also allocates
//  less than its logical size) and an ordinary large file (allocated ≈ logical). Both are pinned
//  below, because a backup that silently drops real data is worse than one that transfers zeros.
//
//  Hermetic: pure arithmetic against `Measurement`, no filesystem. `measure(url:)` is the only
//  part that stats, and it is exercised through the real numbers recorded in
//  `testTheDockerFileFromTheIncident`.
//

import XCTest
@testable import EnterSpace

final class SparseFileGuardTests: XCTestCase {

    private let GiB: Int64 = 1 << 30

    // MARK: - What must be caught

    /// The exact numbers `stat` reported for the file that started this.
    /// size=3996328656896, blocks=9470648 (×512 = 4848971776), flags=0.
    func testTheDockerFileFromTheIncident() {
        let m = SparseFileGuard.Measurement(
            apparentBytes: 3_996_328_656_896,
            allocatedBytes: 9_470_648 * 512,
            isCompressed: false)

        XCTAssertTrue(SparseFileGuard.isWastefullySparse(m),
                      "the 3.6 TiB Docker.raw that held 4.5 GiB must be caught")
        XCTAssertLessThan(m.allocatedFraction, 0.002, "it was ~0.12% allocated")
        XCTAssertGreaterThan(m.unwrittenBytes, 3_900_000_000_000,
                             "~3.99 TB would have crossed the network as zeros")
    }

    /// The cheap prefetch-based pre-filter must catch everything the full check would, or the
    /// expensive second phase never runs and the file sails through.
    func testCheapPreFilterDoesNotUnderSelect() {
        XCTAssertTrue(
            SparseFileGuard.couldBeSparse(apparentBytes: 3_996_328_656_896,
                                          allocatedBytes: 9_470_648 * 512),
            "the pre-filter must select the incident file for the full check")
    }

    func testCatchesAPreallocatedImageRegardlessOfOrigin() {
        // Not Docker: a 64 GiB disk image with 1 GiB written. Nothing names this file.
        let m = SparseFileGuard.Measurement(apparentBytes: 64 * GiB,
                                            allocatedBytes: 1 * GiB,
                                            isCompressed: false)
        XCTAssertTrue(SparseFileGuard.isWastefullySparse(m))
    }

    // MARK: - What must SURVIVE (the half that protects backups)

    /// APFS transparent compression also allocates less than the logical size. Without the
    /// `UF_COMPRESSED` disqualifier a well-compressed archive is indistinguishable from a hole,
    /// and skipping one is straightforward data loss.
    func testCompressedFilesAreNeverSkipped() {
        let m = SparseFileGuard.Measurement(apparentBytes: 100 * GiB,
                                            allocatedBytes: 2 * GiB,   // 50:1, very compressible
                                            isCompressed: true)
        XCTAssertFalse(SparseFileGuard.isWastefullySparse(m),
                       "a compressed file is entirely real data — it must never be skipped")
    }

    /// An ordinary big file allocates what it claims.
    func testOrdinaryLargeFilesSurvive() {
        for (apparent, allocated) in [(100 * GiB, 100 * GiB),
                                      (8 * GiB, 8 * GiB),
                                      (50 * GiB, 49 * GiB)] {
            let m = SparseFileGuard.Measurement(apparentBytes: apparent, allocatedBytes: allocated)
            XCTAssertFalse(SparseFileGuard.isWastefullySparse(m),
                           "a fully-allocated \(apparent) byte file must be backed up")
        }
    }

    /// A ratio test on its own misfires on small files, where a few blocks of slack swamp the
    /// comparison. The absolute floors are what stop that, so they are pinned separately.
    func testSmallFilesAreNeverSkippedHoweverSparse() {
        for apparent: Int64 in [4096, 1_000_000, 100 * 1024 * 1024, GiB - 1] {
            let m = SparseFileGuard.Measurement(apparentBytes: apparent, allocatedBytes: 4096)
            XCTAssertFalse(SparseFileGuard.isWastefullySparse(m),
                           "\(apparent) bytes is below the floor — skipping it saves nothing and risks real data")
        }
    }

    /// Just over the size floor but the wasted span is small: not worth acting on.
    func testSmallWasteIsNotWorthSkipping() {
        let m = SparseFileGuard.Measurement(apparentBytes: 2 * GiB,
                                            allocatedBytes: 2 * GiB - (100 * 1024 * 1024))
        XCTAssertFalse(SparseFileGuard.isWastefullySparse(m),
                       "100 MB of slack in a 2 GiB file is normal allocation behaviour")
    }

    /// APFS clones and preallocation can report MORE allocated than the logical size. That must
    /// read as "fully allocated", not underflow into a huge unwritten span.
    func testOverAllocatedFilesAreNotSkipped() {
        let m = SparseFileGuard.Measurement(apparentBytes: 10 * GiB, allocatedBytes: 11 * GiB)
        XCTAssertEqual(m.unwrittenBytes, 0, "the gap must clamp at zero, not go negative")
        XCTAssertFalse(SparseFileGuard.isWastefullySparse(m))
    }

    func testEmptyFileIsNotSkipped() {
        let m = SparseFileGuard.Measurement(apparentBytes: 0, allocatedBytes: 0)
        XCTAssertEqual(m.allocatedFraction, 1, "a zero-byte file must not divide by zero")
        XCTAssertFalse(SparseFileGuard.isWastefullySparse(m))
    }

    /// The ratio boundary is deliberately generous — a file with a quarter of its size on disk is
    /// ambiguous enough that skipping it would be a guess.
    func testRatioBoundaryIsGenerous() {
        let justInside = SparseFileGuard.Measurement(apparentBytes: 100 * GiB,
                                                     allocatedBytes: 30 * GiB)   // 30%
        XCTAssertFalse(SparseFileGuard.isWastefullySparse(justInside),
                       "30% allocated is not sparse enough to act on")

        let clearlySparse = SparseFileGuard.Measurement(apparentBytes: 100 * GiB,
                                                        allocatedBytes: 10 * GiB)  // 10%
        XCTAssertTrue(SparseFileGuard.isWastefullySparse(clearlySparse))
    }

    // MARK: - Persistence

    /// A sync saved before the guard existed must decode with it ARMED. A missing key meaning
    /// "opted out" would leave every existing job carrying the file this release exists to stop —
    /// which is the exact mistake `applyDefaultExcludes` had to get right for the same reason.
    func testSyncSavedBeforeThisFeatureDecodesAsGuarded() throws {
        let sync = ScheduledSync(
            name: "Home backup",
            sourcePath: "/Users/me",
            sourceRemote: nil,
            destinationPath: "Backup/Home",
            destinationRemote: "Stronghold",
            syncType: .sync,
            triggers: [])
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(sync)) as? [String: Any])

        XCTAssertNotNil(json["skipSparseFiles"], "precondition: the flag is normally encoded")
        json.removeValue(forKey: "skipSparseFiles")

        let legacy = try JSONSerialization.data(withJSONObject: json)
        let reloaded = try JSONDecoder().decode(ScheduledSync.self, from: legacy)
        XCTAssertTrue(reloaded.skipSparseFiles,
                      "a sync saved before the flag existed must come back GUARDED, not opted out")
    }

    /// `ScheduledSync` has a hand-written `Codable`, so a Swift property default alone would let
    /// the toggle appear to work and then revert on the next launch.
    func testOptOutSurvivesEncodeDecode() throws {
        var sync = ScheduledSync(
            name: "Archive the VM on purpose",
            sourcePath: "/Users/me/VMs",
            sourceRemote: nil,
            destinationPath: "Backup/VMs",
            destinationRemote: "Stronghold",
            syncType: .copy,
            triggers: [])
        XCTAssertTrue(sync.skipSparseFiles, "a new sync is guarded by default")

        sync.skipSparseFiles = false
        let reloaded = try JSONDecoder().decode(
            ScheduledSync.self, from: try JSONEncoder().encode(sync))
        XCTAssertFalse(reloaded.skipSparseFiles,
                       "opting out must persist — the flag is encoded and decoded, not just defaulted")
    }

    /// The two switches are independent. Turning off the name list must not disarm the
    /// measurement, which is the only defence against a sparse file nobody listed.
    func testTheTwoSwitchesAreIndependent() throws {
        var sync = ScheduledSync(
            name: "Deliberately archiving caches",
            sourcePath: "/Users/me/Library/Caches",
            sourceRemote: nil,
            destinationPath: "Backup/Caches",
            destinationRemote: "Stronghold",
            syncType: .copy,
            triggers: [])
        sync.applyDefaultExcludes = false

        let reloaded = try JSONDecoder().decode(
            ScheduledSync.self, from: try JSONEncoder().encode(sync))
        XCTAssertFalse(reloaded.applyDefaultExcludes)
        XCTAssertTrue(reloaded.skipSparseFiles,
                      "opting out of the built-in path list must NOT disarm the sparse guard")
    }
}
