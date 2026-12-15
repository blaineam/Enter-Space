//
//  BackupVerificationTests.swift
//  EnterSpaceTests
//
//  Drives the restore-drill sampler and the single-file verifier.
//
//  WHY THESE TESTS LOOK LIKE THIS
//  ------------------------------
//  `selectSamples` is where this feature can fail SILENTLY. A drill that runs
//  every month, passes every month, and only ever samples the newest run's live
//  tree is worse than no drill at all: it manufactures exactly the false
//  confidence the whole subsystem exists to destroy. Nothing about that failure
//  is visible from the UI — the report says "25 of 25 matched" either way. So
//  most of this file is about the STRATIFICATION, not about the arithmetic.
//
//  The other half is about honesty of outcome. `.skipped` and `.failed` mean
//  completely different things to the user ("we couldn't check" versus "your
//  backup is broken") and conflating them is how the alert channel gets muted,
//  after which nothing this app reports can reach anyone again.
//
//  Everything here is pure or filesystem-local: no catalog, no network, no
//  rclone, no waiting.
//

import XCTest
import CryptoKit
@testable import EnterSpace

final class BackupVerificationTests: XCTestCase {

    // MARK: - Fixtures

    private let syncID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let day0 = Date(timeIntervalSince1970: 1_770_000_000)
    private func day(_ n: Int) -> Date { day0.addingTimeInterval(TimeInterval(n) * 86_400) }

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackupVerificationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func version(
        run: UUID,
        kind: CatalogVersion.Kind,
        path: String,
        size: Int64 = 1_000,
        captured: Date,
        presence: BackupManifest.Presence = .present,
        hash: String? = nil,
        hashKind: String? = nil,
        contentFs: String? = nil
    ) -> CatalogVersion {
        CatalogVersion(
            runID: run, syncID: syncID, kind: kind, path: path,
            size: size, modTime: captured, hash: hash, hashKind: hashKind,
            presence: presence,
            // Distinct per (run, kind, path) unless a test says otherwise:
            // the sampler dedupes by `contentFs`, so a fixture that reused one
            // string everywhere would be testing dedup, not stratification.
            contentFs: contentFs ?? "b2:Backup/\(run.uuidString.prefix(4))/\(kind.rawValue)/\(path)",
            capturedAt: captured
        )
    }

    /// Three runs, oldest to newest, with:
    ///   - a big live tree in the newest run (the thing uniform sampling would
    ///     drown in),
    ///   - live + versioned entries in the two older runs,
    ///   - `Documents/deleted.txt`, which exists only in old runs and in a
    ///     snapshot — i.e. a path that no longer exists live.
    private struct Fixture {
        var candidates: [CatalogVersion]
        var oldRun: UUID
        var middleRun: UUID
        var newestRun: UUID
    }

    private func makeFixture(newestLiveFiles: Int = 200) -> Fixture {
        let oldRun = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
        let middleRun = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000002")!
        let newestRun = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000003")!

        var out: [CatalogVersion] = []

        // Oldest run: a small live tree plus one displaced version.
        for index in 0..<8 {
            out.append(version(run: oldRun, kind: .live, path: "Documents/old-\(index).txt", captured: day(0)))
        }
        out.append(version(run: oldRun, kind: .live, path: "Documents/deleted.txt", captured: day(0)))
        out.append(version(run: oldRun, kind: .versioned, path: "Documents/old-0.txt", captured: day(0)))

        // Middle run: the deletion is caught here, on its way out.
        for index in 0..<8 {
            out.append(version(run: middleRun, kind: .live, path: "Documents/old-\(index).txt", captured: day(30)))
        }
        out.append(version(run: middleRun, kind: .versioned, path: "Documents/deleted.txt", captured: day(30)))

        // Newest run: a live tree big enough that a uniform draw would pick
        // nothing else. This is the whole point of the fixture.
        for index in 0..<newestLiveFiles {
            out.append(version(run: newestRun, kind: .live, path: "Photos/new-\(index).jpg", captured: day(60)))
        }
        out.append(version(run: newestRun, kind: .versioned, path: "Documents/old-1.txt", captured: day(60)))

        return Fixture(candidates: out, oldRun: oldRun, middleRun: middleRun, newestRun: newestRun)
    }

