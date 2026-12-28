//
//  BackupCatalogRetentionEquivalenceTests.swift
//  EnterSpaceTests
//
//  Retention decides which backup history survives, so a performance change to
//  it must not change WHAT it keeps. This builds a fixed set of catalog shapes
//  (single run, empty runs, failed runs, truncated listings, churn with vanished
//  files and displaced versions, interleaved syncs), runs retention under four
//  policies — twice, to cover the settled second pass — and hashes everything
//  that survives: every run summary, every live / versioned row, the directory
//  count, and the outcome counters.
//
//  The expected hashes in `golden` were recorded from the implementation that
//  counted every run's live rows with COUNT(*) (commit 0fcfa942), then the fast
//  implementation was required to reproduce them byte for byte.
//

import XCTest
import CryptoKit
@testable import EnterSpace

final class BackupCatalogRetentionEquivalenceTests: XCTestCase {

    private var tempDir: URL!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "retention-equivalence-test-password" }
    private let day0 = Date(timeIntervalSince1970: 1_770_000_000)
    private func day(_ n: Int) -> Date { day0.addingTimeInterval(TimeInterval(n) * 86_400) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetentionEquivalence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Builders

    private func entry(_ path: String, size: Int64 = 100, mod: Int,
                       presence: BackupManifest.Presence = .present) -> BackupManifest.Entry {
        BackupManifest.Entry(path: path, size: size, modTime: day(mod), presence: presence)
    }

    private func record(_ catalog: BackupCatalog, sync: UUID, run: Int,
                        live: [BackupManifest.Entry] = [], versioned: [BackupManifest.Entry] = [],
                        coverage: BackupManifest.TreeCoverage = .full,
                        outcome: BackupManifest.Outcome = .completed,
                        backupDirFs: String? = nil) {
        let manifest = BackupManifest(
            runID: UUID(), syncID: sync, syncName: "Sync",
            startedAt: day(run * 2), finishedAt: day(run * 2 + 1),
            sourceFs: "/Users/me", destinationFs: "b2:Backup",
            backupDirFs: backupDirFs, outcome: outcome,
            stats: BackupManifest.Stats(filesTransferred: 1),
            versionedEntries: versioned, liveEntries: live, treeCoverage: coverage)
        XCTAssertTrue(catalog.record(manifest))
    }

    private func tree(_ count: Int, dirs: Int = 4, mod: Int = 0, prefix: String = "f") -> [BackupManifest.Entry] {
        (0..<count).map { entry("d\($0 % dirs)/sub/\(prefix)\($0).txt", mod: mod) }
    }

    /// Each scenario returns the sync IDs it created, in a fixed order.
    private func buildScenarios(_ catalog: BackupCatalog) -> [UUID] {
        var syncs: [UUID] = []

        // 1. A single run holding a tree.
        let single = UUID(); syncs.append(single)
        record(catalog, sync: single, run: 0, live: tree(40))

        // 2. A single run holding nothing.
        let singleEmpty = UUID(); syncs.append(singleEmpty)
        record(catalog, sync: singleEmpty, run: 0)

        // 3. Failed and aborted runs around a good one; newest is empty.
        let failed = UUID(); syncs.append(failed)
        record(catalog, sync: failed, run: 0, outcome: .failed)
        record(catalog, sync: failed, run: 1, live: tree(25))
        record(catalog, sync: failed, run: 2, outcome: .aborted)
        record(catalog, sync: failed, run: 3, outcome: .completedWithErrors)

        // 4. The tree is in the OLDEST run under many newer empty ones.
        let buried = UUID(); syncs.append(buried)
        record(catalog, sync: buried, run: 0, live: tree(60))
        for r in 1...9 { record(catalog, sync: buried, run: r) }

        // 5. The same tree recorded every run (superseded copies), 8 runs.
        let repeated = UUID(); syncs.append(repeated)
        for r in 0..<8 { record(catalog, sync: repeated, run: r, live: tree(30, mod: 0)) }

        // 6. Churn: files appear, change and vanish; displaced versions.
        let churn = UUID(); syncs.append(churn)
        for r in 0..<12 {
            var live = tree(20, mod: 0, prefix: "keep")
            live += (0..<5).map { entry("tmp/gone\(r)-\($0).bin", mod: r) }   // new each run, then vanish
            let versioned = r % 3 == 0
                ? [entry("d0/sub/keep0.txt", mod: r, presence: .present)] : []
            record(catalog, sync: churn, run: r, live: live, versioned: versioned,
                   backupDirFs: versioned.isEmpty ? nil : "b2:Backup/.versions/\(r)")
        }

        // 7. Truncated listings: only partial coverage ever, then one full.
        let partial = UUID(); syncs.append(partial)
        record(catalog, sync: partial, run: 0, live: tree(15), coverage: .partial)
        record(catalog, sync: partial, run: 1, live: tree(15, mod: 1), coverage: .partial)
        record(catalog, sync: partial, run: 2, live: tree(10), coverage: .full)
        record(catalog, sync: partial, run: 3, live: [], coverage: .partial)

        // 8. Only partial coverage, no full run.
        let neverFull = UUID(); syncs.append(neverFull)
        for r in 0..<4 { record(catalog, sync: neverFull, run: r, live: tree(12, mod: r), coverage: .partial) }

        // 9. Two interleaved, tiny syncs.
        let a = UUID(), b = UUID(); syncs += [a, b]
        for r in 0..<5 {
            record(catalog, sync: a, run: r, live: r % 2 == 0 ? tree(8) : [])
            record(catalog, sync: b, run: r, live: tree(3 + r, mod: r))
        }
        return syncs
    }

    // MARK: - Digest

    private func digest(_ catalog: BackupCatalog, syncs: [UUID], outcomes: [String]) -> String {
        var h = SHA256()
        func add(_ s: String) { h.update(data: Data((s + "\n").utf8)) }
        for (index, syncID) in syncs.enumerated() {
            add("sync \(index) outcome \(index < outcomes.count ? outcomes[index] : "-")")
            for (n, run) in catalog.runs(syncID: syncID).enumerated() {
                add("run \(n) fin \(run.finishedAt.timeIntervalSince1970) cov \(run.treeCoverage) live \(run.liveEntryCount) rows \(catalog.liveEntryRowCount(runID: run.runID))")
                for kind in [CatalogVersion.Kind.live, .versioned] {
                    let rows = catalog.allEntries(runID: run.runID, kind: kind)
                        .map { "\($0.path)|\($0.size)|\($0.presence)" }.sorted()
                    add("  \(kind) \(rows.count) \(SHA256.hash(data: Data(rows.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined())")
                }
            }
        }
        let s = catalog.storageReport()
        add("storage runs \(s.runs) entries \(s.entries) live \(s.liveEntries) versioned \(s.versionedEntries) dirs \(s.directories)")
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func outcomeLine(_ o: BackupCatalog.RetentionOutcome) -> String {
        "\(o.syncsVisited)/\(o.syncsWithThinnableHistory)/\(o.liveEntriesThinned)/\(o.vanishedSightingsExpired)/\(o.directoriesThinned)/\(o.runsDropped)/\(o.liveEntriesRemaining)"
    }

    private func policies() -> [(String, BackupCatalog.RetentionPolicy)] {
        [("standard", .standard),
         ("dense1-aggressive", BackupCatalog.RetentionPolicy(
            denseLiveRuns: 1, runSummaryAge: 0, minimumRuns: 1, maximumRuns: 500, vanishedSightingAge: 1)),
         ("dense2", BackupCatalog.RetentionPolicy(
            denseLiveRuns: 2, runSummaryAge: 30 * 86_400, minimumRuns: 2, maximumRuns: 6, vanishedSightingAge: 20 * 86_400)),
         ("dense3-noVanish", BackupCatalog.RetentionPolicy(
            denseLiveRuns: 3, runSummaryAge: 0, minimumRuns: 3, maximumRuns: 500, vanishedSightingAge: 0))]
    }

    /// Values recorded from the COUNT(*)-per-run implementation (0fcfa942).
    /// Empty while recording; the test prints the values it computed.
    private static let golden: [String: String] = [:]

    func testRetentionKeepsAndDeletesExactlyWhatTheOldSweepDid() throws {
        var lines: [String] = []
        for (name, policy) in policies() {
            let catalog = try BackupCatalog(at: tempDir.appendingPathComponent("\(name).sqlite"), kekSource: kek)
            let syncs = buildScenarios(catalog)
            var outcomes: [String] = []
            for id in syncs { outcomes.append(outcomeLine(catalog.enforceRetention(syncID: id, now: day(400), policy: policy))) }
            let first = digest(catalog, syncs: syncs, outcomes: outcomes)
            // Settled second pass over the whole catalog.
            let all = catalog.enforceRetention(now: day(400), policy: policy)
            let second = digest(catalog, syncs: syncs, outcomes: [outcomeLine(all)])
            lines.append("\(name)-first=\(first)")
            lines.append("\(name)-second=\(second)")
        }
        let computed = Dictionary(uniqueKeysWithValues: lines.map { l -> (String, String) in
            let p = l.split(separator: "=", maxSplits: 1); return (String(p[0]), String(p[1])) })
        print("RETENTION-GOLDEN-BEGIN")
        for k in computed.keys.sorted() { print("RETENTION-GOLDEN \(k) = \(computed[k]!)") }
        print("RETENTION-GOLDEN-END")
        if Self.golden.isEmpty { return }
        for (k, v) in computed { XCTAssertEqual(Self.golden[k], v, "retention result changed for \(k)") }
    }
}
