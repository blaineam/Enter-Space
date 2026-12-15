//
//  SecureDropManagerTests.swift
//  EnterSpaceTests
//
//  Secure Drop (zip -> rclone crypt -> upload -> public link) against the
//  hermetic harness. `qa_local:` is a plain alias onto a temp directory, which
//  cannot mint public links, so a full create always ends in the link step -
//  that failure is the point: it proves every earlier stage really ran (the
//  encrypted zip and the decryptor page are on the "remote"), that the
//  temporary crypt remote is deleted again, and that nothing is recorded for
//  cleanup when the drop did not complete. The entry store is a throwaway
//  UserDefaults suite.
//

import XCTest
@testable import EnterSpace

final class SecureDropStatusTests: XCTestCase {

    func testProgressIsMonotonicAcrossTheHappyPath() {
        let order: [SecureDropStatus] = [.idle, .preparingSource, .creatingCryptRemote, .encrypting,
                                         .uploadingDecryptor, .generatingLink, .cleaningUp, .completed(link: "l")]
        let progress = order.map(\.progress)
        XCTAssertEqual(progress, progress.sorted())
        XCTAssertEqual(progress.first, 0)
        XCTAssertEqual(progress.last, 1)
        XCTAssertEqual(SecureDropStatus.failed(message: "x").progress, 0)
    }

    func testInProgressOnlyForTheWorkingStates() {
        XCTAssertFalse(SecureDropStatus.idle.isInProgress)
        XCTAssertFalse(SecureDropStatus.completed(link: "l").isInProgress)
        XCTAssertFalse(SecureDropStatus.failed(message: "m").isInProgress)
        for s in [SecureDropStatus.preparingSource, .creatingCryptRemote, .encrypting, .uploadingDecryptor, .generatingLink, .cleaningUp] {
            XCTAssertTrue(s.isInProgress, "\(s)")
            XCTAssertFalse(s.displayText.isEmpty)
        }
    }

    func testDisplayText() {
        XCTAssertEqual(SecureDropStatus.idle.displayText, "")
        XCTAssertEqual(SecureDropStatus.completed(link: "x").displayText, "Secure Drop created!")
        XCTAssertEqual(SecureDropStatus.failed(message: "nope").displayText, "Error: nope")
        XCTAssertEqual(SecureDropStatus.completed(link: "a"), .completed(link: "a"))
        XCTAssertNotEqual(SecureDropStatus.completed(link: "a"), .completed(link: "b"))
    }

    func testEntryExpiry() {
        func entry(_ expires: TimeInterval) -> SecureDropEntry {
            SecureDropEntry(id: UUID(), remote: "r", dropFolderPath: "p", createdAt: Date(),
                            expiresAt: Date().addingTimeInterval(expires), originalFileName: "f", publicLink: nil)
        }
        XCTAssertFalse(entry(60).isExpired)
        XCTAssertTrue(entry(-60).isExpired)
    }
}

final class SecureDropManagerTests: HermeticRCTestCase {

    private var suite = ""
    private var defaults: UserDefaults!
    private var folder = ""
    private var source: URL!

