//
//  BackupManifestTests.swift
//  EnterSpaceTests
//
//  Covers the manifest codec and the fs-string algebra everything else in the
//  recovery subsystem is keyed on.
//
//  The codec's contract is asymmetric on purpose and that asymmetry is what
//  these tests pin down: `encode` may throw (the caller skips the manifest),
//  but `decode` must NEVER throw and must return nil for anything it cannot
//  fully trust — including a manifest from a FUTURE build, whose absent-looking
//  fields we would otherwise misread as "nothing was backed up".
//

import XCTest
@testable import EnterSpace

final class BackupManifestTests: XCTestCase {

    // MARK: - Fixtures

    private func makeManifest(
        formatVersion: Int = BackupManifest.currentFormatVersion,
        entries: Int = 3
    ) -> BackupManifest {
        let base = Date(timeIntervalSince1970: 1_770_000_000)
        let live = (0..<entries).map { index in
            BackupManifest.Entry(
                path: "Documents/Folder \(index)/file-\(index).txt",
                size: Int64(1024 * (index + 1)),
                modTime: base.addingTimeInterval(TimeInterval(index) * 60),
                hash: index.isMultiple(of: 2) ? "deadbeef\(index)" : nil,
                hashKind: index.isMultiple(of: 2) ? "md5" : nil,
                presence: .present)
        }
        return BackupManifest(
            formatVersion: formatVersion,
            syncID: UUID(),
            syncName: "Home → B2",
            startedAt: base,
            finishedAt: base.addingTimeInterval(600),
            sourceFs: "/Users/me/Documents",
            destinationFs: "b2crypt:Backup/Home",
            backupDirFs: "b2crypt:.previous-versions/Backup-Home/2026-08-03_02-00-00",
            outcome: .completed,
            stats: BackupManifest.Stats(filesTransferred: 4, filesDeleted: 1,
                                        filesChecked: 900, bytesTransferred: 88_000, errors: 0),
            versionedEntries: [BackupManifest.Entry(path: "Documents/old.txt", size: 12,
                                                    modTime: base, presence: .present)],
            liveEntries: live,
            treeCoverage: .full)
    }

    // MARK: - Round trip

    func testRoundTripPreservesEverything() throws {
        let original = makeManifest()
        let encoded = try BackupManifestCodec.encode(original)
        let decoded = try XCTUnwrap(BackupManifestCodec.decode(encoded))
        XCTAssertEqual(decoded, original)
    }

    func testDatesSurviveToTheSecond() throws {
        // ISO-8601 has second resolution; a manifest whose modTimes drift by a
        // second makes the resolver's `modTime <= asOf` comparison flip.
        let original = makeManifest()
        let decoded = try XCTUnwrap(BackupManifestCodec.decode(try BackupManifestCodec.encode(original)))
        for (lhs, rhs) in zip(original.liveEntries, decoded.liveEntries) {
            XCTAssertEqual(lhs.modTime.timeIntervalSince1970, rhs.modTime.timeIntervalSince1970, accuracy: 0.5)
        }
        XCTAssertEqual(original.finishedAt.timeIntervalSince1970,
                       decoded.finishedAt.timeIntervalSince1970, accuracy: 0.5)
    }

    func testCompressionActuallyShrinksARealisticManifest() throws {
        // The entire reason for a compressed container: repetitive path text.
        let manifest = makeManifest(entries: 500)
        let encoded = try BackupManifestCodec.encode(manifest)
        let plainJSON: Data = {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return (try? encoder.encode(manifest)) ?? Data()
        }()
        XCTAssertFalse(plainJSON.isEmpty)
        XCTAssertLessThan(encoded.count, plainJSON.count / 2,
                          "Expected DEFLATE to at least halve a path-heavy manifest")
    }

    func testEmptyEntryListsRoundTrip() throws {
        var manifest = makeManifest()
        manifest.liveEntries = []
        manifest.versionedEntries = []
        manifest.treeCoverage = .none
        let decoded = try XCTUnwrap(BackupManifestCodec.decode(try BackupManifestCodec.encode(manifest)))
        XCTAssertTrue(decoded.liveEntries.isEmpty)
        XCTAssertEqual(decoded.treeCoverage, .none)
    }

