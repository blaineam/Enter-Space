//
//  MusicLibraryTests.swift
//  EnterSpaceTests
//
//  The Music library above the tag parser: grouping rules (Artists / Albums /
//  Songs), the file-name fallback, the incremental scanner, the encrypted
//  index, and the library object that ties them together.
//

import XCTest
@testable import EnterSpace

private func track(_ title: String, artist: String? = nil, album: String? = nil, albumArtist: String? = nil,
                   number: Int? = nil, disc: Int? = nil, year: Int? = nil, compilation: Bool = false,
                   path: String? = nil, duration: Double? = nil) -> MusicTrack {
    let resolved = path ?? "Music/\(artist ?? "x")/\(album ?? "y")/\(title).mp3"
    return MusicTrack(id: MusicTrack.makeID(remote: "r", path: resolved), remote: "r", path: resolved,
                      title: title, artist: artist, album: album, albumArtist: albumArtist,
                      trackNumber: number, discNumber: disc, year: year, duration: duration,
                      isCompilation: compilation, size: 100, modified: Date(timeIntervalSince1970: 1_000))
}

// MARK: - Grouping

final class MusicLibraryGroupingTests: XCTestCase {

    func testAlbumsGroupByAlbumArtistNotTrackArtist() {
        let index = MusicLibraryGrouping.build([
            track("One", artist: "Gorillaz", album: "Demon Days", albumArtist: "Gorillaz", number: 1),
            track("Two", artist: "Gorillaz feat. De La Soul", album: "Demon Days", albumArtist: "Gorillaz", number: 2),
        ])
        XCTAssertEqual(index.albums.count, 1)
        XCTAssertEqual(index.albums.first?.artist, "Gorillaz")
        XCTAssertEqual(index.artists.map(\.name), ["Gorillaz"])
        XCTAssertEqual(index.artists.first?.trackCount, 2)
    }

    func testSameAlbumTitleByDifferentArtistsStaysSeparate() {
        let index = MusicLibraryGrouping.build([
            track("A", artist: "Weezer", album: "Greatest Hits", number: 1),
            track("B", artist: "Queen", album: "Greatest Hits", number: 1),
        ])
        XCTAssertEqual(index.albums.count, 2)
        XCTAssertEqual(Set(index.albums.map(\.artist)), ["Weezer", "Queen"])
    }

    func testGuestTrackDoesNotSplitAnUntaggedAlbum() {
        let folder = "Music/Daft Punk/Discovery"
        let index = MusicLibraryGrouping.build([
            track("One More Time", artist: "Daft Punk", album: "Discovery", number: 1, path: "\(folder)/01.mp3"),
            track("Aerodynamic", artist: "Daft Punk", album: "Discovery", number: 2, path: "\(folder)/02.mp3"),
            track("Face to Face", artist: "Daft Punk feat. Todd Edwards", album: "Discovery", number: 3,
                  path: "\(folder)/03.mp3"),
        ])
        XCTAssertEqual(index.albums.count, 1)
        XCTAssertEqual(index.albums.first?.artist, "Daft Punk")
        XCTAssertEqual(index.albums.first?.tracks.count, 3)
    }

    func testMixedArtistsWithoutAMajorityBecomeVariousArtists() {
        let folder = "Music/Soundtracks/Drive"
        let index = MusicLibraryGrouping.build([
            track("Nightcall", artist: "Kavinsky", album: "Drive", number: 1, path: "\(folder)/01.mp3"),
            track("Under Your Spell", artist: "Desire", album: "Drive", number: 2, path: "\(folder)/02.mp3"),
            track("A Real Hero", artist: "College", album: "Drive", number: 3, path: "\(folder)/03.mp3"),
        ])
        XCTAssertEqual(index.albums.count, 1)
        XCTAssertEqual(index.albums.first?.artist, MusicLibraryGrouping.variousArtists)
    }

    func testCompilationFlagForcesVariousArtists() {
        let folder = "Music/Now/Now 1"
        let index = MusicLibraryGrouping.build([
            track("A", artist: "Same", album: "Now 1", number: 1, compilation: true, path: "\(folder)/01.mp3"),
            track("B", artist: "Same", album: "Now 1", number: 2, compilation: true, path: "\(folder)/02.mp3"),
        ])
        XCTAssertEqual(index.albums.first?.artist, MusicLibraryGrouping.variousArtists)
    }