    override func setUp() async throws {
        try await super.setUp()
        suite = "SecureDropManagerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        folder = harness.uniqueFolder(name)
        source = harness.scratchDir.appendingPathComponent("drop-src-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        harness.resetConfigFile()
    }

    override func tearDown() async throws {
        // setUp skips before these exist when the harness is unavailable; tearDown still runs.
        defaults?.removePersistentDomain(forName: suite)
        if let source { try? FileManager.default.removeItem(at: source) }
        harness.resetConfigFile()
        try await super.tearDown()
    }

    @MainActor private func manager() -> SecureDropManager { SecureDropManager(defaults: defaults) }

    private func remotes() async throws -> [String] {
        let out = try await harness.rc("config/listremotes")
        return (out["remotes"] as? [String]) ?? []
    }

    // MARK: - Storage + cleanup

    @MainActor
    func testEntriesStartEmptyAndSurviveACorruptStore() {
        let m = manager()
        XCTAssertTrue(m.getAllEntries().isEmpty)
        defaults.set(Data("junk".utf8), forKey: "SecureDropEntries")
        XCTAssertTrue(m.getAllEntries().isEmpty)
    }

    @MainActor
    func testCleanupPurgesExpiredDropFoldersAndKeepsLiveOnes() async throws {
        let dead = "\(folder)/dead", live = "\(folder)/live"
        try harness.writeLocal("\(dead)/x.bin", "x")
        try harness.writeLocal("\(live)/y.bin", "y")
        func entry(_ path: String, _ expires: TimeInterval) -> SecureDropEntry {
            SecureDropEntry(id: UUID(), remote: "qa_local", dropFolderPath: path, createdAt: Date(),
                            expiresAt: Date().addingTimeInterval(expires), originalFileName: "f", publicLink: nil)
        }
        let seeded = [entry(dead, -3600), entry(live, 3600)]
        defaults.set(try JSONEncoder().encode(seeded), forKey: "SecureDropEntries")
        let m = manager()
        m.cleanupExpiredDrops()
        XCTAssertEqual(m.getAllEntries().map(\.dropFolderPath), [live], "expired entry forgotten immediately")
        // The purge itself is a fire-and-forget RC call; wait for its effect.
        let gone = NSPredicate { [harness] _, _ in !harness.localExists(dead) }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: gone, object: nil)], timeout: 20)
        XCTAssertTrue(harness.localExists("\(live)/y.bin"))
    }

    @MainActor
    func testCleanupWithNothingExpiredIsANoOp() {
        let m = manager()
        m.cleanupExpiredDrops()
        XCTAssertTrue(m.getAllEntries().isEmpty)
        XCTAssertEqual(m.status, .idle)
    }

    // MARK: - Create from a local file

    @MainActor
    func testCreateFromLocalUploadsEncryptedZipThenFailsAtTheLinkAndCleansUp() async throws {
        let file = source.appendingPathComponent("secret.txt")
        try Data("top secret".utf8).write(to: file)
        let m = manager()
        do {
            _ = try await m.createSecureDropFromLocal(localURL: file, isDirectory: false,
                                                      destRemote: "qa_local", destPath: folder, password: "pw-\(UUID().uuidString.prefix(6))")
            XCTFail("an alias remote cannot mint a public link")
        } catch {
            guard case .failed(let message) = m.status else { return XCTFail("status \(m.status)") }
            XCTAssertFalse(message.isEmpty)
            XCTAssertEqual(m.status.displayText, "Error: \(message)")
        }
        let drops = try await harness.names("qa_local:", folder)
        XCTAssertEqual(drops.count, 1, "one secure-drop-xxxxxxxx folder: \(drops)")
        let drop = try XCTUnwrap(drops.first)
        XCTAssertTrue(drop.hasPrefix("secure-drop-"))
        let inside = try await harness.names("qa_local:", "\(folder)/\(drop)")
        XCTAssertEqual(inside.filter { $0 != "decrypt.html" }.count, 1, "exactly the encrypted zip: \(inside)")
        XCTAssertFalse(inside.contains { $0.hasSuffix(".zip") }, "file names are encrypted, not 'secret.txt.zip'")
        if Bundle.main.url(forResource: "decrypt", withExtension: "html") != nil {
            XCTAssertTrue(inside.contains("decrypt.html"), "the decryptor page ships next to the ciphertext")
        }
        let leftoverRemotes = try await remotes().filter { $0.contains("secure-drop-crypt") }
        XCTAssertTrue(leftoverRemotes.isEmpty, "temporary crypt remote must be deleted: \(leftoverRemotes)")
        XCTAssertTrue(m.getAllEntries().isEmpty, "an incomplete drop is not tracked for cleanup")
    }

    @MainActor
    func testCreateFromLocalFolderStagesAndZipsIt() async throws {
        let dir = source.appendingPathComponent("album", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: dir.appendingPathComponent("one.txt"))
        try Data("2".utf8).write(to: dir.appendingPathComponent("two.txt"))
        let m = manager()
        do {
            _ = try await m.createSecureDropFromLocal(localURL: dir, isDirectory: true,
                                                      destRemote: "qa_local", destPath: "", password: "pw")
            XCTFail("no public link on an alias remote")
        } catch {
            XCTAssertTrue({ if case .failed = m.status { return true } else { return false } }())
        }
        // destPath "" puts the drop folder at the remote root; sweep it.
        let top = try await harness.names("qa_local:", "").filter { $0.hasPrefix("secure-drop-") }
        XCTAssertEqual(top.count, 1)
        for name in top { try? FileManager.default.removeItem(at: harness.localDir.appendingPathComponent(name)) }
    }

    @MainActor
    func testCreateFromLocalWithAMissingSourceFailsBeforeAnyUpload() async throws {
        let m = manager()
        do {
            _ = try await m.createSecureDropFromLocal(localURL: source.appendingPathComponent("nope.txt"), isDirectory: false,
                                                      destRemote: "qa_local", destPath: folder, password: "pw")
            XCTFail("missing source must throw")
        } catch {
            guard case .failed = m.status else { return XCTFail("status \(m.status)") }
        }
        let made = (try? await harness.names("qa_local:", folder)) ?? []
        XCTAssertTrue(made.isEmpty, "nothing was uploaded: \(made)")
    }

    // MARK: - Create from a remote source

    @MainActor
    func testCreateFromRemoteFileDownloadsThenFailsAtTheLink() async throws {
        try harness.writeLocal("\(folder)/src/report.txt", "quarterly")
        let m = manager()
        do {
            _ = try await m.createSecureDrop(sourceRemote: "qa_local", sourcePath: "/\(folder)/src/report.txt", sourceIsDir: false,
                                             destRemote: "qa_other", destPath: folder, password: "pw")
            XCTFail("no public link on an alias remote")
        } catch {
            guard case .failed = m.status else { return XCTFail("status \(m.status)") }
        }
        let drops = try await harness.names("qa_other:", folder)
        XCTAssertEqual(drops.count, 1, "\(drops)")
        let leftover = try await remotes().filter { $0.contains("secure-drop-crypt") }
        XCTAssertTrue(leftover.isEmpty)
        try? FileManager.default.removeItem(at: harness.otherDir.appendingPathComponent(folder))
    }

    @MainActor
    func testCreateFromRemoteFolder() async throws {
        try harness.writeLocal("\(folder)/tree/a.txt", "a")
        try harness.writeLocal("\(folder)/tree/sub/b.txt", "b")
        let m = manager()
        do {
            _ = try await m.createSecureDrop(sourceRemote: "qa_local", sourcePath: "\(folder)/tree", sourceIsDir: true,
                                             destRemote: "qa_other", destPath: "", password: "pw")
            XCTFail("no public link on an alias remote")
        } catch {
            guard case .failed = m.status else { return XCTFail("status \(m.status)") }
        }
        let top = try await harness.names("qa_other:", "").filter { $0.hasPrefix("secure-drop-") }
        XCTAssertEqual(top.count, 1)
        for name in top { try? FileManager.default.removeItem(at: harness.otherDir.appendingPathComponent(name)) }
    }

    @MainActor
    func testCreateFromRemoteWithMissingSourceReportsTheRCError() async {
        let m = manager()
        do {
            _ = try await m.createSecureDrop(sourceRemote: "qa_local", sourcePath: "\(folder)/absent.txt", sourceIsDir: false,
                                             destRemote: "qa_other", destPath: folder, password: "pw")
            XCTFail("missing source must throw")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("operations/copyfile"), error.localizedDescription)
            guard case .failed = m.status else { return XCTFail("status \(m.status)") }
        }
    }
}