    private func budget(
        files: Int = 25,
        bytes: Int64 = 256 * 1024 * 1024,
        duration: TimeInterval = 600,
        unmetered: Bool = false
    ) -> VerificationBudget {
        VerificationBudget(maxFiles: files, maxBytes: bytes, maxDuration: duration,
                           requiresUnmeteredNetwork: unmetered)
    }

    // MARK: - Determinism

    func testSameSeedSelectsExactlyTheSameFiles() {
        let fixture = makeFixture()
        let first = BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(), seed: 0xDECAF)
        let second = BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(), seed: 0xDECAF)

        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first.map(\.id), second.map(\.id),
                       "A re-run of a drill must test the same files, or a user can never watch a fix take effect.")
    }

    func testInputOrderDoesNotChangeTheSample() {
        let fixture = makeFixture()
        var reversed = fixture.candidates
        reversed.reverse()

        let ordered = BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(), seed: 77)
        let scrambled = BackupVerification.selectSamples(
            candidates: reversed, budget: budget(), seed: 77)

        XCTAssertEqual(ordered.map(\.id), scrambled.map(\.id),
                       "The sample must depend on the seed and the candidate SET, never on SQLite's row order.")
    }

    func testDifferentSeedsSelectDifferentFiles() {
        let fixture = makeFixture()
        let base = BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(), seed: 1).map(\.id)

        // Not every seed has to differ, but over a handful of seeds at least
        // one must — otherwise `seed` is decorative and every drill for the
        // lifetime of the sync tests one fixed 25 files.
        let differs = (2...8).contains { seed in
            BackupVerification.selectSamples(
                candidates: fixture.candidates, budget: budget(), seed: UInt64(seed)).map(\.id) != base
        }
        XCTAssertTrue(differs)
    }

    func testSeedIsStableForARunAndRollsWithANewRun() {
        let runA = UUID()
        let runB = UUID()
        XCTAssertEqual(BackupVerification.seed(syncID: syncID, runID: runA),
                       BackupVerification.seed(syncID: syncID, runID: runA))
        XCTAssertNotEqual(BackupVerification.seed(syncID: syncID, runID: runA),
                          BackupVerification.seed(syncID: syncID, runID: runB))
        XCTAssertNotEqual(BackupVerification.seed(syncID: syncID, runID: runA),
                          BackupVerification.seed(syncID: UUID(), runID: runA))
    }

    // MARK: - Budget

    func testRespectsTheFileCountCeiling() {
        let fixture = makeFixture()
        for maxFiles in [1, 2, 3, 5, 25, 40] {
            let samples = BackupVerification.selectSamples(
                candidates: fixture.candidates, budget: budget(files: maxFiles), seed: 5)
            XCTAssertLessThanOrEqual(samples.count, maxFiles, "maxFiles = \(maxFiles)")
            XCTAssertFalse(samples.isEmpty, "maxFiles = \(maxFiles)")
        }
    }

    func testRespectsTheByteCeiling() {
        let fixture = makeFixture()
        // Every fixture file is 1,000 bytes, so a 4,500-byte ceiling can afford
        // exactly four of them however the 25-file budget is spent.
        let samples = BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(files: 25, bytes: 4_500), seed: 9)

        XCTAssertEqual(samples.count, 4)
        XCTAssertLessThanOrEqual(samples.reduce(0) { $0 + $1.size }, 4_500)
    }

    func testFilesLargerThanTheWholeBudgetAreNeverSelected() {
        let run = UUID()
        let candidates = [
            version(run: run, kind: .live, path: "huge.iso", size: 10_000, captured: day(1)),
            version(run: run, kind: .live, path: "small.txt", size: 10, captured: day(1)),
        ]
        let samples = BackupVerification.selectSamples(
            candidates: candidates, budget: budget(files: 25, bytes: 100), seed: 3)

        XCTAssertEqual(samples.map(\.path), ["small.txt"],
                       "A file that cannot fit under the ceiling however the budget is spent must never be picked.")
    }

    func testZeroBudgetSelectsNothing() {
        let fixture = makeFixture()
        XCTAssertTrue(BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(files: 0), seed: 1).isEmpty)
        XCTAssertTrue(BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(bytes: 0), seed: 1).isEmpty)
    }

    func testEmptyCandidatesSelectNothing() {
        XCTAssertTrue(BackupVerification.selectSamples(
            candidates: [], budget: budget(), seed: 1).isEmpty)
    }

    // MARK: - Stratification (the guarantees that matter)

    func testSampleIsNeverDrawnOnlyFromTheNewestRun() {
        let fixture = makeFixture(newestLiveFiles: 5_000)

        // Every seed, not one lucky one. This property has to hold for the
        // seed the user's sync actually gets, and we don't get to pick that.
        for seed in UInt64(0)..<40 {
            let samples = BackupVerification.selectSamples(
                candidates: fixture.candidates, budget: budget(), seed: seed)
            let runs = Set(samples.map(\.runID))
            XCTAssertTrue(runs.contains(fixture.oldRun),
                          "seed \(seed): no sample from the oldest run — old versions are exactly what rots.")
            XCTAssertGreaterThan(runs.count, 1, "seed \(seed): every sample came from one run.")
        }
    }

    func testSampleAlwaysIncludesAVersionedEntry() {
        let fixture = makeFixture(newestLiveFiles: 5_000)
        for seed in UInt64(0)..<40 {
            let samples = BackupVerification.selectSamples(
                candidates: fixture.candidates, budget: budget(), seed: seed)
            XCTAssertTrue(samples.contains { $0.kind == .versioned },
                          "seed \(seed): no .versioned sample — the dated backup dirs would never be tested.")
        }
    }

    func testSampleAlwaysIncludesAPathThatNoLongerExistsLive() {
        let fixture = makeFixture(newestLiveFiles: 5_000)
        // The newest run's live tree is entirely `Photos/new-*`; every
        // `Documents/*` path is gone from it.
        for seed in UInt64(0)..<40 {
            let samples = BackupVerification.selectSamples(
                candidates: fixture.candidates, budget: budget(), seed: seed)
            XCTAssertTrue(samples.contains { $0.path.hasPrefix("Documents/") },
                          "seed \(seed): nothing from a path that no longer exists live.")
        }
    }

    func testSampleSpansAgesEvenAtATwoFileBudget() {
        let fixture = makeFixture(newestLiveFiles: 5_000)
        for seed in UInt64(0)..<40 {
            let samples = BackupVerification.selectSamples(
                candidates: fixture.candidates, budget: budget(files: 2), seed: seed)
            XCTAssertEqual(samples.count, 2, "seed \(seed)")
            XCTAssertEqual(Set(samples.map(\.runID)).count, 2,
                           "seed \(seed): a two-file budget spent entirely on one run tests one point in time.")
        }
    }

    func testSamplesAreOrderedOldestFirst() {
        let fixture = makeFixture()
        let samples = BackupVerification.selectSamples(
            candidates: fixture.candidates, budget: budget(), seed: 21)
        let dates = samples.map(\.capturedAt)
        XCTAssertEqual(dates, dates.sorted(),
                       "A drill that runs out of time must have tested the OLD end, so it works forward.")
    }

    func testSingleRunCatalogStillProducesASample() {
        let run = UUID()
        let candidates = (0..<10).map {
            version(run: run, kind: .live, path: "file-\($0).txt", captured: day(1))
        }
        let samples = BackupVerification.selectSamples(
            candidates: candidates, budget: budget(files: 3), seed: 4)
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(Set(samples.map(\.runID)), [run])
    }

    // MARK: - Unfetchable candidates

    func testPrunedVersionsAreNeverSelected() {
        let run = UUID()
        var candidates = (0..<5).map {
            version(run: run, kind: .versioned, path: "gone-\($0).txt",
                    captured: day(1), presence: .prunedByRetention)
        }
        candidates.append(version(run: run, kind: .live, path: "here.txt", captured: day(1)))

        let samples = BackupVerification.selectSamples(
            candidates: candidates, budget: budget(), seed: 6)

        XCTAssertEqual(samples.map(\.path), ["here.txt"],
                       "Drilling a version we already know retention removed reports a failure we already understand — "
                       + "which is how a user learns to ignore failures.")
    }

    func testIdenticalBytesAreOnlySampledOnce() {
        // Two runs, one unchanged file: both rows point at the same live
        // object, so fetching it twice proves nothing and spends the budget
        // twice.
        let runA = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000001")!
        let runB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
        let candidates = [
            version(run: runA, kind: .live, path: "same.txt", captured: day(1),
                    contentFs: "b2:Backup/same.txt"),
            version(run: runB, kind: .live, path: "same.txt", captured: day(2),
                    contentFs: "b2:Backup/same.txt"),
        ]
        let samples = BackupVerification.selectSamples(
            candidates: candidates, budget: budget(), seed: 8)
        XCTAssertEqual(samples.count, 1)
    }

    // MARK: - Scratch-path safety

    func testScratchNamesCannotEscapeTheScratchDirectory() {
        // `path` and `contentFs` are remote data. A backend will happily store
        // "../../../../etc/passwd", and joining that onto the scratch URL would
        // be a write outside the sandbox this feature promises to stay inside.
        for hostile in ["../../../../etc/passwd", "/absolute/thing", "a/b/c.txt", ""] {
            let name = BackupVerification.scratchFileName(for: hostile)
            XCTAssertEqual(name.count, 64)
            XCTAssertFalse(name.contains("/"))
            XCTAssertFalse(name.contains("."))
        }
        XCTAssertNotEqual(BackupVerification.scratchFileName(for: "a"),
                          BackupVerification.scratchFileName(for: "b"))
    }

    // MARK: - verify(), against a real local destination

    private func writeFile(_ name: String, bytes: Data) throws -> String {
        let url = tempDir.appendingPathComponent(name)
        try bytes.write(to: url)
        return url.path
    }

    private func md5Hex(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testVerifyMatchesWhenTheHashAgrees() async throws {
        let payload = Data("the bytes that were backed up".utf8)
        let path = try writeFile("match.bin", bytes: payload)
        let sample = version(run: UUID(), kind: .live, path: "match.bin",
                             size: Int64(payload.count), captured: day(1),
                             hash: md5Hex(payload), hashKind: "md5", contentFs: path)

        let result = await BackupVerification.verify(sample: sample, scratchDirectory: tempDir)

        XCTAssertEqual(result.integrity, .matched)
        XCTAssertEqual(result.actualSize, Int64(payload.count))
        XCTAssertNil(result.error)
    }

    func testVerifyReportsMismatchWhenTheHashDisagrees() async throws {
        let payload = Data("what is actually there now".utf8)
        let path = try writeFile("drifted.bin", bytes: payload)
        let sample = version(run: UUID(), kind: .live, path: "drifted.bin",
                             size: Int64(payload.count), captured: day(1),
                             hash: md5Hex(Data("what was backed up".utf8)), hashKind: "md5",
                             contentFs: path)

        let result = await BackupVerification.verify(sample: sample, scratchDirectory: tempDir)

        XCTAssertEqual(result.integrity, .mismatched)
        XCTAssertNotNil(result.error)
    }

    func testVerifyReportsSizeOnlyWhenTheBackendGaveNoHash() async throws {
        let payload = Data(repeating: 0x41, count: 4_096)
        let path = try writeFile("nohash.bin", bytes: payload)
        let sample = version(run: UUID(), kind: .live, path: "nohash.bin",
                             size: 4_096, captured: day(1), contentFs: path)

        let result = await BackupVerification.verify(sample: sample, scratchDirectory: tempDir)

        XCTAssertEqual(result.integrity, .sizeOnlyMatched,
                       "A size match with no reference hash is a real signal, but it is not a pass we can justify calling `.matched`.")
    }

    func testVerifyReportsMismatchOnASizeDisagreement() async throws {
        let payload = Data(repeating: 0x42, count: 10)
        let path = try writeFile("short.bin", bytes: payload)
        let sample = version(run: UUID(), kind: .live, path: "short.bin",
                             size: 9_999, captured: day(1), contentFs: path)

        let result = await BackupVerification.verify(sample: sample, scratchDirectory: tempDir)

        XCTAssertEqual(result.integrity, .mismatched)
    }

    func testVerifyFailsWithAReasonWhenTheFileIsGone() async {
        let sample = version(run: UUID(), kind: .live, path: "vanished.bin",
                             size: 10, captured: day(1),
                             contentFs: tempDir.appendingPathComponent("vanished.bin").path)

        let result = await BackupVerification.verify(sample: sample, scratchDirectory: tempDir)

        XCTAssertEqual(result.integrity, .failed)
        XCTAssertNotNil(result.error, "‘Verification failed’ with no detail is not actionable.")
    }

    func testVerifyRefusesAPrunedVersionWithoutTouchingTheNetwork() async {
        let sample = version(run: UUID(), kind: .versioned, path: "pruned.bin",
                             size: 10, captured: day(1), presence: .prunedByRetention,
                             contentFs: "b2:Backup/pruned.bin")

        let result = await BackupVerification.verify(sample: sample, scratchDirectory: tempDir)

        XCTAssertEqual(result.integrity, .failed)
        XCTAssertEqual(result.error?.contains("retention"), true)
    }

    func testVerifyLeavesNothingBehindInTheScratchDirectory() async throws {
        let payload = Data("cleanup".utf8)
        let path = try writeFile("cleanup-source.bin", bytes: payload)
        let scratch = tempDir.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let sample = version(run: UUID(), kind: .live, path: "cleanup-source.bin",
                             size: Int64(payload.count), captured: day(1), contentFs: path)
        _ = await BackupVerification.verify(sample: sample, scratchDirectory: scratch)

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: scratch.path)
        XCTAssertTrue(leftovers.isEmpty,
                      "The restored copy must be deleted as soon as it has been compared, so a drill's peak footprint is one file.")
        // And the source is untouched: a verifier that can damage the thing it
        // verifies is worse than no verifier.
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    // MARK: - Outcomes

    @MainActor
    func testDrillWithNoCatalogedRunsIsSkippedNotFailed() async {
        // A sync id the catalog has never heard of stands in for "no data",
        // whether or not a catalog is open in the test host.
        let unknown = UUID()
        defer { BackupVerificationRunner.shared.forget(syncID: unknown) }

        let report = await BackupVerificationRunner.shared.runDrill(syncID: unknown)

        XCTAssertNotNil(report)
        XCTAssertEqual(report?.outcome, .skipped)
        XCTAssertNotEqual(report?.outcome, .failed,
                          "‘We couldn't check’ is not ‘your backup is broken’. Conflating them is how alert fatigue starts.")
        XCTAssertNotNil(report?.skipReason, "A skip the user can't understand is indistinguishable from a bug.")
        XCTAssertTrue(report?.samples.isEmpty == true)
    }

    @MainActor
    func testASkippedDrillNeverCountsAsAVerification() async {
        let unknown = UUID()
        defer { BackupVerificationRunner.shared.forget(syncID: unknown) }
        _ = await BackupVerificationRunner.shared.runDrill(syncID: unknown)

        // This is the contract `BackupWatchdog.refresh` relies on: a skipped
        // report must not reset the "overdue a restore test" clock, or a
        // permanently-offline destination would look permanently verified.
        let report = BackupVerificationRunner.shared.reports[unknown]
        XCTAssertEqual(report?.outcome, .skipped)
        XCTAssertNil(report?.oldestVerifiedInstant)
        XCTAssertEqual(report?.bytesTransferred, 0)
    }

    func testReportCountsDistinguishPassesFromFailures() {
        func sample(_ integrity: VerificationSample.Integrity) -> VerificationSample {
            VerificationSample(path: "p", capturedAt: day(1), sourceFs: "b2:p",
                               expectedSize: 1, integrity: integrity)
        }
        let report = VerificationReport(
            syncID: syncID, syncName: "Home", startedAt: day(1), finishedAt: day(1),
            samples: [sample(.matched), sample(.sizeOnlyMatched), sample(.notAvailable),
                      sample(.mismatched), sample(.failed)],
            oldestVerifiedInstant: day(1), bytesTransferred: 10, outcome: .partial)

        XCTAssertEqual(report.passedCount, 2)
        XCTAssertEqual(report.failedSamples.count, 2)
        // `.notAvailable` is neither: it says our records were too thin to
        // judge, which is a statement about us, not about the backup.
        XCTAssertEqual(report.samples.filter { !$0.isPass && !$0.isFailure }.count, 1)
    }

    func testReportsRoundTripThroughJSON() throws {
        let report = VerificationReport(
            syncID: syncID, syncName: "Home → B2", startedAt: day(1), finishedAt: day(1),
            samples: [VerificationSample(path: "a/b.txt", capturedAt: day(0), sourceFs: "b2:a/b.txt",
                                         expectedSize: 12, actualSize: 12, integrity: .matched)],
            oldestVerifiedInstant: day(0), bytesTransferred: 12, outcome: .passed)

        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(VerificationReport.self, from: try encoder.encode(report))

        XCTAssertEqual(decoded, report,
                       "Reports are the evidence this feature produces; losing them on quit resets every date to ‘never tested’.")
    }
}