    func testUntaggedAlbumsInDifferentFoldersResolveSeparately() {
        // Two different "Unknown Album" folders must not vote together.
        let index = MusicLibraryGrouping.build([
            track("a", artist: "Alpha", path: "Music/loose-a/a.mp3"),
            track("b", artist: "Beta", path: "Music/loose-b/b.mp3"),
        ])
        XCTAssertEqual(index.albums.count, 2)
        XCTAssertEqual(Set(index.albums.map(\.artist)), ["Alpha", "Beta"])
        XCTAssertEqual(Set(index.albums.map(\.title)), [MusicLibraryGrouping.unknownAlbum])
    }

    func testMissingTagsFallBackToUnknown() {
        let index = MusicLibraryGrouping.build([track("Mystery", path: "Music/mystery.mp3")])
        XCTAssertEqual(index.albums.first?.title, MusicLibraryGrouping.unknownAlbum)
        XCTAssertEqual(index.albums.first?.artist, MusicLibraryGrouping.unknownArtist)
        XCTAssertEqual(index.songs.map(\.title), ["Mystery"])
    }

    func testCaseAndAccentVariantsMerge() {
        let index = MusicLibraryGrouping.build([
            track("Halo", artist: "Beyoncé", album: "I Am… Sasha Fierce", albumArtist: "Beyoncé", number: 1),
            track("Diva", artist: "beyonce", album: "i am… sasha fierce ", albumArtist: "BEYONCE", number: 2),
        ])
        XCTAssertEqual(index.albums.count, 1)
        XCTAssertEqual(index.artists.count, 1)
    }

    func testTracksOrderByDiscThenNumberThenTitle() {
        let index = MusicLibraryGrouping.build([
            track("D2-1", artist: "A", album: "X", albumArtist: "A", number: 1, disc: 2),
            track("D1-2", artist: "A", album: "X", albumArtist: "A", number: 2, disc: 1),
            track("D1-10", artist: "A", album: "X", albumArtist: "A", number: 10, disc: 1),
            track("D1-1", artist: "A", album: "X", albumArtist: "A", number: 1),
            track("Zed unnumbered", artist: "A", album: "X", albumArtist: "A"),
            track("Alpha unnumbered", artist: "A", album: "X", albumArtist: "A"),
        ])
        XCTAssertEqual(index.albums.first?.tracks.map(\.title),
                       ["D1-1", "D1-2", "D1-10", "Alpha unnumbered", "Zed unnumbered", "D2-1"])
        XCTAssertEqual(index.albums.first?.discCount, 2)
    }

    func testArtistsAndAlbumsSortIgnoringLeadingArticles() {
        let index = MusicLibraryGrouping.build([
            track("s", artist: "The Beatles", album: "Abbey Road", albumArtist: "The Beatles", year: 1969),
            track("s", artist: "The Beatles", album: "Revolver", albumArtist: "The Beatles", year: 1966),
            track("s", artist: "The Beatles", album: "Anthology", albumArtist: "The Beatles"),
            track("s", artist: "ABBA", album: "Arrival", albumArtist: "ABBA", year: 1976),
            track("s", artist: "Zedd", album: "Clarity", albumArtist: "Zedd", year: 2012),
        ])
        XCTAssertEqual(index.artists.map(\.name), ["ABBA", "The Beatles", "Zedd"])
        // Within an artist: oldest first, undated last.
        XCTAssertEqual(index.artist(id: MusicLibraryGrouping.normalized("The Beatles"))?.albums.map(\.title),
                       ["Revolver", "Abbey Road", "Anthology"])
        XCTAssertEqual(index.albums.map(\.title), ["Abbey Road", "Anthology", "Arrival", "Clarity", "Revolver"])
    }

    func testNumericTitlesSortNaturally() {
        let index = MusicLibraryGrouping.build([
            track("Track 10", artist: "A", album: "X"), track("Track 2", artist: "A", album: "X"),
            track("Track 1", artist: "A", album: "X"),
        ])
        XCTAssertEqual(index.songs.map(\.title), ["Track 1", "Track 2", "Track 10"])
    }

