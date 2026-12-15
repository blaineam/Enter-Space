//
//  FileProviderOfflineTests.swift
//  EnterSpaceTests
//
//  The File Provider extension serving Keep Offline content when a remote is
//  unreachable (read-only). What is tested here is everything the extension
//  decides and reads through shared code:
//    - OfflineMirrorListing: a folder's children from mirror entries, the
//      path down to pins below it, single-file pins, name normalization;
//    - OfflineMirrorReader: reading the app's registry + mirrors READ-ONLY
//      (never creating or writing anything), streaming a file out, and
//      answering nothing when the key is missing or wrong;
//    - EncryptedSQLiteStore's read-only mode, next to a live writer;
//    - OfflineMirrorLocation: the one-time move into the shared container;
//    - FolderChangeStore's record of which folders the system holds, and
//      FileProviderLogic's decision of what an offline listing may contain
//      (a partial listing must never reach a folder the system already has);
//    - which errors count as "unreachable".
//
//  Everything runs in per-test temp directories with a fixed KEK: no
//  Keychain, no app-group container, no network.
//

import XCTest
import FileProvider
@testable import EnterSpace

final class FileProviderOfflineTests: XCTestCase {

    typealias E = FolderChangeLogic.Entry

    private var tempDir: URL!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "fpe-offline-test-password" }
    private let modTime = "2026-06-11T10:00:00Z"

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileProviderOfflineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private var base: URL { tempDir.appendingPathComponent("OfflineFiles", isDirectory: true) }

    private func entry(_ relPath: String, size: Int64 = 3) -> OfflineMirrorEntry {
        OfflineMirrorEntry(relPath: relPath, size: size, modTime: modTime, mimeType: "application/octet-stream")
    }

    /// Write a pin and its mirrored files the way the app does, then close
    /// every store (the reader is another process in production).
    @discardableResult
    private func makePin(remote: String = "Drive", path: String, files: [String: Data], fileCount: Int? = nil) throws -> OfflinePin {
        let pin = OfflinePin(remote: remote, path: path, lastSyncStatus: .upToDate, fileCount: fileCount ?? files.count)
        let registry = try OfflinePinStore(at: base.appendingPathComponent("pins.sqlite"), kekSource: kek)
        XCTAssertTrue(registry.upsert(pin))
        registry.close()
        let mirror = try OfflineMirrorStore(pinId: pin.id, base: base.appendingPathComponent("mirrors"), kekSource: kek)
        for (relPath, data) in files {
            try mirror.storeFile(entry(relPath, size: Int64(data.count)), data: data)
        }
        mirror.close()
        return pin
    }

    private func makeReader(kek override: EncryptedSQLiteKEKSource?? = nil) -> OfflineMirrorReader {
        let source: EncryptedSQLiteKEKSource? = override ?? kek
        return OfflineMirrorReader(baseDirectory: base, kekSource: { source }, pinCacheLifetime: 0)
    }

    private func names(_ items: [OfflineMirrorListing.Item]?) -> [String] {
        (items ?? []).map { $0.isDir ? "\($0.name)/" : $0.name }
    }

    /// Every file under `url`, with its size: proof that nothing was created or changed.
    private func fingerprint(_ url: URL) -> [String: Int] {
        var out: [String: Int] = [:]
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return out }
        for case let file as URL in walker {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            // SQLite's own side files come and go with any connection.
            if name.hasSuffix("-wal") || name.hasSuffix("-shm") { continue }
            out[file.path.replacingOccurrences(of: url.path, with: "")] = values?.fileSize ?? -1
        }
        return out
    }

    // MARK: - Listing builder

    func testListingShowsFilesAndImpliedSubfoldersOfTheCoveringPin() {
        var listing = OfflineMirrorListing(folderPath: "/Documents/Work/")
        for rel in ["a.txt", "Reports/q1.pdf", "Reports/2026/q2.pdf", "Notes/n.md"] {
            listing.add(entry: entry(rel), ofPinAt: "Documents/Work")
        }
        XCTAssertEqual(names(listing.sorted), ["Notes/", "Reports/", "a.txt"])
        let file = listing.sorted.first { $0.name == "a.txt" }
        XCTAssertEqual(file, OfflineMirrorListing.Item(name: "a.txt", isDir: false, size: 3, modTime: modTime, mimeType: "application/octet-stream"))
        // A folder the mirror only implies has a stable version and no date.
        let folder = listing.sorted.first { $0.name == "Reports" }
        XCTAssertEqual(folder?.modTime, OfflineMirrorListing.impliedFolderModTime)
        XCTAssertNil(FileProviderLogic.displayDate(modTime: OfflineMirrorListing.impliedFolderModTime))
    }

    func testListingInsideThePinOnlyShowsThatSubfolder() {
        var listing = OfflineMirrorListing(folderPath: "Documents/Work/Reports")
        for rel in ["a.txt", "Reports/q1.pdf", "Reports/2026/q2.pdf", "ReportsOld/x.pdf"] {
            listing.add(entry: entry(rel), ofPinAt: "Documents/Work")
        }
        XCTAssertEqual(names(listing.sorted), ["2026/", "q1.pdf"])
    }

    func testAncestorFoldersLeadDownToAPin() {
        var root = OfflineMirrorListing(folderPath: "")
        root.add(pinBeneathAt: "Documents/Work/Reports", singleFile: nil)
        root.add(pinBeneathAt: "Photos", singleFile: nil)
        XCTAssertEqual(names(root.sorted), ["Documents/", "Photos/"])

        var documents = OfflineMirrorListing(folderPath: "Documents")
        documents.add(pinBeneathAt: "Documents/Work/Reports", singleFile: nil)
        documents.add(pinBeneathAt: "Photos", singleFile: nil)          // not under Documents
        documents.add(pinBeneathAt: "Documents", singleFile: nil)       // the folder itself is not beneath itself
        documents.add(pinBeneathAt: "DocumentsOld/x", singleFile: nil)  // a sibling with the same prefix
        XCTAssertEqual(names(documents.sorted), ["Work/"])
    }

    func testASingleFilePinIsShownAsAFileInItsFolder() {
        var listing = OfflineMirrorListing(folderPath: "Documents")
        listing.add(pinBeneathAt: "Documents/taxes.pdf", singleFile: entry("taxes.pdf", size: 77))
        XCTAssertEqual(listing.sorted, [OfflineMirrorListing.Item(name: "taxes.pdf", isDir: false, size: 77, modTime: modTime, mimeType: "application/octet-stream")])

        // One level up it is still a folder on the way down.
        var root = OfflineMirrorListing(folderPath: "")
        root.add(pinBeneathAt: "Documents/taxes.pdf", singleFile: entry("taxes.pdf", size: 77))
        XCTAssertEqual(names(root.sorted), ["Documents/"])
    }

    func testAMirroredFileWinsOverAFolderImpliedUnderTheSameName() {
        var listing = OfflineMirrorListing(folderPath: "Docs")
        listing.add(pinBeneathAt: "Docs/thing/deeper", singleFile: nil)
        listing.add(entry: entry("thing", size: 9), ofPinAt: "Docs")
        XCTAssertEqual(listing.sorted, [OfflineMirrorListing.Item(name: "thing", isDir: false, size: 9, modTime: modTime, mimeType: "application/octet-stream")])
    }

    func testAFolderSpelledDecomposedMatchesAPinSpelledComposed() {
        let composed = "Università".precomposedStringWithCanonicalMapping
        let decomposed = "Università".decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))

        var listing = OfflineMirrorListing(folderPath: decomposed)
        listing.add(entry: entry("esame.pdf"), ofPinAt: composed)
        XCTAssertEqual(names(listing.sorted), ["esame.pdf"])
    }

    func testMirrorRelPath() {
        XCTAssertEqual(OfflineMirrorListing.mirrorRelPath(pinPath: "Docs", filePath: "/Docs/a/b.txt"), "a/b.txt")
        XCTAssertEqual(OfflineMirrorListing.mirrorRelPath(pinPath: "", filePath: "a/b.txt"), "a/b.txt")
        XCTAssertNil(OfflineMirrorListing.mirrorRelPath(pinPath: "Docs", filePath: "DocsOld/b.txt"))
        // A single-file pin: its own path maps to the file's name in the mirror.
        XCTAssertEqual(OfflineMirrorListing.mirrorRelPath(pinPath: "Docs/taxes.pdf", filePath: "Docs/taxes.pdf"), "taxes.pdf")
        XCTAssertNil(OfflineMirrorListing.mirrorRelPath(pinPath: "", filePath: "/"))
    }

    // MARK: - Reader

    func testReaderWalksFromTheRemoteRootDownToPinnedFiles() throws {
        try makePin(path: "Documents/Work", files: [
            "a.txt": Data("aaa".utf8),
            "Reports/q1.pdf": Data("q1".utf8),
        ])
        try makePin(path: "Documents/taxes.pdf", files: ["taxes.pdf": Data("tax".utf8)])
        try makePin(remote: "Other", path: "Elsewhere", files: ["x": Data("x".utf8)])
        let reader = makeReader()

        XCTAssertEqual(names(reader.listing(remote: "Drive", folderPath: "/")), ["Documents/"])
        XCTAssertEqual(names(reader.listing(remote: "Drive", folderPath: "Documents")), ["Work/", "taxes.pdf"])
        XCTAssertEqual(names(reader.listing(remote: "Drive", folderPath: "Documents/Work")), ["Reports/", "a.txt"])
        XCTAssertEqual(names(reader.listing(remote: "Drive", folderPath: "Documents/Work/Reports")), ["q1.pdf"])
        // Nothing pinned here: no listing at all (the caller fails as before).
        XCTAssertNil(reader.listing(remote: "Drive", folderPath: "Music"))
        XCTAssertNil(reader.listing(remote: "Nope", folderPath: ""))

        XCTAssertTrue(reader.mayServe(remote: "Drive", path: "/"))
        XCTAssertTrue(reader.mayServe(remote: "Drive", path: "Documents/Work/Reports"))
        XCTAssertFalse(reader.mayServe(remote: "Drive", path: "Music"))
        XCTAssertFalse(reader.mayServe(remote: "Drive", path: "DocumentsOld"))
    }

    func testReaderFindsFilesIncludingASingleFilePinAndOtherSpellings() throws {
        let decomposed = "Università".decomposedStringWithCanonicalMapping
        let composed = "Università".precomposedStringWithCanonicalMapping
        try makePin(path: "Documents/Work", files: ["\(decomposed)/esame.pdf": Data("esame".utf8)])
        try makePin(path: "Documents/taxes.pdf", files: ["taxes.pdf": Data("tax".utf8)])
        let reader = makeReader()

        XCTAssertEqual(reader.file(remote: "Drive", path: "Documents/taxes.pdf")?.entry.size, 3)
        // The identifier spells the folder composed; the mirror recorded it decomposed.
        let file = try XCTUnwrap(reader.file(remote: "Drive", path: "Documents/Work/\(composed)/esame.pdf"))
        XCTAssertEqual(file.entry.size, 5)
        XCTAssertNil(reader.file(remote: "Drive", path: "Documents/Work/missing.txt"))
        XCTAssertNil(reader.file(remote: "Drive", path: "Documents/Work"))
        XCTAssertNil(reader.file(remote: "Drive", path: "Music/song.mp3"))
    }

    func testReaderStreamsALargeFileOutByteForByte() throws {
        // Three sealed chunks (4 MiB each) plus a tail, so the chunk mapping
        // crosses page-unaligned offsets.
        var payload = Data(count: 2 * OfflineMirrorStore.chunkSize + 12_345)
        payload.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in stride(from: 0, to: bytes.count, by: 251) { bytes[index] = UInt8(truncatingIfNeeded: index / 251) }
        }
        try makePin(path: "Big", files: ["movie.bin": payload, "empty.bin": Data()])
        let reader = makeReader()

        let destination = tempDir.appendingPathComponent("out.bin")
        var reported: [Int64] = []
        let file = try XCTUnwrap(reader.file(remote: "Drive", path: "Big/movie.bin"))
        let written = try reader.write(file, to: destination) { reported.append($0) }
        XCTAssertEqual(written, Int64(payload.count))
        XCTAssertEqual(try Data(contentsOf: destination), payload)
        XCTAssertEqual(reported.last, Int64(payload.count))
        XCTAssertEqual(reported.count, 3, "one progress call per sealed chunk")

        let empty = try XCTUnwrap(reader.file(remote: "Drive", path: "Big/empty.bin"))
        XCTAssertEqual(try reader.write(empty, to: destination), 0)
        XCTAssertEqual(try Data(contentsOf: destination), Data())
    }

    func testACorruptBlobFailsAndLeavesNoPartialFile() throws {
        let pin = try makePin(path: "Docs", files: ["a.txt": Data(repeating: 7, count: 4096)])
        let blobs = base.appendingPathComponent("mirrors/\(pin.id.uuidString)/blobs")
        let blob = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: blobs, includingPropertiesForKeys: nil).first)
        var bytes = try Data(contentsOf: blob)
        bytes[bytes.count - 5] ^= 0xFF
        try bytes.write(to: blob)

        let reader = makeReader()
        let destination = tempDir.appendingPathComponent("out.txt")
        let file = try XCTUnwrap(reader.file(remote: "Drive", path: "Docs/a.txt"))
        XCTAssertThrowsError(try reader.write(file, to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testReaderNeverCreatesOrChangesAnything() throws {
        // Nothing there at all: still nothing afterwards.
        let empty = makeReader()
        XCTAssertEqual(empty.pins().count, 0)
        XCTAssertNil(empty.listing(remote: "Drive", folderPath: ""))
        XCTAssertNil(empty.file(remote: "Drive", path: "a"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.path))

        try makePin(path: "Docs", files: ["a.txt": Data("aaa".utf8)])
        let before = fingerprint(base)
        let reader = makeReader()
        _ = reader.listing(remote: "Drive", folderPath: "")
        _ = reader.listing(remote: "Drive", folderPath: "Docs")
        let file = try XCTUnwrap(reader.file(remote: "Drive", path: "Docs/a.txt"))
        _ = try reader.write(file, to: tempDir.appendingPathComponent("out.txt"))
        XCTAssertEqual(fingerprint(base), before)
    }

    func testReaderAnswersNothingWithoutTheKeyAndLeavesTheStoresAlone() throws {
        try makePin(path: "Docs", files: ["a.txt": Data("aaa".utf8)])
        let before = fingerprint(base)

        // No key (device not unlocked since boot, or nothing ever pinned on it).
        let locked = makeReader(kek: .some(nil))
        XCTAssertEqual(locked.pins().count, 0)
        XCTAssertNil(locked.listing(remote: "Drive", folderPath: "Docs"))
        XCTAssertFalse(locked.mayServe(remote: "Drive", path: "Docs"))

        // A wrong key must fail closed, not recreate the registry.
        let wrong = makeReader(kek: .some(.rotatingPassword { "some-other-password" }))
        XCTAssertEqual(wrong.pins().count, 0)
        XCTAssertNil(wrong.file(remote: "Drive", path: "Docs/a.txt"))

        XCTAssertEqual(fingerprint(base), before)
        XCTAssertEqual(makeReader().pins().count, 1, "the right key still opens it")
    }

    func testReaderSeesAPinAddedWhileTheAppStillHasTheRegistryOpen() throws {
        let registry = try OfflinePinStore(at: base.appendingPathComponent("pins.sqlite"), kekSource: kek)
        defer { registry.close() }
        let reader = makeReader()
        XCTAssertEqual(reader.pins().count, 0)
        XCTAssertTrue(registry.upsert(OfflinePin(remote: "Drive", path: "Docs")))
        XCTAssertEqual(reader.pins().map(\.path), ["Docs"])
    }

    func testAPinAddedAfterTheReaderLookedIsSeenAtOnce() throws {
        // A long cache lifetime: only the registry changing on disk can refresh it.
        let reader = OfflineMirrorReader(baseDirectory: base, kekSource: { [kek] in kek }, pinCacheLifetime: 3_600)
        XCTAssertFalse(reader.mayServe(remote: "Drive", path: "Docs"))
        try makePin(path: "Docs", files: ["a.txt": Data("aaa".utf8)])
        XCTAssertTrue(reader.mayServe(remote: "Drive", path: "Docs"))
        XCTAssertEqual(names(reader.listing(remote: "Drive", folderPath: "Docs")), ["a.txt"])
    }

    // MARK: - Read-only store

    func testReadOnlyStoreNeverCreatesAFile() {
        let url = tempDir.appendingPathComponent("absent.sqlite")
        XCTAssertThrowsError(try EncryptedSQLiteStore(at: url, schema: OfflinePinStore.schema, kekSource: kek, readOnly: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testReadOnlyStoreRefusesWrites() throws {
        let url = tempDir.appendingPathComponent("ro.sqlite")
        let writer = try EncryptedSQLiteStore(at: url, schema: OfflinePinStore.schema, kekSource: kek)
        writer.close()
        let reader = try EncryptedSQLiteStore(at: url, schema: OfflinePinStore.schema, kekSource: kek, readOnly: true)
        defer { reader.close() }
        XCTAssertTrue(reader.isReadOnly)
        XCTAssertNotEqual(reader.exec("INSERT INTO pins(id, payload) VALUES ('x', x'00')"), 0)
        XCTAssertNotEqual(reader.exec("CREATE TABLE extra (k TEXT)"), 0)
    }

    // MARK: - Location

    func testMirrorsMoveIntoTheSharedContainerOnce() throws {
        let fm = FileManager.default
        let legacy = tempDir.appendingPathComponent("app/Enter Space/OfflineFiles", isDirectory: true)
        let shared = tempDir.appendingPathComponent("group/Library/Application Support/OfflineFiles", isDirectory: true)
        try fm.createDirectory(at: legacy.appendingPathComponent("mirrors/abc/blobs"), withIntermediateDirectories: true)
        try Data("registry".utf8).write(to: legacy.appendingPathComponent("pins.sqlite"))
        try Data("blob".utf8).write(to: legacy.appendingPathComponent("mirrors/abc/blobs/1.esblob"))

        XCTAssertEqual(OfflineMirrorLocation.resolve(legacy: legacy, shared: shared), .shared(moved: true))
        XCTAssertFalse(fm.fileExists(atPath: legacy.path))
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("pins.sqlite")), Data("registry".utf8))
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("mirrors/abc/blobs/1.esblob")), Data("blob".utf8))

        // Asked again: already there, nothing to do.
        XCTAssertEqual(OfflineMirrorLocation.resolve(legacy: legacy, shared: shared), .shared(moved: false))
    }

    func testAFreshInstallUsesTheSharedContainer() {
        let legacy = tempDir.appendingPathComponent("app/OfflineFiles", isDirectory: true)
        let shared = tempDir.appendingPathComponent("group/OfflineFiles", isDirectory: true)
        XCTAssertEqual(OfflineMirrorLocation.resolve(legacy: legacy, shared: shared), .shared(moved: false))
    }

    func testAnEmptyLeftoverSharedFolderDoesNotBlockTheMove() throws {
        let fm = FileManager.default
        let legacy = tempDir.appendingPathComponent("app/OfflineFiles", isDirectory: true)
        let shared = tempDir.appendingPathComponent("group/OfflineFiles", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        try Data("registry".utf8).write(to: legacy.appendingPathComponent("pins.sqlite"))
        XCTAssertEqual(OfflineMirrorLocation.resolve(legacy: legacy, shared: shared), .shared(moved: true))
        XCTAssertTrue(fm.fileExists(atPath: shared.appendingPathComponent("pins.sqlite").path))
    }

    func testTheMoveNeverDeletesOrOverwritesExistingData() throws {
        let fm = FileManager.default
        let legacy = tempDir.appendingPathComponent("app/OfflineFiles", isDirectory: true)
        let shared = tempDir.appendingPathComponent("group/OfflineFiles", isDirectory: true)
        try fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        try fm.createDirectory(at: shared.appendingPathComponent("mirrors"), withIntermediateDirectories: true)
        try Data("legacy".utf8).write(to: legacy.appendingPathComponent("pins.sqlite"))
        try Data("stray".utf8).write(to: shared.appendingPathComponent("mirrors/stray.bin"))

        // The shared folder holds something but no registry: refuse, keep both.
        guard case .legacy = OfflineMirrorLocation.resolve(legacy: legacy, shared: shared) else {
            return XCTFail("a non-empty shared folder must not be replaced")
        }
        XCTAssertEqual(try Data(contentsOf: legacy.appendingPathComponent("pins.sqlite")), Data("legacy".utf8))
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("mirrors/stray.bin")), Data("stray".utf8))

        // Both hold a registry: the shared one is used and the legacy one stays.
        try Data("shared".utf8).write(to: shared.appendingPathComponent("pins.sqlite"))
        XCTAssertEqual(OfflineMirrorLocation.resolve(legacy: legacy, shared: shared), .shared(moved: false))
        XCTAssertEqual(try Data(contentsOf: legacy.appendingPathComponent("pins.sqlite")), Data("legacy".utf8))
        XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("pins.sqlite")), Data("shared".utf8))
    }

    func testTheAppBaseDirectoryIsLeftAloneUnderATestHost() {
        // A macOS test host runs as the production app: moving its mirrors
        // would take them away from the installed release build.
        let resolved = OfflineMirrorLocation.appBaseDirectory()
        XCTAssertEqual(resolved.url, OfflineMirrorLocation.legacyBaseDirectory())
        XCTAssertEqual(resolved.resolution, .legacy(reason: "unit-test host"))
    }

    // MARK: - Which folders the system holds

    func testNoFolderIsKnownUnlistedUntilTheSetIsSeeded() {
        let store = FolderChangeStore(directory: tempDir.appendingPathComponent("snapshots"))
        XCTAssertFalse(store.listedSetIsSeeded)
        XCTAssertTrue(store.systemMayHoldListing("Drive/Never/Seen"))
        store.markListed("Drive/Docs")
        XCTAssertTrue(store.systemMayHoldListing("Drive/Never/Seen"), "marking one folder is not knowing about the others")
    }

    func testSeededSetKnowsHeldFoldersAndSurvivesARestart() {
        let dir = tempDir.appendingPathComponent("snapshots")
        let store = FolderChangeStore(directory: dir)
        store.markListed("Drive/Early")                 // listed before the seed finished
        store.seedListed(held: ["Drive", "Drive/Docs", "Drive/Docs"])
        XCTAssertTrue(store.listedSetIsSeeded)
        XCTAssertTrue(store.systemMayHoldListing("Drive"))
        XCTAssertTrue(store.systemMayHoldListing("Drive/Docs"))
        XCTAssertTrue(store.systemMayHoldListing("Drive/Early"))
        XCTAssertFalse(store.systemMayHoldListing("Drive/Docs/Never"))
        XCTAssertFalse(store.systemMayHoldListing("Drive/Doc"))

        store.markListed("Drive/Docs/Never")
        store.markListed("Drive/Docs/Never")
        let reopened = FolderChangeStore(directory: dir)
        XCTAssertTrue(reopened.systemMayHoldListing("Drive/Docs/Never"))
        XCTAssertFalse(reopened.systemMayHoldListing("Drive/Other"))
        let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("listed-folders.bin").path))?[.size] as? Int
        XCTAssertEqual(size, 4 * 8, "one 8-byte key per folder, no duplicates")
    }

    func testSeedingManyFoldersAtOnceStoresEachOnce() {
        let dir = tempDir.appendingPathComponent("snapshots")
        let store = FolderChangeStore(directory: dir)
        store.markListed("Drive/F7")
        let held = (0..<300).map { "Drive/F\($0)" }
        store.seedListed(held: held + held)
        for folder in held { XCTAssertTrue(store.systemMayHoldListing(folder), folder) }
        XCTAssertFalse(store.systemMayHoldListing("Drive/F300"))
        let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("listed-folders.bin").path))?[.size] as? Int
        XCTAssertEqual(size, 300 * 8)
    }

    func testRemovingTheDomainForgetsWhatTheSystemHeld() {
        let dir = tempDir.appendingPathComponent("snapshots")
        let store = FolderChangeStore(directory: dir)
        store.seedListed(held: ["Drive/Docs"])
        FolderChangeStore.clearAllOnDisk(directory: dir)
        let fresh = FolderChangeStore(directory: dir)
        XCTAssertFalse(fresh.listedSetIsSeeded)
        XCTAssertTrue(fresh.systemMayHoldListing("Drive/Anything"), "unknown again until the next seed")
    }

    func testAnOverfullSetStopsBeingTrusted() {
        let dir = tempDir.appendingPathComponent("snapshots")
        let store = FolderChangeStore(directory: dir)
        store.seedListed(held: [])
        XCTAssertFalse(store.systemMayHoldListing("Drive/A"))
        // Fill the file to the limit directly, then add one more.
        let full = Data(count: FolderChangeStore.maxListedFolders * 8)
        try? full.write(to: dir.appendingPathComponent("listed-folders.bin"))
        store.markListed("Drive/Overflow")
        XCTAssertFalse(store.listedSetIsSeeded)
        XCTAssertTrue(store.systemMayHoldListing("Drive/A"))
    }

    func testAFileServedOfflineAtAnOlderVersionMakesItsFolderDueForACheck() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let store = FolderChangeStore(directory: tempDir.appendingPathComponent("snapshots"))
        let listed = E(isDir: false, modTime: "2026-06-12T00:00:00Z", size: 20)
        let mirrored = E(isDir: false, modTime: "2026-06-11T00:00:00Z", size: 10)
        store.recordListing(folder: "Drive/Docs", entries: ["a.txt": listed, "b.txt": listed], openedByUser: false, now: now)
        XCTAssertEqual(store.dueFolders(now: now, limit: 16), [])

        store.noteServedOffline(folder: "Drive/Docs", name: "a.txt", entry: mirrored, now: now)
        XCTAssertEqual(store.snapshot("Drive/Docs"), ["a.txt": mirrored, "b.txt": listed])
        XCTAssertEqual(store.dueFolders(now: now, limit: 16), ["Drive/Docs"])
        // Against the service's listing the file now reads as changed.
        let changes = FolderChangeLogic.changes(previous: store.snapshot("Drive/Docs"), current: ["a.txt": listed, "b.txt": listed])
        XCTAssertEqual(changes.updated, ["a.txt"])
        XCTAssertEqual(changes.deleted, [])

        // A folder with no stored listing starts being tracked instead.
        store.noteServedOffline(folder: "Drive/Other", name: "c.txt", entry: mirrored, now: now)
        XCTAssertTrue(store.isTracked("Drive/Other"))
        XCTAssertFalse(store.hasSnapshot("Drive/Other"))
    }

    // MARK: - What an offline listing may contain

    func testOfflineListingKeepsEverythingTheSystemHolds() {
        let listed = E(isDir: false, modTime: "2026-06-12T00:00:00Z", size: 20)
        let mirrored = E(isDir: false, modTime: "2026-06-11T00:00:00Z", size: 10)
        let folder = E(isDir: true, modTime: OfflineMirrorListing.impliedFolderModTime, size: 0)
        let result = FileProviderLogic.offlineFolderListing(
            mirror: ["pinned.txt": mirrored, "New": folder],
            snapshot: ["pinned.txt": listed, "unpinned.txt": listed],
            systemMayHoldListing: true)
        // The unpinned file stays, the pinned one keeps the version it was
        // listed with, and what only the mirror knows is added.
        XCTAssertEqual(result, ["pinned.txt": listed, "unpinned.txt": listed, "New": folder])
    }

    func testAPartialListingIsOnlyGivenToAFolderTheSystemNeverListed() {
        let mirrored = E(isDir: false, modTime: "2026-06-11T00:00:00Z", size: 10)
        XCTAssertEqual(FileProviderLogic.offlineFolderListing(mirror: ["a": mirrored], snapshot: nil, systemMayHoldListing: false),
                       ["a": mirrored])
        XCTAssertNil(FileProviderLogic.offlineFolderListing(mirror: ["a": mirrored], snapshot: nil, systemMayHoldListing: true),
                     "the system may hold unpinned children a partial listing would drop")
        // Nothing kept offline here: fail as before, even with a stored listing.
        XCTAssertNil(FileProviderLogic.offlineFolderListing(mirror: [:], snapshot: ["a": mirrored], systemMayHoldListing: false))
    }

    // MARK: - Unreachable or not

    func testUnreachableErrors() {
        func unreachable(_ text: String, domain: String = "rclone", code: Int = 0) -> Bool {
            FileProviderLogic.isRemoteUnreachable(domain: domain, code: code, errorText: text)
        }
        XCTAssertTrue(unreachable("Get \"https://api.example.com/\": dial tcp: lookup api.example.com: no such host"))
        XCTAssertTrue(unreachable("read tcp 10.0.0.2:50000->1.2.3.4:443: i/o timeout"))
        XCTAssertTrue(unreachable("connect: network is unreachable"))
        XCTAssertTrue(unreachable("", domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet))
        XCTAssertTrue(unreachable("", domain: NSPOSIXErrorDomain, code: Int(ENETDOWN)))
        // An offline OAuth remote fails refreshing its token: a network failure
        // that mentions auth, not an auth failure.
        XCTAssertTrue(unreachable("couldn't fetch token: Post \"https://oauth2.googleapis.com/token\": dial tcp: lookup oauth2.googleapis.com: no such host"))

        // The remote answered. Believe it.
        XCTAssertFalse(unreachable("directory not found"))
        XCTAssertFalse(unreachable("object not found"))
        XCTAssertFalse(unreachable("401 Unauthorized: invalid credentials"))
        XCTAssertFalse(unreachable("couldn't fetch token: invalid_grant"))
        XCTAssertFalse(unreachable("SCRYPT_CACHE_MISS: Encryption key not cached"))
        XCTAssertFalse(unreachable("something else entirely"))
        XCTAssertFalse(unreachable("", domain: NSURLErrorDomain, code: NSURLErrorUserAuthenticationRequired))
        XCTAssertFalse(unreachable("", domain: NSCocoaErrorDomain, code: 4))
    }

    func testWhatRcloneSaidDecidesWhenTheErrorCarriesIt() {
        // The extension's native listing reports every failure as "no such
        // item"; what rclone said travels with it and is what counts.
        func listingError(_ said: String) -> NSError {
            NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.Code.noSuchItem.rawValue,
                    userInfo: [FileProviderLogic.rcloneErrorTextKey: said])
        }
        XCTAssertTrue(FileProviderLogic.isRemoteUnreachable(
            listingError("Propfind \"http://127.0.0.1:54227/x\": dial tcp 127.0.0.1:54227: connect: connection refused")))
        XCTAssertFalse(FileProviderLogic.isRemoteUnreachable(listingError("directory not found")))
        XCTAssertFalse(FileProviderLogic.isRemoteUnreachable(listingError("401 Unauthorized")))
        XCTAssertEqual(RemoteFiles.rcloneErrorTextKey, FileProviderLogic.rcloneErrorTextKey, "the listing writes the key the classifier reads")
        // Without the text it is just a missing item.
        XCTAssertFalse(FileProviderLogic.isRemoteUnreachable(NSFileProviderError(.noSuchItem)))
        // The extension's own "unreachable" verdict counts when nothing else is known.
        XCTAssertTrue(FileProviderLogic.isRemoteUnreachable(NSFileProviderError(.serverUnreachable)))
    }

    func testAnUnreachableRemoteIsNotAskedAgainForAShortWhile() {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        var memory = FileProviderLogic.ReachabilityMemory()
        XCTAssertFalse(memory.isUnreachable("nas", now: start))
        XCTAssertFalse(memory.isSuspect("nas", now: start))

        // Slow: only mirrored content skips the remote.
        memory.noteSlow("nas", now: start)
        XCTAssertTrue(memory.isSuspect("nas", now: start.addingTimeInterval(10)))
        XCTAssertFalse(memory.isUnreachable("nas", now: start.addingTimeInterval(10)))
        XCTAssertFalse(memory.isSuspect("drive", now: start.addingTimeInterval(10)), "other remotes are unaffected")

        // Failed as unreachable: nothing asks it until the window ends.
        memory.noteUnreachable("nas", now: start)
        XCTAssertTrue(memory.isUnreachable("nas", now: start.addingTimeInterval(29)))
        XCTAssertFalse(memory.isUnreachable("nas", now: start.addingTimeInterval(31)), "it is tried again after the window")
        XCTAssertFalse(memory.isSuspect("nas", now: start.addingTimeInterval(31)))

        // A remote that answered moments ago need not be asked first; one that
        // has been quiet, or just failed, must be.
        var fresh = FileProviderLogic.ReachabilityMemory()
        XCTAssertFalse(fresh.answeredRecently("nas", now: start))
        fresh.noteReachable("nas", now: start)
        XCTAssertTrue(fresh.answeredRecently("nas", now: start.addingTimeInterval(5)))
        XCTAssertFalse(fresh.answeredRecently("nas", now: start.addingTimeInterval(11)))
        XCTAssertFalse(fresh.answeredRecently("drive", now: start.addingTimeInterval(5)))
        fresh.noteReachable("nas", now: start)
        fresh.noteUnreachable("nas", now: start.addingTimeInterval(1))
        XCTAssertFalse(fresh.answeredRecently("nas", now: start.addingTimeInterval(2)))

        // Any answer ends it at once.
        memory.noteUnreachable("nas", now: start)
        memory.noteReachable("nas")
        XCTAssertFalse(memory.isSuspect("nas", now: start.addingTimeInterval(1)))
    }

    func testUnreachableIsFoundInAnUnderlyingError() {
        let underlying = NSError(domain: "rclone", code: 1, userInfo: [NSLocalizedDescriptionKey: "dial tcp 1.2.3.4:443: connect: connection refused"])
        let wrapped = NSError(domain: "com.blainemiller.ReSpace", code: -1, userInfo: [NSUnderlyingErrorKey: underlying])
        XCTAssertTrue(FileProviderLogic.isRemoteUnreachable(wrapped))
        XCTAssertFalse(FileProviderLogic.isRemoteUnreachable(NSError(domain: "rclone", code: 1, userInfo: [NSLocalizedDescriptionKey: "directory not found"])))
    }
}