// MARK: - A deleted file is not a failed backup

/// Locks in the fix for a false alarm found in real reports on 2026-08-21:
/// 40 samples across three syncs failed with "object not found", and for every
/// one of them the SOURCE file was gone from the Mac too — `.DS_Store`,
/// `.gradle/kotlin-profile/*`, `.claude/sessions/*`, Ari's `DispatchQueue/*`.
/// These syncs are mirrors, so the destination copies were deleted correctly
/// when the originals disappeared; the catalog simply still had rows for them.
/// Recovery Confidence reported "unverified" for backups that had lost nothing.
final class VerificationDeletedSourceTests: XCTestCase {

    /// Only genuine not-found errors may be waved through. A timeout or a
    /// permission refusal must still fail loudly — those say nothing about
    /// whether the data is there.
    func testOnlyNotFoundErrorsQualify() {
        struct E: LocalizedError { let s: String; var errorDescription: String? { s } }
        XCTAssertTrue(BackupVerification.isNotFound(E(s: "failed to get source object: object not found")))
        XCTAssertTrue(BackupVerification.isNotFound(E(s: "No such file or directory")))
        XCTAssertFalse(BackupVerification.isNotFound(E(s: "operation timed out")))
        XCTAssertFalse(BackupVerification.isNotFound(E(s: "permission denied")))
        XCTAssertFalse(BackupVerification.isNotFound(E(s: "connection reset by peer")))
    }