    func testAlbumYearIsTheMostCommonTrackYear() {
        let index = MusicLibraryGrouping.build([
            track("a", artist: "A", album: "X", albumArtist: "A", number: 1, year: 1999),
            track("b", artist: "A", album: "X", albumArtist: "A", number: 2, year: 1999),
            track("c", artist: "A", album: "X", albumArtist: "A", number: 3, year: 2011),
        ])
        XCTAssertEqual(index.albums.first?.year, 1999)
    }

    func testSearchMatchesAcrossFieldsIgnoringAccents() {
        let index = MusicLibraryGrouping.build([
            track("Jóga", artist: "Björk", album: "Homogenic", albumArtist: "Björk"),
            track("Angel", artist: "Massive Attack", album: "Mezzanine", albumArtist: "Massive Attack"),
        ])
        let hits = index.search("bjork")
        XCTAssertEqual(hits.songs.map(\.title), ["Jóga"])
        XCTAssertEqual(hits.albums.map(\.title), ["Homogenic"])
        XCTAssertEqual(hits.artists.map(\.name), ["Björk"])
        XCTAssertEqual(index.search("mezz").songs.map(\.title), ["Angel"])
        XCTAssertTrue(index.search("nothing here").isEmpty)
        XCTAssertEqual(index.search("  ").songs.count, 2)
    }

    func testEmptyInput() {
        XCTAssertTrue(MusicLibraryGrouping.build([]).isEmpty)
    }
}

// MARK: - Path fallback

final class MusicPathFallbackTests: XCTestCase {

    func testArtistAlbumTrackLayout() {
        let guess = MusicPathFallback.guess(relativePath: "Radiohead/OK Computer/02 - Paranoid Android.flac")
        XCTAssertEqual(guess, .init(title: "Paranoid Android", artist: "Radiohead", album: "OK Computer",
                                    trackNumber: 2, discNumber: nil))
    }

    func testDiscFoldersAndDiscTrackPrefixes() {
        let nested = MusicPathFallback.guess(relativePath: "Pink Floyd/The Wall/CD2/03. Vera.mp3")
        XCTAssertEqual(nested.album, "The Wall")
        XCTAssertEqual(nested.artist, "Pink Floyd")
        XCTAssertEqual(nested.discNumber, 2)
        XCTAssertEqual(nested.trackNumber, 3)
        XCTAssertEqual(nested.title, "Vera")

        let prefixed = MusicPathFallback.guess(relativePath: "The Wall/2-03 Vera.mp3")
        XCTAssertEqual(prefixed.discNumber, 2)
        XCTAssertEqual(prefixed.trackNumber, 3)
        XCTAssertEqual(prefixed.title, "Vera")
        XCTAssertEqual(prefixed.album, "The Wall")
        XCTAssertNil(prefixed.artist)
    }

    func testNumbersThatAreTheTitleAreKept() {
        XCTAssertEqual(MusicPathFallback.guess(relativePath: "1979.mp3").title, "1979")
        XCTAssertNil(MusicPathFallback.guess(relativePath: "1979.mp3").trackNumber)
        XCTAssertEqual(MusicPathFallback.guess(relativePath: "7.mp3").title, "7")
        XCTAssertEqual(MusicPathFallback.guess(relativePath: "Album/track_one.m4a").title, "track one")
    }

    func testFormats() {
        XCTAssertTrue(MusicFormats.isMusicFile("Song.MP3"))
        XCTAssertTrue(MusicFormats.isMusicFile("a.flac"))
        XCTAssertFalse(MusicFormats.isMusicFile("._Song.mp3"))
        XCTAssertFalse(MusicFormats.isMusicFile("cover.jpg"))
        XCTAssertFalse(MusicFormats.isMusicFile("mp3"))
    }
}

// MARK: - Scanner

final class MusicScannerTests: XCTestCase {

    private func taggedFile(title: String, artist: String, album: String, number: Int) -> [UInt8] {
        MusicFixture.id3(version: 3, frames: [
            ("TIT2", MusicFixture.latin1(title)), ("TPE1", MusicFixture.latin1(artist)),
            ("TALB", MusicFixture.latin1(album)), ("TRCK", MusicFixture.latin1(String(number))),
        ]) + MusicFixture.mpegAudio(bytes: 2_000)
    }

    /// Files by remote-root path, served through counting sources.
    private final class Files: @unchecked Sendable {
        private let lock = NSLock()
        private var sources: [String: CountingMusicSource] = [:]
        var failing = false

