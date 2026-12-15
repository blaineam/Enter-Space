//
//  OfflinePinTests.swift
//  EnterSpaceTests
//
//  Offline folder pinning ("Keep Offline"):
//  - pin registry CRUD + persistence across reopen, encrypted at rest,
//  - mirror container encryption round-trip (single + multi-chunk +
//    empty files), no plaintext on disk, remove + purge-on-unpin,
//  - reconciliation planning (added / changed / removed, modify-window
//    tolerance for 1-second-precision backends),
//  - full engine sync against a mocked OfflineRemoteInterface (never
//    touches the network or the rclone RC server),
//  - Spotlight policy interplay: a pinned folder on an encrypted remote
//    is NOT indexable by default — the existing
//    SpotlightIndexPolicy.shouldIndex gate stays authoritative.
//
//  Everything runs in per-test temp directories with a fixed-string
//  KEK provider, so no Keychain, no app-group container, no network.
//

import XCTest
@testable import EnterSpace

/// Test-only convenience: decrypt a mirrored file fully into memory for
/// fixture-sized assertions. Deliberately NOT in the production store —
/// accumulating a whole decrypted file into one Data is a multi-GB landmine
/// there; production reads stream via `streamDecrypted` /
/// `decryptToTemporaryFile`. (Also used by RealRcloneRemoteTests.)
extension OfflineMirrorStore {
    func readFileData(relPath: String) throws -> Data {
        var out = Data()
        try streamDecrypted(relPath: relPath) { out.append($0) }
        return out
    }
}

final class OfflinePinTests: XCTestCase {

