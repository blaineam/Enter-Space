//
//  MusicFileSwapTests.swift
//  EnterSpaceTests
//
//  The safe replace of a remote music file, on an in-memory remote that can be
//  told to fail at each step. The property under test: whatever fails, the
//  remote still holds a complete copy of the original, and the user's file is
//  never overwritten in place.
//

import XCTest
import LatheMeta
@testable import EnterSpace

/// A remote that is a dictionary, with a failure knob per operation.
private final class FakeRemote: MusicRemoteFileOps, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (data: Data, modified: Date)] = [:]
    private(set) var log: [String] = []
    var failUploadSize = false           // upload stores a truncated file
    var failMoveInto: String?            // moving TO this path throws, once
    var failAllMoves = false

    struct Boom: Error {}

    func put(_ path: String, _ data: Data, modified: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        lock.lock(); files[path] = (data, modified); lock.unlock()
    }
    func data(_ path: String) -> Data? { lock.lock(); defer { lock.unlock() }; return files[path]?.data }
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return files.keys.sorted() }
    private func note(_ line: String) { lock.lock(); log.append(line); lock.unlock() }

    private func statNow(_ path: String) -> MusicRemoteStat? {
        lock.withLock { files[path].map { MusicRemoteStat(size: Int64($0.data.count), modified: $0.modified) } }
    }
    func stat(_ path: String) async throws -> MusicRemoteStat? { statNow(path) }
    func download(_ path: String, to local: URL) async throws {
        note("download \(path)")
        guard let data = self.data(path) else { throw Boom() }
        try data.write(to: local)
    }
    func upload(_ local: URL, to path: String) async throws {
        note("upload \(path)")
        var data = try Data(contentsOf: local)
        if failUploadSize { data = data.prefix(max(0, data.count - 3)) }
        put(path, data, modified: Date())
    }
    private func moveNow(_ from: String, _ to: String) throws {
        try lock.withLock {
            if failAllMoves { throw Boom() }
            // Fails once: the rollback that follows must be allowed through.
            if to == failMoveInto { failMoveInto = nil; throw Boom() }
            guard let file = files[from], files[to] == nil else { throw Boom() }
            files[to] = file; files[from] = nil
        }
    }
    func move(_ from: String, to: String) async throws {
        note("move \(from) -> \(to)")
        try moveNow(from, to)
    }
    private func deleteNow(_ path: String) { lock.withLock { files[path] = nil } }
    func delete(_ path: String) async throws {
        note("delete \(path)")
        deleteNow(path)
    }
}

final class MusicFileSwapTests: XCTestCase {

    private let path = "Music/Artist/Album/01 Song.mp3"
    private let original = Data("ORIGINAL-BYTES".utf8)
    private var work: URL!