        func set(_ path: String, _ bytes: [UInt8]) {
            lock.lock(); sources[path] = CountingMusicSource(bytes); lock.unlock()
        }

        var totalReads: Int { lock.lock(); defer { lock.unlock() }; return sources.values.reduce(0) { $0 + $1.reads } }

        var factory: MusicScanner.ByteSourceFactory {
            { [self] _, path, size in
                lock.lock(); defer { lock.unlock() }
                if failing {
                    return MusicByteSource(size: size) { _, _ in throw URLError(.timedOut) }
                }
                return sources[path]?.source ?? MusicByteSource(data: Data())
            }
        }
    }

    private let source = MusicSource(remote: "nas", path: "Media/Music")
    private let modified = Date(timeIntervalSince1970: 1_700_000_000)

    private func entry(_ path: String, size: Int, modified: Date? = nil) -> TheaterListingEntry {
        TheaterListingEntry(path: path, size: Int64(size), isDirectory: false, modified: modified ?? self.modified)
    }

    func testScanReadsTagsAndFallsBackToPaths() async throws {
        let files = Files()
        let tagged = taggedFile(title: "Tagged", artist: "Tag Artist", album: "Tag Album", number: 4)
        files.set("Media/Music/Tag Artist/Tag Album/04.mp3", tagged)
        let untagged = MusicFixture.mpegAudio(bytes: 3_000)
        files.set("Media/Music/Path Artist/Path Album/07 - From Path.mp3", untagged)
        let listing = TheaterFakeListing(entries: [
            TheaterListingEntry(path: "Tag Artist", isDirectory: true),
            entry("Tag Artist/Tag Album/04.mp3", size: tagged.count),
            entry("Path Artist/Path Album/07 - From Path.mp3", size: untagged.count),
            entry("Path Artist/Path Album/cover.jpg", size: 900),
            entry("Path Artist/Path Album/empty.mp3", size: 0),
        ])
        let scanner = MusicScanner(listing: listing, byteSource: files.factory)
        let tracks = try await scanner.scan(source: source, known: [:]) { _, _ in }

        XCTAssertEqual(tracks.count, 2, "non-audio and empty files are ignored")
        let byTitle = Dictionary(uniqueKeysWithValues: tracks.map { ($0.title, $0) })
        let first = try XCTUnwrap(byTitle["Tagged"])
        XCTAssertEqual(first.artist, "Tag Artist")
        XCTAssertEqual(first.album, "Tag Album")
        XCTAssertEqual(first.trackNumber, 4)
        XCTAssertEqual(first.path, "Media/Music/Tag Artist/Tag Album/04.mp3")
        XCTAssertEqual(first.remote, "nas")
        XCTAssertTrue(first.tagsRead)
        let second = try XCTUnwrap(byTitle["From Path"])
        XCTAssertEqual(second.artist, "Path Artist")
        XCTAssertEqual(second.album, "Path Album")
        XCTAssertEqual(second.trackNumber, 7)
        XCTAssertTrue(source.contains(first))
    }

    func testRescanOfUnchangedFilesReadsNothing() async throws {
        let files = Files()
        let bytes = taggedFile(title: "Song", artist: "A", album: "B", number: 1)
        files.set("Media/Music/a.mp3", bytes)
        let listing = TheaterFakeListing(entries: [entry("a.mp3", size: bytes.count)])
        let scanner = MusicScanner(listing: listing, byteSource: files.factory)

        let first = try await scanner.scan(source: source, known: [:]) { _, _ in }
        let readsAfterFirst = files.totalReads
        XCTAssertGreaterThan(readsAfterFirst, 0)

        let known = Dictionary(uniqueKeysWithValues: first.map { ($0.id, $0) })
        let second = try await scanner.scan(source: source, known: known) { _, _ in }
        XCTAssertEqual(second, first)
        XCTAssertEqual(files.totalReads, readsAfterFirst, "an unchanged file must not be read again")

        // A new modified time means new tags.
        let retitled = taggedFile(title: "Renamed", artist: "A", album: "B", number: 1)
        files.set("Media/Music/a.mp3", retitled)
        listing.setEntries([entry("a.mp3", size: retitled.count, modified: modified.addingTimeInterval(60))])
        let third = try await scanner.scan(source: source, known: known) { _, _ in }
        XCTAssertEqual(third.map(\.title), ["Renamed"])
    }

