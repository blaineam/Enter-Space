//
//  WatchSyncTests.swift
//  EnterSpaceTests
//
//  Watch media pipeline, fully hermetic (no CloudKit, no
//  WatchConnectivity, no Keychain, no AVFoundation):
//  - transcode-settings logic: screen-class bucketing + per-class
//    dimensions/bitrates, AAC cap honored,
//  - identity: deterministic itemIDs / version fingerprints,
//  - ESWMED01 framing: Data + file round-trips (multi-chunk, empty),
//    tamper and wrong-key rejection, magic check,
//  - sync-selection reconciliation: new/changed/removed/unchanged +
//    duplicate collapse,
//  - storage accounting: totals, LRU cap eviction, protected items,
//  - encrypted phone-side registry (selections + uploads index)
//    persistence across reopen,
//  - full engine pass against mocked uplink/transcoder/source:
//    uploads, deletes, manifest revision, failure tolerance, and
//    ciphertext-only transport payloads.
//

import XCTest
import AVFoundation
import CryptoKit
@testable import EnterSpace

final class WatchSyncTests: XCTestCase {

    private var tempDir: URL!
    private let key = SymmetricKey(size: .bits256)

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchSyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Transcode plan

    func testScreenClassBucketing() {
        XCTAssertEqual(WatchScreenClass(longestEdgePixels: 394), .compact) // 40mm
        XCTAssertEqual(WatchScreenClass(longestEdgePixels: 430), .compact) // 41mm
        XCTAssertEqual(WatchScreenClass(longestEdgePixels: 448), .compact) // 44mm
        XCTAssertEqual(WatchScreenClass(longestEdgePixels: 484), .regular) // 45mm
        XCTAssertEqual(WatchScreenClass(longestEdgePixels: 496), .regular) // 46mm
        XCTAssertEqual(WatchScreenClass(longestEdgePixels: 502), .ultra)   // 49mm
    }

    func testPlanPhotoTargetIsThreeTimesScreenLongEdge() {
        XCTAssertEqual(WatchTranscodePlan.plan(for: .compact).photoMaxLongEdgePixels, 1344)
        XCTAssertEqual(WatchTranscodePlan.plan(for: .regular).photoMaxLongEdgePixels, 1488)
        XCTAssertEqual(WatchTranscodePlan.plan(for: .ultra).photoMaxLongEdgePixels, 1506)
    }

    func testPlanVideoAndAudioParameters() {
        for screenClass in WatchScreenClass.allCases {
            let plan = WatchTranscodePlan.plan(for: screenClass)
            // PRIORITY 4: video is now a WATCH-SIZED 540p export, NOT 1080p —
            // the old HEVC1920x1080 preset bloated blobs and broke transfers.
            XCTAssertEqual(plan.videoExportPreset, "AVAssetExportPreset960x540")
            XCTAssertNotEqual(plan.videoExportPreset, "AVAssetExportPresetHEVC1920x1080",
                              "1080p must be gone — the watch panel is ~410x502")
            XCTAssertEqual(plan.videoMaxLongEdgePixels, 960)
            // The video long edge must be far below 1080p and only a small
            // multiple of the watch's own long edge.
            XCTAssertLessThanOrEqual(plan.videoMaxLongEdgePixels, 960)
            XCTAssertLessThan(plan.videoMaxLongEdgePixels, 1920)
            XCTAssertLessThanOrEqual(plan.audioBitrate, WatchTranscodePlan.audioBitrateCap,
                                     "user rule: AAC ≤128 kbps")
            XCTAssertEqual(plan.audioSampleRate, 44_100)
            XCTAssertEqual(plan.audioChannelLimit, 2)
            XCTAssertGreaterThan(plan.heicQuality, 0)
            XCTAssertLessThanOrEqual(plan.heicQuality, 1)
        }
    }

    func testVideoPresetIsWatchSizedForEveryQualityTier() {
        // Even the HIGH quality tier keeps the watch-sized video preset —
        // quality scales photo/audio, never re-introduces 1080p video.
        for screenClass in WatchScreenClass.allCases {
            for quality in WatchSyncQuality.allCases {
                let plan = WatchTranscodePlan.plan(for: screenClass, quality: quality)
                XCTAssertEqual(plan.videoExportPreset, "AVAssetExportPreset960x540")
                XCTAssertEqual(plan.videoMaxLongEdgePixels, 960)
            }
        }
    }

    // MARK: - Identity

    func testItemIDDeterministicAndDistinct() {
        let a1 = WatchManifestEntry.itemID(remote: "Drive", path: "Photos/a.jpg")
        let a2 = WatchManifestEntry.itemID(remote: "Drive", path: "Photos/a.jpg")
        let b = WatchManifestEntry.itemID(remote: "Drive", path: "Photos/b.jpg")
        let c = WatchManifestEntry.itemID(remote: "Box", path: "Photos/a.jpg")
        XCTAssertEqual(a1, a2)
        XCTAssertNotEqual(a1, b)
        XCTAssertNotEqual(a1, c)
        XCTAssertEqual(a1.count, 64) // SHA-256 hex
    }

    func testVersionFingerprintChangesWithSizeAndModTime() {
        let v1 = WatchManifestEntry.version(size: 10, modTime: "2026-06-01T00:00:00Z")
        let v2 = WatchManifestEntry.version(size: 11, modTime: "2026-06-01T00:00:00Z")
        let v3 = WatchManifestEntry.version(size: 10, modTime: "2026-06-02T00:00:00Z")
        XCTAssertNotEqual(v1, v2)
        XCTAssertNotEqual(v1, v3)
    }

    func testMediaKindFromMimeType() {
        XCTAssertEqual(WatchMediaKind.from(mimeType: "image/heic"), .photo)
        XCTAssertEqual(WatchMediaKind.from(mimeType: "video/mp4"), .video)
        XCTAssertEqual(WatchMediaKind.from(mimeType: "audio/mpeg"), .audio)
        XCTAssertNil(WatchMediaKind.from(mimeType: "application/pdf"))
        XCTAssertNil(WatchMediaKind.from(mimeType: "text/plain"))
    }

    // MARK: - Crypto framing

    func testDataRoundTrip() throws {
        let plaintext = Data("hello watch".utf8)
        let sealed = try WatchMediaCrypto.encrypt(plaintext, key: key)
        XCTAssertTrue(sealed.starts(with: WatchMediaCrypto.magic))
        XCTAssertNotEqual(sealed, plaintext)
        XCTAssertEqual(try WatchMediaCrypto.decrypt(sealed, key: key), plaintext)
    }

    func testEmptyDataRoundTrip() throws {
        let sealed = try WatchMediaCrypto.encrypt(Data(), key: key)
        XCTAssertEqual(try WatchMediaCrypto.decrypt(sealed, key: key), Data())
    }

    func testMultiChunkFileRoundTrip() throws {
        // 9 MiB + 1 byte → three sealed chunks.
        var big = Data(count: 9 * 1024 * 1024 + 1)
        big.withUnsafeMutableBytes { raw in
            for i in stride(from: 0, to: raw.count, by: 4096) { raw[i] = UInt8(i % 251) }
        }
        let input = tempDir.appendingPathComponent("in.bin")
        let sealed = tempDir.appendingPathComponent("sealed.esw")
        let output = tempDir.appendingPathComponent("out.bin")
        try big.write(to: input)

        try WatchMediaCrypto.encryptFile(at: input, to: sealed, key: key)
        let sealedData = try Data(contentsOf: sealed)
        XCTAssertTrue(sealedData.starts(with: WatchMediaCrypto.magic))
        // No plaintext run survives in the ciphertext.
        XCTAssertNil(sealedData.range(of: big.subdata(in: 0..<64)))

        try WatchMediaCrypto.decryptFile(at: sealed, to: output, key: key)
        XCTAssertEqual(try Data(contentsOf: output), big)
    }

    func testEmptyFileRoundTrip() throws {
        let input = tempDir.appendingPathComponent("empty.bin")
        let sealed = tempDir.appendingPathComponent("empty.esw")
        let output = tempDir.appendingPathComponent("empty.out")
        try Data().write(to: input)
        try WatchMediaCrypto.encryptFile(at: input, to: sealed, key: key)
        try WatchMediaCrypto.decryptFile(at: sealed, to: output, key: key)
        XCTAssertEqual(try Data(contentsOf: output), Data())
    }

    func testTamperedPayloadRejected() throws {
        var sealed = try WatchMediaCrypto.encrypt(Data("payload".utf8), key: key)
        sealed[sealed.count - 1] ^= 0xFF
        XCTAssertThrowsError(try WatchMediaCrypto.decrypt(sealed, key: key))
    }

    func testWrongKeyRejected() throws {
        let sealed = try WatchMediaCrypto.encrypt(Data("payload".utf8), key: key)
        XCTAssertThrowsError(try WatchMediaCrypto.decrypt(sealed, key: SymmetricKey(size: .bits256)))
    }

    func testBadMagicRejected() {
        XCTAssertThrowsError(try WatchMediaCrypto.decrypt(Data("NOTMAGIC-and-more".utf8), key: key))
    }

    // MARK: - Reconciler

    private func entry(_ path: String, version: String = "1|t", remote: String = "Drive") -> WatchManifestEntry {
        WatchManifestEntry(
            id: WatchManifestEntry.itemID(remote: remote, path: path),
            remote: remote, path: path,
            name: (path as NSString).lastPathComponent,
            folder: "\(remote):\((path as NSString).deletingLastPathComponent)",
            kind: .photo, version: version
        )
    }

    func testReconcilerFreshUploadsEverything() {
        let desired = [entry("a.jpg"), entry("b.jpg")]
        let diff = WatchSyncReconciler.diff(desired: desired, uploaded: [:])
        XCTAssertEqual(diff.uploads.map(\.id), desired.map(\.id))
        XCTAssertTrue(diff.deletes.isEmpty)
        XCTAssertTrue(diff.unchanged.isEmpty)
    }

    func testReconcilerUnchangedSkipped() {
        let a = entry("a.jpg")
        let diff = WatchSyncReconciler.diff(desired: [a], uploaded: [a.id: a.version])
        XCTAssertTrue(diff.uploads.isEmpty)
        XCTAssertEqual(diff.unchanged, [a.id])
        XCTAssertTrue(diff.isEmpty)
    }

    func testReconcilerVersionChangeReuploads() {
        let a = entry("a.jpg", version: "2|t2")
        let diff = WatchSyncReconciler.diff(desired: [a], uploaded: [a.id: "1|t1"])
        XCTAssertEqual(diff.uploads.map(\.id), [a.id])
        XCTAssertTrue(diff.deletes.isEmpty)
    }

    func testReconcilerRemovedItemsDeleted() {
        let a = entry("a.jpg")
        let gone = entry("gone.jpg")
        let diff = WatchSyncReconciler.diff(
            desired: [a],
            uploaded: [a.id: a.version, gone.id: gone.version]
        )
        XCTAssertTrue(diff.uploads.isEmpty)
        XCTAssertEqual(diff.deletes, [gone.id])
    }

    func testReconcilerDuplicateDesiredCollapses() {
        let a = entry("a.jpg")
        let diff = WatchSyncReconciler.diff(desired: [a, a], uploaded: [:])
        XCTAssertEqual(diff.uploads.count, 1)
    }

    // MARK: - Storage accountant

    private func stored(_ id: String, bytes: Int64, age: TimeInterval) -> WatchStoredItem {
        WatchStoredItem(id: id, bytes: bytes, lastAccess: Date(timeIntervalSinceNow: -age))
    }

    func testAccountantTotal() {
        let items = [stored("a", bytes: 100, age: 10), stored("b", bytes: 250, age: 5)]
        XCTAssertEqual(WatchStorageAccountant.totalBytes(items), 350)
    }

    func testAccountantNoCapMeansNoEviction() {
        let items = [stored("a", bytes: 1_000_000, age: 10)]
        XCTAssertTrue(WatchStorageAccountant.evictionList(items: items, capBytes: 0).isEmpty)
        XCTAssertTrue(WatchStorageAccountant.evictionList(items: items, capBytes: -1).isEmpty)
    }

    func testAccountantUnderCapNoEviction() {
        let items = [stored("a", bytes: 100, age: 10), stored("b", bytes: 100, age: 5)]
        XCTAssertTrue(WatchStorageAccountant.evictionList(items: items, capBytes: 200).isEmpty)
    }

    func testAccountantEvictsLRUFirst() {
        let items = [
            stored("newest", bytes: 100, age: 1),
            stored("oldest", bytes: 100, age: 100),
            stored("middle", bytes: 100, age: 50)
        ]
        // Cap 150 → must shed 150 bytes → oldest then middle.
        XCTAssertEqual(WatchStorageAccountant.evictionList(items: items, capBytes: 150),
                       ["oldest", "middle"])
    }

    func testAccountantProtectedItemsSurvive() {
        let items = [
            stored("protected-old", bytes: 100, age: 100),
            stored("young", bytes: 100, age: 1)
        ]
        let evicted = WatchStorageAccountant.evictionList(
            items: items, capBytes: 100, protected: ["protected-old"])
        XCTAssertEqual(evicted, ["young"])
    }