    /// The source path has to be resolved against the sync's own root, and only
    /// for LOCAL sources — a remote source cannot be stat'd, and guessing would
    /// turn a real failure into a shrug.
    func testSourcePathResolution() {
        var v = CatalogVersion(
            runID: UUID(), syncID: UUID(), kind: .live,
            path: ".gradle/kotlin-profile/abc.profile", size: 10,
            modTime: Date(), hash: nil, hashKind: nil,
            presence: .present, contentFs: "S3:bucket/x", capturedAt: Date())

        XCTAssertEqual(
            BackupVerification.sourcePath(for: v, sourceFs: "/Users/someone"),
            "/Users/someone/.gradle/kotlin-profile/abc.profile")

        // A remote source: nothing to stat, so no downgrade.
        XCTAssertNil(BackupVerification.sourcePath(for: v, sourceFs: "PCloud:backup"))
        // No source recorded at all: keep the failure.
        XCTAssertNil(BackupVerification.sourcePath(for: v, sourceFs: nil))
        XCTAssertNil(BackupVerification.sourcePath(for: v, sourceFs: ""))

        v.path = "Photos/2026/07/30/IMG_5857.PNG"
        XCTAssertEqual(
            BackupVerification.sourcePath(for: v, sourceFs: "/Volumes/Ark"),
            "/Volumes/Ark/Photos/2026/07/30/IMG_5857.PNG")
    }
}