    func testUnreachableFileIsIndexedByNameAndRetried() async throws {
        let files = Files()
        let bytes = taggedFile(title: "Real Title", artist: "A", album: "B", number: 1)
        files.set("Media/Music/Artist/Album/01 Placeholder.mp3", bytes)
        let listing = TheaterFakeListing(entries: [entry("Artist/Album/01 Placeholder.mp3", size: bytes.count)])
        let scanner = MusicScanner(listing: listing, byteSource: files.factory)

        files.failing = true
        let offline = try await scanner.scan(source: source, known: [:]) { _, _ in }
        XCTAssertEqual(offline.map(\.title), ["Placeholder"])
        XCTAssertEqual(offline.first?.tagsRead, false)

        files.failing = false
        let known = Dictionary(uniqueKeysWithValues: offline.map { ($0.id, $0) })
        let online = try await scanner.scan(source: source, known: known) { _, _ in }
        XCTAssertEqual(online.map(\.title), ["Real Title"])
        XCTAssertEqual(online.first?.tagsRead, true)
    }

    func testListingFailurePropagates() async {
        let listing = TheaterFakeListing(entries: [])
        listing.setFailure(URLError(.cannotConnectToHost))
        let scanner = MusicScanner(listing: listing, byteSource: Files().factory)
        do {
            _ = try await scanner.scan(source: source, known: [:]) { _, _ in }
            XCTFail("expected the listing error")
        } catch {
            XCTAssertTrue(error is URLError)
        }
    }

    func testProgressReachesTheTotal() async throws {
        let files = Files()
        var entries: [TheaterListingEntry] = []
        for index in 0..<7 {
            let bytes = taggedFile(title: "T\(index)", artist: "A", album: "B", number: index + 1)
            files.set("Media/Music/\(index).mp3", bytes)
            entries.append(entry("\(index).mp3", size: bytes.count))
        }
        let scanner = MusicScanner(listing: TheaterFakeListing(entries: entries), byteSource: files.factory)
        let seen = ProgressLog()
        let tracks = try await scanner.scan(source: source, known: [:]) { done, total in seen.add(done, total) }
        XCTAssertEqual(tracks.count, 7)
        XCTAssertEqual(seen.last?.0, 7)
        XCTAssertEqual(seen.last?.1, 7)
    }

    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(Int, Int)] = []
        func add(_ done: Int, _ total: Int) { lock.lock(); values.append((done, total)); lock.unlock() }
        var last: (Int, Int)? { lock.lock(); defer { lock.unlock() }; return values.max { $0.0 < $1.0 } }
    }
}

// MARK: - Index store