    override func setUpWithError() throws {
        work = FileManager.default.temporaryDirectory.appendingPathComponent("swap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: work) }

    private func holding() -> String { MusicFileSwap.holdingPath(for: path, root: "Music", at: Date(timeIntervalSince1970: 0)) }

    private func run(_ remote: FakeRemote, baseline: MusicRemoteStat? = nil) async throws -> MusicSwapResult {
        let current = try await remote.stat(path)
        let stat = try baseline ?? XCTUnwrap(current)
        return try await MusicFileSwap.replace(
            path: path, baseline: stat, holdingPath: holding(), ops: remote, workDirectory: work,
            transform: { _, destination in try Data("RETAGGED".utf8).write(to: destination) })
    }

    func testSwapPutsTheRetaggedFileInPlaceAndKeepsTheOriginalInHolding() async throws {
        let remote = FakeRemote(); remote.put(path, original)
        let result = try await run(remote)
        XCTAssertEqual(remote.data(path), Data("RETAGGED".utf8))
        XCTAssertEqual(remote.data(result.holdingPath), original, "the original is kept, not deleted")
        XCTAssertEqual(result.holdingPath, "Music/.enterspace-originals/19700101-000000/Artist/Album/01 Song.mp3")
        XCTAssertEqual(remote.paths.count, 2, "no temporary file is left behind: \(remote.paths)")
        XCTAssertFalse(remote.log.contains { $0.hasPrefix("upload \(path)") }, "never uploads straight over the original")
    }

    func testTheTemporaryAndHoldingNamesAreHiddenFromTheScanner() async throws {
        let remote = FakeRemote(); remote.put(path, original)
        let result = try await run(remote)
        let uploads = remote.log.filter { $0.hasPrefix("upload ") }
        XCTAssertEqual(uploads.count, 1)
        for name in uploads + [result.holdingPath] {
            let components = name.split(separator: "/").map(String.init)
            XCTAssertTrue(components.contains { $0.hasPrefix(".") }, "\(name) must have a dot-prefixed component")
        }
    }

    func testAFileChangedSinceLookupIsNotTouched() async throws {
        let remote = FakeRemote(); remote.put(path, original)
        let stale = MusicRemoteStat(size: 5, modified: nil)
        do { _ = try await run(remote, baseline: stale); XCTFail("must refuse") }
        catch { XCTAssertEqual(error as? MusicSwapError, .sourceChanged(path)) }
        XCTAssertEqual(remote.data(path), original)
        XCTAssertTrue(remote.log.isEmpty, "nothing is even downloaded: \(remote.log)")
    }

    func testATruncatedUploadIsRejectedAndTheOriginalStays() async throws {
        let remote = FakeRemote(); remote.put(path, original); remote.failUploadSize = true
        do { _ = try await run(remote); XCTFail("must refuse") }
        catch { guard case .uploadMismatch = error as? MusicSwapError else { return XCTFail("\(error)") } }
        XCTAssertEqual(remote.data(path), original)
        XCTAssertEqual(remote.paths, [path], "the bad temporary copy is removed")
    }

    func testFailureMovingTheOriginalAsideLeavesItInPlace() async throws {
        let remote = FakeRemote(); remote.put(path, original); remote.failAllMoves = true
        do { _ = try await run(remote); XCTFail("must fail") } catch {}
        XCTAssertEqual(remote.data(path), original)
        XCTAssertEqual(remote.paths, [path], "temporary copy removed")
    }

    func testFailureMovingTheNewCopyIntoPlacePutsTheOriginalBack() async throws {
        let remote = FakeRemote(); remote.put(path, original); remote.failMoveInto = path
        do { _ = try await run(remote); XCTFail("must fail") } catch {}
        XCTAssertEqual(remote.data(path), original, "rolled back")
        XCTAssertFalse(remote.paths.contains { $0.contains(".es-tmp-") && remote.data($0) == nil })
    }

    func testAFileEditedDuringTheRunIsNotSwappedAway() async throws {
        let remote = FakeRemote(); remote.put(path, original)
        let current = try await remote.stat(path)
        let baseline = try XCTUnwrap(current)
        // The transform runs mid-swap; a concurrent edit lands then.
        let target = path
        do {
            _ = try await MusicFileSwap.replace(
                path: path, baseline: baseline, holdingPath: holding(), ops: remote, workDirectory: work,
                transform: { _, destination in
                    try Data("RETAGGED".utf8).write(to: destination)
                    remote.put(target, Data("SOMEONE-ELSE-EDITED".utf8), modified: Date())
                })
            XCTFail("must refuse")
        } catch { XCTAssertEqual(error as? MusicSwapError, .sourceChanged(path)) }
        XCTAssertEqual(remote.data(path), Data("SOMEONE-ELSE-EDITED".utf8), "their edit survives")
        XCTAssertEqual(remote.paths, [path])
    }

    func testHoldingPathRelativeToTheRoot() {
        XCTAssertEqual(
            MusicFileSwap.holdingPath(for: "/Music/A/b.mp3", root: "/Music", at: Date(timeIntervalSince1970: 86_400)),
            "/Music/.enterspace-originals/19700102-000000/A/b.mp3")
    }
}

final class MusicTagWritingTests: XCTestCase {

    func testMergeOverridesOnlyWhatTheEditNames() {
        var existing = MediaMetadata()
        existing.title = "Old"
        existing.creators = ["Old Artist"]
        existing.genre = "Rock"
        existing.track = TrackInfo(albumName: "Old Album", trackNumber: 3, trackCount: 10)
        existing.custom["TXXX:keep"] = "me"

        var edit = MusicTagEdit()
        edit.title = "New"
        edit.album = "New Album"
        let merged = MusicTagWriter.merged(existing, with: edit)

        XCTAssertEqual(merged.title, "New")
        XCTAssertEqual(merged.track?.albumName, "New Album")
        XCTAssertEqual(merged.creators, ["Old Artist"])
        XCTAssertEqual(merged.genre, "Rock")
        XCTAssertEqual(merged.track?.trackNumber, 3)
        XCTAssertEqual(merged.custom["TXXX:keep"], "me", "unknown fields survive")
    }

    func testYearKeepsAFullerDateInTheSameYear() {
        var existing = MediaMetadata()
        let cal = Calendar(identifier: .gregorian)
        let full = cal.date(from: DateComponents(timeZone: TimeZone(identifier: "UTC"), year: 1999, month: 6, day: 15))!
        existing.date = full
        var edit = MusicTagEdit(); edit.year = 1999
        XCTAssertEqual(MusicTagWriter.merged(existing, with: edit).date, full)
        edit.year = 2001
        let changed = MusicTagWriter.merged(existing, with: edit).date
        XCTAssertEqual(cal.dateComponents(in: TimeZone(identifier: "UTC")!, from: try! XCTUnwrap(changed)).year, 2001)
    }

    func testEditFromAMatchNumbersTheTrackWithinItsDiscAndRecordsTheId() {
        let match = MusicAlbumMatch(
            provider: .musicBrainz, providerID: "mbid-1", title: "Album", albumArtist: "Band", year: 1999,
            genre: "Ambient",
            tracks: [MusicMatchTrack(disc: 1, number: 1, title: "A"), MusicMatchTrack(disc: 1, number: 2, title: "B"),
                     MusicMatchTrack(disc: 2, number: 1, title: "C", artist: "Guest")])
        let edit = MusicTagEdit.from(match: match, track: match.tracks[2])
        XCTAssertEqual(edit.title, "C")
        XCTAssertEqual(edit.artist, "Guest")
        XCTAssertEqual(edit.discNumber, 2)
        XCTAssertEqual(edit.discCount, 2)
        XCTAssertEqual(edit.trackCount, 1, "the disc's own track count")
        XCTAssertEqual(edit.identifiers, ["musicBrainz": "mbid-1"])
    }

    func testOnlyMP3AndM4AAreWritable() {
        XCTAssertTrue(MusicTagWriter.canWrite("a/b.MP3"))
        XCTAssertTrue(MusicTagWriter.canWrite("a/b.m4a"))
        XCTAssertFalse(MusicTagWriter.canWrite("a/b.flac"))
    }

    func testAnMP3GetsItsTagsAndKeepsItsAudioBytes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tagw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // One MPEG-1 Layer III frame (128 kbps, 44.1 kHz, 417 bytes), repeated.
        var frame = Data([0xFF, 0xFB, 0x90, 0x64]); frame.append(Data(repeating: 0, count: 413))
        var audio = Data(); for _ in 0..<8 { audio.append(frame) }
        let source = dir.appendingPathComponent("in.mp3"), output = dir.appendingPathComponent("out.mp3")
        try audio.write(to: source)

        var edit = MusicTagEdit()
        edit.title = "Song"; edit.album = "Album"; edit.trackNumber = 4; edit.year = 1984
        edit.identifiers = ["musicbrainz": "abc"]
        try await MusicTagWriter.apply(edit, from: source, to: output)

        let read = try await MetadataReader().read(output)
        XCTAssertEqual(read.title, "Song")
        XCTAssertEqual(read.track?.albumName, "Album")
        XCTAssertEqual(read.track?.trackNumber, 4)
        XCTAssertEqual(read.identifiers["musicbrainz"], "abc")
        XCTAssertTrue(try Data(contentsOf: output).suffix(audio.count) == audio, "the audio frames are copied byte for byte")
        XCTAssertEqual(try Data(contentsOf: source), audio, "the source is untouched")
    }
}