    private var tempDir: URL!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "offline-pin-test-password" }

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflinePinTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeRegistry() throws -> OfflinePinStore {
        try OfflinePinStore(at: tempDir.appendingPathComponent("pins.sqlite"), kekSource: kek)
    }

    private func makeMirror(pinId: UUID = UUID()) throws -> OfflineMirrorStore {
        try OfflineMirrorStore(pinId: pinId, base: tempDir.appendingPathComponent("mirrors"), kekSource: kek)
    }

    private func entry(_ relPath: String, size: Int64 = 0, modTime: String = "2026-06-11T10:00:00Z") -> OfflineMirrorEntry {
        OfflineMirrorEntry(relPath: relPath, size: size, modTime: modTime, mimeType: "application/octet-stream")
    }

    private func remoteEntry(_ relPath: String, size: Int64, modTime: String = "2026-06-11T10:00:00Z", isDir: Bool = false) -> OfflineRemoteEntry {
        OfflineRemoteEntry(relPath: relPath, size: size, modTime: modTime, isDir: isDir)
    }

    // MARK: - Offline listing (browse with no connection)

    /// A nested pin must be reachable by walking DOWN from the remote
    /// root offline: every ancestor folder lists the next component.
    func testOfflineListingSynthesizesAncestorsOfNestedPin() {
        let pin = OfflinePin(remote: "Drive", path: "Documents/Work/Reports")
        let beneath: [(pin: OfflinePin, singleFile: OfflineMirrorEntry?)] = [(pin, nil)]

        let root = OfflinePinManager.offlineListing(folderPath: "/", covering: nil, beneath: beneath)
        XCTAssertEqual(root?.map(\.path), ["Documents"])
        XCTAssertEqual(root?.first?.isDir, true)

        let docs = OfflinePinManager.offlineListing(folderPath: "/Documents", covering: nil, beneath: beneath)
        XCTAssertEqual(docs?.map(\.path), ["Documents/Work"])

        let work = OfflinePinManager.offlineListing(folderPath: "Documents/Work/", covering: nil, beneath: beneath)
        XCTAssertEqual(work?.map(\.path), ["Documents/Work/Reports"])
        XCTAssertEqual(work?.first?.name, "Reports")

        // A sibling folder with no pin under it has nothing offline, and a
        // name that merely shares a prefix is not an ancestor.
        XCTAssertNil(OfflinePinManager.offlineListing(folderPath: "Photos", covering: nil, beneath: beneath))
        XCTAssertNil(OfflinePinManager.offlineListing(folderPath: "Doc", covering: nil, beneath: beneath))
    }

    func testOfflineListingInsidePinListsFilesAndNestedFolders() {
        let pin = OfflinePin(remote: "Drive", path: "Documents/Reports")
        let entries = [entry("q1.pdf", size: 10), entry("2026/q2.pdf", size: 20), entry("2026/deep/q3.pdf", size: 30)]

        let top = OfflinePinManager.offlineListing(folderPath: "Documents/Reports", covering: (pin, entries), beneath: [])
        XCTAssertEqual(top?.map(\.path), ["Documents/Reports/2026", "Documents/Reports/q1.pdf"])
        XCTAssertEqual(top?.map(\.isDir), [true, false])

        let nested = OfflinePinManager.offlineListing(folderPath: "Documents/Reports/2026", covering: (pin, entries), beneath: [])
        XCTAssertEqual(nested?.map(\.path), ["Documents/Reports/2026/deep", "Documents/Reports/2026/q2.pdf"])
        XCTAssertEqual(nested?.last?.size, 20)
    }

    /// Several pins under one ancestor merge, a covering pin's content
    /// and a nested pin don't duplicate, and a single-file pin shows as
    /// a FILE in its parent folder.
    func testOfflineListingMergesPinsAndShowsSingleFilePinAsFile() {
        let reports = OfflinePin(remote: "Drive", path: "Documents/Reports")
        let photos = OfflinePin(remote: "Drive", path: "Photos/2026")
        let filePin = OfflinePin(remote: "Drive", path: "Documents/taxes.pdf")
        let fileEntry = entry("taxes.pdf", size: 99)
        let beneath: [(pin: OfflinePin, singleFile: OfflineMirrorEntry?)] =
            [(reports, nil), (photos, nil), (filePin, fileEntry)]

        let root = OfflinePinManager.offlineListing(folderPath: "", covering: nil, beneath: beneath)
        XCTAssertEqual(root?.map(\.path), ["Documents", "Photos"])

        let docs = OfflinePinManager.offlineListing(folderPath: "Documents", covering: nil, beneath: beneath)
        XCTAssertEqual(docs?.map(\.path), ["Documents/Reports", "Documents/taxes.pdf"])
        XCTAssertEqual(docs?.map(\.isDir), [true, false])
        XCTAssertEqual(docs?.last?.size, 99)

        // Covering pin "Documents" already mirrors Reports/…; the nested
        // Reports pin must not add a second "Reports" row.
        let documents = OfflinePin(remote: "Drive", path: "Documents")
        let merged = OfflinePinManager.offlineListing(
            folderPath: "Documents",
            covering: (documents, [entry("Reports/q1.pdf"), entry("notes.txt")]),
            beneath: [(reports, nil)])
        XCTAssertEqual(merged?.map(\.path), ["Documents/Reports", "Documents/notes.txt"])
    }

    func testIsStrictlyBeneath() {
        let pin = OfflinePin(remote: "Drive", path: "Documents/Reports")
        XCTAssertTrue(pin.isStrictlyBeneath(folder: ""))
        XCTAssertTrue(pin.isStrictlyBeneath(folder: "Documents"))
        XCTAssertFalse(pin.isStrictlyBeneath(folder: "Documents/Reports"))
        XCTAssertFalse(pin.isStrictlyBeneath(folder: "Doc"))
        XCTAssertFalse(OfflinePin(remote: "Drive", path: "").isStrictlyBeneath(folder: ""))
    }

    /// A single-file pin's file is fetched at the pin path itself. Asking for
    /// "<file>/<file>" found nothing on any remote, so a file kept offline on
    /// its own never downloaded.
    func testSingleFilePinDownloadsThePinPathItself() {
        XCTAssertTrue(RcloneOfflineRemote.mayBeSingleFilePin(pinPath: "Music/LP/01.m4a", relPath: "01.m4a"))
        XCTAssertFalse(RcloneOfflineRemote.mayBeSingleFilePin(pinPath: "Music/LP", relPath: "01.m4a"))
        XCTAssertFalse(RcloneOfflineRemote.mayBeSingleFilePin(pinPath: "Music/LP", relPath: "LP/LP"), "nested, not the pin itself")
        XCTAssertFalse(RcloneOfflineRemote.mayBeSingleFilePin(pinPath: "", relPath: "01.m4a"))
        XCTAssertEqual(RcloneOfflineRemote.downloadPath(pinPath: "Music/LP/01.m4a", relPath: "01.m4a", pinIsFile: true),
                       "Music/LP/01.m4a")
        // A folder that happens to hold a file of its own name is still a folder.
        XCTAssertEqual(RcloneOfflineRemote.downloadPath(pinPath: "Music/LP", relPath: "LP", pinIsFile: false), "Music/LP/LP")
        XCTAssertEqual(RcloneOfflineRemote.downloadPath(pinPath: "", relPath: "a/b.mp3", pinIsFile: false), "a/b.mp3")
    }

    /// A single-file pin stores its file under the file's own name while
    /// the pin path maps to the pin root — it must still resolve.
    func testMirrorRelPathResolvesSingleFilePin() {
        let filePin = OfflinePin(remote: "Drive", path: "Documents/taxes.pdf")
        XCTAssertEqual(
            OfflinePinManager.mirrorRelPath(pin: filePin, filePath: "/Documents/taxes.pdf") { $0 == "taxes.pdf" },
            "taxes.pdf")

        let folderPin = OfflinePin(remote: "Drive", path: "Documents")
        XCTAssertEqual(
            OfflinePinManager.mirrorRelPath(pin: folderPin, filePath: "Documents/a/b.txt") { $0 == "a/b.txt" },
            "a/b.txt")
        // The folder itself is not a file, a missing entry is not a copy,
        // and a path outside the pin never resolves.
        XCTAssertNil(OfflinePinManager.mirrorRelPath(pin: folderPin, filePath: "Documents") { _ in false })
        XCTAssertNil(OfflinePinManager.mirrorRelPath(pin: folderPin, filePath: "Documents/gone.txt") { _ in false })
        XCTAssertNil(OfflinePinManager.mirrorRelPath(pin: folderPin, filePath: "Other/x.txt") { _ in true })
    }

    // MARK: - Pin model semantics

    func testPinPathNormalizationAndCoverage() {
        let pin = OfflinePin(remote: "Drive", path: "/Documents/Reports/")
        XCTAssertEqual(pin.path, "Documents/Reports")

        XCTAssertTrue(pin.covers(remote: "Drive", path: "Documents/Reports"))
        XCTAssertTrue(pin.covers(remote: "Drive", path: "/Documents/Reports/2026/q1.pdf"))
        XCTAssertFalse(pin.covers(remote: "Drive", path: "Documents/ReportsOld/file.txt"))
        XCTAssertFalse(pin.covers(remote: "OtherRemote", path: "Documents/Reports"))

        XCTAssertEqual(pin.relativePath(forRemotePath: "Documents/Reports"), "")
        XCTAssertEqual(pin.relativePath(forRemotePath: "Documents/Reports/2026/q1.pdf"), "2026/q1.pdf")
        XCTAssertNil(pin.relativePath(forRemotePath: "Documents/Other"))

        // Whole-remote pin
        let rootPin = OfflinePin(remote: "Drive", path: "")
        XCTAssertTrue(rootPin.covers(remote: "Drive", path: "anything/at/all"))
        XCTAssertEqual(rootPin.relativePath(forRemotePath: "/a/b"), "a/b")
    }

    // MARK: - Registry CRUD

    func testPinRegistryCRUDAndPersistence() throws {
        let registry = try makeRegistry()
        XCTAssertTrue(registry.loadAll().isEmpty)

        var pin = OfflinePin(remote: "Drive", path: "Documents/Reports")
        XCTAssertTrue(registry.upsert(pin))

        var loaded = registry.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].remote, "Drive")
        XCTAssertEqual(loaded[0].path, "Documents/Reports")
        XCTAssertTrue(loaded[0].wifiOnly, "Wi-Fi only must default ON")

        // Update in place (same id → upsert replaces)
        pin.wifiOnly = false
        pin.lastSyncStatus = .upToDate
        pin.fileCount = 42
        XCTAssertTrue(registry.upsert(pin))
        loaded = registry.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertFalse(loaded[0].wifiOnly)
        XCTAssertEqual(loaded[0].lastSyncStatus, .upToDate)
        XCTAssertEqual(loaded[0].fileCount, 42)

        // Second pin + delete first
        let pin2 = OfflinePin(remote: "S3", path: "bucket/photos")
        XCTAssertTrue(registry.upsert(pin2))
        XCTAssertEqual(registry.loadAll().count, 2)
        XCTAssertTrue(registry.delete(id: pin.id))
        loaded = registry.loadAll()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].id, pin2.id)

        // Persistence across close/reopen with the same password
        registry.close()
        let reopened = try makeRegistry()
        let persisted = reopened.loadAll()
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted[0].remote, "S3")
        XCTAssertEqual(persisted[0].path, "bucket/photos")
        reopened.close()
    }

    func testPinRegistryIsEncryptedAtRest() throws {
        let registry = try makeRegistry()
        let secretPath = "Tax-Returns-And-Passwords/2026"
        XCTAssertTrue(registry.upsert(OfflinePin(remote: "SecretRemote", path: secretPath)))
        registry.close()

        let raw = try Data(contentsOf: tempDir.appendingPathComponent("pins.sqlite"))
        XCTAssertNil(raw.range(of: Data("SecretRemote".utf8)),
                     "remote name must not appear in plaintext in the registry file")
        XCTAssertNil(raw.range(of: Data(secretPath.utf8)),
                     "pinned path must not appear in plaintext in the registry file")
    }

    // MARK: - Mirror container

    func testMirrorEncryptionRoundTripSmallFile() throws {
        let mirror = try makeMirror()
        let plaintext = Data("hello offline encrypted world — adiós äöü 🚀".utf8)
        try mirror.storeFile(entry("docs/note.txt", size: Int64(plaintext.count)), data: plaintext)

        XCTAssertEqual(try mirror.readFileData(relPath: "docs/note.txt"), plaintext)
        XCTAssertEqual(mirror.fileCount(), 1)
        XCTAssertEqual(mirror.entries().first?.relPath, "docs/note.txt")

        // Decrypt-to-temp path used by previews
        let tempURL = try mirror.decryptToTemporaryFile(relPath: "docs/note.txt")
        defer { try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent()) }
        XCTAssertEqual(try Data(contentsOf: tempURL), plaintext)
        XCTAssertEqual(tempURL.lastPathComponent, "note.txt")
        mirror.close()
    }

    func testMirrorNeverStoresPlaintextOnDisk() throws {
        let pinId = UUID()
        let mirror = try makeMirror(pinId: pinId)
        // Highly-recognizable plaintext, larger than one AES-GCM block.
        let marker = "TOP-SECRET-MIRROR-PLAINTEXT-MARKER"
        let plaintext = Data(String(repeating: marker, count: 2000).utf8)
        try mirror.storeFile(entry("secret.bin", size: Int64(plaintext.count)), data: plaintext)
        mirror.close()

        // Walk EVERY file in the per-pin mirror directory: index, blobs,
        // WAL sidecars. None may contain the marker.
        let dir = tempDir.appendingPathComponent("mirrors").appendingPathComponent(pinId.uuidString)
        let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey])!
        var checked = 0
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let raw = try Data(contentsOf: url)
            XCTAssertNil(raw.range(of: Data(marker.utf8)),
                         "plaintext leaked into \(url.lastPathComponent)")
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 2, "expected at least index + one blob to be checked")
    }

    func testMirrorMultiChunkAndEmptyFiles() throws {
        let mirror = try makeMirror()

        // > one 4 MiB chunk: 5 MiB of a repeating, position-dependent
        // pattern so chunk reordering/truncation would be caught.
        var big = Data(capacity: 5 * 1024 * 1024)
        var i: UInt32 = 0
        while big.count < 5 * 1024 * 1024 {
            withUnsafeBytes(of: i.bigEndian) { big.append(contentsOf: $0) }
            i += 1
        }
        try mirror.storeFile(entry("big.bin", size: Int64(big.count)), data: big)
        XCTAssertEqual(try mirror.readFileData(relPath: "big.bin"), big)

        // Zero-byte file round-trips
        try mirror.storeFile(entry("empty.txt", size: 0), data: Data())
        XCTAssertEqual(try mirror.readFileData(relPath: "empty.txt"), Data())

        XCTAssertEqual(mirror.fileCount(), 2)
        XCTAssertGreaterThan(mirror.encryptedBytesOnDisk(), Int64(big.count),
                             "encrypted footprint includes per-chunk nonce+tag overhead")
        mirror.close()
    }

    func testMirrorRemoveFileAndOverwrite() throws {
        let mirror = try makeMirror()
        try mirror.storeFile(entry("a.txt", size: 1), data: Data("a".utf8))
        try mirror.storeFile(entry("b.txt", size: 1), data: Data("b".utf8))

        // Overwrite replaces content (changed-file re-download path)
        try mirror.storeFile(entry("a.txt", size: 2, modTime: "2026-06-12T00:00:00Z"), data: Data("A2".utf8))
        XCTAssertEqual(try mirror.readFileData(relPath: "a.txt"), Data("A2".utf8))
        XCTAssertEqual(mirror.fileCount(), 2)

        mirror.removeFile(relPath: "a.txt")
        XCTAssertEqual(mirror.fileCount(), 1)
        XCTAssertThrowsError(try mirror.readFileData(relPath: "a.txt"))
        XCTAssertEqual(try mirror.readFileData(relPath: "b.txt"), Data("b".utf8))
        mirror.close()
    }

    func testPurgeOnUnpinDeletesEverything() throws {
        let pinId = UUID()
        let mirror = try makeMirror(pinId: pinId)
        try mirror.storeFile(entry("keep/me.txt", size: 4), data: Data("data".utf8))
        let dir = mirror.directory
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))

        mirror.purge()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path),
                       "purge must delete the entire per-pin mirror directory")
    }

    // MARK: - Stable-KEK DB open (round-9 root-cause fix, es.offline.pin-bulk-download)

    /// THE round-9 regression test. A registry created by an OLDER build —
    /// whose DEK was wrapped under the rolling app password — must still
    /// open after the switch to a STABLE KEK, under the realistic device
    /// condition "the rolling password is now EMPTY (app locked) or has
    /// CHANGED, but the stable secret + a legacy key are available." The
    /// store transparently re-keys to the stable KEK and the pin data
    /// survives — no manual lock/unlock, which was the unacceptable
    /// workaround.
    func testRegistryOpensUnderStableKEKWhenRollingPasswordEmptyOrChanged() throws {
        let url = tempDir.appendingPathComponent("pins.sqlite")
        let stableSecret = "stable-offline-files-kek-\(UUID().uuidString)"
        let oldRollingPassword = "rolling-pw-from-when-the-pin-was-made"

        // 1. OLD build: registry created with the rolling password as KEK.
        let legacyStore = try OfflinePinStore(
            at: url, kekSource: .rotatingPassword { oldRollingPassword })
        let pin = OfflinePin(remote: "Drive", path: "Documents/Reports")
        XCTAssertTrue(legacyStore.upsert(pin))
        legacyStore.close()

        // 2. NEW build opens the SAME file with the stable source. The
        //    rolling password is now EMPTY (locked) — exactly the device
        //    condition that used to throw dekUnwrapFailed and leave the
        //    registry nil. The legacy provider still surfaces the old
        //    password (keychain history), so the DEK unwraps and re-wraps.
        let rollingNowEmpty = ""
        let reopened = try OfflinePinStore(
            at: url,
            kekSource: .stableWithLegacyFallback(
                stable: stableSecret,
                legacy: { [rollingNowEmpty, oldRollingPassword].filter { !$0.isEmpty } }))
        let loaded = reopened.loadAll()
        XCTAssertEqual(loaded.count, 1, "the pin created under the old rolling password must survive the migration")
        XCTAssertEqual(loaded[0].remote, "Drive")
        XCTAssertEqual(loaded[0].path, "Documents/Reports")
        reopened.close()

        // 3. After migration the DB is wrapped under the STABLE KEK, so a
        //    subsequent open with NO legacy keys at all (rolling password
        //    gone forever) STILL works — this is the durability guarantee
        //    that makes Keep Offline "just work" regardless of unlock state.
        let afterMigration = try OfflinePinStore(
            at: url,
            kekSource: .stableWithLegacyFallback(stable: stableSecret, legacy: { [] }))
        XCTAssertEqual(afterMigration.loadAll().count, 1,
                       "once re-keyed to the stable KEK the DB opens with no legacy key available")
        afterMigration.close()
    }

    /// A fresh registry created directly under the stable source opens and
    /// round-trips with NO password/keychain dependency whatsoever —
    /// proving the open path no longer hinges on the rolling password.
    func testFreshRegistryUnderStableKEKNeedsNoRollingPassword() throws {
        let url = tempDir.appendingPathComponent("fresh.sqlite")
        let stableSecret = "fresh-stable-\(UUID().uuidString)"
        let store = try OfflinePinStore(
            at: url, kekSource: .stableWithLegacyFallback(stable: stableSecret, legacy: { [] }))
        XCTAssertTrue(store.upsert(OfflinePin(remote: "S3", path: "bucket")))
        store.close()
        let reopened = try OfflinePinStore(
            at: url, kekSource: .stableWithLegacyFallback(stable: stableSecret, legacy: { [] }))
        XCTAssertEqual(reopened.loadAll().count, 1)
        reopened.close()
    }

    /// The encrypted mirror container honors the same stable-KEK migration:
    /// a mirror written under the old rolling password keeps decrypting its
    /// blobs after the stable-KEK re-key (the DEK is unchanged, so no blob
    /// re-encryption is needed). This is what lets Sync-to-Watch read the
    /// mirror after the fix without re-downloading anything.
    func testMirrorBlobsSurviveStableKEKMigration() throws {
        let pinId = UUID()
        let base = tempDir.appendingPathComponent("mirrors")
        let stableSecret = "stable-mirror-\(UUID().uuidString)"
        let oldPw = "old-rolling-mirror-pw"
        let plaintext = Data("mirror body that must survive re-key".utf8)

        let oldMirror = try OfflineMirrorStore(
            pinId: pinId, base: base, kekSource: .rotatingPassword { oldPw })
        try oldMirror.storeFile(
            entry("docs/note.txt", size: Int64(plaintext.count)), data: plaintext)
        oldMirror.close()

        let migrated = try OfflineMirrorStore(
            pinId: pinId, base: base,
            kekSource: .stableWithLegacyFallback(stable: stableSecret, legacy: { ["", oldPw] }))
        XCTAssertEqual(try migrated.readFileData(relPath: "docs/note.txt"), plaintext,
                       "mirror blobs must still decrypt after the DEK is re-wrapped under the stable KEK")
        migrated.close()
    }

    // MARK: - Reconciler

    func testReconcilerAddedChangedRemoved() {
        let remote = [
            remoteEntry("unchanged.txt", size: 10),
            remoteEntry("changed-size.txt", size: 99),
            remoteEntry("changed-time.txt", size: 5, modTime: "2026-06-11T12:00:00Z"),
            remoteEntry("added.txt", size: 1),
            remoteEntry("subdir", size: 0, isDir: true), // directories are never downloaded
        ]
        let local = [
            entry("unchanged.txt", size: 10),
            entry("changed-size.txt", size: 50),
            entry("changed-time.txt", size: 5, modTime: "2026-06-11T10:00:00Z"),
            entry("removed.txt", size: 7),
        ]

        let plan = OfflineMirrorReconciler.plan(remoteEntries: remote, localEntries: local)

        XCTAssertEqual(Set(plan.downloads.map(\.relPath)),
                       ["changed-size.txt", "changed-time.txt", "added.txt"])
        XCTAssertEqual(plan.deletions, ["removed.txt"])
        XCTAssertEqual(plan.unchangedCount, 1)
    }

    func testReconcilerModifyWindowTolerance() {
        // 0.4 s drift within the default 1 s window → unchanged.
        let remote = [remoteEntry("a.txt", size: 5, modTime: "2026-06-11T10:00:00.400Z")]
        let local = [entry("a.txt", size: 5, modTime: "2026-06-11T10:00:00Z")]
        var plan = OfflineMirrorReconciler.plan(remoteEntries: remote, localEntries: local)
        XCTAssertTrue(plan.downloads.isEmpty)
        XCTAssertEqual(plan.unchangedCount, 1)

        // 2 s drift → changed.
        let remote2 = [remoteEntry("a.txt", size: 5, modTime: "2026-06-11T10:00:02Z")]
        plan = OfflineMirrorReconciler.plan(remoteEntries: remote2, localEntries: local)
        XCTAssertEqual(plan.downloads.map(\.relPath), ["a.txt"])

        // Unparseable modtimes fall back to string comparison.
        let remote3 = [remoteEntry("a.txt", size: 5, modTime: "not-a-date")]
        plan = OfflineMirrorReconciler.plan(remoteEntries: remote3, localEntries: local)
        XCTAssertEqual(plan.downloads.map(\.relPath), ["a.txt"])
    }

    // MARK: - Engine with mocked rclone

    /// In-memory OfflineRemoteInterface: a dictionary of entries and
    /// contents, plus optional per-path failure injection.
    private final class MockRemote: OfflineRemoteInterface, @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: (entry: OfflineRemoteEntry, data: Data)] = [:]
        private var failingPaths: Set<String> = []
        private(set) var downloadCalls: [String] = []

        func set(_ relPath: String, data: Data, modTime: String = "2026-06-11T10:00:00Z") {
            lock.lock(); defer { lock.unlock() }
            files[relPath] = (OfflineRemoteEntry(relPath: relPath, size: Int64(data.count), modTime: modTime, isDir: false), data)
        }

        func remove(_ relPath: String) {
            lock.lock(); defer { lock.unlock() }
            files.removeValue(forKey: relPath)
        }

        func fail(_ relPath: String) {
            lock.lock(); defer { lock.unlock() }
            failingPaths.insert(relPath)
        }

        /// Synchronous locked helpers — NSLock.lock/unlock are
        /// unavailable from async contexts (Swift 6), so the async
        /// protocol methods hop through these.
        private func snapshotEntries() -> [OfflineRemoteEntry] {
            lock.lock(); defer { lock.unlock() }
            return files.values.map(\.entry).sorted { $0.relPath < $1.relPath }
        }

        private func beginDownload(_ relPath: String) -> (failing: Bool, data: Data?) {
            lock.lock(); defer { lock.unlock() }
            downloadCalls.append(relPath)
            return (failingPaths.contains(relPath), files[relPath]?.data)
        }

        func listRecursive(remote: String, path: String) async throws -> [OfflineRemoteEntry] {
            snapshotEntries()
        }

        func downloadFile(remote: String, path: String, relPath: String, chunkHandler: (Data) throws -> Void) async throws {
            let (failing, data) = beginDownload(relPath)
            if failing {
                throw NSError(domain: "MockRemote", code: 42,
                              userInfo: [NSLocalizedDescriptionKey: "injected failure"])
            }
            guard let data else {
                throw NSError(domain: "MockRemote", code: 404)
            }
            // Deliver in two chunks to exercise streaming assembly.
            let mid = data.count / 2
            try chunkHandler(data.prefix(mid))
            try chunkHandler(data.suffix(data.count - mid))
        }
    }

    func testEngineInitialAndIncrementalSync() async throws {
        let mock = MockRemote()
        mock.set("readme.md", data: Data("# hello".utf8))
        mock.set("photos/cat.jpg", data: Data(repeating: 0xCA, count: 2048))

        let pin = OfflinePin(remote: "Drive", path: "Documents")
        let mirror = try makeMirror(pinId: pin.id)
        let engine = OfflinePinSyncEngine(remoteInterface: mock)

        // Initial bulk download
        var result = try await engine.sync(pin: pin, mirror: mirror)
        XCTAssertEqual(result.downloaded, 2)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.fileCount, 2)
        XCTAssertEqual(result.totalBytes, Int64("# hello".utf8.count + 2048))
        XCTAssertEqual(try mirror.readFileData(relPath: "readme.md"), Data("# hello".utf8))

        // No-op second pass
        result = try await engine.sync(pin: pin, mirror: mirror)
        XCTAssertEqual(result.downloaded, 0)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.unchanged, 2)

        // Change one, remove one, add one
        mock.set("readme.md", data: Data("# hello v2".utf8), modTime: "2026-06-12T08:00:00Z")
        mock.remove("photos/cat.jpg")
        mock.set("new/file.txt", data: Data("fresh".utf8))

        result = try await engine.sync(pin: pin, mirror: mirror)
        XCTAssertEqual(result.downloaded, 2) // changed readme + added file
        XCTAssertEqual(result.deleted, 1)    // cat.jpg removed locally too
        XCTAssertEqual(result.fileCount, 2)
        XCTAssertEqual(try mirror.readFileData(relPath: "readme.md"), Data("# hello v2".utf8))
        XCTAssertEqual(try mirror.readFileData(relPath: "new/file.txt"), Data("fresh".utf8))
        XCTAssertThrowsError(try mirror.readFileData(relPath: "photos/cat.jpg"))
        mirror.close()
    }

    /// USER QA es.watch.sync-folder ROOT CAUSE REGRESSION: rclone's RC
    /// operations/list reads listing options from the nested "opt"
    /// object — a top-level "recurse" key is silently ignored, which
    /// made every pin mirror only loose files at the pin root and left
    /// subfolders to the lazy per-access cache. The recurse flag must
    /// live inside "opt" (camelCase), like every other call site.
    func testRcloneListPayloadPutsRecurseInsideOpt() {
        let payload = RcloneOfflineRemote.listPayload(remote: "Drive", path: "Docs/Photos")
        XCTAssertNil(payload["recurse"], "top-level recurse is ignored by rclone — must be inside opt")
        let opt = payload["opt"] as? [String: Any]
        XCTAssertNotNil(opt, "operations/list options must be nested under opt")
        XCTAssertEqual(opt?["recurse"] as? Bool, true)
        XCTAssertEqual(opt?["filesOnly"] as? Bool, true)
        XCTAssertEqual(opt?["noModTime"] as? Bool, false)
        XCTAssertEqual(opt?["noMimeType"] as? Bool, false)
        XCTAssertEqual(payload["fs"] as? String, "Drive:")
        XCTAssertEqual(payload["remote"] as? String, "Docs/Photos")
    }

    /// Pin-create must IMMEDIATELY start a full eager bulk download of
    /// the entire folder (every file, recursively) — not lazily cache
    /// items as they're accessed. Exercises the real manager wiring:
    /// OfflinePinManager.pin → initial sync task → engine → mirror.
    @MainActor
    func testPinCreateTriggersFullEagerBulkDownload() async throws {
        let pauseKey = "enter-space-offline-sync-paused"
        let savedPause = UserDefaults.standard.object(forKey: pauseKey)
        defer {
            if let savedPause {
                UserDefaults.standard.set(savedPause, forKey: pauseKey)
            } else {
                UserDefaults.standard.removeObject(forKey: pauseKey)
            }
        }

        let mock = MockRemote()
        mock.set("notes.txt", data: Data("root file".utf8))
        mock.set("photos/cat.jpg", data: Data(repeating: 0xCA, count: 1024))
        mock.set("photos/albums/dog.png", data: Data(repeating: 0xD0, count: 2048))
        mock.set("videos/clip.mp4", data: Data(repeating: 0x4D, count: 4096))

        let manager = OfflinePinManager(
            baseDirectory: tempDir.appendingPathComponent("manager", isDirectory: true),
            remoteInterface: mock,
            kekSource: kek,
            installHooks: false
        )
        manager.globalPauseEnabled = false

        let pin = manager.pin(remote: "Drive", path: "Media")
        XCTAssertNotNil(pin, "pin-create must persist and return the pin")

        // Pin-create must have kicked off the initial sync on its own —
        // we only await the task it already started.
        let initialSync = manager.lastInitialSyncTask
        XCTAssertNotNil(initialSync, "pin-create must immediately start the initial bulk download")
        await initialSync?.value

        // EVERY file was fetched eagerly, including nested subfolders.
        XCTAssertEqual(
            Set(mock.downloadCalls),
            ["notes.txt", "photos/cat.jpg", "photos/albums/dog.png", "videos/clip.mp4"],
            "initial sync must download the whole folder, not just root-level files"
        )

        let synced = try XCTUnwrap(manager.pins.first { $0.id == pin?.id })
        XCTAssertEqual(synced.lastSyncStatus, .upToDate)
        XCTAssertEqual(synced.fileCount, 4)
        XCTAssertNotNil(synced.lastSyncedDate)

        // The mirror serves the nested file offline.
        XCTAssertTrue(manager.hasOfflineCopy(remote: "Drive", filePath: "Media/photos/albums/dog.png"))
        XCTAssertTrue(manager.hasOfflineCopy(remote: "Drive", filePath: "Media/videos/clip.mp4"))
    }

    /// The engine reports per-file download progress (drives the
    /// determinate bar on the Offline Files screen).
    func testEngineReportsDownloadProgress() async throws {
        let mock = MockRemote()
        mock.set("a.txt", data: Data("a".utf8))
        mock.set("b.txt", data: Data("b".utf8))
        mock.set("c.txt", data: Data("c".utf8))

        let pin = OfflinePin(remote: "Drive", path: "")
        let mirror = try makeMirror(pinId: pin.id)
        defer { mirror.close() }
        let engine = OfflinePinSyncEngine(remoteInterface: mock)

        let recorded = ProgressRecorder()
        _ = try await engine.sync(pin: pin, mirror: mirror, progress: { completed, total, runningFiles, runningBytes in
            recorded.append(completed: completed, total: total,
                            runningFiles: runningFiles, runningBytes: runningBytes)
        })
        let events = recorded.events
        XCTAssertEqual(events.first?.total, 3)
        XCTAssertEqual(events.last?.completed, 3, "final progress callback reports all files done")
        XCTAssertEqual(events.last?.total, 3)
        XCTAssertEqual(events.map(\.completed), events.map(\.completed).sorted(), "progress is monotonic")
        // LIVE counts: the running file count + bytes must CLIMB as files land
        // (zero before the first download, full after the last) instead of only
        // being correct at the end.
        XCTAssertEqual(events.first?.runningFiles, 0, "no files mirrored before the first download")
        XCTAssertEqual(events.first?.runningBytes, 0)
        XCTAssertEqual(events.last?.runningFiles, 3, "all three files counted live by the final callback")
        XCTAssertGreaterThan(events.last?.runningBytes ?? 0, 0)
        XCTAssertEqual(events.map(\.runningFiles), events.map(\.runningFiles).sorted(),
                       "live file count is monotonic")
    }

    private final class ProgressRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [(completed: Int, total: Int, runningFiles: Int, runningBytes: Int64)] = []
        var events: [(completed: Int, total: Int, runningFiles: Int, runningBytes: Int64)] {
            lock.lock(); defer { lock.unlock() }
            return _events
        }
        func append(completed: Int, total: Int, runningFiles: Int, runningBytes: Int64) {
            lock.lock(); defer { lock.unlock() }
            _events.append((completed, total, runningFiles, runningBytes))
        }
    }

    func testEnginePerFileFailureDoesNotAbortPass() async throws {
        let mock = MockRemote()
        mock.set("good1.txt", data: Data("one".utf8))
        mock.set("bad.txt", data: Data("nope".utf8))
        mock.set("good2.txt", data: Data("two".utf8))
        mock.fail("bad.txt")

        let pin = OfflinePin(remote: "Drive", path: "")
        let mirror = try makeMirror(pinId: pin.id)
        let engine = OfflinePinSyncEngine(remoteInterface: mock)

        let result = try await engine.sync(pin: pin, mirror: mirror)
        XCTAssertEqual(result.downloaded, 2)
        XCTAssertEqual(result.failed, 1)
        XCTAssertNotNil(result.firstError)
        XCTAssertTrue(result.firstError?.contains("bad.txt") == true)
        // The failed file must NOT be recorded as mirrored.
        XCTAssertEqual(mirror.fileCount(), 2)
        XCTAssertThrowsError(try mirror.readFileData(relPath: "bad.txt"))
        // And no stray .partial blob may linger.
        let blobs = try FileManager.default.contentsOfDirectory(
            at: mirror.directory.appendingPathComponent("blobs"), includingPropertiesForKeys: nil)
        XCTAssertTrue(blobs.allSatisfy { !$0.lastPathComponent.hasSuffix(".partial") })
        mirror.close()
    }

    // MARK: - Spotlight policy interplay

    /// Pinning a folder makes its files locally available, but local
    /// availability must NOT bypass the Spotlight privacy gate: an
    /// encrypted remote's pinned content stays out of the index unless
    /// that remote was explicitly opted in, and hidden paths stay out
    /// always. (OfflinePinManager never writes to the index itself —
    /// SpotlightIndexManager remains the only writer, and it routes
    /// every item through this gate.)
    func testEncryptedRemotePinIsNotIndexableByDefault() {
        // Private settings store — same discipline as
        // SpotlightPrivacyGateTests. Save/restore against the shared App
        // Group suite is not enough: parallel test processes race on it.
        let settings = SpotlightSettingsIsolation()
        defer { settings.tearDown() }
        SpotlightSettings.indexingEnabled = true
        SpotlightSettings.disabledSources = []
        SpotlightSettings.enabledEncryptedSources = []

        // A crypt remote wrapping a cloud backend — the classic
        // encrypted-remote setup users pin folders from.
        let sections: [String: [String: String]] = [
            "SecureVault": ["type": "crypt", "remote": "Backing:vault"],
            "Backing": ["type": "drive"],
        ]
        XCTAssertTrue(SpotlightIndexPolicy.isEncryptedSource("SecureVault", in: sections))

        let source = SpotlightSource(
            name: "SecureVault", displayName: "SecureVault", type: "crypt",
            localPath: nil, isEncrypted: true, isPrivate: false
        )

        // The pinned folder's files are mirrored locally now, but the
        // gate must still say NO by default.
        let pin = OfflinePin(remote: "SecureVault", path: "Documents/Reports")
        let pinnedFilePath = "\(pin.path)/2026/q1.pdf"
        XCTAssertFalse(
            SpotlightIndexPolicy.shouldIndex(source: source, relativePath: pinnedFilePath),
            "encrypted-remote pinned content must stay out of Spotlight without explicit opt-in"
        )

        // Explicit per-remote opt-in flips it…
        SpotlightSettings.setEncryptedSource("SecureVault", enabled: true)
        XCTAssertTrue(SpotlightIndexPolicy.shouldIndex(source: source, relativePath: pinnedFilePath))

        // …but hidden files stay out even then.
        XCTAssertFalse(SpotlightIndexPolicy.shouldIndex(
            source: source, relativePath: "\(pin.path)/.hidden/secret.txt"))

        // A non-encrypted source's pinned content is indexable normally.
        let plainSource = SpotlightSource(
            name: "Drive", displayName: "Drive", type: "drive",
            localPath: nil, isEncrypted: false, isPrivate: false
        )
        XCTAssertTrue(SpotlightIndexPolicy.shouldIndex(source: plainSource, relativePath: pinnedFilePath))
    }

    // MARK: - Wi-Fi-only network gate (es.offline.wifi-only-cellular)

    @MainActor
    func testWifiOnlyGateSkipsExpensiveNetwork() {
        // HARD CAP: Wi-Fi-only pin on CELLULAR → skipped, even manual.
        // The QA contract is "nothing downloads on cellular".
        XCTAssertEqual(
            OfflinePinManager.syncSkipReason(
                pinWifiOnly: true, globalPaused: false,
                networkExpensive: true, networkCellular: true, manual: false),
            .expensiveNetwork
        )
        XCTAssertEqual(
            OfflinePinManager.syncSkipReason(
                pinWifiOnly: true, globalPaused: false,
                networkExpensive: true, networkCellular: true, manual: true),
            .expensiveNetwork,
            "manual Sync Now must NOT bypass the cellular cap"
        )
        // …and the skip maps to the user-visible status message.
        XCTAssertEqual(
            OfflinePinManager.status(for: .expensiveNetwork), .skippedNetwork)
        XCTAssertEqual(
            OfflinePinSyncStatus.skippedNetwork.rawValue, "Waiting for Wi-Fi",
            "the pin row must SAY why nothing synced")

        // SOFT GATE: expensive-but-not-cellular (hotspot Wi-Fi, Low Data
        // Mode) skips AUTOMATIC refreshes…
        XCTAssertEqual(
            OfflinePinManager.syncSkipReason(
                pinWifiOnly: true, globalPaused: false,
                networkExpensive: true, networkCellular: false, manual: false),
            .expensiveNetwork
        )
        // …but a MANUAL sync (Sync Now / the initial download right after
        // tapping "Keep Offline") proceeds — the build-851 regression made
        // this skip too, which broke the Keep Offline and Sync-to-Watch
        // toggles for anyone on a hotspot or Low Data Mode network.
        XCTAssertNil(
            OfflinePinManager.syncSkipReason(
                pinWifiOnly: true, globalPaused: false,
                networkExpensive: true, networkCellular: false, manual: true),
            "user-initiated syncs on non-cellular networks must run"
        )

        // Cheap network: the gate opens.
        XCTAssertNil(
            OfflinePinManager.syncSkipReason(
                pinWifiOnly: true, globalPaused: false,
                networkExpensive: false, networkCellular: false, manual: false))
        // Wi-Fi-only OFF: cellular is allowed.
        XCTAssertNil(
            OfflinePinManager.syncSkipReason(
                pinWifiOnly: false, globalPaused: false,
                networkExpensive: true, networkCellular: true, manual: false))
        // Global pause wins over everything, manual included.
        XCTAssertEqual(
            OfflinePinManager.syncSkipReason(
                pinWifiOnly: false, globalPaused: true,
                networkExpensive: false, networkCellular: false, manual: true),
            .paused
        )
        // Defaults: a fresh pin is Wi-Fi-only (the QA item's precondition).
        XCTAssertTrue(OfflinePin(remote: "Drive", path: "x").wifiOnly)
    }

    // MARK: - Toggle path (build-851 regression repro)

    /// The "Keep Offline" toggle end to end on an expensive (hotspot /
    /// Low-Data) but non-cellular network: the pin must be created AND
    /// the initial bulk download must actually run — in build 851 the
    /// hardened gate skipped the initial sync, so the toggle looked
    /// completely dead (and Sync-to-Watch, which rides on the pin
    /// mirror, broke with it).
    @MainActor
    func testKeepOfflineToggleDownloadsOnExpensiveNonCellularNetwork() async throws {
        let remote = MockRemote()
        remote.set("a.txt", data: Data("hello".utf8))
        remote.set("sub/b.txt", data: Data("world".utf8))

        let savedExpensive = OfflinePinManager.isNetworkExpensiveProvider
        let savedCellular = OfflinePinManager.isNetworkCellularProvider
        defer {
            OfflinePinManager.isNetworkExpensiveProvider = savedExpensive
            OfflinePinManager.isNetworkCellularProvider = savedCellular
        }
        OfflinePinManager.isNetworkExpensiveProvider = { true }   // hotspot / Low Data Mode
        OfflinePinManager.isNetworkCellularProvider = { false }   // …but NOT cellular

        let manager = OfflinePinManager(
            baseDirectory: tempDir.appendingPathComponent("toggle-mgr", isDirectory: true),
            remoteInterface: remote,
            kekSource: kek,
            installHooks: false
        )
        manager.globalPauseEnabled = false

        // Toggle ON: the pin lands in the registry immediately…
        let pin = try XCTUnwrap(manager.pin(remote: "Drive", path: "Photos"))
        XCTAssertTrue(manager.isPinned(remote: "Drive", path: "Photos"))

        // …and the initial (manual) download RUNS despite the expensive path.
        await manager.lastInitialSyncTask?.value
        let synced = try XCTUnwrap(manager.pins.first { $0.id == pin.id })
        XCTAssertEqual(synced.lastSyncStatus, .upToDate,
                       "initial download must run on a non-cellular expensive network")
        XCTAssertEqual(synced.fileCount, 2)

        // Toggle OFF: the pin is gone from the registry.
        manager.unpin(id: pin.id)
        XCTAssertFalse(manager.isPinned(remote: "Drive", path: "Photos"))
    }

    // MARK: - Context-menu action path (QA round-5 #1)

    /// Drives the EXACT logic the file-browser "Keep Offline" context-menu
    /// button runs — `offlinePinManager.pin(remote:, path: file.path)` —
    /// for BOTH a plain remote and a hidden / device-specific
    /// UUID-prefixed remote, and asserts the pin persists in the store AND
    /// the initial sync begins.
    ///
    /// Round-5 root cause was a GESTURE conflict (a competing
    /// `.onLongPressGesture` flipped selection mode and emptied the
    /// `.contextMenu` body, so the action was unreachable on device) —
    /// that's a SwiftUI-layer fix verified separately in the simulator.
    /// This test pins down the OTHER half the QA item names: that the
    /// action's key/path math is correct for hidden-storage UUID-prefixed
    /// paths and that nothing in the toggle gate bails before persisting.
    @MainActor
    func testContextMenuKeepOfflineActionPinsAndSyncsForHiddenAndShownRemotes() async throws {
        // Match the context-menu site: `file.path` arrives WITH a leading
        // slash from rclone listings, and hidden/device remotes carry a
        // UUID prefix in the remote NAME. Both must round-trip.
        let deviceUUID = UUID().uuidString
        let hiddenRemote = "\(deviceUUID)-MacBook"   // device-specific, "hidden" storage
        let shownRemote = "Drive"                    // ordinary visible remote

        let mock = MockRemote()
        mock.set("report.pdf", data: Data("shown remote body".utf8))
        mock.set("nested/photo.jpg", data: Data(repeating: 0x11, count: 512))

        let manager = OfflinePinManager(
            baseDirectory: tempDir.appendingPathComponent("ctx-menu-mgr", isDirectory: true),
            remoteInterface: mock,
            kekSource: kek,
            installHooks: false
        )
        manager.globalPauseEnabled = false

        // --- SHOWN remote: the button hands a leading-slash path straight
        // from the listing, exactly like RemoteFilesView.fileContextMenu. ---
        let shownPin = try XCTUnwrap(
            manager.pin(remote: shownRemote, path: "/Documents/Reports"),
            "context-menu Keep Offline must create the pin for a shown remote")
        XCTAssertTrue(manager.isPinned(remote: shownRemote, path: "/Documents/Reports"),
                      "isPinned (what the menu reads to flip its label) must agree with what pin() wrote")
        // The store normalized the leading slash away — the badge predicate
        // (`pinCovering`) and the store must agree on the SAME key.
        XCTAssertEqual(shownPin.path, "Documents/Reports")
        XCTAssertNotNil(manager.pinCovering(remote: shownRemote, path: "Documents/Reports/q1.pdf"),
                        "offline badge predicate must see the just-pinned subtree")

        // --- HIDDEN / device-specific UUID-prefixed remote ---
        let hiddenPin = try XCTUnwrap(
            manager.pin(remote: hiddenRemote, path: "/Backups/2026"),
            "context-menu Keep Offline must ALSO work for a hidden UUID-prefixed remote")
        XCTAssertTrue(manager.isPinned(remote: hiddenRemote, path: "Backups/2026"))
        XCTAssertEqual(hiddenPin.remote, hiddenRemote,
                       "UUID-prefixed remote name must be stored verbatim, not stripped")

        // Both initial syncs must have been kicked off by pin() itself and
        // must reach the mirror (the watch-publish precondition, #2).
        await manager.lastInitialSyncTask?.value
        let syncedHidden = try XCTUnwrap(manager.pins.first { $0.id == hiddenPin.id })
        XCTAssertEqual(syncedHidden.lastSyncStatus, .upToDate,
                       "the menu action must START a sync that completes, not just persist a row")
        XCTAssertEqual(syncedHidden.fileCount, 2)
        XCTAssertTrue(manager.hasOfflineCopy(remote: hiddenRemote, filePath: "Backups/2026/nested/photo.jpg"),
                      "the nested file must be mirrored offline so Sync-to-Watch can read it")

        XCTAssertEqual(manager.pins.count, 2, "both context-menu pins persisted")
    }

    /// Same toggle on CELLULAR: the pin is still created (the toggle
    /// itself must never look dead) but the hard cap defers the
    /// download with the visible "Waiting for Wi-Fi" status.
    @MainActor
    func testKeepOfflineToggleOnCellularCreatesPinAndShowsWaitingStatus() async throws {
        let remote = MockRemote()
        remote.set("a.txt", data: Data("hello".utf8))

        let savedExpensive = OfflinePinManager.isNetworkExpensiveProvider
        let savedCellular = OfflinePinManager.isNetworkCellularProvider
        defer {
            OfflinePinManager.isNetworkExpensiveProvider = savedExpensive
            OfflinePinManager.isNetworkCellularProvider = savedCellular
        }
        OfflinePinManager.isNetworkExpensiveProvider = { true }
        OfflinePinManager.isNetworkCellularProvider = { true }

        let manager = OfflinePinManager(
            baseDirectory: tempDir.appendingPathComponent("cell-mgr", isDirectory: true),
            remoteInterface: remote,
            kekSource: kek,
            installHooks: false
        )
        manager.globalPauseEnabled = false

        let pin = try XCTUnwrap(manager.pin(remote: "Drive", path: "Docs"))
        XCTAssertTrue(manager.isPinned(remote: "Drive", path: "Docs"))
        await manager.lastInitialSyncTask?.value
        let after = try XCTUnwrap(manager.pins.first { $0.id == pin.id })
        XCTAssertEqual(after.lastSyncStatus, .skippedNetwork,
                       "cellular hard cap: no download, visible Waiting-for-Wi-Fi status")
        XCTAssertEqual(after.fileCount, 0)
    }
}