final class MusicIndexStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-index-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func open() throws -> MusicIndexStore {
        try MusicIndexStore(at: directory.appendingPathComponent("music.sqlite"),
                            kekSource: .rotatingPassword({ "unit-test-key" }))
    }

    func testTracksRoundTripAcrossReopenAndReplaceDropsStaleRows() async throws {
        let one = track("One", artist: "A", album: "X", number: 1, path: "Music/A/X/1.mp3")
        let two = track("Two", artist: "A", album: "X", number: 2, path: "Music/A/X/2.mp3")
        do {
            let store = try open()
            try await store.replaceTracks(ofSource: "source-1", with: [one, two])
            let other = track("Other", artist: "B", album: "Y", path: "Other/B/Y/1.mp3")
            try await store.replaceTracks(ofSource: "source-2", with: [other])
            let all = await store.allTracks()
            XCTAssertEqual(Set(all.map(\.title)), ["One", "Two", "Other"])
        }
        let reopened = try open()
        let persisted = await reopened.allTracks()
        XCTAssertEqual(Set(persisted.map(\.title)), ["One", "Two", "Other"])
        XCTAssertEqual(persisted.first { $0.title == "One" }, one)

        try await reopened.replaceTracks(ofSource: "source-1", with: [two])
        let afterReplace = await reopened.allTracks()
        XCTAssertEqual(Set(afterReplace.map(\.title)), ["Two", "Other"])

        await reopened.removeTracks(ofSource: "source-2")
        let afterRemove = await reopened.allTracks()
        XCTAssertEqual(afterRemove.map(\.title), ["Two"])
    }

    func testChangedTagsOverwriteTheStoredRow() async throws {
        let store = try open()
        var song = track("Placeholder", path: "Music/1.mp3")
        song.tagsRead = false
        try await store.replaceTracks(ofSource: "s", with: [song])
        song.title = "Real"
        song.tagsRead = true
        try await store.replaceTracks(ofSource: "s", with: [song])
        let all = await store.allTracks()
        XCTAssertEqual(all.map(\.title), ["Real"])
    }

    func testNothingReadableIsStoredInTheClear() async throws {
        let store = try open()
        try await store.replaceTracks(ofSource: "nas\u{1F}Media/Music",
                                      with: [track("Secret Song Title", artist: "Secret Artist",
                                                   album: "Secret Album", path: "Media/Music/Secret Folder/1.mp3")])
        await store.setArtwork(Data("cover-bytes-in-the-clear".utf8), forAlbum: "secret artist\u{1}secret album")
        var raw = Data()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            raw.append(try Data(contentsOf: directory.appendingPathComponent(name)))
        }
        for needle in ["Secret Song Title", "Secret Artist", "Secret Folder", "Media/Music", "cover-bytes-in-the-clear"] {
            XCTAssertNil(raw.range(of: Data(needle.utf8)), "\(needle) leaked into the database files")
        }
    }

    func testArtworkRoundTripAndPrune() async throws {
        let store = try open()
        await store.setArtwork(Data([1, 2, 3]), forAlbum: "keep")
        await store.setArtwork(Data([4, 5, 6]), forAlbum: "drop")
        let kept = await store.artwork(forAlbum: "keep")
        XCTAssertEqual(kept, Data([1, 2, 3]))
        await store.pruneArtwork(keepingAlbums: ["keep"])
        let stillKept = await store.artwork(forAlbum: "keep")
        let dropped = await store.artwork(forAlbum: "drop")
        XCTAssertEqual(stillKept, Data([1, 2, 3]))
        XCTAssertNil(dropped)
        let missing = await store.artwork(forAlbum: "never")
        XCTAssertNil(missing)
    }
}

// MARK: - Library

@MainActor
final class MusicLibraryTests: XCTestCase {

    private func makeDefaults() -> UserDefaults {
        let name = "music-library-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func file(_ title: String, artist: String, album: String, number: Int) -> [UInt8] {
        MusicFixture.id3(version: 3, frames: [
            ("TIT2", MusicFixture.latin1(title)), ("TPE1", MusicFixture.latin1(artist)),
            ("TALB", MusicFixture.latin1(album)), ("TRCK", MusicFixture.latin1(String(number))),
        ]) + MusicFixture.mpegAudio(bytes: 1_000)
    }

    func testScanPublishesGroupedLibraryAndSourcesPersist() async throws {
        let defaults = makeDefaults()
        let a = file("First", artist: "Artist", album: "Album", number: 1)
        let b = file("Second", artist: "Artist", album: "Album", number: 2)
        let blobs: [String: [UInt8]] = ["Music/1.mp3": a, "Music/2.mp3": b]
        let listing = TheaterFakeListing(entries: [
            TheaterListingEntry(path: "1.mp3", size: Int64(a.count), isDirectory: false, modified: Date(timeIntervalSince1970: 5)),
            TheaterListingEntry(path: "2.mp3", size: Int64(b.count), isDirectory: false, modified: Date(timeIntervalSince1970: 5)),
        ])
        let scanner = MusicScanner(listing: listing, byteSource: { _, path, _ in
            MusicByteSource(data: Data(blobs[path] ?? []))
        })
        let library = MusicLibrary(scanner: scanner, defaults: defaults, storeProvider: { nil }, remoteCacheProvider: { _ in nil })
        await library.awaitLoad()
        XCTAssertTrue(library.index.isEmpty)

        library.addSource(remote: "nas", path: "/Music/")
        library.addSource(remote: "nas", path: "Music")
        XCTAssertEqual(library.sources, [MusicSource(remote: "nas", path: "Music")], "the same folder is added once")
        library.scanAll()
        await library.awaitScan()

        XCTAssertEqual(library.index.songs.map(\.title), ["First", "Second"])
        XCTAssertEqual(library.index.albums.map(\.title), ["Album"])
        XCTAssertEqual(library.index.artists.map(\.name), ["Artist"])
        XCTAssertFalse(library.scanProgress.isActive)
        XCTAssertFalse(library.scanProgress.isError)

        // A second library over the same defaults starts with the same sources.
        let relaunched = MusicLibrary(scanner: scanner, defaults: defaults, storeProvider: { nil }, remoteCacheProvider: { _ in nil })
        XCTAssertEqual(relaunched.sources, library.sources)

        library.removeSource(library.sources[0])
        XCTAssertTrue(library.index.isEmpty)
        XCTAssertTrue(library.sources.isEmpty)
    }