    /// Crash regression (EXC_CRASH, WC background-action watchdog, 2s CPU):
    /// `WatchLibraryStore.enforceCap` evicted one id at a time, rewriting the
    /// whole access-date map per eviction (O(n²)). The cap pass must be a
    /// single batch: one plan, one survivor map.
    func testAccountantEvictionPlanIsOnePassAndConsistent() {
        let count = 50_000
        var downloaded: [String: Int64] = [:]
        var lastAccess: [String: Date] = [:]
        for i in 0..<count {
            downloaded["item-\(i)"] = 100
            // Older index = older access, so eviction order is predictable.
            lastAccess["item-\(i)"] = Date(timeIntervalSince1970: 1_700_000_000 + Double(i))
        }
        // Cap keeps 10 items; "item-0" is the oldest but protected.
        let started = Date()
        let plan = WatchStorageAccountant.evictionPlan(
            downloadedBytes: downloaded, lastAccess: lastAccess,
            capBytes: 1_000, protected: ["item-0"])
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 1.0, "eviction planning must not be quadratic")
        XCTAssertEqual(plan.evicted.count, count - 10)
        XCTAssertFalse(plan.evicted.contains("item-0"))
        XCTAssertEqual(plan.downloadedBytes.count, 10)
        XCTAssertEqual(plan.lastAccess.count, 10)
        XCTAssertNotNil(plan.downloadedBytes["item-0"])
        XCTAssertNotNil(plan.downloadedBytes["item-\(count - 1)"])
        XCTAssertEqual(Set(plan.lastAccess.keys), Set(plan.downloadedBytes.keys))
    }

    func testAccountantEvictionPlanUnderCapIsEmpty() {
        let plan = WatchStorageAccountant.evictionPlan(
            downloadedBytes: ["a": 100], lastAccess: ["a": Date()],
            capBytes: 1_000, protected: [])
        XCTAssertTrue(plan.evicted.isEmpty)
        XCTAssertEqual(plan.downloadedBytes, ["a": 100])
    }

    // MARK: - Encrypted registry

    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "watch-sync-test-password" }

    func testSelectionCRUDAndPersistence() throws {
        let url = tempDir.appendingPathComponent("watchsync.sqlite")
        let store = try WatchSyncStore(at: url, kekSource: kek)
        // Whole-second date: the registry persists dates as ISO-8601
        // (second precision), so sub-second fractions don't round-trip.
        let selection = WatchSyncSelection(
            remote: "Drive", path: "/Photos/Vacation/",
            createdDate: Date(timeIntervalSince1970: 1_760_000_000)
        )
        XCTAssertEqual(selection.path, "Photos/Vacation", "paths normalize like OfflinePin")
        XCTAssertTrue(store.upsertSelection(selection))
        XCTAssertEqual(store.loadSelections(), [selection])
        store.close()

        // Reopen — survives, decrypts.
        let reopened = try WatchSyncStore(at: url, kekSource: kek)
        XCTAssertEqual(reopened.loadSelections(), [selection])
        XCTAssertTrue(reopened.deleteSelection(id: selection.id))
        XCTAssertTrue(reopened.loadSelections().isEmpty)
        reopened.close()
    }

    func testUploadIndexRoundTripAndRev() throws {
        let url = tempDir.appendingPathComponent("watchsync.sqlite")
        let store = try WatchSyncStore(at: url, kekSource: kek)
        var e = entry("a.jpg")
        e.encryptedBytes = 1234
        XCTAssertTrue(store.upsertUpload(WatchUploadedItem(entry: e)))
        XCTAssertEqual(store.loadUploads()[e.id]?.entry, e)
        XCTAssertEqual(store.manifestRev, 0)
        store.setManifestRev(7)
        XCTAssertEqual(store.manifestRev, 7)
        XCTAssertTrue(store.deleteUpload(itemId: e.id))
        XCTAssertTrue(store.loadUploads().isEmpty)
        store.close()
    }

    func testSelectionPayloadEncryptedAtRest() throws {
        let url = tempDir.appendingPathComponent("watchsync.sqlite")
        let store = try WatchSyncStore(at: url, kekSource: kek)
        store.upsertSelection(WatchSyncSelection(remote: "SecretRemote", path: "Sensitive/Folder"))
        store.close()
        let raw = try Data(contentsOf: url)
        XCTAssertNil(raw.range(of: Data("SecretRemote".utf8)))
        XCTAssertNil(raw.range(of: Data("Sensitive".utf8)))
    }

    // MARK: - Engine (mocked transport framing)

    /// Captures every uplink call; stores blobs/manifests for assertions.
    /// Also conforms to WatchSyncDownlink so a single in-memory transport
    /// models BOTH the phone publishing and the watch downloading — the
    /// round-trip the watch's offline cache depends on.
    private final class MockUplink: WatchSyncUplink, WatchSyncDownlink, @unchecked Sendable {
        var items: [String: (version: String, sealedMeta: Data, blob: Data)] = [:]
        var manifests: [(rev: Int, ciphertext: Data)] = []
        var deletes: [String] = []
        var failUploadsFor: Set<String> = []
        /// When set, the downlink simulates a signed-out / phone-free watch
        /// that can't reach CloudKit (every fetch throws .unavailable).
        var downlinkUnavailable = false

        func uploadItem(id: String, version: String, sealedMeta: Data, ciphertextFile: URL) async throws {
            if failUploadsFor.contains(id) {
                throw WatchTransportError.unavailable
            }
            items[id] = (version, sealedMeta, try Data(contentsOf: ciphertextFile))
        }
        func deleteItem(id: String) async throws {
            deletes.append(id)
            items.removeValue(forKey: id)
        }
        func uploadManifest(rev: Int, ciphertext: Data) async throws {
            manifests.append((rev, ciphertext))
        }

        // MARK: Downlink (watch side)
        func fetchManifestCiphertext() async throws -> Data? {
            if downlinkUnavailable { throw WatchTransportError.unavailable }
            return manifests.last?.ciphertext
        }
        func fetchItemCiphertext(id: String) async throws -> URL {
            if downlinkUnavailable { throw WatchTransportError.unavailable }
            guard let blob = items[id]?.blob else { throw WatchTransportError.itemNotFound(id) }
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("dl-\(id)-\(UUID().uuidString).esw")
            try blob.write(to: dest)
            return dest
        }
    }

    /// Identity "transcoder" — copies input to a new temp file.
    private struct PassthroughTranscoder: WatchMediaTranscoding {
        func transcode(input: URL, kind: WatchMediaKind, plan: WatchTranscodePlan) async throws -> URL {
            let out = input.deletingLastPathComponent()
                .appendingPathComponent("transcoded-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: input, to: out)
            return out
        }
    }

    /// Like PassthroughTranscoder but emits a synthetic poster for photos
    /// and video (nil for audio), so the engine's thumbnail wiring is
    /// testable without ImageIO/AVFoundation.
    private struct PosterTranscoder: WatchMediaTranscoding {
        func transcode(input: URL, kind: WatchMediaKind, plan: WatchTranscodePlan) async throws -> URL {
            let out = input.deletingLastPathComponent()
                .appendingPathComponent("transcoded-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: input, to: out)
            return out
        }
        func posterImage(input: URL, kind: WatchMediaKind) async -> Data? {
            switch kind {
            case .photo: return Data("poster-photo".utf8)
            case .video: return Data("poster-video".utf8)
            case .audio: return nil
            }
        }
    }

    /// In-memory source: (remote, folder) → files, with byte payloads.
    private final class MockSource: WatchSyncSourceReading, @unchecked Sendable {
        var files: [String: [WatchSyncSourceFile]] = [:]
        var payloads: [String: Data] = [:]
        /// "remote:path" → mirror availability. Absent ⇒ available (the default
        /// behaviour); set false to simulate a transient mirror outage.
        var available: [String: Bool] = [:]
        let dir: URL
        /// Plaintext temp files handed out — each one is a full-size write to
        /// disk, which is exactly what stills must no longer cost.
        var tempFileCalls = 0
        /// Called with the running in-memory fetch count, so a test can observe
        /// the world PART WAY THROUGH a fingerprinting pass.
        var onPlaintextData: ((Int) -> Void)?
        private var dataCalls = 0
        init(dir: URL) { self.dir = dir }

        func mediaFiles(remote: String, underPath path: String) async -> [WatchSyncSourceFile] {
            files["\(remote):\(path)"] ?? []
        }
        func sourceAvailable(remote: String, underPath path: String) async -> Bool {
            available["\(remote):\(path)"] ?? true
        }
        func plaintextTempFile(remote: String, filePath: String) async throws -> URL {
            tempFileCalls += 1
            let url = dir.appendingPathComponent("src-\(UUID().uuidString)")
            try (payloads["\(remote):\(filePath)"] ?? Data()).write(to: url)
            return url
        }
        // Mirrors the real mirror-backed source: decrypt in memory, write nothing.
        func plaintextData(remote: String, filePath: String, maxBytes: Int) async throws -> Data? {
            dataCalls += 1
            onPlaintextData?(dataCalls)
            let data = payloads["\(remote):\(filePath)"] ?? Data()
            return data.count > maxBytes ? nil : data
        }
    }

    private func makeEngine(
        uplink: MockUplink,
        publishPolicy: WatchSyncPublishPolicy = .debounced
    ) -> WatchSyncEngine {
        WatchSyncEngine(
            uplink: uplink,
            key: key,
            transcoder: PassthroughTranscoder(),
            screenClass: .regular,
            blobCacheDirectory: tempDir.appendingPathComponent("blobcache", isDirectory: true),
            isFavorite: { _, path in path.contains("fav") },
            publishPolicy: publishPolicy
        )
    }

    private func makeSource() -> MockSource {
        let source = MockSource(dir: tempDir)
        source.files["Drive:Media"] = [
            WatchSyncSourceFile(path: "Media/fav-song.mp3", name: "fav-song.mp3", size: 9, modTime: "t1", mimeType: "audio/mpeg"),
            WatchSyncSourceFile(path: "Media/photo.jpg", name: "photo.jpg", size: 5, modTime: "t1", mimeType: "image/jpeg"),
            WatchSyncSourceFile(path: "Media/notes.txt", name: "notes.txt", size: 3, modTime: "t1", mimeType: "text/plain")
        ]
        source.payloads["Drive:Media/fav-song.mp3"] = Data("song-data".utf8)
        source.payloads["Drive:Media/photo.jpg"] = Data("photo".utf8)
        return source
    }

    // MARK: - Fingerprinting must not dirty the disk

    /// Stills are fingerprinted from memory. Decrypting each one to a plaintext
    /// temp file dirtied the original's full size per item per pass, which is
    /// what pushed the process past its daily disk-write allowance (measured at
    /// 17 GB in 21 minutes) and got it killed by RunningBoard.
    func testStillsAreFingerprintedWithoutWritingPlaintextTempFiles() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = MockSource(dir: tempDir)
        source.files["Drive:Media"] = (0..<10).map {
            WatchSyncSourceFile(path: "Media/p\($0).jpg", name: "p\($0).jpg",
                                size: 5, modTime: "t1", mimeType: "image/jpeg")
        }
        for i in 0..<10 { source.payloads["Drive:Media/p\(i).jpg"] = Data("photo-\(i)".utf8) }

        // Fingerprinting runs before the upload loop, and uploading an original
        // legitimately needs a file — so watch the temp-file count DURING
        // fingerprinting rather than at the end of the whole pass.
        var fetched = 0
        var tempFilesDuringFingerprinting = 0
        source.onPlaintextData = { n in
            fetched = n
            tempFilesDuringFingerprinting = max(tempFilesDuringFingerprinting, source.tempFileCalls)
        }

        _ = await engine.sync(selections: [WatchSyncSelection(remote: "Drive", path: "Media")],
                              source: source, previousUploads: [:], previousRev: 0)

        XCTAssertEqual(fetched, 10, "every still should be fingerprinted from memory")
        XCTAssertEqual(tempFilesDuringFingerprinting, 0,
                       "stills must be fingerprinted in memory, never via a plaintext temp file")
    }

    /// The fingerprint cache is flushed AS the pass runs. It used to be written
    /// only after the last item, so a pass cut short — the user backgrounding
    /// the app, or RunningBoard reclaiming it, which it does BECAUSE of this
    /// work — banked nothing and the next pass re-decoded everything.
    func testFingerprintCacheIsPersistedDuringThePassNotOnlyAtTheEnd() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = MockSource(dir: tempDir)
        let count = 80
        source.files["Drive:Media"] = (0..<count).map {
            WatchSyncSourceFile(path: "Media/p\($0).jpg", name: "p\($0).jpg",
                                size: 5, modTime: "t1", mimeType: "image/jpeg")
        }
        for i in 0..<count { source.payloads["Drive:Media/p\(i).jpg"] = Data("photo-\(i)".utf8) }

        let cacheURL = tempDir.appendingPathComponent("blobcache", isDirectory: true)
            .appendingPathComponent("fingerprints.json")
        // Sample once, deep into the pass but well before it ends.
        var existedMidPass = false
        var sampled = false
        source.onPlaintextData = { n in
            guard n == 60, !sampled else { return }
            sampled = true
            existedMidPass = FileManager.default.fileExists(atPath: cacheURL.path)
        }

        _ = await engine.sync(selections: [WatchSyncSelection(remote: "Drive", path: "Media")],
                              source: source, previousUploads: [:], previousRev: 0)

        XCTAssertTrue(sampled, "the pass should have fingerprinted at least 60 stills")
        XCTAssertTrue(existedMidPass,
                      "fingerprint cache must already be on disk mid-pass so an interrupted pass banks its work")
    }

    /// Fails every file whose name contains "bad".
    private struct PickyTranscoder: WatchMediaTranscoding {
        func transcode(input: URL, kind: WatchMediaKind, plan: WatchTranscodePlan) async throws -> URL {
            if let name = try? String(contentsOf: input, encoding: .utf8), name == "bad" {
                throw WatchTranscodeError.exportFailed("Invalid sample cursor")
            }
            let out = input.deletingLastPathComponent().appendingPathComponent("transcoded-\(UUID().uuidString)")
            try FileManager.default.copyItem(at: input, to: out)
            return out
        }
    }

    func testAFailedItemIsReportedAgainstItsOwnSelectionOnly() async throws {
        let engine = WatchSyncEngine(
            uplink: MockUplink(), key: key, transcoder: PickyTranscoder(), screenClass: .regular,
            blobCacheDirectory: tempDir.appendingPathComponent("blobcache-picky", isDirectory: true),
            isFavorite: { _, _ in false }, publishPolicy: .debounced)
        let source = MockSource(dir: tempDir)
        source.files["Drive:Clips"] = [
            WatchSyncSourceFile(path: "Clips/broken.mp3", name: "broken.mp3", size: 3, modTime: "t1", mimeType: "audio/mpeg")]
        source.files["Drive:Songs"] = [
            WatchSyncSourceFile(path: "Songs/fine.mp3", name: "fine.mp3", size: 4, modTime: "t1", mimeType: "audio/mpeg")]
        source.payloads["Drive:Clips/broken.mp3"] = Data("bad".utf8)
        source.payloads["Drive:Songs/fine.mp3"] = Data("good".utf8)
        let clips = WatchSyncSelection(remote: "Drive", path: "Clips")
        let songs = WatchSyncSelection(remote: "Drive", path: "Songs")

        let result = await engine.sync(selections: [clips, songs], source: source, previousUploads: [:], previousRev: 0)

        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.uploaded, 1)
        XCTAssertEqual(result.selectionErrors[clips.id], "broken.mp3: Watch transcode failed: Invalid sample cursor")
        XCTAssertNil(result.selectionErrors[songs.id], "another selection's failure is not this one's")
    }

    func testPendingMusicMessageCountsSongsNotYetOnTheDevice() {
        let music = WatchSyncSelection(remote: "Drive", path: "Music", musicKey: "playlist:p", title: "Mix",
                                       files: ["Music/a.mp3", "Music/b.mp3", "Music/c.mp3"])
        XCTAssertEqual(
            WatchSyncManager.pendingMusicMessage(for: music) { _, path in path == "Music/a.mp3" },
            "Downloading 2 of 3 songs to this device first. They go to the watch as they arrive.")
        XCTAssertNil(WatchSyncManager.pendingMusicMessage(for: music) { _, _ in true })
        XCTAssertNil(WatchSyncManager.pendingMusicMessage(for: WatchSyncSelection(remote: "Drive", path: "Music")) { _, _ in false },
                     "folder selections have no song list")
    }

    func testTheFallbackAudioDecoderProducesAnAACFile() async throws {
        // One second of a 440 Hz tone as a WAV file.
        let wav = tempDir.appendingPathComponent("tone.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: wav, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 22_050, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
            buffer.frameLength = 22_050
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<22_050 { samples[i] = sinf(Float(i) * 2 * .pi * 440 / 22_050) * 0.5 }
            try file.write(from: buffer)
        }
        let out = tempDir.appendingPathComponent("tone.m4a")
        let plan = WatchTranscodePlan.plan(for: .regular, quality: .balanced)
        _ = try WatchMediaTranscoder.transcodeAudioWithAudioFile(input: wav, output: out, plan: plan)
        let duration = try await AVURLAsset(url: out).load(.duration).seconds
        XCTAssertEqual(duration, 1.0, accuracy: 0.2)
        let track = try await AVURLAsset(url: out).loadTracks(withMediaType: .audio).first
        XCTAssertNotNil(track)

        // Something that is not audio fails rather than producing an empty file.
        let junk = tempDir.appendingPathComponent("junk.mp3")
        try Data("not audio".utf8).write(to: junk)
        let junkOut = tempDir.appendingPathComponent("junk.m4a")
        XCTAssertThrowsError(try WatchMediaTranscoder.transcodeAudioWithAudioFile(input: junk, output: junkOut, plan: plan))
        XCTAssertFalse(FileManager.default.fileExists(atPath: junkOut.path))
    }

    func testAMusicSelectionSyncsOnlyItsListedSongs() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = MockSource(dir: tempDir)
        source.files["Drive:"] = [
            WatchSyncSourceFile(path: "Music/A/LP/01.mp3", name: "01.mp3", size: 9, modTime: "t1", mimeType: "audio/mpeg"),
            WatchSyncSourceFile(path: "Music/A/LP/02.mp3", name: "02.mp3", size: 9, modTime: "t1", mimeType: "audio/mpeg"),
            WatchSyncSourceFile(path: "Music/B/EP/01.mp3", name: "01.mp3", size: 9, modTime: "t1", mimeType: "audio/mpeg"),
        ]
        let selection = WatchSyncSelection(
            remote: "Drive", path: "Music", syncPhotos: false, syncVideos: false,
            musicKey: "playlist:p", title: "Mix", files: ["Music/A/LP/02.mp3", "Music/B/EP/01.mp3", "Music/gone.mp3"])

        let result = await engine.sync(selections: [selection], source: source, previousUploads: [:], previousRev: 0)

        XCTAssertEqual(result.uploaded, 2)
        XCTAssertEqual(Set(result.manifest?.entries.map(\.path) ?? []), ["Music/A/LP/02.mp3", "Music/B/EP/01.mp3"],
                       "the album's other song stays off the watch")
        XCTAssertEqual(result.perSelection[selection.id]?.items, 2)
    }

    func testVisibleMusicThenPhotosThenVideosGoBeforeAnythingHidden() {
        func entry(_ name: String, _ kind: WatchMediaKind, hidden: Bool = false) -> WatchManifestEntry {
            WatchManifestEntry(
                id: name, remote: "Drive", path: name, name: name, folder: "Drive:", kind: kind,
                version: "v1", encryptedBytes: 1, originalBytes: 1, hidden: hidden)
        }
        let mixed = [
            entry("hidden-song", .audio, hidden: true), entry("video-1", .video), entry("photo-1", .photo),
            entry("hidden-photo", .photo, hidden: true), entry("song-1", .audio), entry("photo-2", .photo),
            entry("hidden-video", .video, hidden: true), entry("song-2", .audio),
        ]
        XCTAssertEqual(WatchSyncPriority.ordered(mixed).map(\.id), [
            "song-1", "song-2", "photo-1", "photo-2", "video-1",
            "hidden-song", "hidden-photo", "hidden-video",
        ])
    }

    func testASongWithoutACoverOfItsOwnGetsItsAlbumCover() async throws {
        let uplink = MockUplink()
        var engine = makeEngine(uplink: uplink)
        engine.albumCover = { remote, path in Data("cover of \(remote):\(path)".utf8) }
        let source = MockSource(dir: tempDir)
        source.files["Drive:"] = [
            WatchSyncSourceFile(path: "Music/A/LP/01.mp3", name: "01.mp3", size: 9, modTime: "t1", mimeType: "audio/mpeg"),
        ]
        let selection = WatchSyncSelection(
            remote: "Drive", path: "Music", syncPhotos: false, syncVideos: false,
            musicKey: "album:a", title: "LP", files: ["Music/A/LP/01.mp3"])

        let result = await engine.sync(selections: [selection], source: source, previousUploads: [:], previousRev: 0)

        XCTAssertEqual(result.manifest?.entries.first?.thumbnail, Data("cover of Drive:Music/A/LP/01.mp3".utf8),
                       "a song with no embedded cover should carry its album's")
    }

    func testMusicSelectionFieldsPersistAndOldRowsDecodeWithoutThem() throws {
        let selection = WatchSyncSelection(
            remote: "Drive", path: "Music", createdDate: Date(timeIntervalSince1970: 1_790_000_000),
            musicKey: "artist:a", title: "A",
            files: ["/Music/x.mp3/"], ownedPinPaths: ["Music/x.mp3"])
        XCTAssertEqual(selection.files, ["Music/x.mp3"], "listed paths are normalized")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(WatchSyncSelection.self, from: encoder.encode(selection)), selection)

        let legacy = """
        {"id":"\(UUID().uuidString)","remote":"Drive","path":"Media",
         "createdDate":"2026-06-01T00:00:00Z","itemCount":3,"encryptedBytes":42}
        """
        let old = try decoder.decode(WatchSyncSelection.self, from: Data(legacy.utf8))
        XCTAssertNil(old.musicKey)
        XCTAssertNil(old.files)
        XCTAssertFalse(old.isMusic)
        XCTAssertEqual(old.displayName, "Media")
    }

    func testEngineFullPassUploadsMediaOnlyAndPublishesManifest() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = makeSource()
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        let result = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0
        )

        XCTAssertEqual(result.uploaded, 2, "notes.txt is not media")
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(uplink.items.count, 2)
        // Incremental publish under the debounced default: the FIRST item
        // publishes immediately (the watch shows something right away) and the
        // final flush covers the rest → two publishes for two fresh uploads.
        XCTAssertEqual(result.manifest?.rev, 2)
        XCTAssertEqual(uplink.manifests.count, 2, "first item publishes immediately; the flush covers the rest")
        XCTAssertEqual(uplink.manifests.map(\.rev), [1, 2], "rev increments monotonically per publish")
        XCTAssertEqual(result.manifest?.entries.count, 2)
        XCTAssertEqual(result.perSelection[selection.id]?.items, 2)

        // Favorites flow through.
        let song = result.manifest?.entries.first { $0.name == "fav-song.mp3" }
        XCTAssertEqual(song?.isFavorite, true)
        XCTAssertEqual(song?.kind, .audio)

        // Transport only ever carried ciphertext: blob decrypts back to
        // the source payload, plaintext absent from the wire bytes.
        let songId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/fav-song.mp3")
        let wire = try XCTUnwrap(uplink.items[songId])
        XCTAssertTrue(wire.blob.starts(with: WatchMediaCrypto.magic))
        XCTAssertNil(wire.blob.range(of: Data("song-data".utf8)))
        let sealed = try WatchMediaCrypto.decrypt(wire.blob, key: key)
        XCTAssertEqual(sealed, Data("song-data".utf8))

        // Sealed meta decrypts to the manifest entry.
        let meta = try WatchMediaCrypto.decrypt(wire.sealedMeta, key: key)
        let decoded = try JSONDecoder().decode(WatchManifestEntry.self, from: meta)
        XCTAssertEqual(decoded.id, songId)
        XCTAssertGreaterThan(decoded.encryptedBytes, 0)

        // Manifest ciphertext round-trips too.
        let manifestWire = try XCTUnwrap(uplink.manifests.last)
        let manifestPlain = try WatchMediaCrypto.decrypt(manifestWire.ciphertext, key: key)
        let manifest = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: manifestPlain)
        XCTAssertEqual(manifest.rev, 2)
        XCTAssertEqual(Set(manifest.entries.map(\.id)), Set(result.uploadedIndex.keys))
    }

    // MARK: - Watch offline cache: download → decrypt → cache → available
    //         (es.watch.media-unavailable-on-tap root-cause fix, build 873)

    /// THE critical fix's contract, end to end through the real shared
    /// transport protocols + crypto: the phone publishes encrypted blobs to
    /// a transport; the watch DOWNLOADS each manifest entry's blob from that
    /// SAME transport, the cached ciphertext is the unchanged ESWMED01 blob
    /// (encrypted at rest), and it decrypts back to the original media under
    /// the shared key — i.e. the item is now playable OFFLINE, no iPhone.
    /// Before build 873 the watch never reached this download path because
    /// the CloudKit transport gated on `ubiquityIdentityToken` (always nil
    /// on watchOS), so every tap fell back to "request from iPhone".
    func testWatchDownloadsDecryptsAndCachesItemForOfflinePlayback() async throws {
        // 1. Phone publishes (engine → mock transport).
        let transport = MockUplink()
        let engine = makeEngine(uplink: transport)
        let source = makeSource() // audio + photo
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")
        let result = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0)
        XCTAssertEqual(result.uploaded, 2)

        // 2. Watch downloads the photo blob from the transport (the path
        // that was dead pre-873) and caches the ciphertext UNCHANGED.
        let photoId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/photo.jpg")
        let cacheDir = tempDir.appendingPathComponent("watch-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let downloaded = try await transport.fetchItemCiphertext(id: photoId)
        let cached = cacheDir.appendingPathComponent("\(photoId).esw")
        try FileManager.default.moveItem(at: downloaded, to: cached) // = WatchLibraryStore.adoptBlob

        // The blob at rest is ciphertext (ESWMED01), never the plaintext.
        let atRest = try Data(contentsOf: cached)
        XCTAssertTrue(atRest.starts(with: WatchMediaCrypto.magic))
        XCTAssertNil(atRest.range(of: Data("photo".utf8)),
                     "the cached blob must be encrypted at rest")

        // 3. Decrypt-on-display (= WatchLibraryStore.decryptToTemporaryFile)
        // yields the original media → it plays offline.
        let display = cacheDir.appendingPathComponent("display.heic")
        try WatchMediaCrypto.decryptFile(at: cached, to: display, key: key)
        XCTAssertEqual(try Data(contentsOf: display), Data("photo".utf8),
                       "the downloaded+cached item decrypts to the original — playable with no iPhone")
    }

    /// When the transport is unreachable (signed-out / phone-free watch),
    /// the download fails cleanly with `.unavailable` — which is exactly the
    /// condition that routes the watch to the "request from iPhone" WC
    /// fallback. This pins that a reachable transport (the fixed state)
    /// succeeds and an unreachable one fails, so the fallback is ONLY a
    /// fallback.
    func testWatchDownloadFailsWhenTransportUnavailable() async throws {
        let transport = MockUplink()
        let engine = makeEngine(uplink: transport)
        _ = await engine.sync(
            selections: [WatchSyncSelection(remote: "Drive", path: "Media")],
            source: makeSource(), previousUploads: [:], previousRev: 0)
        let photoId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/photo.jpg")

        // Reachable transport → download succeeds (offline-ready).
        let ok = try await transport.fetchItemCiphertext(id: photoId)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ok.path))

        // Unreachable transport → throws .unavailable (→ WC fallback path).
        transport.downlinkUnavailable = true
        var threwUnavailable = false
        do {
            _ = try await transport.fetchItemCiphertext(id: photoId)
        } catch let error as WatchTransportError {
            if case .unavailable = error { threwUnavailable = true }
        }
        XCTAssertTrue(threwUnavailable,
                      "an unreachable transport must throw .unavailable, routing to the iPhone fallback")
    }

    // MARK: - Thumbnail sync (es.watch.thumbnail-sync, build 873)

    /// The manifest round-trips a per-item thumbnail blob through the sealed
    /// JSON coders used on the wire, and an absent thumbnail decodes to nil
    /// (backward-compatible).
    func testManifestThumbnailRefRoundTrips() throws {
        let withThumb = WatchManifestEntry(
            id: "id1", remote: "Drive", path: "p/v.mp4", name: "v.mp4",
            folder: "Drive:p", kind: .video, version: "1|t",
            thumbnail: Data("poster-bytes".utf8))
        let without = WatchManifestEntry(
            id: "id2", remote: "Drive", path: "p/a.mp3", name: "a.mp3",
            folder: "Drive:p", kind: .audio, version: "1|t")
        let manifest = WatchManifest(rev: 1, entries: [withThumb, without])

        let data = try WatchSyncJSON.encoder().encode(manifest)
        let decoded = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: data)
        XCTAssertEqual(decoded.entries.first { $0.id == "id1" }?.thumbnail,
                       Data("poster-bytes".utf8))
        XCTAssertNil(decoded.entries.first { $0.id == "id2" }?.thumbnail)
    }

    /// An OLD manifest (sealed before `thumbnail` existed) decodes with
    /// `thumbnail == nil` — no image, exactly the pre-thumbnail behaviour.
    func testOldManifestEntryDecodesThumbnailNil() throws {
        let legacy = """
        {"rev":1,"generatedAt":"2026-01-01T00:00:00Z","entries":[
          {"id":"a","remote":"Drive","path":"p/x.jpg","name":"x.jpg",
           "folder":"Drive:p","kind":"photo","version":"1|t",
           "encryptedBytes":10,"originalBytes":20,"isFavorite":false,"hidden":false}
        ]}
        """
        let decoded = try WatchSyncJSON.decoder().decode(
            WatchManifest.self, from: Data(legacy.utf8))
        XCTAssertNil(decoded.entries[0].thumbnail,
                     "absent thumbnail key must default to nil (blank row)")
    }

    /// The engine attaches a poster to each video/photo manifest entry and
    /// leaves audio posterless, sourced from the transcoder. The poster
    /// rides inside the (sealed) manifest — so it's delivered encrypted with
    /// the rest of the manifest, no separate transport hop.
    func testEngineEmitsThumbnailPerVisualItem() async throws {
        let uplink = MockUplink()
        let engine = WatchSyncEngine(
            uplink: uplink, key: key,
            transcoder: PosterTranscoder(),
            screenClass: .regular,
            blobCacheDirectory: tempDir.appendingPathComponent("blobcache-thumb", isDirectory: true),
            isFavorite: { _, _ in false })
        let source = makeSource() // photo + audio
        // Add a video so the video-poster path is covered too.
        source.files["Drive:Media"]?.append(
            WatchSyncSourceFile(path: "Media/clip.mp4", name: "clip.mp4",
                                size: 7, modTime: "t1", mimeType: "video/mp4"))
        source.payloads["Drive:Media/clip.mp4"] = Data("vid".utf8)

        let result = await engine.sync(
            selections: [WatchSyncSelection(remote: "Drive", path: "Media")],
            source: source, previousUploads: [:], previousRev: 0)

        let entries = try XCTUnwrap(result.manifest?.entries)
        XCTAssertEqual(entries.first { $0.name == "photo.jpg" }?.thumbnail,
                       Data("poster-photo".utf8))
        XCTAssertEqual(entries.first { $0.name == "clip.mp4" }?.thumbnail,
                       Data("poster-video".utf8))
        XCTAssertNil(entries.first { $0.name == "fav-song.mp3" }?.thumbnail,
                     "audio rows carry no poster")

        // The poster is inside the SEALED manifest on the wire (encrypted).
        let wire = try XCTUnwrap(uplink.manifests.last)
        XCTAssertNil(wire.ciphertext.range(of: Data("poster-photo".utf8)),
                     "the thumbnail must be encrypted within the sealed manifest")
        let plain = try WatchMediaCrypto.decrypt(wire.ciphertext, key: key)
        let manifest = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: plain)
        XCTAssertEqual(manifest.entries.first { $0.name == "photo.jpg" }?.thumbnail,
                       Data("poster-photo".utf8))
    }

    // MARK: - Watch sync source = offline mirror (round-9 #2 linkage)

    /// A WatchSyncSourceReading backed by a REAL encrypted OfflineMirrorStore,
    /// applying the SAME mime-synthesis the production OfflineMirrorSourceReader
    /// uses (rclone reports octet-stream for media, so the reader maps the
    /// file's classified kind to a kind-bearing mime). This is the bridge
    /// the watch engine reads from on device.
    private final class MirrorBackedSource: WatchSyncSourceReading, @unchecked Sendable {
        let mirror: OfflineMirrorStore
        let remote: String
        let pinPath: String
        init(mirror: OfflineMirrorStore, remote: String, pinPath: String) {
            self.mirror = mirror; self.remote = remote; self.pinPath = pinPath
        }
        func mediaFiles(remote: String, underPath path: String) async -> [WatchSyncSourceFile] {
            mirror.entries().compactMap { e in
                let full = pinPath.isEmpty ? e.relPath : "\(pinPath)/\(e.relPath)"
                let ext = (e.relPath as NSString).pathExtension.lowercased()
                let mime: String
                switch ext {
                case "jpg", "jpeg", "png", "heic": mime = "image/*"
                case "mp4", "mov": mime = "video/*"
                case "mp3", "m4a", "aac": mime = "audio/*"
                default: return nil
                }
                return WatchSyncSourceFile(path: full, name: (e.relPath as NSString).lastPathComponent,
                                           size: e.size, modTime: e.modTime, mimeType: mime)
            }
        }
        func plaintextTempFile(remote: String, filePath: String) async throws -> URL {
            let rel = pinPath.isEmpty ? filePath
                : String(filePath.dropFirst(pinPath.count + 1))
            return try mirror.decryptToTemporaryFile(relPath: rel)
        }
    }

    /// ROUND-9 #2 ROOT-CAUSE REGRESSION (es.watch.sync-folder): the watch
    /// pass enumerates its source from the Keep Offline mirror. When bug #1
    /// left the mirror unreadable (empty), the engine saw ZERO media and
    /// produced nothing — the exact "Sync to Watch does nothing" device
    /// symptom. With the offline DB now opening reliably, a populated mirror
    /// yields uploads; an empty mirror yields the explicit zero-item pass.
    /// This pins the linkage and the source bridge.
    func testWatchPassProducesItemsWhenMirrorReadableAndNoneWhenEmpty() async throws {
        // EMPTY mirror → the pass produces nothing (the broken-DB symptom).
        let emptyMirror = try OfflineMirrorStore(
            pinId: UUID(), base: tempDir.appendingPathComponent("empty"),
            kekSource: .stableWithLegacyFallback(stable: "stable-\(UUID().uuidString)", legacy: { [] }))
        let emptySource = MirrorBackedSource(mirror: emptyMirror, remote: "Drive", pinPath: "Media")
        let emptyResult = await makeEngine(uplink: MockUplink()).sync(
            selections: [WatchSyncSelection(remote: "Drive", path: "Media")],
            source: emptySource, previousUploads: [:], previousRev: 0)
        XCTAssertEqual(emptyResult.uploaded, 0,
                       "an unreadable/empty mirror yields a zero-item pass (the bug-#1 symptom)")
        emptyMirror.close()

        // POPULATED mirror (the fixed state) → media uploads, non-media skipped.
        let mirror = try OfflineMirrorStore(
            pinId: UUID(), base: tempDir.appendingPathComponent("full"),
            kekSource: .stableWithLegacyFallback(stable: "stable-\(UUID().uuidString)", legacy: { [] }))
        try mirror.storeFile(
            OfflineMirrorEntry(relPath: "photo.jpg", size: 5, modTime: "t1", mimeType: "application/octet-stream"),
            data: Data("photo".utf8))
        try mirror.storeFile(
            OfflineMirrorEntry(relPath: "clip.mp4", size: 6, modTime: "t1", mimeType: "application/octet-stream"),
            data: Data("video!".utf8))
        try mirror.storeFile(
            OfflineMirrorEntry(relPath: "notes.txt", size: 3, modTime: "t1", mimeType: "text/plain"),
            data: Data("abc".utf8))

        let uplink = MockUplink()
        let source = MirrorBackedSource(mirror: mirror, remote: "Drive", pinPath: "Media")
        let result = await makeEngine(uplink: uplink).sync(
            selections: [WatchSyncSelection(remote: "Drive", path: "Media")],
            source: source, previousUploads: [:], previousRev: 0)

        XCTAssertEqual(result.uploaded, 2, "only the photo + video are media; notes.txt is skipped")
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.manifest?.entries.count, 2)
        XCTAssertEqual(uplink.items.count, 2, "the pass actually transferred optimized blobs to the (mock) watch transport")
        // The transferred blobs decrypt back to the mirror's plaintext —
        // proving the transcode→encrypt→upload pipeline ran end to end off
        // the encrypted mirror, never re-downloading from the network.
        let photoId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/photo.jpg")
        let wire = try XCTUnwrap(uplink.items[photoId])
        XCTAssertEqual(try WatchMediaCrypto.decrypt(wire.blob, key: key), Data("photo".utf8))
        mirror.close()
    }

    func testEngineSecondPassIsIdempotentAndDeletesRemoved() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = makeSource()
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        let first = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0
        )

        // Unchanged second pass: nothing re-uploads, rev still bumps.
        let second = await engine.sync(
            selections: [selection], source: source,
            previousUploads: first.uploadedIndex, previousRev: first.manifest?.rev ?? 1
        )
        XCTAssertEqual(second.uploaded, 0)
        XCTAssertEqual(second.unchanged, 2)
        // First pass published two incremental manifests (rev 1, 2); an
        // all-unchanged second pass still publishes once to re-validate → rev 3.
        XCTAssertEqual(second.manifest?.rev, 3)

        // Drop the photo from the source → third pass deletes it.
        source.files["Drive:Media"]?.removeAll { $0.name == "photo.jpg" }
        let third = await engine.sync(
            selections: [selection], source: source,
            previousUploads: second.uploadedIndex, previousRev: second.manifest?.rev ?? 2
        )
        let photoId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/photo.jpg")
        XCTAssertEqual(third.deleted, 1)
        XCTAssertEqual(uplink.deletes, [photoId])
        XCTAssertNil(third.uploadedIndex[photoId])
        XCTAssertEqual(third.manifest?.entries.count, 1)
    }

    /// REGRESSION (watch sync "went backwards" with No Limit): a transient
    /// mirror outage must NOT delete already-synced media. When a selection's
    /// source is unavailable this pass it enumerates empty — identical on the
    /// wire to "user removed everything" — but the engine must carry the items
    /// forward (no transport delete, still in the manifest) so the watch keeps
    /// them. Contrast with `testEngineSecondPassIsIdempotentAndDeletesRemoved`,
    /// where an AVAILABLE-but-empty source DOES delete.
    func testEngineUnavailableSourceDoesNotDeleteSyncedItems() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = makeSource()
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        // Pass 1: two media items land.
        let first = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0
        )
        XCTAssertEqual(first.uploaded, 2)
        XCTAssertEqual(first.manifest?.entries.count, 2)

        // Pass 2: mirror blinks out — source enumerates empty AND reports
        // unavailable. Nothing must be deleted; the manifest must still carry
        // both items so the watch doesn't prune them.
        source.files["Drive:Media"] = []
        source.available["Drive:Media"] = false
        let second = await engine.sync(
            selections: [selection], source: source,
            previousUploads: first.uploadedIndex, previousRev: first.manifest?.rev ?? 1
        )
        XCTAssertEqual(second.deleted, 0, "an unreadable mirror must not delete synced media")
        XCTAssertTrue(uplink.deletes.isEmpty, "no transport deletes for a transient outage")
        XCTAssertEqual(second.manifest?.entries.count, 2, "both items carried forward in the manifest")
        XCTAssertEqual(second.uploadedIndex.count, 2, "uploaded index preserved across the outage")

        // Pass 3: mirror recovers but the photo really was removed → it deletes.
        source.available["Drive:Media"] = true
        source.files["Drive:Media"] = [
            WatchSyncSourceFile(path: "Media/fav-song.mp3", name: "fav-song.mp3", size: 9, modTime: "t1", mimeType: "audio/mpeg")
        ]
        let third = await engine.sync(
            selections: [selection], source: source,
            previousUploads: second.uploadedIndex, previousRev: second.manifest?.rev ?? 2
        )
        let photoId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/photo.jpg")
        XCTAssertEqual(third.deleted, 1, "a readable mirror that's genuinely missing the photo deletes it")
        XCTAssertEqual(uplink.deletes, [photoId])
        XCTAssertEqual(third.manifest?.entries.count, 1)
    }

    func testEngineVersionChangeReuploads() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = makeSource()
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        let first = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0
        )

        // Touch the photo (new modTime) → exactly one re-upload.
        source.files["Drive:Media"] = source.files["Drive:Media"]?.map { file in
            file.name == "photo.jpg"
                ? WatchSyncSourceFile(path: file.path, name: file.name, size: file.size, modTime: "t2", mimeType: file.mimeType)
                : file
        }
        let second = await engine.sync(
            selections: [selection], source: source,
            previousUploads: first.uploadedIndex, previousRev: 1
        )
        XCTAssertEqual(second.uploaded, 1)
        XCTAssertEqual(second.unchanged, 1)
    }

    func testEngineToleratesPerItemFailure() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = makeSource()
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")
        let photoId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/photo.jpg")
        uplink.failUploadsFor = [photoId]

        let result = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0
        )
        XCTAssertEqual(result.uploaded, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertNotNil(result.firstError)
        // The failed item is absent from the published manifest; the
        // good one made it.
        XCTAssertEqual(result.manifest?.entries.count, 1)
        XCTAssertNil(result.uploadedIndex[photoId])
    }

    // MARK: - Incremental "one by one" publish (es.watch.incremental-publish)

    /// The PRIMARY watch-sync UX fix: items must publish ONE BY ONE, not as a
    /// single end-of-batch manifest. In `.perItem` mode, after each successful
    /// item upload the engine re-publishes the sealed manifest at a fresh rev,
    /// so the watch can pull each item as it lands and the published count
    /// climbs per item. This pins (a) one manifest published per item, (b)
    /// strictly increasing rev per publish, and (c) each published manifest
    /// growing by exactly one entry and referencing only already-uploaded
    /// media. (Production uses `.debounced`, which trades per-item publishes
    /// for O(1)-ish per-item cost — see the debounce test below.)
    func testEnginePublishesManifestPerItemWithMonotonicRev() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink, publishPolicy: .perItem)
        let source = MockSource(dir: tempDir)
        // Five media items so the "one by one" growth is unambiguous.
        var files: [WatchSyncSourceFile] = []
        for i in 0..<5 {
            let name = "img\(i).jpg"
            files.append(WatchSyncSourceFile(
                path: "Media/\(name)", name: name, size: Int64(5 + i),
                modTime: "t1", mimeType: "image/jpeg"))
            source.payloads["Drive:Media/\(name)"] = Data("photo-\(i)".utf8)
        }
        source.files["Drive:Media"] = files
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        let result = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0)

        XCTAssertEqual(result.uploaded, 5)
        XCTAssertEqual(result.failed, 0)
        // One manifest published per item — NOT a single batch publish.
        XCTAssertEqual(uplink.manifests.count, 5)
        // Rev increments by one per publish, strictly monotonic.
        XCTAssertEqual(uplink.manifests.map(\.rev), [1, 2, 3, 4, 5])
        XCTAssertEqual(result.manifest?.rev, 5)

        // Each successive published manifest grows by exactly one entry, and
        // every entry it references has actually been uploaded by that point.
        for (index, published) in uplink.manifests.enumerated() {
            let plain = try WatchMediaCrypto.decrypt(published.ciphertext, key: key)
            let manifest = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: plain)
            XCTAssertEqual(manifest.entries.count, index + 1,
                           "manifest \(index) should reference \(index + 1) item(s) landed so far")
            for entry in manifest.entries {
                XCTAssertNotNil(uplink.items[entry.id],
                                "a published manifest must never reference media that isn't uploaded")
            }
        }
    }

    /// Failure isolation under incremental publish: a middle item that fails to
    /// upload must NOT abort the pass — the items before AND after it still
    /// upload and still publish, and no published manifest ever references the
    /// failed item's (absent) media.
    func testEngineIncrementalPublishIsolatesAFailingItem() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink, publishPolicy: .perItem)
        let source = MockSource(dir: tempDir)
        var files: [WatchSyncSourceFile] = []
        for i in 0..<4 {
            let name = "img\(i).jpg"
            files.append(WatchSyncSourceFile(
                path: "Media/\(name)", name: name, size: Int64(5 + i),
                modTime: "t1", mimeType: "image/jpeg"))
            source.payloads["Drive:Media/\(name)"] = Data("photo-\(i)".utf8)
        }
        // Reconciler sorts uploads by (folder, name)/id; pick a deterministic
        // victim by id so it sits in the middle of the upload order.
        source.files["Drive:Media"] = files
        let victimId = WatchManifestEntry.itemID(remote: "Drive", path: "Media/img2.jpg")
        uplink.failUploadsFor = [victimId]
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        let result = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0)

        // Three of four uploaded; the failing one is tallied and skipped.
        XCTAssertEqual(result.uploaded, 3)
        XCTAssertEqual(result.failed, 1)
        XCTAssertNotNil(result.firstError)
        // One publish per SUCCESSFUL item (the failed item triggers no publish).
        XCTAssertEqual(uplink.manifests.count, 3)
        XCTAssertEqual(uplink.manifests.map(\.rev), [1, 2, 3], "rev only advances on a real publish")
        // The failed item never appears in the index or any published manifest.
        XCTAssertNil(result.uploadedIndex[victimId])
        XCTAssertNil(result.manifest?.entries.first { $0.id == victimId })
        for published in uplink.manifests {
            let plain = try WatchMediaCrypto.decrypt(published.ciphertext, key: key)
            let manifest = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: plain)
            XCTAssertNil(manifest.entries.first { $0.id == victimId },
                         "the failed item must never be referenced by any published manifest")
        }
    }

    /// The `onItemPublished` callback fires after each successful publish with
    /// the growing published totals, so the phone-side manager can advance the
    /// live "Published to Watch" count as items appear one by one.
    func testEngineOnItemPublishedCallbackFiresPerItem() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink, publishPolicy: .perItem)
        let source = makeSource() // 2 media items (audio + photo)
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        actor Captured {
            var counts: [Int] = []
            var revs: [Int] = []
            var rollupItems: [Int] = []
            func record(_ count: Int, _ rev: Int, _ items: Int) {
                counts.append(count); revs.append(rev); rollupItems.append(items)
            }
        }
        let captured = Captured()

        _ = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0,
            onItemPublished: { rev, published, liveRollup in
                // The running per-selection rollup must climb with the publishes
                // so the watch-sync row's count/size update DURING the pass.
                let items = liveRollup[selection.id]?.items ?? 0
                Task { await captured.record(published.items, rev, items) }
            })

        // Allow the detached recording tasks to drain.
        for _ in 0..<50 where await captured.counts.count < 2 {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let counts = await captured.counts
        let revs = await captured.revs
        let rollupItems = await captured.rollupItems
        XCTAssertEqual(counts, [1, 2], "published count grows by one per item")
        XCTAssertEqual(revs, [1, 2], "callback sees the fresh per-item rev")
        XCTAssertEqual(rollupItems, [1, 2],
                       "live per-selection rollup climbs one item at a time during the pass")
    }

    /// The O(N²) fix (es.watch.publish-debounce): a manifest publish rebuilds +
    /// seals + uploads the WHOLE library, so production debounces it while
    /// per-item durability moves to the O(1) `onItemUploaded` hook. This pins:
    /// (a) every item still fires `onItemUploaded` the moment its media is on
    /// the transport (crash-resume never re-transcodes a landed item), (b)
    /// publishes happen every `maxPendingItems` with a final flush covering the
    /// tail, (c) every published manifest references only uploaded media, and
    /// (d) the engine caches the EXACT sealed bytes it uploaded (no caller-side
    /// re-encode/re-encrypt of the manifest).
    func testEngineDebouncedPublishKeepsPerItemDurability() async throws {
        let uplink = MockUplink()
        // Item-count trigger only: an infinite interval also proves the time
        // clause can't fire mid-test on a slow CI box.
        let engine = makeEngine(
            uplink: uplink,
            publishPolicy: WatchSyncPublishPolicy(maxPendingItems: 2, maxInterval: .infinity))
        let source = MockSource(dir: tempDir)
        var files: [WatchSyncSourceFile] = []
        for i in 0..<5 {
            let name = "img\(i).jpg"
            files.append(WatchSyncSourceFile(
                path: "Media/\(name)", name: name, size: Int64(5 + i),
                modTime: "t1", mimeType: "image/jpeg"))
            source.payloads["Drive:Media/\(name)"] = Data("photo-\(i)".utf8)
        }
        source.files["Drive:Media"] = files
        let selection = WatchSyncSelection(remote: "Drive", path: "Media")

        final class Uploaded: @unchecked Sendable {
            let lock = NSLock()
            var items: [String] = []
            func record(_ id: String) { lock.lock(); items.append(id); lock.unlock() }
        }
        let uploaded = Uploaded()

        let result = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0,
            onItemUploaded: { item in uploaded.record(item.entry.id) })

        XCTAssertEqual(result.uploaded, 5)
        XCTAssertEqual(result.failed, 0)
        // (a) durability: one onItemUploaded per item, no debouncing there.
        XCTAssertEqual(uploaded.items.count, 5, "every landed item is offered for O(1) persistence")
        XCTAssertEqual(Set(uploaded.items), Set(result.uploadedIndex.keys))
        // (b) publishes at items 2 and 4, final flush covers item 5.
        XCTAssertEqual(uplink.manifests.map(\.rev), [1, 2, 3])
        XCTAssertEqual(result.manifest?.rev, 3)
        XCTAssertEqual(result.manifest?.entries.count, 5, "the flush covers the tail")
        // (c) no published manifest ever references un-uploaded media.
        for published in uplink.manifests {
            let plain = try WatchMediaCrypto.decrypt(published.ciphertext, key: key)
            let manifest = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: plain)
            for entry in manifest.entries {
                XCTAssertNotNil(uplink.items[entry.id],
                                "a published manifest must never reference media that isn't uploaded")
            }
        }
        // (d) the cached sealed manifest is byte-identical to the last upload —
        // proof the caller never needs a second encode + encrypt.
        let cached = try Data(contentsOf: tempDir
            .appendingPathComponent("blobcache", isDirectory: true)
            .appendingPathComponent("manifest.esw"))
        XCTAssertEqual(cached, uplink.manifests.last?.ciphertext)
    }

    /// Large-library shape of the same fix: publish count (each one an
    /// O(library) rebuild + seal + upload) must scale with N / maxPendingItems,
    /// not with N — while durability stays exactly per-item. 300 items at a
    /// 25-item cadence → 12 publishes, 300 durability callbacks.
    func testEngineLargeLibraryPublishCountStaysBounded() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(
            uplink: uplink,
            publishPolicy: WatchSyncPublishPolicy(maxPendingItems: 25, maxInterval: .infinity))
        let source = MockSource(dir: tempDir)
        var files: [WatchSyncSourceFile] = []
        for i in 0..<300 {
            let name = "img\(String(format: "%03d", i)).jpg"
            files.append(WatchSyncSourceFile(
                path: "Media/\(name)", name: name, size: Int64(100 + i),
                modTime: "t1", mimeType: "image/jpeg"))
            source.payloads["Drive:Media/\(name)"] = Data("photo-\(i)".utf8)
        }
        source.files["Drive:Media"] = files

        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            func bump() { lock.lock(); count += 1; lock.unlock() }
        }
        let uploadedCount = Counter()

        let result = await engine.sync(
            selections: [WatchSyncSelection(remote: "Drive", path: "Media")],
            source: source, previousUploads: [:], previousRev: 0,
            onItemUploaded: { _ in uploadedCount.bump() })

        XCTAssertEqual(result.uploaded, 300)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(uploadedCount.count, 300, "durability stays strictly per-item")
        XCTAssertEqual(uplink.manifests.count, 12, "full republishes scale with N/25, not N")
        XCTAssertEqual(uplink.manifests.map(\.rev), Array(1...12))
        XCTAssertEqual(result.manifest?.entries.count, 300)
    }

    // MARK: - Sync filters (per-selection: kinds, size cap, subfolders, quality)

    func testQualityTierPlans() {
        let compact = WatchTranscodePlan.plan(for: .regular, quality: .compact)
        let balanced = WatchTranscodePlan.plan(for: .regular, quality: .balanced)
        let high = WatchTranscodePlan.plan(for: .regular, quality: .high)

        // Balanced must be bit-identical to the legacy single plan.
        XCTAssertEqual(balanced, WatchTranscodePlan.plan(for: .regular))

        XCTAssertEqual(compact.photoMaxLongEdgePixels, 496 * 2)
        XCTAssertEqual(balanced.photoMaxLongEdgePixels, 496 * 3)
        XCTAssertEqual(high.photoMaxLongEdgePixels, 496 * 4)
        XCTAssertLessThan(compact.heicQuality, balanced.heicQuality)
        XCTAssertLessThan(balanced.heicQuality, high.heicQuality)
        XCTAssertEqual(compact.audioBitrate, 64_000)
        XCTAssertEqual(high.audioBitrate, WatchTranscodePlan.audioBitrateCap)
        // The user's hard cap holds at every tier.
        for tier in WatchSyncQuality.allCases {
            XCTAssertLessThanOrEqual(
                WatchTranscodePlan.plan(for: .ultra, quality: tier).audioBitrate,
                WatchTranscodePlan.audioBitrateCap
            )
        }
    }

    func testSelectionFilterPredicates() {
        var selection = WatchSyncSelection(remote: "Drive", path: "Media")
        // Defaults: everything syncs.
        XCTAssertTrue(selection.includesFile(path: "Media/a.jpg", size: 1, kind: .photo))
        XCTAssertTrue(selection.includesFile(path: "Media/Sub/b.mp4", size: 1, kind: .video))

        // Kind toggles.
        selection.syncVideos = false
        XCTAssertFalse(selection.includesFile(path: "Media/Sub/b.mp4", size: 1, kind: .video))
        XCTAssertTrue(selection.includesFile(path: "Media/a.jpg", size: 1, kind: .photo))
        selection.syncVideos = true

        // Size cap applies to the ORIGINAL.
        selection.maxSourceBytes = 100
        XCTAssertTrue(selection.includesFile(path: "Media/a.jpg", size: 100, kind: .photo))
        XCTAssertFalse(selection.includesFile(path: "Media/a.jpg", size: 101, kind: .photo))
        selection.maxSourceBytes = nil

        // Subfolder exclusion: only direct children.
        selection.includeSubfolders = false
        XCTAssertTrue(selection.includesFile(path: "Media/a.jpg", size: 1, kind: .photo))
        XCTAssertFalse(selection.includesFile(path: "Media/Sub/b.jpg", size: 1, kind: .photo))

        // Whole-remote selection: direct children only when toggled off.
        var root = WatchSyncSelection(remote: "Drive", path: "")
        root.includeSubfolders = false
        XCTAssertTrue(root.includesFile(path: "top.jpg", size: 1, kind: .photo))
        XCTAssertFalse(root.includesFile(path: "Sub/deep.jpg", size: 1, kind: .photo))
    }

    func testEngineHonorsSelectionFilters() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = makeSource()
        source.files["Drive:Media"] = [
            WatchSyncSourceFile(path: "Media/photo.jpg", name: "photo.jpg", size: 5, modTime: "t1", mimeType: "image/jpeg"),
            WatchSyncSourceFile(path: "Media/big-movie.mp4", name: "big-movie.mp4", size: 5_000, modTime: "t1", mimeType: "video/mp4"),
            WatchSyncSourceFile(path: "Media/Sub/nested.jpg", name: "nested.jpg", size: 5, modTime: "t1", mimeType: "image/jpeg"),
            WatchSyncSourceFile(path: "Media/song.mp3", name: "song.mp3", size: 9, modTime: "t1", mimeType: "audio/mpeg"),
        ]
        source.payloads["Drive:Media/photo.jpg"] = Data("p".utf8)

        // Photos only, ≤100-byte originals, no subfolders.
        let selection = WatchSyncSelection(
            remote: "Drive", path: "Media",
            syncPhotos: true, syncVideos: false, syncAudio: false,
            maxSourceBytes: 100, includeSubfolders: false
        )
        let result = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0
        )
        XCTAssertEqual(result.uploaded, 1, "only the direct-child photo passes every filter")
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(result.manifest?.entries.map(\.name), ["photo.jpg"])
    }

    func testEngineFilterChangeRemovesExcludedItems() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = makeSource()
        var selection = WatchSyncSelection(remote: "Drive", path: "Media")

        let first = await engine.sync(
            selections: [selection], source: source,
            previousUploads: [:], previousRev: 0
        )
        XCTAssertEqual(first.uploaded, 2) // photo + audio

        // Turn audio off → the reconciler deletes the published song.
        selection.syncAudio = false
        let second = await engine.sync(
            selections: [selection], source: source,
            previousUploads: first.uploadedIndex, previousRev: 1
        )
        XCTAssertEqual(second.deleted, 1)
        XCTAssertEqual(second.manifest?.entries.map(\.name), ["photo.jpg"])
    }

    func testSelectionFiltersPersistAndOldRowsDecodeWithDefaults() throws {
        let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "watch-sync-test-password" }
        let url = tempDir.appendingPathComponent("filters.sqlite")
        let store = try WatchSyncStore(at: url, kekSource: kek)

        var selection = WatchSyncSelection(remote: "Drive", path: "Media")
        selection.syncVideos = false
        selection.maxSourceBytes = 50_000_000
        selection.includeSubfolders = false
        selection.quality = .high
        XCTAssertTrue(store.upsertSelection(selection))
        store.close()

        let reopened = try WatchSyncStore(at: url, kekSource: kek)
        let loaded = try XCTUnwrap(reopened.loadSelections().first)
        XCTAssertFalse(loaded.syncVideos)
        XCTAssertEqual(loaded.maxSourceBytes, 50_000_000)
        XCTAssertFalse(loaded.includeSubfolders)
        XCTAssertEqual(loaded.quality, .high)
        reopened.close()

        // Backward compatibility: a payload WITHOUT the filter keys (a
        // pre-851 row) decodes with permissive defaults.
        let legacyJSON = """
        {"id":"\(UUID().uuidString)","remote":"Drive","path":"Media",
         "createdDate":"2026-06-01T00:00:00Z","itemCount":3,"encryptedBytes":42}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = try decoder.decode(WatchSyncSelection.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.syncPhotos)
        XCTAssertTrue(legacy.syncVideos)
        XCTAssertTrue(legacy.syncAudio)
        XCTAssertNil(legacy.maxSourceBytes)
        XCTAssertTrue(legacy.includeSubfolders)
        XCTAssertEqual(legacy.quality, .balanced)
    }

    // MARK: - Store-write failure root cause (es.watch.sync-folder, build 867)

    /// ROUND-13 DEVICE ROOT CAUSE: the user saw "encrypted database write
    /// failed" because the on-device watchsync.sqlite couldn't be opened
    /// (its wrapped DEK didn't unwrap under the stable KEK OR any legacy
    /// key), so `store` was nil and EVERY `upsertSelection` returned false.
    ///
    /// This pins the contract the WatchSyncManager.openStore() recovery now
    /// guarantees: a watch-sync store created under an OLD rolling password
    /// is transparently re-keyed to the stable watch-sync KEK on open, the
    /// prior selection survives, and a NEW upsertSelection SUCCEEDS and
    /// round-trips. (The manager applies the same migration via
    /// `.stableWithLegacyFallback`.)
    func testWatchSyncStoreMigratesToStableKEKAndUpsertSucceeds() throws {
        let url = tempDir.appendingPathComponent("watchsync.sqlite")
        let stableSecret = "stable-watch-sync-\(UUID().uuidString)"
        let oldRollingPassword = "rolling-watch-pw-from-when-the-selection-was-made"

        // OLD build: store created with the rolling password as KEK.
        let legacyStore = try WatchSyncStore(
            at: url, kekSource: .rotatingPassword { oldRollingPassword })
        let saved = WatchSyncSelection(remote: "Drive", path: "Photos/Trip")
        XCTAssertTrue(legacyStore.upsertSelection(saved))
        legacyStore.close()

        // NEW build opens the SAME file with the stable source while the
        // rolling password is now EMPTY (locked). The legacy provider still
        // surfaces the old password, so the DEK unwraps + re-keys.
        let reopened = try WatchSyncStore(
            at: url,
            kekSource: .stableWithLegacyFallback(
                stable: stableSecret,
                legacy: { ["", oldRollingPassword].filter { !$0.isEmpty } }))
        XCTAssertEqual(reopened.loadSelections().map(\.locationDescription), [saved.locationDescription],
                       "the selection made under the old rolling password must survive the migration")
        // The actual user action: pick media types + Start Syncing → upsert.
        let newPick = WatchSyncSelection(
            remote: "Box", path: "Camera",
            syncPhotos: true, syncVideos: false, syncAudio: true)
        XCTAssertTrue(reopened.upsertSelection(newPick),
                      "after the store opens under the stable KEK, upsertSelection MUST succeed (no 'database write failed')")
        XCTAssertEqual(Set(reopened.loadSelections().map(\.locationDescription)),
                       [saved.locationDescription, newPick.locationDescription])
        reopened.close()

        // Durability: once re-keyed, the DB opens with NO legacy key at all
        // and the write still round-trips — so writes succeed whenever the
        // app is usable, regardless of unlock state.
        let afterMigration = try WatchSyncStore(
            at: url, kekSource: .stableWithLegacyFallback(stable: stableSecret, legacy: { [] }))
        XCTAssertEqual(afterMigration.loadSelections().count, 2)
        let third = WatchSyncSelection(remote: "S3", path: "bucket/media")
        XCTAssertTrue(afterMigration.upsertSelection(third))
        XCTAssertEqual(afterMigration.loadSelections().count, 3)
        afterMigration.close()
    }

    /// The "store can't open at all" case the openStore() recovery handles:
    /// when an existing file's DEK unwraps under NEITHER the stable KEK nor
    /// any legacy key, opening it THROWS (dekUnwrapFailed). The manager's
    /// recovery then orphans the file and creates a fresh stable-KEK store so
    /// upsertSelection succeeds. This pins the throw (the trigger) and that a
    /// fresh store at the same URL writes successfully.
    func testUnopenableStoreThrowsThenFreshStoreUpsertSucceeds() throws {
        let url = tempDir.appendingPathComponent("watchsync.sqlite")

        // Create a store under a key that will be unavailable later.
        let strandedKey = "stranded-\(UUID().uuidString)"
        let stranded = try WatchSyncStore(at: url, kekSource: .rotatingPassword { strandedKey })
        XCTAssertTrue(stranded.upsertSelection(WatchSyncSelection(remote: "Drive", path: "Old")))
        stranded.close()

        // Open with a stable KEK whose legacy list does NOT include the
        // stranded key → DEK can't unwrap → throws, exactly the condition that
        // left `store` nil on device.
        let stableSecret = "stable-\(UUID().uuidString)"
        XCTAssertThrowsError(
            try WatchSyncStore(
                at: url,
                kekSource: .stableWithLegacyFallback(stable: stableSecret, legacy: { ["wrong-key"] })),
            "an existing store whose DEK unwraps under no available key must throw — this is what openStore()'s recovery catches")

        // Recovery: orphan the un-openable file (as the manager does) and
        // create a fresh stable-KEK store. upsertSelection now succeeds.
        let stamp = Int(Date().timeIntervalSince1970)
        try FileManager.default.moveItem(at: url, to: URL(fileURLWithPath: url.path + ".orphaned-\(stamp)"))
        let fresh = try WatchSyncStore(
            at: url, kekSource: .stableWithLegacyFallback(stable: stableSecret, legacy: { [] }))
        let pick = WatchSyncSelection(remote: "Drive", path: "New")
        XCTAssertTrue(fresh.upsertSelection(pick),
                      "after recreate, the user's media-type pick persists — Start Syncing no longer reports a write failure")
        XCTAssertEqual(fresh.loadSelections().map(\.path), ["New"])
        fresh.close()
    }

    // MARK: - Hidden flag (watch privacy)

    /// The manifest round-trips the per-item `hidden` flag through the
    /// sealed-JSON coders used on the wire.
    func testManifestHiddenFlagRoundTrips() throws {
        let entry = WatchManifestEntry(
            id: "id1", remote: "Secret", path: "p/x.jpg", name: "x.jpg",
            folder: "Secret:p", kind: .photo, version: "1|t", hidden: true)
        let visible = WatchManifestEntry(
            id: "id2", remote: "Drive", path: "p/y.jpg", name: "y.jpg",
            folder: "Drive:p", kind: .photo, version: "1|t")
        let manifest = WatchManifest(rev: 3, entries: [entry, visible])

        let data = try WatchSyncJSON.encoder().encode(manifest)
        let decoded = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: data)

        XCTAssertEqual(decoded.entries.first { $0.id == "id1" }?.hidden, true)
        XCTAssertEqual(decoded.entries.first { $0.id == "id2" }?.hidden, false)
    }

    /// An OLD manifest (sealed before `hidden` existed — no such JSON key)
    /// decodes with `hidden == false`, preserving backward compatibility.
    func testOldManifestEntryDecodesHiddenFalse() throws {
        // Manifest JSON with NO "hidden" key, as the pre-feature encoder wrote.
        let legacy = """
        {"rev":1,"generatedAt":"2026-01-01T00:00:00Z","entries":[
          {"id":"a","remote":"Drive","path":"p/x.jpg","name":"x.jpg",
           "folder":"Drive:p","kind":"photo","version":"1|t",
           "encryptedBytes":10,"originalBytes":20,"isFavorite":false}
        ]}
        """
        let decoded = try WatchSyncJSON.decoder().decode(
            WatchManifest.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.entries.count, 1)
        XCTAssertEqual(decoded.entries[0].hidden, false,
                       "absent hidden key must default to false")
        XCTAssertEqual(decoded.entries[0].name, "x.jpg")
    }

    /// The engine tags an item hidden iff its SOURCE REMOTE is hidden, and
    /// hidden items STILL sync (same encrypted pipeline) — they're just
    /// flagged.
    func testEngineTagsItemsFromHiddenRemote() async throws {
        let uplink = MockUplink()
        let engine = WatchSyncEngine(
            uplink: uplink,
            key: key,
            transcoder: PassthroughTranscoder(),
            screenClass: .regular,
            blobCacheDirectory: tempDir.appendingPathComponent("blobcache", isDirectory: true),
            isFavorite: { _, _ in false },
            isRemoteHidden: { remote in remote == "Secret" }
        )
        let source = MockSource(dir: tempDir)
        source.files["Secret:Vault"] = [
            WatchSyncSourceFile(path: "Vault/secret.jpg", name: "secret.jpg",
                                size: 5, modTime: "t1", mimeType: "image/jpeg")
        ]
        source.files["Drive:Media"] = [
            WatchSyncSourceFile(path: "Media/public.jpg", name: "public.jpg",
                                size: 5, modTime: "t1", mimeType: "image/jpeg")
        ]
        source.payloads["Secret:Vault/secret.jpg"] = Data("secret".utf8)
        source.payloads["Drive:Media/public.jpg"] = Data("public".utf8)

        let result = await engine.sync(
            selections: [
                WatchSyncSelection(remote: "Secret", path: "Vault"),
                WatchSyncSelection(remote: "Drive", path: "Media")
            ],
            source: source, previousUploads: [:], previousRev: 0)

        // Both items synced (hidden ones still go through the pipeline).
        XCTAssertEqual(result.uploaded, 2)
        let entries = try XCTUnwrap(result.manifest?.entries)
        XCTAssertEqual(entries.first { $0.name == "secret.jpg" }?.hidden, true)
        XCTAssertEqual(entries.first { $0.name == "public.jpg" }?.hidden, false)

        // The hidden item's media is actually on the transport.
        let secretId = WatchManifestEntry.itemID(remote: "Secret", path: "Vault/secret.jpg")
        XCTAssertNotNil(uplink.items[secretId])
    }

    /// PRIORITY 2 regression (build 884, es.watch.hidden-flag-not-applied):
    /// when a remote's source-hidden check returns true, EVERY resulting
    /// manifest entry from that remote must be tagged hidden=true — including
    /// when the same pass also folds in already-uploaded items via the
    /// browse-metadata refresh. The on-device bug was the injected closure
    /// returning false for a hidden folder (it consulted `SharedData.isRemoteHidden`,
    /// which is false while preview/developer mode is on — the exact state the
    /// user is in when syncing a hidden folder). Here we assert the engine
    /// honours a true source-hidden closure across MULTIPLE files and a
    /// re-published (previously-uploaded) entry.
    func testHiddenSourceFlagAppliedToEveryEntryAndRepublish() async throws {
        let uplink = MockUplink()
        let engine = WatchSyncEngine(
            uplink: uplink,
            key: key,
            transcoder: PassthroughTranscoder(),
            screenClass: .regular,
            blobCacheDirectory: tempDir.appendingPathComponent("blobcache2", isDirectory: true),
            isFavorite: { _, _ in false },
            // Stand-in for the FIXED production closure
            // (SharedData.isRemoteHiddenSource || FavoritesManager.isRemoteHiddenFromTV):
            // a hidden-source remote returns true regardless of preview mode.
            isRemoteHidden: { remote in remote == "Private" }
        )
        let source = MockSource(dir: tempDir)
        source.files["Private:Album"] = [
            WatchSyncSourceFile(path: "Album/one.jpg", name: "one.jpg",
                                size: 5, modTime: "t1", mimeType: "image/jpeg"),
            WatchSyncSourceFile(path: "Album/two.jpg", name: "two.jpg",
                                size: 6, modTime: "t1", mimeType: "image/jpeg")
        ]
        source.payloads["Private:Album/one.jpg"] = Data("one".utf8)
        source.payloads["Private:Album/two.jpg"] = Data("two".utf8)

        let result = await engine.sync(
            selections: [WatchSyncSelection(remote: "Private", path: "Album")],
            source: source, previousUploads: [:], previousRev: 0)

        let entries = try XCTUnwrap(result.manifest?.entries)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.allSatisfy { $0.hidden },
                      "EVERY entry from a hidden-source remote must be hidden=true")

        // A SECOND pass over the SAME (now already-uploaded) items must keep
        // them hidden via the browse-metadata refresh path (the engine
        // re-stamps `hidden` from the freshly-built desired list).
        let result2 = await engine.sync(
            selections: [WatchSyncSelection(remote: "Private", path: "Album")],
            source: source,
            previousUploads: result.uploadedIndex,
            previousRev: result.manifest?.rev ?? 0)
        let entries2 = try XCTUnwrap(result2.manifest?.entries)
        XCTAssertTrue(entries2.allSatisfy { $0.hidden },
                      "re-published (unchanged) hidden-source entries stay hidden=true")
    }

    // MARK: - Custom hidden-content passcode (shared hash core)

    func testPasscodeFormatValidation() {
        XCTAssertTrue(WatchHiddenPasscodeHash.isValidFormat("1234"))
        XCTAssertTrue(WatchHiddenPasscodeHash.isValidFormat("123456"))
        XCTAssertFalse(WatchHiddenPasscodeHash.isValidFormat("123"), "too short")
        XCTAssertFalse(WatchHiddenPasscodeHash.isValidFormat("1234567"), "too long")
        XCTAssertFalse(WatchHiddenPasscodeHash.isValidFormat("12a4"), "non-digit")
        XCTAssertFalse(WatchHiddenPasscodeHash.isValidFormat(""), "empty")
    }

    func testPasscodeSetVerifyAndReject() {
        let record = try! XCTUnwrap(WatchHiddenPasscodeHash.makeRecord(for: "4827"))
        XCTAssertTrue(WatchHiddenPasscodeHash.verify("4827", against: record),
                      "correct passcode verifies")
        XCTAssertFalse(WatchHiddenPasscodeHash.verify("4826", against: record),
                       "wrong passcode rejected")
        XCTAssertFalse(WatchHiddenPasscodeHash.verify("48270", against: record),
                       "different length rejected")
        XCTAssertFalse(WatchHiddenPasscodeHash.verify("abcd", against: record),
                       "malformed rejected")
    }

    func testPasscodeStoredAsSaltedHashNotPlaintext() {
        let record = try! XCTUnwrap(WatchHiddenPasscodeHash.makeRecord(for: "135790"))
        // The stored hash must not contain the plaintext digits' bytes, and
        // the salt must be non-empty + 32-byte SHA-256 output.
        XCTAssertEqual(record.hash.count, 32)
        XCTAssertFalse(record.salt.isEmpty)
        XCTAssertNil(record.hash.range(of: Data("135790".utf8)),
                     "plaintext code must not appear in the stored hash")
    }

    func testPasscodeSaltIsRandomPerSet() {
        let a = try! XCTUnwrap(WatchHiddenPasscodeHash.makeRecord(for: "0000"))
        let b = try! XCTUnwrap(WatchHiddenPasscodeHash.makeRecord(for: "0000"))
        XCTAssertNotEqual(a.salt, b.salt, "fresh salt per record")
        XCTAssertNotEqual(a.hash, b.hash, "same code, different salt → different hash")
        // Both still verify against their own record.
        XCTAssertTrue(WatchHiddenPasscodeHash.verify("0000", against: a))
        XCTAssertTrue(WatchHiddenPasscodeHash.verify("0000", against: b))
    }

    func testPasscodeMakeRecordRejectsBadFormat() {
        XCTAssertNil(WatchHiddenPasscodeHash.makeRecord(for: "12"))
        XCTAssertNil(WatchHiddenPasscodeHash.makeRecord(for: "12345678"))
        XCTAssertNil(WatchHiddenPasscodeHash.makeRecord(for: "12x4"))
    }

    // MARK: - Phase 2: relative path + browse mode round-trip

    /// `relativePath` + `browseStructured` survive the sealed wire coders,
    /// and an entry written before they existed decodes flat (nil / false).
    func testManifestRelativePathAndModeRoundTrip() throws {
        let structured = WatchManifestEntry(
            id: "id1", remote: "Drive", path: "Trips/Iceland/Day 2/g.heic",
            name: "g.heic", folder: "Drive:Trips/Iceland/Day 2",
            kind: .photo, version: "1|t",
            relativePath: "Iceland/Day 2/g.heic", browseStructured: true)
        let manifest = WatchManifest(rev: 3, entries: [structured])
        let encoded = try WatchSyncJSON.encoder().encode(manifest)
        let decoded = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: encoded)
        XCTAssertEqual(decoded.entries.first?.relativePath, "Iceland/Day 2/g.heic")
        XCTAssertEqual(decoded.entries.first?.browseStructured, true)

        // Legacy entry: no relativePath / browseStructured keys → flat defaults.
        let legacyJSON = """
        {"rev":1,"generatedAt":"2024-01-01T00:00:00Z","entries":[
          {"id":"x","remote":"Drive","path":"a/b.jpg","name":"b.jpg",
           "folder":"Drive:a","kind":"photo","version":"1|t"}]}
        """
        let legacy = try WatchSyncJSON.decoder().decode(
            WatchManifest.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.entries.first?.relativePath)
        XCTAssertEqual(legacy.entries.first?.browseStructured, false)
    }

    /// The selection's browse mode + per-file relative-path derivation, and
    /// that browseMode survives the encrypted registry round-trip.
    func testSelectionBrowseModePersistsAndRelativePath() throws {
        let sel = WatchSyncSelection(remote: "Drive", path: "Photos/Trip", browseMode: .structured)
        XCTAssertEqual(sel.relativePath(forFilePath: "Photos/Trip/Day1/a.jpg"), "Day1/a.jpg")
        XCTAssertEqual(sel.relativePath(forFilePath: "Photos/Trip/a.jpg"), "a.jpg")
        // Whole-remote selection: relative path is the file path unchanged.
        let whole = WatchSyncSelection(remote: "Drive", path: "")
        XCTAssertEqual(whole.relativePath(forFilePath: "Sub/x.mov"), "Sub/x.mov")

        let url = tempDir.appendingPathComponent("watchsync.sqlite")
        let store = try WatchSyncStore(at: url, kekSource: kek)
        XCTAssertTrue(store.upsertSelection(sel))
        store.close()
        let reopened = try WatchSyncStore(at: url, kekSource: kek)
        XCTAssertEqual(reopened.loadSelections().first?.browseMode, .structured)
        reopened.close()
    }

    // MARK: - Phase 2: flat-vs-structured tree building

    private func structuredEntries() -> [WatchManifestEntry] {
        func e(_ rel: String, _ kind: WatchMediaKind = .photo) -> WatchManifestEntry {
            WatchManifestEntry(
                id: rel, remote: "Drive", path: "Root/\(rel)",
                name: (rel as NSString).lastPathComponent,
                folder: "Drive:Root/\((rel as NSString).deletingLastPathComponent)",
                kind: kind, version: "1|t",
                relativePath: rel, browseStructured: true)
        }
        return [
            e("top.heic"),
            e("Iceland/glacier.mov", .video),
            e("Iceland/aurora.heic"),
            e("Iceland/Day 2/geyser.heic"),
            e("Japan/kyoto.heic"),
        ]
    }

    func testTreeRootLevelListsChildFoldersAndRootFiles() {
        let level = WatchFolderTree.level(of: structuredEntries(), at: "")
        // Two child folders (Iceland, Japan) + one root file (top.heic).
        var folders: [String] = []
        var files: [String] = []
        for node in level.nodes {
            switch node {
            case let .folder(name, _, count): folders.append("\(name):\(count)")
            case let .file(entry, _): files.append(entry.name)
            }
        }
        XCTAssertEqual(folders, ["Iceland:3", "Japan:1"], "child folders sorted, recursive counts")
        XCTAssertEqual(files, ["top.heic"])
        XCTAssertEqual(level.playableEntries.map(\.name), ["top.heic"])
    }

    func testTreeDescendsIntoSubfolder() {
        let entries = structuredEntries()
        let iceland = WatchFolderTree.level(of: entries, at: "Iceland")
        var folders: [String] = []
        var files: [String] = []
        for node in iceland.nodes {
            switch node {
            case let .folder(name, prefix, _): folders.append("\(name)|\(prefix)")
            case let .file(entry, _): files.append(entry.name)
            }
        }
        XCTAssertEqual(folders, ["Day 2|Iceland/Day 2"], "nested folder with full descend prefix")
        XCTAssertEqual(files, ["aurora.heic", "glacier.mov"], "level files name-sorted")
        // Deepest level: only the file, no folders.
        let deep = WatchFolderTree.level(of: entries, at: "Iceland/Day 2")
        XCTAssertEqual(deep.playableEntries.map(\.name), ["geyser.heic"])
        XCTAssertFalse(deep.nodes.contains {
            if case .folder = $0 { return true } else { return false }
        })
    }

    func testTreeFlatEntriesCoversEveryItem() {
        let flat = WatchFolderTree.flatEntries(structuredEntries())
        XCTAssertEqual(flat.count, 5, "flat mode shows every recursively-synced item")
    }

    /// Pre-relativePath entries (relativePath == nil) fall back to a FLAT
    /// render: every one sits at the root level keyed by its name.
    func testTreeLegacyEntriesRenderFlatAtRoot() {
        let legacy = [
            WatchManifestEntry(id: "1", remote: "D", path: "a.jpg", name: "a.jpg",
                               folder: "D:", kind: .photo, version: "1|t"),
            WatchManifestEntry(id: "2", remote: "D", path: "b.jpg", name: "b.jpg",
                               folder: "D:", kind: .photo, version: "1|t"),
        ]
        let level = WatchFolderTree.level(of: legacy, at: "")
        XCTAssertEqual(level.playableEntries.map(\.name), ["a.jpg", "b.jpg"])
        XCTAssertFalse(level.nodes.contains {
            if case .folder = $0 { return true } else { return false }
        }, "no folders synthesized from pre-relativePath entries")
    }

    // MARK: - Phase 2: grid/list selection → player index

    /// A tapped file in a structured level opens the player on THAT level's
    /// file list at the matching index — the parity the grid/list share.
    func testStructuredFileNodeIndexMatchesPlayableEntries() {
        let level = WatchFolderTree.level(of: structuredEntries(), at: "Iceland")
        for node in level.nodes {
            if case let .file(entry, playlistIndex) = node {
                XCTAssertEqual(level.playableEntries[playlistIndex].id, entry.id,
                               "the file node's index addresses itself in the playlist")
            }
        }
    }

    // MARK: - Phase 2: engine stamps relative path + structured flag

    func testEngineStampsRelativePathAndStructuredFlag() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = MockSource(dir: tempDir)
        source.files["Drive:Trip"] = [
            WatchSyncSourceFile(path: "Trip/a.jpg", name: "a.jpg", size: 5, modTime: "t", mimeType: "image/jpeg"),
            WatchSyncSourceFile(path: "Trip/Sub/b.jpg", name: "b.jpg", size: 6, modTime: "t", mimeType: "image/jpeg"),
        ]
        source.payloads["Drive:Trip/a.jpg"] = Data("a".utf8)
        source.payloads["Drive:Trip/Sub/b.jpg"] = Data("b".utf8)

        let selection = WatchSyncSelection(
            remote: "Drive", path: "Trip", includeSubfolders: true, browseMode: .structured)
        let result = await engine.sync(
            selections: [selection], source: source, previousUploads: [:], previousRev: 0)
        let entries = try XCTUnwrap(result.manifest?.entries)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        XCTAssertEqual(byName["a.jpg"]?.relativePath, "a.jpg")
        XCTAssertEqual(byName["b.jpg"]?.relativePath, "Sub/b.jpg")
        XCTAssertEqual(byName["a.jpg"]?.browseStructured, true)
        XCTAssertEqual(byName["b.jpg"]?.browseStructured, true)
    }

    /// A FLAT, single-level selection never marks items structured (no tree
    /// to preserve), and still carries the relative path.
    func testEngineFlatSelectionDoesNotMarkStructured() async throws {
        let uplink = MockUplink()
        let engine = makeEngine(uplink: uplink)
        let source = MockSource(dir: tempDir)
        source.files["Drive:Trip"] = [
            WatchSyncSourceFile(path: "Trip/a.jpg", name: "a.jpg", size: 5, modTime: "t", mimeType: "image/jpeg"),
        ]
        source.payloads["Drive:Trip/a.jpg"] = Data("a".utf8)
        let selection = WatchSyncSelection(
            remote: "Drive", path: "Trip", includeSubfolders: true, browseMode: .flat)
        let result = await engine.sync(
            selections: [selection], source: source, previousUploads: [:], previousRev: 0)
        XCTAssertEqual(result.manifest?.entries.first?.browseStructured, false)
        XCTAssertEqual(result.manifest?.entries.first?.relativePath, "a.jpg")
    }

    // MARK: - WatchConnectivity direct-push reconciliation (PRIORITY 1)

    /// Fresh ledger: every cached item is pending a WC transfer, in order.
    func testWCPushPendingTransfersFreshLedger() {
        let entries = [entry("a.mov"), entry("b.mov"), entry("c.mov")]
        let cached = Set(entries.map(\.id))
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: entries, cachedItemIDs: cached, ledger: .init())
        XCTAssertEqual(pending, entries.map(\.id))
    }

    /// Only blobs actually on disk (cached) can be transferred — an entry
    /// whose ciphertext isn't cached yet is NOT pushed.
    func testWCPushSkipsUncachedEntries() {
        let a = entry("a.mov")
        let b = entry("b.mov")
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: [a, b], cachedItemIDs: [a.id], ledger: .init())
        XCTAssertEqual(pending, [a.id])
    }

    /// An item already handed to transferFile at its CURRENT version is not
    /// re-pushed — a no-change pass / reachability flap sends nothing.
    func testWCPushSkipsAlreadyDeliveredSameVersion() {
        let a = entry("a.mov", version: "v1")
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: a.id, version: "v1")
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: [a], cachedItemIDs: [a.id], ledger: ledger)
        XCTAssertTrue(pending.isEmpty)
    }

    /// A version bump (re-transcode) re-pushes the item even though it was
    /// delivered before.
    func testWCPushReDeliversOnVersionBump() {
        let old = entry("a.mov", version: "v1")
        let new = entry("a.mov", version: "v2")
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: old.id, version: "v1")
        let pending = WatchWCPushReconciler.pendingTransfers(
            manifestEntries: [new], cachedItemIDs: [new.id], ledger: ledger)
        XCTAssertEqual(pending, [new.id])
    }

    /// Pruning drops ledger entries for items no longer in the library so a
    /// re-added id is treated as new (and the ledger never grows unbounded).
    func testWCDeliveryLedgerPrunesDeletedItems() {
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: "keep", version: "1")
        ledger.markEnqueued(id: "drop", version: "1")
        ledger.prune(keepingOnly: ["keep"])
        XCTAssertEqual(ledger.delivered, ["keep": "1"])
    }

    /// The ledger round-trips through Codable (it is persisted in
    /// UserDefaults on the phone).
    func testWCDeliveryLedgerCodableRoundTrip() throws {
        var ledger = WatchWCDeliveryLedger()
        ledger.markEnqueued(id: "x", version: "v9")
        let data = try JSONEncoder().encode(ledger)
        let decoded = try JSONDecoder().decode(WatchWCDeliveryLedger.self, from: data)
        XCTAssertEqual(decoded, ledger)
    }

    // MARK: - Set-passcode flow (PRIORITY 2)

    /// A well-formed first entry advances to the confirm phase.
    func testPasscodeSetFlowValidFirstEntryAdvances() {
        XCTAssertEqual(
            WatchPasscodeSetFlow.enterStep(firstCode: "1234"),
            .advanceToConfirm)
    }

    /// A too-short / non-numeric first entry is rejected with a format error
    /// and stays in the enter phase (the view clears the digits).
    func testPasscodeSetFlowRejectsBadFormat() {
        if case .invalidFormat = WatchPasscodeSetFlow.enterStep(firstCode: "12") {
            // expected
        } else {
            XCTFail("short code should be invalidFormat")
        }
        if case .invalidFormat = WatchPasscodeSetFlow.enterStep(firstCode: "12ab") {
            // expected
        } else {
            XCTFail("non-numeric code should be invalidFormat")
        }
    }

    /// A confirm that matches the first entry commits exactly that code.
    func testPasscodeSetFlowMatchingConfirmCommits() {
        XCTAssertEqual(
            WatchPasscodeSetFlow.confirmStep(firstCode: "4321", confirmCode: "4321"),
            .commit(code: "4321"))
    }

    /// A confirm that does NOT match restarts at the enter phase with an error
    /// — never commits the wrong code.
    func testPasscodeSetFlowMismatchedConfirmRestarts() {
        if case .mismatch = WatchPasscodeSetFlow.confirmStep(firstCode: "1234", confirmCode: "5678") {
            // expected
        } else {
            XCTFail("non-matching confirm should be a mismatch, not a commit")
        }
    }

    /// A 6-digit code is within range and commits.
    func testPasscodeSetFlowSixDigitsAllowed() {
        XCTAssertEqual(
            WatchPasscodeSetFlow.enterStep(firstCode: "123456"),
            .advanceToConfirm)
        XCTAssertEqual(
            WatchPasscodeSetFlow.confirmStep(firstCode: "123456", confirmCode: "123456"),
            .commit(code: "123456"))
    }

    // MARK: - BG continued-processing keepalive + resume (PRIORITY 3)

    /// A keepalive nudge moves progress forward by one unit while below the
    /// ceiling, so a quiet transcode keeps the continued task alive.
    func testKeepaliveNudgesForwardBelowCeiling() {
        XCTAssertEqual(
            WatchOptimizeKeepalivePolicy.keepaliveNudge(current: 10, ceiling: 99), 11)
    }

    /// The nudge never crosses the ceiling — it can't report a unit done
    /// before the encoder actually finishes it.
    func testKeepaliveNeverExceedsCeiling() {
        XCTAssertEqual(
            WatchOptimizeKeepalivePolicy.keepaliveNudge(current: 99, ceiling: 99), 99)
        XCTAssertEqual(
            WatchOptimizeKeepalivePolicy.keepaliveNudge(current: 150, ceiling: 99), 150)
    }

    func testHungOptimizePassIsAbandonedSoThePillCannotStayForever() {
        // Recent progress: keep waiting.
        XCTAssertFalse(WatchOptimizeKeepalivePolicy.shouldAbandon(sinceRealProgress: 60, sinceStart: 120))
        // Nothing finished for the stall limit: let go.
        XCTAssertTrue(WatchOptimizeKeepalivePolicy.shouldAbandon(
            sinceRealProgress: WatchOptimizeKeepalivePolicy.stallLimit, sinceStart: 700))
        // Busy but up too long: let go anyway.
        XCTAssertTrue(WatchOptimizeKeepalivePolicy.shouldAbandon(
            sinceRealProgress: 5, sinceStart: WatchOptimizeKeepalivePolicy.maxTaskDuration))
        // The stall limit is far shorter than the ~33 min a hung item could previously hold the pill.
        XCTAssertLessThan(WatchOptimizeKeepalivePolicy.stallLimit, 33 * 60)
    }

    /// The ceiling is one unit shy of the total so a keepalive alone can never
    /// hit 100 % — only a real success reports completion.
    func testKeepaliveCeilingIsOneBelowTotal() {
        XCTAssertEqual(WatchOptimizeKeepalivePolicy.keepaliveCeiling(total: 500), 499)
        XCTAssertEqual(WatchOptimizeKeepalivePolicy.keepaliveCeiling(total: 0), 0)
    }

    /// An expiration with items remaining is resumable; one with nothing left
    /// is not (the pass already finished).
    func testResumeDecision() {
        XCTAssertTrue(WatchOptimizeKeepalivePolicy.shouldResume(itemsRemaining: 3))
        XCTAssertFalse(WatchOptimizeKeepalivePolicy.shouldResume(itemsRemaining: 0))
    }
}
