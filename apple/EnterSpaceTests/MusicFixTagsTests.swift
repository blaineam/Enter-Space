//
//  MusicFixTagsTests.swift
//  EnterSpaceTests
//
//  The Fix Tags flow end to end against a stub lookup service and an in-memory
//  remote: ranking candidates, what gets written, what is reported as skipped,
//  one failure not stopping the rest, and the library being told afterwards.
//

import XCTest
@testable import EnterSpace

private struct StubService: MusicLookupService {
    var provider: MusicLookupProvider { .musicBrainz }
    var matches: [MusicAlbumMatch]
    var error: Error?
    func search(album: String, artist: String?, limit: Int) async throws -> [MusicAlbumMatch] {
        if let error { throw error }
        return matches
    }
}

private final class MemoryRemote: MusicRemoteFileOps, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (Data, Date)] = [:]
    var failUploadFor: String?          // upload of a temp copy beside this file throws
    func put(_ path: String, _ data: Data, _ modified: Date) { lock.lock(); files[path] = (data, modified); lock.unlock() }
    func data(_ path: String) -> Data? { lock.lock(); defer { lock.unlock() }; return files[path]?.0 }
    var paths: [String] { lock.lock(); defer { lock.unlock() }; return files.keys.sorted() }
    struct Boom: Error {}
    private func statNow(_ path: String) -> MusicRemoteStat? {
        lock.withLock { files[path].map { MusicRemoteStat(size: Int64($0.0.count), modified: $0.1) } }
    }
    func stat(_ path: String) async throws -> MusicRemoteStat? { statNow(path) }
    func download(_ path: String, to local: URL) async throws {
        guard let d = data(path) else { throw Boom() }
        try d.write(to: local)
    }
    func upload(_ local: URL, to path: String) async throws {
        if let failUploadFor, path.hasPrefix((failUploadFor as NSString).deletingLastPathComponent) {
            throw Boom()
        }
        put(path, try Data(contentsOf: local), Date())
    }
    private func moveNow(_ from: String, _ to: String) throws {
        try lock.withLock {
            guard let f = files[from], files[to] == nil else { throw Boom() }
            files[to] = f; files[from] = nil
        }
    }
    func move(_ from: String, to: String) async throws { try moveNow(from, to) }
    private func deleteNow(_ path: String) { lock.withLock { files[path] = nil } }
    func delete(_ path: String) async throws { deleteNow(path) }
}

@MainActor
final class MusicFixTagsTests: XCTestCase {

    private let modified = Date(timeIntervalSince1970: 1_700_000_000)
    private var remote: MemoryRemote!
    private var work: URL!