    /// Started in the background with the device locked, the saved library
    /// cannot be read. It must come back when Music is next opened rather than
    /// look empty until the app is restarted.
    func testASavedLibraryThatCouldNotBeReadAtLaunchIsReadLater() async throws {
        let defaults = makeDefaults()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-reload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("music.sqlite")
        let a = file("First", artist: "Artist", album: "Album", number: 1)
        let blobs: [String: [UInt8]] = ["Music/1.mp3": a]
        let listing = TheaterFakeListing(entries: [
            TheaterListingEntry(path: "1.mp3", size: Int64(a.count), isDirectory: false, modified: Date(timeIntervalSince1970: 5)),
        ])
        let scanner = MusicScanner(listing: listing, byteSource: { _, path, _ in
            MusicByteSource(data: Data(blobs[path] ?? []))
        })
        do {
            let library = MusicLibrary(
                scanner: scanner, defaults: defaults,
                storeProvider: { try? MusicIndexStore(at: url, kekSource: .rotatingPassword({ "k" })) },
                remoteCacheProvider: { _ in nil })
            await library.awaitLoad()
            library.addSource(remote: "nas", path: "Music")
            library.scanAll()
            await library.awaitScan()
            XCTAssertEqual(library.index.songs.map(\.title), ["First"])
        }

        final class Lock: @unchecked Sendable { var locked = true }
        let lock = Lock()
        let relaunched = MusicLibrary(
            scanner: scanner, defaults: defaults,
            storeProvider: { lock.locked ? nil : try? MusicIndexStore(at: url, kekSource: .rotatingPassword({ "k" })) },
            remoteCacheProvider: { _ in nil })
        await relaunched.awaitLoad()
        XCTAssertTrue(relaunched.index.isEmpty, "nothing can be read while the key is unavailable")
        XCTAssertEqual(relaunched.sources.count, 1, "the folders are still known")

        lock.locked = false
        await relaunched.reloadIfNeeded()
        XCTAssertEqual(relaunched.index.songs.map(\.title), ["First"], "the saved songs should come back once readable")
    }

    func testUnreachableSourceReportsAnErrorAndKeepsTheLibrary() async throws {
        let defaults = makeDefaults()
        let bytes = file("Kept", artist: "A", album: "B", number: 1)
        let listing = TheaterFakeListing(entries: [
            TheaterListingEntry(path: "k.mp3", size: Int64(bytes.count), isDirectory: false, modified: Date(timeIntervalSince1970: 9)),
        ])
        let scanner = MusicScanner(listing: listing, byteSource: { _, _, _ in MusicByteSource(data: Data(bytes)) })
        let library = MusicLibrary(scanner: scanner, defaults: defaults, storeProvider: { nil }, remoteCacheProvider: { _ in nil })
        library.addSource(remote: "nas", path: "Music")
        library.scanAll()
        await library.awaitScan()
        XCTAssertEqual(library.index.songs.map(\.title), ["Kept"])

        listing.setFailure(URLError(.cannotConnectToHost))
        library.scanAll()
        await library.awaitScan()
        XCTAssertTrue(library.scanProgress.isError)
        XCTAssertEqual(library.index.songs.map(\.title), ["Kept"], "an outage must not empty the library")
        library.dismissScanError()
        XCTAssertFalse(library.scanProgress.isError)
    }
}

// MARK: - Apple Watch

final class WatchMusicLibraryTests: XCTestCase {

    private func entry(_ name: String, relativePath: String, kind: WatchMediaKind = .audio,
                       music: WatchMusicTags? = nil, thumbnail: Data? = nil) -> WatchManifestEntry {
        let path = "Music/" + relativePath
        return WatchManifestEntry(
            id: WatchManifestEntry.itemID(remote: "nas", path: path), remote: "nas", path: path, name: name,
            folder: "nas:Music", kind: kind, version: "1|1", thumbnail: thumbnail, relativePath: relativePath,
            durationSeconds: 200, music: music)
    }