    func testAbortedManifestCarriesItsReason() throws {
        var manifest = makeManifest()
        manifest.outcome = .aborted
        manifest.stats.abortReason = "Delete guard: 92% of destination would be removed"
        let decoded = try XCTUnwrap(BackupManifestCodec.decode(try BackupManifestCodec.encode(manifest)))
        XCTAssertEqual(decoded.outcome, .aborted)
        XCTAssertEqual(decoded.stats.abortReason,
                       "Delete guard: 92% of destination would be removed")
    }

    // MARK: - Decode must fail SOFT

    func testDecodeReturnsNilForGarbage() {
        XCTAssertNil(BackupManifestCodec.decode(Data([0x00, 0x01, 0x02, 0x03, 0xFF, 0xFE])))
    }

    func testDecodeReturnsNilForEmptyData() {
        XCTAssertNil(BackupManifestCodec.decode(Data()))
    }

    func testDecodeReturnsNilForTruncatedPayload() throws {
        let encoded = try BackupManifestCodec.encode(makeManifest())
        let truncated = encoded.prefix(encoded.count / 2)
        XCTAssertNil(BackupManifestCodec.decode(Data(truncated)))
    }

    func testDecodeReturnsNilForWellFormedJSONOfTheWrongShape() {
        let json = Data(#"{"hello":"world"}"#.utf8)
        XCTAssertNil(BackupManifestCodec.decode(json))
    }

    func testDecodeRefusesAFutureFormatVersion() throws {
        let future = makeManifest(formatVersion: BackupManifest.currentFormatVersion + 1)
        let encoded = try BackupManifestCodec.encode(future)
        XCTAssertNil(BackupManifestCodec.decode(encoded),
                     "A newer on-disk shape must degrade to 'no data', never to a partial read")
    }

    func testDecodeAcceptsCurrentFormatVersion() throws {
        let manifest = makeManifest(formatVersion: BackupManifest.currentFormatVersion)
        XCTAssertNotNil(BackupManifestCodec.decode(try BackupManifestCodec.encode(manifest)))
    }

    func testDecodeAcceptsUncompressedJSON() throws {
        // The encoder falls back to plain JSON if compression ever fails, so the
        // decoder has to accept both containers.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plain = try encoder.encode(makeManifest())
        XCTAssertNotNil(BackupManifestCodec.decode(plain))
    }

    // MARK: - Destination paths

    func testDestinationPathIsStableAndParsable() {
        let syncID = UUID()
        let runID = UUID()
        let path = BackupManifestCodec.destinationPath(syncID: syncID, runID: runID)
        XCTAssertTrue(path.hasPrefix(".enterspace/manifests/\(syncID.uuidString)/"))
        XCTAssertEqual(BackupManifestCodec.destinationDirectory(syncID: syncID),
                       ".enterspace/manifests/\(syncID.uuidString)")
        let fileName = BackupManifestCodec.destinationFileName(runID: runID)
        XCTAssertEqual(BackupManifestCodec.runID(fromFileName: fileName), runID)
    }

    func testManifestFileNameExtensionIsHonest() {
        // The bytes are raw DEFLATE, not gzip. Naming them .gz would produce
        // files no other tool on the machine can open.
        let name = BackupManifestCodec.destinationFileName(runID: UUID())
        XCTAssertTrue(name.hasSuffix(".json.deflate"))
        XCTAssertFalse(name.hasSuffix(".gz"))
    }

    func testRunIDFromFileNameRejectsStrangers() {
        XCTAssertNil(BackupManifestCodec.runID(fromFileName: "notes.txt"))
        XCTAssertNil(BackupManifestCodec.runID(fromFileName: "\(UUID().uuidString).json"))
        XCTAssertNil(BackupManifestCodec.runID(fromFileName: "not-a-uuid.json.deflate"))
    }

    // MARK: - BackupFs

    func testFsStringsForRemoteAndLocal() {
        XCTAssertEqual(BackupFs.make(remote: "b2crypt", path: "Backup/Home"), "b2crypt:Backup/Home")
        XCTAssertEqual(BackupFs.make(remote: "b2crypt", path: "/Backup/Home/"), "b2crypt:Backup/Home")
        XCTAssertEqual(BackupFs.make(remote: nil, path: "/Volumes/Archive/Home"), "/Volumes/Archive/Home")
        XCTAssertTrue(BackupFs.isLocal("/Volumes/Archive/Home"))
        XCTAssertFalse(BackupFs.isLocal("b2crypt:Backup/Home"))
    }

    func testFsSplitRoundTrips() {
        let (remote, path) = BackupFs.split("b2crypt:Backup/Home")
        XCTAssertEqual(remote, "b2crypt")
        XCTAssertEqual(path, "Backup/Home")

        let (localRemote, localPath) = BackupFs.split("/Volumes/Archive")
        XCTAssertNil(localRemote)
        XCTAssertEqual(localPath, "/Volumes/Archive")
    }

    func testFsAppendingNeverDoublesSlashes() {
        XCTAssertEqual(BackupFs.appending("b2:Backup/Home", "a/b.txt"), "b2:Backup/Home/a/b.txt")
        XCTAssertEqual(BackupFs.appending("b2:Backup/Home/", "/a/b.txt"), "b2:Backup/Home/a/b.txt")
        XCTAssertEqual(BackupFs.appending("b2:", "a.txt"), "b2:a.txt")
        XCTAssertEqual(BackupFs.appending("/Volumes/Archive", "a.txt"), "/Volumes/Archive/a.txt")
        XCTAssertEqual(BackupFs.appending("b2:Backup", ""), "b2:Backup")
    }

    func testFsPreservesUnicodePathsByteForByte() {
        // Remote paths must not be normalised on the way through — an NFD name
        // that becomes NFC (or vice versa) is a different file to the backend.
        let decomposed = "Cafe\u{0301}/re\u{0301}sume\u{0301}.pdf"
        let joined = BackupFs.appending("b2:Backup", decomposed)
        XCTAssertTrue(joined.hasSuffix(decomposed))
        XCTAssertEqual(joined.unicodeScalars.count, "b2:Backup/".unicodeScalars.count + decomposed.unicodeScalars.count)
    }
}

// MARK: - Enter Space's own destination files are not backup content

/// A Photos -> FORTRESS backup failed EVERY restore test and re-running it
/// never helped, because the destination enumeration was cataloguing files we
/// write there ourselves and keep rewriting after the run records their size.
/// Both the recorder (don't catalogue them) and verification (don't sample
/// them) ask this one predicate.
final class BackupControlFilesTests: XCTestCase {

