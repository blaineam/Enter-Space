//
//  RestoreVerificationTests.swift
//  EnterSpaceTests
//
//  After Time Portal restores a file, RestoreService.verifyRestored decides
//  whether to tell the user "restored" — a missing file, a short file or a
//  checksum mismatch must never be reported as verified. Local snapshot
//  discovery decides which dated backup folders Time Portal can offer at all.
//  Local paths only (temp dirs); remote verification needs the rclone RC.
//

import XCTest
import CryptoKit
@testable import EnterSpace

final class RestoreVerificationTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func isVerified(_ o: RestoreService.VerificationOutcome) -> Bool {
        if case .verified = o { return true }; return false
    }

    private func isMismatch(_ o: RestoreService.VerificationOutcome) -> Bool {
        if case .mismatch = o { return true }; return false
    }

    func testLocalRestoreVerificationBySizeAndHash() async throws {
        let body = Data("restored contents\n".utf8)
        let file = dir.appendingPathComponent("doc.txt")
        try body.write(to: file)
        let md5 = Insecure.MD5.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let sha256 = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let svc = RestoreService.shared

        var o = await svc.verifyRestored(fs: file.path, expectedSize: Int64(body.count))
        XCTAssertTrue(isVerified(o), "size match with no hash to compare")

        o = await svc.verifyRestored(fs: file.path, expectedSize: Int64(body.count), expectedHash: md5.uppercased(), hashKind: "MD5")
        XCTAssertTrue(isVerified(o), "hash compare is case-insensitive")

        o = await svc.verifyRestored(fs: file.path, expectedSize: Int64(body.count), expectedHash: sha256, hashKind: "sha256")
        XCTAssertTrue(isVerified(o))

        o = await svc.verifyRestored(fs: file.path, expectedSize: Int64(body.count), expectedHash: md5, hashKind: "sha256")
        XCTAssertTrue(isMismatch(o), "an MD5 presented as SHA-256 must not pass")

        o = await svc.verifyRestored(fs: file.path, expectedSize: Int64(body.count) + 1)
        XCTAssertTrue(isMismatch(o), "short restore is a mismatch")

        o = await svc.verifyRestored(fs: dir.appendingPathComponent("missing.txt").path, expectedSize: 1)
        XCTAssertTrue(isMismatch(o))
    }

    func testLocalSnapshotsAreDatedDirectoriesNewestFirst() async throws {
        let fm = FileManager.default
        for name in ["2026-01-02_03-04-05", "2025-12-31_23-59-59", "2026-03-01_00-00-00", "not-a-date", ".DS_Store_dir"] {
            try fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try Data().write(to: dir.appendingPathComponent("2026-04-01_00-00-00")) // a FILE with a date name

        let snaps = await VersionDiscoveryService.listLocalBackupSnapshots(
            basePath: dir.path, dateFormat: "yyyy-MM-dd_HH-mm-ss", source: .remoteVersioning(remoteName: "local"))
        XCTAssertEqual(snaps.map { ($0.path as NSString).lastPathComponent },
                       ["2026-03-01_00-00-00", "2026-01-02_03-04-05", "2025-12-31_23-59-59"])

        let none = await VersionDiscoveryService.listLocalBackupSnapshots(
            basePath: dir.appendingPathComponent("nope").path, dateFormat: "", source: .remoteVersioning(remoteName: "local"))
        XCTAssertTrue(none.isEmpty)
    }
}