    func testTaggedAndUntaggedSongsGroupTogetherAndMapBackToEntries() throws {
        let tagged = entry("a1.m4a", relativePath: "x/a1.m4a",
                           music: WatchMusicTags(title: "Second", artist: "Artist", album: "Album",
                                                 albumArtist: "Artist", trackNumber: 2),
                           thumbnail: Data([9, 9]))
        let alsoTagged = entry("a0.m4a", relativePath: "x/a0.m4a",
                               music: WatchMusicTags(title: "First", artist: "Artist", album: "Album",
                                                     albumArtist: "Artist", trackNumber: 1))
        let untagged = entry("03 - Loose Song.mp3", relativePath: "Other Artist/Other Album/03 - Loose Song.mp3")
        let photo = entry("p.heic", relativePath: "p.heic", kind: .photo)
        let library = WatchMusicLibrary(entries: [tagged, untagged, photo, alsoTagged])

        XCTAssertEqual(library.index.songs.count, 3, "only audio items are music")
        XCTAssertEqual(library.index.artists.map(\.name), ["Artist", "Other Artist"])
        let album = try XCTUnwrap(library.index.albums.first { $0.title == "Album" })
        XCTAssertEqual(album.tracks.map(\.title), ["First", "Second"])
        XCTAssertEqual(library.entries(for: album.tracks).map(\.id), [alsoTagged.id, tagged.id],
                       "the play queue follows album order")
        XCTAssertEqual(library.coverData(for: album), Data([9, 9]))

        let loose = try XCTUnwrap(library.index.albums.first { $0.title == "Other Album" })
        XCTAssertEqual(loose.tracks.first?.title, "Loose Song")
        XCTAssertEqual(loose.tracks.first?.trackNumber, 3)
        XCTAssertEqual(loose.tracks.first?.duration, 200)
        XCTAssertNil(library.coverData(for: loose))
        XCTAssertEqual(untagged.displayTitle, "03 - Loose Song.mp3")
        XCTAssertEqual(tagged.displayTitle, "Second")
    }

    func testManifestEntriesWithoutMusicStillDecode() throws {
        // What a phone running an older version publishes.
        let old = #"{"id":"abc","remote":"r","path":"a/b.mp3","name":"b.mp3","folder":"r:a","kind":"audio","version":"1|2"}"#
        let decoded = try JSONDecoder().decode(WatchManifestEntry.self, from: Data(old.utf8))
        XCTAssertNil(decoded.music)
        XCTAssertEqual(decoded.displayTitle, "b.mp3")

        let tagged = entry("x.mp3", relativePath: "x.mp3",
                           music: WatchMusicTags(title: "T", artist: "A", album: "B", trackNumber: 4, isCompilation: true))
        let roundTripped = try JSONDecoder().decode(WatchManifestEntry.self, from: JSONEncoder().encode(tagged))
        XCTAssertEqual(roundTripped, tagged)
    }

    func testTagsAreReadFromTheLocalOriginal() async throws {
        let bytes = MusicFixture.id3(version: 3, frames: [
            ("TIT2", MusicFixture.latin1("On Disk")), ("TPE1", MusicFixture.latin1("Disk Artist")),
            ("TALB", MusicFixture.latin1("Disk Album")), ("TRCK", MusicFixture.latin1("5")),
        ]) + MusicFixture.mpegAudio(bytes: 3_000)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("watch-tag-\(UUID().uuidString).mp3")
        try Data(bytes).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let song = await WatchMusicTagging.read(url)
        XCTAssertEqual(song.tags, WatchMusicTags(title: "On Disk", artist: "Disk Artist", album: "Disk Album", trackNumber: 5))
        XCTAssertNil(song.cover)

        let untaggedURL = FileManager.default.temporaryDirectory.appendingPathComponent("watch-tag-\(UUID().uuidString).mp3")
        try Data(MusicFixture.mpegAudio(bytes: 2_000)).write(to: untaggedURL)
        defer { try? FileManager.default.removeItem(at: untaggedURL) }
        let untagged = await WatchMusicTagging.read(untaggedURL)
        XCTAssertNil(untagged.tags)
        let missing = await WatchMusicTagging.read(URL(fileURLWithPath: "/nonexistent/none.mp3"))
        XCTAssertNil(missing.tags)
    }
}