    /// The three paths from the failing report.
    func testObservedFailingSamplesAreOurs() {
        for p in [".enterspace/media-index/manifest.json",
                  ".enterspace/media-index/manifest.meta",
                  ".pbsdb"] {
            XCTAssertTrue(BackupControlFiles.isOurs(p), "should be ours: \(p)")
        }
    }

    /// The reserved directory is ours at any depth, and holds more than the
    /// media index — manifest copies and thumbnail caches live there too.
    func testNamespaceIsOursAtAnyDepth() {
        for p in [".enterspace/manifests/\(UUID().uuidString).json.deflate",
                  "Photos/2026/.enterspace/media-index/manifest.json",
                  "a/b/.enterspace/media-index/thumbs/0f/aa.jpg"] {
            XCTAssertTrue(BackupControlFiles.isOurs(p), "should be ours: \(p)")
        }
    }

    /// SQLite does not keep a database in one file; a -wal left by a crashed
    /// write is exactly as live as the database.
    func testPhotosDatabaseSidecarsAreOurs() {
        for p in [".pbsdb.lock", ".pbsdb-wal", ".pbsdb-shm", ".pbsdb-journal",
                  ".pbson", "Photos/.pbsdb"] {
            XCTAssertTrue(BackupControlFiles.isOurs(p), "should be ours: \(p)")
        }
    }

    /// The important direction. This predicate now decides what gets BACKED UP,
    /// so a false positive silently drops a user's file from their backup —
    /// much worse than the false alarm it was written to prevent.
    func testUserContentIsNeverOurs() {
        for p in ["enterspace/photo.jpg",           // no leading dot
                  ".enterspace-backup/photo.jpg",   // not an exact component
                  "My .enterspace notes/x.txt",
                  "Archive/pbsdb.sqlite",           // no leading dot
                  "Documents/notes-about-pbsdb.md",
                  "Photos/2026/IMG_5857.PNG",
                  "Documents/taxes.pdf"] {
            XCTAssertFalse(BackupControlFiles.isOurs(p), "should be the user's: \(p)")
        }
    }

    /// The manifest directory the codec writes to must be covered by the
    /// predicate — otherwise a manifest ends up listing itself.
    func testManifestDestinationIsOurs() {
        XCTAssertTrue(BackupControlFiles.isOurs(
            BackupManifestCodec.destinationSubpath + "/x.json.deflate"))
    }
}