// MARK: - OS scratch is never a verification subject

/// Four of twenty "not found" failures on one real sync were `.DS_Store`.
/// Finder rewrites and deletes that file constantly, so it is the file most
/// likely to have moved on since the backup and the least likely to matter if
/// it has — a sample slot spent on it proves nothing whether it passes or
/// fails, and failing on it reported a backup as unrestorable.
final class VerificationScratchExclusionTests: XCTestCase {

    func testFinderScratchIsExcluded() {
        for p in [".DS_Store", "2019/.DS_Store", "a/b/c/.DS_Store",
                  ".localized", "x/Thumbs.db", "y/desktop.ini"] {
            XCTAssertTrue(BackupVerification.isNotWorthVerifying(p), "should skip: \(p)")
        }
    }

    /// The name has to match exactly — a real document must never be skipped
    /// because it merely resembles scratch.
    func testRealFilesAreStillVerified() {
        for p in ["Documents/taxes.pdf", "notes/DS_Store.md", "a/.DS_Store_backup",
                  "my.DS_Store.txt", "Photos/2026/IMG_5857.PNG"] {
            XCTAssertFalse(BackupVerification.isNotWorthVerifying(p), "should verify: \(p)")
        }
    }
}

// MARK: - Our own control files are never a verification subject

/// A Photos -> FORTRESS backup failed EVERY restore test, and running the
/// backup again never cleared it, because all three failing samples were files
/// Enter Space itself writes at the destination and keeps rewriting after the
/// run that catalogued them. Their recorded size is stale by construction, so
/// the check could never converge. These must not be selectable at all.
final class VerificationControlFileExclusionTests: XCTestCase {