    override func setUp() async throws {
        remote = MemoryRemote()
        work = FileManager.default.temporaryDirectory.appendingPathComponent("fixtags-\(UUID().uuidString)")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: work) }

    private func track(_ name: String, number: Int, ext: String = "mp3") -> MusicTrack {
        let path = "Music/Band/Album/\(name).\(ext)"
        remote.put(path, Data("orig-\(name)".utf8), modified)
        return MusicTrack(id: "R\u{1F}\(path)", remote: "R", path: path, title: name, size: Int64("orig-\(name)".utf8.count),
                          modified: modified)
            .with(number: number)
    }

    private func release() -> MusicAlbumMatch {
        MusicAlbumMatch(provider: .musicBrainz, providerID: "id1", title: "Album", albumArtist: "Band", year: 1999,
                        genre: "Rock",
                        tracks: [MusicMatchTrack(number: 1, title: "One"), MusicMatchTrack(number: 2, title: "Two")])
    }

    private func model(tracks: [MusicTrack], matches: [MusicAlbumMatch], onRewrite: @escaping @MainActor (Set<String>) -> Void = { _ in },
                       transform: MusicFileSwap.Transform? = nil) -> MusicFixTagsModel {
        let album = MusicAlbum(id: "album-1", title: "Album", artist: "Band", artistID: "band", year: nil, tracks: tracks)
        let ops = remote!
        return MusicFixTagsModel(
            album: album, source: MusicSource(remote: "R", path: "Music"),
            service: StubService(matches: matches), opsFactory: { _ in ops },
            fetchArtwork: { _ in nil },
            transform: transform ?? { _, dst in try Data("TAGGED".utf8).write(to: dst) },
            workDirectory: work, now: { Date(timeIntervalSince1970: 0) }, libraryDidRewrite: onRewrite)
    }

    func testBestFittingReleaseIsListedFirst() async {
        let good = release()
        var bad = release(); bad.providerID = "id2"
        bad.tracks = [MusicMatchTrack(number: 1, title: "Nope"), MusicMatchTrack(number: 2, title: "Nada")]
        let m = model(tracks: [track("One", number: 1), track("Two", number: 2)], matches: [bad, good])
        await m.search()
        XCTAssertEqual(m.candidates.map(\.match.providerID), ["id1", "id2"])
        XCTAssertEqual(m.phase, .choosing)
    }

    func testLookupErrorsAreShownNotThrown() async {
        let album = MusicAlbum(id: "a", title: "A", artist: "B", artistID: "b", year: nil, tracks: [])
        let m = MusicFixTagsModel(album: album, source: MusicSource(remote: "R", path: ""),
                                  service: StubService(matches: [], error: MusicLookupError.missingKey(.discogs)))
        await m.search()
        XCTAssertEqual(m.phase, .idle)
        XCTAssertTrue(m.errorMessage?.contains("Discogs") ?? false, m.errorMessage ?? "nil")
    }

    func testApplyWritesPairedFilesKeepsOriginalsAndTellsTheLibrary() async throws {
        let one = track("One", number: 1), two = track("Two", number: 2)
        var rewritten: Set<String> = []
        let m = model(tracks: [one, two], matches: [release()], onRewrite: { rewritten = $0 })
        await m.search()
        m.choose(try XCTUnwrap(m.candidates.first))
        await m.apply()

        XCTAssertEqual(m.phase, .finished)
        XCTAssertEqual(m.outcomes.filter { $0.result == .written }.count, 2)
        XCTAssertEqual(remote.data(one.path), Data("TAGGED".utf8))
        let held = remote.paths.filter { $0.contains(".enterspace-originals") }
        XCTAssertEqual(held.count, 2, "both originals are kept: \(remote.paths)")
        XCTAssertEqual(remote.data(held.first { $0.hasSuffix("One.mp3") } ?? ""), Data("orig-One".utf8))
        XCTAssertEqual(rewritten, ["album-1"])
    }

    func testAnUnpairedOrUnsupportedFileIsReportedNotWritten() async throws {
        let one = track("One", number: 1), extra = track("Hidden", number: 9), flac = track("Two", number: 2, ext: "flac")
        let m = model(tracks: [one, extra, flac], matches: [release()])
        await m.search()
        m.choose(try XCTUnwrap(m.candidates.first))
        await m.apply()

        let byName = Dictionary(uniqueKeysWithValues: m.outcomes.map { ($0.track.title, $0.result) })
        XCTAssertEqual(byName["One"], .written)
        guard case .skipped(let why1)? = byName["Hidden"] else { return XCTFail("\(String(describing: byName["Hidden"]))") }
        XCTAssertTrue(why1.contains("No matching track"), why1)
        guard case .skipped(let why2)? = byName["Two"] else { return XCTFail("\(String(describing: byName["Two"]))") }
        XCTAssertTrue(why2.contains("can't be tagged"), why2)
        XCTAssertEqual(remote.data(extra.path), Data("orig-Hidden".utf8), "an unpaired file is not touched")
        XCTAssertEqual(remote.data(flac.path), Data("orig-Two".utf8))
    }

    func testOneFailureDoesNotStopTheRest() async throws {
        let one = track("One", number: 1), two = track("Two", number: 2)
        let m = model(tracks: [one, two], matches: [release()],
                      transform: { src, dst in
                          if src.lastPathComponent.hasPrefix("orig"), (try? String(contentsOf: src, encoding: .utf8))?.hasSuffix("One") == true {
                              throw MemoryRemote.Boom()
                          }
                          try Data("TAGGED".utf8).write(to: dst)
                      })
        await m.search()
        m.choose(try XCTUnwrap(m.candidates.first))
        await m.apply()
        let byName = Dictionary(uniqueKeysWithValues: m.outcomes.map { ($0.track.title, $0.result) })
        guard case .failed? = byName["One"] else { return XCTFail("\(String(describing: byName["One"]))") }
        XCTAssertEqual(byName["Two"], .written)
        XCTAssertEqual(remote.data(one.path), Data("orig-One".utf8), "the failed file is untouched")
    }

    func testAPairSwitchedOffIsLeftAlone() async throws {
        let one = track("One", number: 1), two = track("Two", number: 2)
        let m = model(tracks: [one, two], matches: [release()])
        await m.search()
        m.choose(try XCTUnwrap(m.candidates.first))
        m.toggle(two.id)
        await m.apply()
        XCTAssertEqual(remote.data(two.path), Data("orig-Two".utf8))
        XCTAssertEqual(remote.data(one.path), Data("TAGGED".utf8))
    }
}

private extension MusicTrack {
    func with(number: Int) -> MusicTrack { var copy = self; copy.trackNumber = number; return copy }
}
