//
//  BackupCatalogScaleTests.swift
//  EnterSpaceTests
//
//  Measurement harness, not a gate: builds a large SYNTHETIC catalog (never the
//  owner's real one) and reports how long retention takes and how much memory
//  the process holds while it runs. It only runs when `/tmp/es-scale.json`
//  exists on the machine running the tests (the Hank guest), e.g.
//      {"syncs": 3, "runs": 20, "entries": 30000}
//  and prints `SCALE …` lines for the report.
//

import XCTest
import SQLite3
import Darwin
@testable import EnterSpace

final class BackupCatalogScaleTests: XCTestCase {

    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "scale-test-password" }
    private let day0 = Date(timeIntervalSince1970: 1_770_000_000)

    /// Current physical footprint (what Activity Monitor calls Memory) in MB.
    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    private func peakRSSMB() -> Double {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1_048_576          // bytes on macOS
    }

    private func sqliteMB() -> Double { Double(sqlite3_memory_used()) / 1_048_576 }

    private func cpuSeconds() -> Double {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return s(usage.ru_utime) + s(usage.ru_stime)
    }

    func testScaleReport() throws {
        guard let data = FileManager.default.contents(atPath: "/tmp/es-scale.json"),
              let cfg = try? JSONSerialization.jsonObject(with: data) as? [String: Int] else {
            throw XCTSkip("no /tmp/es-scale.json — measurement harness only")
        }
        let syncs = cfg["syncs"] ?? 2, runs = cfg["runs"] ?? 10, entries = cfg["entries"] ?? 10_000
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let catalog = try BackupCatalog(at: dir.appendingPathComponent("c.sqlite"), kekSource: kek)

        print("SCALE config syncs=\(syncs) runs=\(runs) entries=\(entries)")
        let buildStart = Date()
        for s in 0..<syncs {
            let syncID = UUID()
            for r in 0..<runs {
                // A tree that is mostly the same each run, with a little churn:
                // the shape the real catalog has.
                let live = (0..<entries).map { i -> BackupManifest.Entry in
                    let churn = i % 50 == 0
                    return BackupManifest.Entry(
                        path: "area\(i % 40)/folder\(i % 997)/file-\(churn ? i + r * entries : i).dat",
                        size: Int64(i), modTime: day0.addingTimeInterval(churn ? Double(r) : 0),
                        presence: .present)
                }
                let m = BackupManifest(
                    runID: UUID(), syncID: syncID, syncName: "Scale \(s)",
                    startedAt: day0.addingTimeInterval(Double(r) * 86_400),
                    finishedAt: day0.addingTimeInterval(Double(r) * 86_400 + 3_600),
                    sourceFs: "/Users/me", destinationFs: "b2:Backup",
                    backupDirFs: nil, outcome: .completed,
                    stats: BackupManifest.Stats(filesTransferred: 1),
                    versionedEntries: [], liveEntries: live, treeCoverage: .full)
                XCTAssertTrue(catalog.record(m))
            }
        }
        let report = catalog.storageReport()
        print("SCALE built in \(String(format: "%.1f", Date().timeIntervalSince(buildStart)))s: runs=\(report.runs) rows=\(report.entries) dbMB=\(report.bytes / 1_048_576) footprintMB=\(String(format: "%.0f", footprintMB())) sqliteMB=\(String(format: "%.1f", sqliteMB())) peakRSSMB=\(String(format: "%.0f", peakRSSMB()))")

        for pass in 1...2 {
            let cpu0 = cpuSeconds(), t0 = Date(), fp0 = footprintMB()
            let outcome = catalog.enforceRetention(now: day0.addingTimeInterval(400 * 86_400))
            let wall = Date().timeIntervalSince(t0)
            print("SCALE retention pass \(pass): wall=\(String(format: "%.2f", wall))s cpu=\(String(format: "%.2f", cpuSeconds() - cpu0))s footprintMB \(String(format: "%.0f", fp0)) -> \(String(format: "%.0f", footprintMB())) sqliteMB=\(String(format: "%.1f", sqliteMB())) peakRSSMB=\(String(format: "%.0f", peakRSSMB())) \(outcome.summary)")
        }
    }
}