    /// The exact paths from the failing report.
    func testObservedFailingSamplesAreExcluded() {
        for p in [".enterspace/media-index/manifest.json",
                  ".enterspace/media-index/manifest.meta",
                  ".pbsdb"] {
            XCTAssertTrue(BackupVerification.isNotWorthVerifying(p), "should skip: \(p)")
        }
    }

    /// `.enterspace/` is ours at ANY depth, and holds more than the media
    /// index — manifests and thumbnail caches live there too.
    func testEnterSpaceNamespaceIsExcludedAtAnyDepth() {
        for p in [".enterspace/manifests/abc/def.json.deflate",
                  "Photos/2026/.enterspace/media-index/manifest.json",
                  "a/b/.enterspace/media-index/thumbs/0f/aa.jpg"] {
            XCTAssertTrue(BackupVerification.isNotWorthVerifying(p), "should skip: \(p)")
        }
    }

    /// SQLite does not keep the database in one file. A -wal left behind by a
    /// crashed write is exactly as live as the database itself.
    func testPhotosDatabaseSidecarsAreExcluded() {
        for p in [".pbsdb.lock", ".pbsdb-wal", ".pbsdb-shm", ".pbsdb-journal",
                  ".pbson", "Photos/.pbsdb"] {
            XCTAssertTrue(BackupVerification.isNotWorthVerifying(p), "should skip: \(p)")
        }
    }

    /// The reserved names are matched as WHOLE path components / prefixes of a
    /// dotfile, so a user's own similarly-named content still gets verified.
    /// Silently declining to test someone's real photos would be the worse bug.
    func testUserContentThatMerelyResemblesOursIsStillVerified() {
        for p in ["enterspace/photo.jpg",              // no leading dot
                  ".enterspace-backup/photo.jpg",      // not an exact component
                  "My .enterspace notes/x.txt",
                  "Archive/pbsdb.sqlite",              // no leading dot
                  "Documents/notes-about-pbsdb.md"] {
            XCTAssertFalse(BackupVerification.isNotWorthVerifying(p), "should verify: \(p)")
        }
    }
}
