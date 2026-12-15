//
//  MusicPlaylistTests.swift
//  EnterSpaceTests
//
//  Playlists in the Music library: the M3U8 and iTunes Library XML formats,
//  matching playlist entries to library songs, editing, import, saving to the
//  music folder, playlist files found in a folder, automatic playlists from
//  play counts, and the library riding the source's `.enterspace/music/`
//  folder to another device.
//

import CryptoKit
import XCTest
@testable import EnterSpace

private func song(_ title: String, artist: String = "Artist", album: String = "Album", number: Int? = nil,
                  remote: String = "nas", path: String, modified: Double = 1_000) -> MusicTrack {
    MusicTrack(id: MusicTrack.makeID(remote: remote, path: path), remote: remote, path: path, title: title,
               artist: artist, album: album, albumArtist: artist, trackNumber: number, duration: 200,
               size: 1_000, modified: Date(timeIntervalSince1970: modified))
}

// MARK: - Formats

final class MusicPlaylistFormatTests: XCTestCase {

    func testM3UParsesExtendedInfoPathsAndIgnoresStreams() {
        let text = """
        \u{FEFF}#EXTM3U
        #EXTINF:215,Massive Attack - Teardrop
        ../Massive Attack/Mezzanine/03 Teardrop.m4a
        # a comment

        #EXTINF:-1,Just A Title
        C:\\Music\\Loose\\song.mp3
        file:///Volumes/Disk/My%20Music/a%20b.flac
        http://example.com/stream.mp3
        plain/relative.mp3
        """
        let entries = M3UPlaylist.parse(Data(text.utf8))
        XCTAssertEqual(entries, [
            MusicPlaylistEntry(path: "../Massive Attack/Mezzanine/03 Teardrop.m4a", title: "Teardrop",
                               artist: "Massive Attack", duration: 215),
            MusicPlaylistEntry(path: "/Music/Loose/song.mp3", title: "Just A Title"),
            MusicPlaylistEntry(path: "/Volumes/Disk/My Music/a b.flac"),
            MusicPlaylistEntry(path: "plain/relative.mp3"),
        ])
    }

    func testLatin1M3UStillDecodes() {
        let bytes = Data([0x42, 0x6A, 0xF6, 0x72, 0x6B, 0x2F, 0x61, 0x2E, 0x6D, 0x70, 0x33]) // "Björk/a.mp3" in Latin-1
        XCTAssertEqual(M3UPlaylist.parse(bytes).map(\.path), ["Björk/a.mp3"])
    }

    func testSerializeRoundTripsAndPathsAreRelativeToThePlaylist() {
        let entries = [
            MusicPlaylistEntry(path: "../Rock/One.mp3", title: "One", artist: "A", duration: 61.4),
            MusicPlaylistEntry(path: "../Jazz/Two.mp3", title: "Two"),
            MusicPlaylistEntry(path: "Three.mp3"),
        ]
        let text = M3UPlaylist.serialize(entries)
        XCTAssertTrue(text.hasPrefix("#EXTM3U\n"))
        XCTAssertEqual(M3UPlaylist.parse(text), [
            MusicPlaylistEntry(path: "../Rock/One.mp3", title: "One", artist: "A", duration: 61),
            MusicPlaylistEntry(path: "../Jazz/Two.mp3", title: "Two"),
            MusicPlaylistEntry(path: "Three.mp3"),
        ])

        XCTAssertEqual(M3UPlaylist.relativePath(of: "Music/Rock/a.mp3", fromFolder: "Music/Playlists"), "../Rock/a.mp3")
        XCTAssertEqual(M3UPlaylist.relativePath(of: "Music/Playlists/a.mp3", fromFolder: "Music/Playlists"), "a.mp3")
        XCTAssertEqual(M3UPlaylist.relativePath(of: "Other/a.mp3", fromFolder: "Music/Playlists"), "../../Other/a.mp3")
        XCTAssertEqual(M3UPlaylist.relativePath(of: "a.mp3", fromFolder: ""), "a.mp3")
        XCTAssertEqual(M3UPlaylist.resolve("../Rock/a.mp3", relativeToFolder: "Music/Playlists"), "Music/Rock/a.mp3")
        XCTAssertEqual(M3UPlaylist.resolve("./a.mp3", relativeToFolder: "Music"), "Music/a.mp3")
        XCTAssertEqual(M3UPlaylist.resolve("/abs/a.mp3", relativeToFolder: "Music"), "/abs/a.mp3")
        XCTAssertTrue(M3UPlaylist.isPlaylistFile("Road Trip.M3U8"))
        XCTAssertFalse(M3UPlaylist.isPlaylistFile("._Road Trip.m3u"))
        XCTAssertFalse(M3UPlaylist.isPlaylistFile("song.mp3"))
    }

    static let iTunesXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple Computer//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
      <key>Major Version</key><integer>1</integer>
      <key>Tracks</key><dict>
        <key>101</key><dict>
          <key>Track ID</key><integer>101</integer><key>Name</key><string>Teardrop</string>
          <key>Artist</key><string>Massive Attack</string><key>Album</key><string>Mezzanine</string>
          <key>Total Time</key><integer>330000</integer>
          <key>Location</key><string>file:///Users/me/Music/Music/Media.localized/Massive%20Attack/Mezzanine/03%20Teardrop.m4a</string>
        </dict>
        <key>102</key><dict>
          <key>Track ID</key><integer>102</integer><key>Name</key><string>Angel</string>
          <key>Artist</key><string>Massive Attack</string><key>Album</key><string>Mezzanine</string>
          <key>Location</key><string>file:///Users/me/Music/Music/Media.localized/Massive%20Attack/Mezzanine/01%20Angel.m4a</string>
        </dict>
        <key>103</key><dict>
          <key>Track ID</key><integer>103</integer><key>Name</key><string>Cloud Only</string>
        </dict>
      </dict>
      <key>Playlists</key><array>
        <dict><key>Name</key><string>Library</string><key>Master</key><true/>
          <key>Playlist Items</key><array><dict><key>Track ID</key><integer>101</integer></dict></array></dict>
        <dict><key>Name</key><string>Music</string><key>Distinguished Kind</key><integer>4</integer>
          <key>Playlist Items</key><array><dict><key>Track ID</key><integer>101</integer></dict></array></dict>
        <dict><key>Name</key><string>Folder</string><key>Folder</key><true/></dict>
        <dict><key>Name</key><string>Late Night</string>
          <key>Playlist Items</key><array>
            <dict><key>Track ID</key><integer>102</integer></dict>
            <dict><key>Track ID</key><integer>103</integer></dict>
            <dict><key>Track ID</key><integer>101</integer></dict>
          </array></dict>
        <dict><key>Name</key><string>Empty</string></dict>
      </array>
    </dict></plist>
    """

    func testITunesLibraryXMLYieldsOnlyTheUsersPlaylistsInOrder() throws {
        let lists = try XCTUnwrap(ITunesLibraryXML.playlists(from: Data(Self.iTunesXML.utf8)))
        XCTAssertEqual(lists.map(\.name), ["Late Night"])
        XCTAssertEqual(lists[0].entries.map(\.title), ["Angel", "Teardrop"], "a song with no file is skipped")
        XCTAssertEqual(lists[0].entries[1].path,
                       "/Users/me/Music/Music/Media.localized/Massive Attack/Mezzanine/03 Teardrop.m4a")
        XCTAssertEqual(lists[0].entries[1].duration, 330)
        XCTAssertEqual(lists[0].entries[1].album, "Mezzanine")
        XCTAssertNil(ITunesLibraryXML.playlists(from: Data("#EXTM3U\na.mp3\n".utf8)))
    }
}

// MARK: - Matching

final class MusicPlaylistMatcherTests: XCTestCase {
    private let tracks = [
        song("Teardrop", artist: "Massive Attack", album: "Mezzanine", path: "Music/Massive Attack/Mezzanine/03 Teardrop.m4a"),
        song("Angel", artist: "Massive Attack", album: "Mezzanine", path: "Music/Massive Attack/Mezzanine/01 Angel.m4a"),
        song("Intro", artist: "One", album: "First", path: "Music/One/First/01 Intro.mp3"),
        song("Intro", artist: "Two", album: "Second", path: "Music/Two/Second/01 Intro.mp3"),
    ]

    func testRelativePathsResolveAgainstThePlaylistsFolder() {
        let matcher = MusicPlaylistMatcher(tracks: tracks)
        let hit = matcher.match(MusicPlaylistEntry(path: "../Massive Attack/Mezzanine/03 Teardrop.m4a"),
                                remote: "nas", folder: "Music/Playlists")
        XCTAssertEqual(hit?.title, "Teardrop")
        // Case and Unicode form differences in the written path are tolerated.
        let folded = matcher.match(MusicPlaylistEntry(path: "../massive attack/MEZZANINE/01 angel.m4a"),
                                   remote: "nas", folder: "Music/Playlists")
        XCTAssertEqual(folded?.title, "Angel")
    }

    func testAbsolutePathsFromAnotherMachineMatchByTheirTail() {
        let matcher = MusicPlaylistMatcher(tracks: tracks)
        XCTAssertEqual(matcher.match(MusicPlaylistEntry(path: "/Volumes/Old/Tunes/Massive Attack/Mezzanine/03 Teardrop.m4a"))?.title,
                       "Teardrop")
        // Two songs share the file name: the folder above decides.
        XCTAssertEqual(matcher.match(MusicPlaylistEntry(path: "/x/Two/Second/01 Intro.mp3"))?.artist, "Two")
        // Nothing but the shared file name: ambiguous, so no guess.
        XCTAssertNil(matcher.match(MusicPlaylistEntry(path: "/elsewhere/01 Intro.mp3")))
    }

    func testTitleAndArtistAreTheLastResort() {
        let matcher = MusicPlaylistMatcher(tracks: tracks)
        XCTAssertEqual(matcher.match(MusicPlaylistEntry(path: "/gone/renamed.m4a", title: "ANGEL", artist: "massive attack"))?.title,
                       "Angel")
        XCTAssertEqual(matcher.match(MusicPlaylistEntry(path: "/gone/x.mp3", title: "Intro", artist: "Two"))?.artist, "Two")
        XCTAssertNil(matcher.match(MusicPlaylistEntry(path: "/gone/x.mp3", title: "Intro")), "an ambiguous title alone is not a match")
        XCTAssertEqual(matcher.match(MusicPlaylistEntry(path: "/gone/x.mp3", title: "Teardrop"))?.title, "Teardrop")
        XCTAssertNil(matcher.match(MusicPlaylistEntry(path: "/gone/x.mp3", title: "Not Here", artist: "Nobody")))
    }

    func testNaming() {
        XCTAssertEqual(MusicPlaylistNaming.fileName(for: "Road/Trip: 2026?"), "Road-Trip- 2026-.m3u8")
        XCTAssertEqual(MusicPlaylistNaming.fileName(for: "  "), "Playlist.m3u8")
        XCTAssertEqual(MusicPlaylistNaming.displayName(forFile: "Road Trip.m3u8"), "Road Trip")
        XCTAssertEqual(MusicPlaylistNaming.unique("Mix", among: ["mix", "Mix 2"]), "Mix 3")
        XCTAssertEqual(MusicPlaylistNaming.unique("Fresh", among: ["Mix"]), "Fresh")
    }
}

// MARK: - Library

@MainActor
final class MusicPlaylistLibraryTests: XCTestCase {

    private final class Uploads: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: String] = [:]
        func put(_ key: String, _ text: String) { lock.lock(); stored[key] = text; lock.unlock() }
        var all: [String: String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        private let ticking: Bool
        /// `ticking`: every reading is a second later than the last, so
        /// successive edits are ordered without the test moving the clock.
        init(_ date: Date, ticking: Bool = false) { value = date; self.ticking = ticking }
        var now: Date {
            lock.lock(); defer { lock.unlock() }
            if ticking { value = value.addingTimeInterval(1) }
            return value
        }
        func set(_ date: Date) { lock.lock(); value = date; lock.unlock() }
        func advance(_ seconds: TimeInterval) { lock.lock(); value = value.addingTimeInterval(seconds); lock.unlock() }
    }

    private func date(_ year: Int, _ month: Int = 6, _ day: Int = 15) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private func makeDefaults() -> UserDefaults {
        let name = "music-playlist-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    private func tagged(_ title: String, artist: String, album: String, number: Int) -> [UInt8] {
        MusicFixture.id3(version: 3, frames: [
            ("TIT2", MusicFixture.latin1(title)), ("TPE1", MusicFixture.latin1(artist)),
            ("TALB", MusicFixture.latin1(album)), ("TRCK", MusicFixture.latin1(String(number))),
        ]) + MusicFixture.mpegAudio(bytes: 1_000)
    }

    /// A library over one music folder "nas:Music" holding four tagged songs
    /// (and whatever extra files the test lists), with nothing touching disk.
    private func makeLibrary(extraFiles: [String: String] = [:], listing providedListing: TheaterFakeListing? = nil,
                             uploads: Uploads = Uploads(), clock: Clock? = nil,
                             remoteCache: MusicLibrary.RemoteCacheProvider? = nil,
                             reads: CountingReads? = nil) async -> (MusicLibrary, TheaterFakeListing) {
        let files: [(String, [UInt8])] = [
            ("A/One/01 First.mp3", tagged("First", artist: "A", album: "One", number: 1)),
            ("A/One/02 Second.mp3", tagged("Second", artist: "A", album: "One", number: 2)),
            ("B/Two/01 Third.mp3", tagged("Third", artist: "B", album: "Two", number: 1)),
            ("B/Two/02 Fourth.mp3", tagged("Fourth", artist: "B", album: "Two", number: 2)),
        ]
        var blobs: [String: [UInt8]] = [:]
        var entries: [TheaterListingEntry] = []
        for (index, file) in files.enumerated() {
            blobs["Music/" + file.0] = file.1
            entries.append(TheaterListingEntry(path: file.0, size: Int64(file.1.count), isDirectory: false,
                                               modified: Date(timeIntervalSince1970: Double(1_000 + index))))
        }
        for (path, text) in extraFiles {
            entries.append(TheaterListingEntry(path: path, size: Int64(text.utf8.count), isDirectory: false,
                                               modified: Date(timeIntervalSince1970: 5_000)))
        }
        let listing = providedListing ?? TheaterFakeListing(entries: entries, files: extraFiles)
        let frozen = blobs
        let scanner = MusicScanner(listing: listing, byteSource: { _, path, _ in
            reads?.bump()
            return MusicByteSource(data: Data(frozen[path] ?? []))
        })
        let time = clock ?? Clock(date(2026), ticking: true)
        let library = MusicLibrary(
            scanner: scanner, defaults: makeDefaults(), storeProvider: { nil },
            remoteCacheProvider: remoteCache ?? { _ in nil },
            uploader: { local, remote, remotePath in
                uploads.put("\(remote):\(remotePath)", try String(contentsOf: local, encoding: .utf8))
            },
            now: { time.now })
        library.publishesImmediately = true
        library.addSource(remote: "nas", path: "Music")
        return (library, listing)
    }

    final class CountingReads: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func scanned(_ library: MusicLibrary) async {
        library.scanAll()
        await library.awaitScan()
    }

    private func track(_ library: MusicLibrary, _ title: String) throws -> MusicTrack {
        try XCTUnwrap(library.index.songs.first { $0.title == title })
    }

    func testCreateAddReorderRemoveRenameDelete() async throws {
        let (library, _) = await makeLibrary()
        await scanned(library)
        let first = try track(library, "First"), second = try track(library, "Second"), third = try track(library, "Third")

        let made = library.createPlaylist(named: "  Mix  ", tracks: [first])
        XCTAssertEqual(made.name, "Mix")
        XCTAssertEqual(library.createPlaylist(named: "Mix").name, "Mix 2", "names stay distinct")
        library.add([second, third], toPlaylist: made.id)
        XCTAssertEqual(library.tracks(in: try XCTUnwrap(library.playlist(id: made.id))).map(\.title), ["First", "Second", "Third"])

        library.moveTracks(from: IndexSet(integer: 2), to: 0, inPlaylist: made.id)
        library.removeTracks(at: IndexSet(integer: 1), fromPlaylist: made.id)
        XCTAssertEqual(library.tracks(in: try XCTUnwrap(library.playlist(id: made.id))).map(\.title), ["Third", "Second"])

        library.renamePlaylist(id: made.id, to: "Evening")
        XCTAssertEqual(library.playlist(id: made.id)?.name, "Evening")
        XCTAssertEqual(library.playlists.map(\.name), ["Evening", "Mix 2"])

        library.deletePlaylist(id: made.id)
        XCTAssertNil(library.playlist(id: made.id))
        XCTAssertEqual(library.playlists.map(\.name), ["Mix 2"])
    }

    func testImportsM3UAndITunesXMLMatchingWhatTheLibraryHas() async throws {
        let (library, _) = await makeLibrary()
        await scanned(library)

        let m3u = "#EXTM3U\n#EXTINF:200,B - Third\n/Volumes/Elsewhere/B/Two/01 Third.mp3\n/nowhere/Missing.mp3\n../A/One/01 First.mp3\n"
        let summary = library.importPlaylists(from: Data(m3u.utf8), fileName: "Road Trip.m3u8")
        XCTAssertEqual(summary, .init(playlists: 1, songs: 2, missing: 1))
        let road = try XCTUnwrap(library.playlists.first { $0.name == "Road Trip" })
        XCTAssertEqual(library.tracks(in: road).map(\.title), ["Third", "First"])
        XCTAssertTrue(road.isEditable)

        let xml = MusicPlaylistFormatTests.iTunesXML
            .replacingOccurrences(of: "Massive%20Attack/Mezzanine/03%20Teardrop.m4a", with: "A/One/02%20Second.mp3")
            .replacingOccurrences(of: "Massive%20Attack/Mezzanine/01%20Angel.m4a", with: "B/Two/02%20Fourth.mp3")
        let fromApple = library.importPlaylists(from: Data(xml.utf8), fileName: "Library.xml")
        XCTAssertEqual(fromApple, .init(playlists: 1, songs: 2, missing: 0))
        let late = try XCTUnwrap(library.playlists.first { $0.name == "Late Night" })
        XCTAssertEqual(library.tracks(in: late).map(\.title), ["Fourth", "Second"])

        let nothing = library.importPlaylists(from: Data("#EXTM3U\n/x/y.mp3\n".utf8), fileName: "None.m3u")
        XCTAssertEqual(nothing, .init(playlists: 0, songs: 0, missing: 1))
        XCTAssertNil(library.playlists.first { $0.name == "None" })
    }

    func testSaveToMusicFolderWritesARelativeM3U8AndTheFileIsNotListedTwice() async throws {
        let uploads = Uploads()
        let (library, listing) = await makeLibrary(uploads: uploads)
        await scanned(library)
        let made = library.createPlaylist(named: "Drive: Home", tracks: [try track(library, "Third"), try track(library, "First")])

        let location = try await library.saveToMusicFolder(playlistID: made.id)
        XCTAssertEqual(location, "nas:Music/Playlists/Drive- Home.m3u8")
        let text = try XCTUnwrap(uploads.all["nas:Music/Playlists/Drive- Home.m3u8"])
        XCTAssertEqual(M3UPlaylist.parse(text).map(\.path), ["../B/Two/01 Third.mp3", "../A/One/01 First.mp3"])
        XCTAssertEqual(M3UPlaylist.parse(text).first?.title, "Third")

        // The next scan sees that file in the folder; it must not become a second playlist.
        var entries = listing.entries
        entries.append(TheaterListingEntry(path: "Playlists/Drive- Home.m3u8", size: Int64(text.utf8.count),
                                           isDirectory: false, modified: Date(timeIntervalSince1970: 9_000)))
        listing.setEntries(entries)
        await scanned(library)
        XCTAssertEqual(library.playlists.map(\.name), ["Drive: Home"])

        // A rename keeps writing to the same file.
        library.renamePlaylist(id: made.id, to: "Homeward")
        let again = try await library.saveToMusicFolder(playlistID: made.id)
        XCTAssertEqual(again, location)

        do {
            _ = try await library.saveToMusicFolder(playlistID: library.createPlaylist(named: "Empty").id)
            XCTFail("an empty playlist has nothing to save")
        } catch {}
    }

    func testPlaylistFilesInTheMusicFolderAppearReadOnlyAndFollowTheFile() async throws {
        let body = "#EXTM3U\n../A/One/02 Second.mp3\n../B/Two/01 Third.mp3\n"
        let (library, listing) = await makeLibrary(extraFiles: ["Playlists/Chill.m3u": body])
        await scanned(library)

        let chill = try XCTUnwrap(library.playlists.first { $0.name == "Chill" })
        XCTAssertFalse(chill.isEditable)
        XCTAssertEqual(library.tracks(in: chill).map(\.title), ["Second", "Third"])
        library.add([try track(library, "First")], toPlaylist: chill.id)
        XCTAssertEqual(library.tracks(in: try XCTUnwrap(library.playlist(id: chill.id))).count, 2, "a file playlist is not edited")

        let copy = library.copyToMyPlaylists(chill)
        XCTAssertTrue(copy.isEditable)
        XCTAssertEqual(copy.name, "Chill 2")

        // The file disappears from the folder: so does its playlist; the copy stays.
        listing.setEntries(listing.entries.filter { !$0.path.hasSuffix(".m3u") })
        await scanned(library)
        XCTAssertEqual(library.playlists.map(\.name), ["Chill 2"])
    }

    func testAutomaticPlaylistsRankByPlaysAndKeepEachYear() async throws {
        let clock = Clock(date(2025))
        let (library, _) = await makeLibrary(clock: clock)
        await scanned(library)
        let first = try track(library, "First"), second = try track(library, "Second"), third = try track(library, "Third")
        XCTAssertEqual(library.smartPlaylists.map(\.id), ["smart:recently-added"], "nothing played yet")

        // 2025: First ×3, Second ×1.
        for _ in 0..<3 { library.recordPlay(of: first); clock.advance(60) }
        library.recordPlay(of: second)
        // 2026: Third ×2, Second ×2.
        clock.set(date(2026))
        for _ in 0..<2 { library.recordPlay(of: third); clock.advance(60) }
        for _ in 0..<2 { library.recordPlay(of: second); clock.advance(60) }

        func list(_ id: String) -> [String] { library.smartPlaylists.first { $0.id == id }?.tracks.map(\.title) ?? [] }
        XCTAssertEqual(library.smartPlaylists.map(\.id),
                       ["smart:most-played", "smart:recently-played", "smart:most-played-2026",
                        "smart:most-played-2025", "smart:recently-added"])
        XCTAssertEqual(list("smart:most-played"), ["Second", "First", "Third"], "3 plays each for the top two: the later play leads")
        XCTAssertEqual(list("smart:most-played-2025"), ["First", "Second"], "last year's list is unchanged by this year's plays")
        XCTAssertEqual(list("smart:most-played-2026"), ["Second", "Third"])
        XCTAssertEqual(list("smart:recently-played"), ["Second", "Third", "First"])
        XCTAssertEqual(list("smart:recently-added"), ["Fourth", "Third", "Second", "First"])
        XCTAssertEqual(library.playCount(of: second), 3)
        XCTAssertEqual(library.smartPlaylists.first { $0.id == "smart:most-played-2025" }?.name, "Most Played 2025")
        XCTAssertEqual(MusicPlayer.playThreshold(duration: 240), 30)
        XCTAssertEqual(MusicPlayer.playThreshold(duration: 20), 10)
        XCTAssertEqual(MusicPlayer.playThreshold(duration: 4), 5)
    }

    // MARK: Riding the source's storage

    private func remoteCacheProvider(transport: FakeIndexTransport, cover: Data? = nil) -> MusicLibrary.RemoteCacheProvider {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-mirror-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return { library in
            MusicRemoteCache(mirrorKey: SymmetricKey(size: .bits256), mirrorDirectory: directory, transport: transport) {
                [weak library] albumID in
                if let cover { return cover }
                return await library?.coverJPEG(forAlbumID: albumID)
            }
        }
    }

    func testASecondDeviceGetsTheLibraryAndPlaylistsFromTheMusicFolderWithoutReadingTags() async throws {
        let transport = FakeIndexTransport()
        let (publisher, _) = await makeLibrary(remoteCache: remoteCacheProvider(transport: transport))
        await scanned(publisher)
        let mix = publisher.createPlaylist(named: "Mix", tracks: [try track(publisher, "Third"), try track(publisher, "First")])
        await publisher.publishRemoteCaches()

        XCTAssertNotNil(transport.data(remote: "nas", path: "Music/.enterspace/music/manifest.json"),
                        "the library is published inside the music folder")
        let manifest = try JSONDecoder().decode(
            MusicCacheManifest.self,
            from: try XCTUnwrap(transport.data(remote: "nas", path: "Music/.enterspace/music/manifest.json")))
        XCTAssertEqual(manifest.tracks.map(\.path).sorted(),
                       ["A/One/01 First.mp3", "A/One/02 Second.mp3", "B/Two/01 Third.mp3", "B/Two/02 Fourth.mp3"],
                       "paths are relative to the music folder, never device-specific")
        XCTAssertEqual(manifest.playlists.first?.tracks, ["B/Two/01 Third.mp3", "A/One/01 First.mp3"])

        // Another device: same folder, nothing scanned yet.
        let reads = CountingReads()
        let (second, _) = await makeLibrary(remoteCache: remoteCacheProvider(transport: transport), reads: reads)
        await second.awaitLoad()
        await second.pullRemoteCaches()
        XCTAssertEqual(second.index.songs.map(\.title), ["First", "Fourth", "Second", "Third"])
        XCTAssertEqual(second.index.albums.map(\.title), ["One", "Two"])
        let pulled = try XCTUnwrap(second.playlist(id: mix.id))
        XCTAssertEqual(second.tracks(in: pulled).map(\.title), ["Third", "First"])
        XCTAssertEqual(reads.count, 0)

        // Its own scan then confirms the files and reads no tags at all.
        await scanned(second)
        XCTAssertEqual(reads.count, 0, "published songs with a matching size and date are not read again")
        XCTAssertEqual(second.index.songs.count, 4)

        // A deletion on the first device reaches the second.
        publisher.deletePlaylist(id: mix.id)
        await publisher.publishRemoteCaches()
        await second.pullRemoteCaches()
        XCTAssertNil(second.playlist(id: mix.id))
    }

    func testNewerPlaylistEditWinsAndOlderIsIgnored() async throws {
        let transport = FakeIndexTransport()
        let clockA = Clock(date(2026, 1, 1)), clockB = Clock(date(2026, 2, 1))
        let (a, _) = await makeLibrary(clock: clockA, remoteCache: remoteCacheProvider(transport: transport))
        await scanned(a)
        let mix = a.createPlaylist(named: "Mix", tracks: [try track(a, "First")])
        await a.publishRemoteCaches()

        let (b, _) = await makeLibrary(clock: clockB, remoteCache: remoteCacheProvider(transport: transport))
        await b.awaitLoad()
        await scanned(b)
        b.add([try track(b, "Fourth")], toPlaylist: mix.id)      // edited later, on B
        await b.publishRemoteCaches()

        clockA.set(date(2026, 1, 2))
        await a.pullRemoteCaches()
        XCTAssertEqual(a.tracks(in: try XCTUnwrap(a.playlist(id: mix.id))).map(\.title), ["First", "Fourth"],
                       "B's later edit replaces A's copy")

        // An older copy arriving afterwards changes nothing.
        clockA.set(date(2026, 3, 1))
        a.renamePlaylist(id: mix.id, to: "Newest")
        await b.publishRemoteCaches()
        await a.pullRemoteCaches()
        XCTAssertEqual(a.playlist(id: mix.id)?.name, "Newest")
    }

    func testSliceIsStableForUnchangedContentAndSkipsUnreadSongs() throws {
        let source = MusicSource(remote: "nas", path: "Music")
        var unread = song("Unread", path: "Music/x/unread.mp3")
        unread.tagsRead = false
        let tracks = [song("One", path: "Music/a/1.mp3"), song("Two", path: "Music/a/2.mp3"), unread,
                      song("Elsewhere", path: "Other/3.mp3")]
        let playlists = [MusicPlaylist(id: "p1", name: "Mix", trackIDs: [tracks[1].id, tracks[3].id, tracks[0].id],
                                       modified: Date(timeIntervalSince1970: 50)),
                         MusicPlaylist(id: "file:x", name: "FromFile", trackIDs: [tracks[0].id], modified: Date(),
                                       file: .init(remote: "nas", path: "Music/Playlists/x.m3u", version: "1|1"))]
        let albums = MusicLibraryGrouping.build(tracks).albums
        let first = try XCTUnwrap(MusicRemoteCache.makeSlice(source: source, tracks: tracks, playlists: playlists, albums: albums))
        let again = try XCTUnwrap(MusicRemoteCache.makeSlice(source: source, tracks: tracks.reversed(), playlists: playlists.reversed(), albums: albums))
        XCTAssertEqual(first.generation, again.generation, "the same library publishes as a no-op")
        XCTAssertFalse(first.isEmpty)

        let manifest = try JSONDecoder().decode(MusicCacheManifest.self, from: first.body)
        XCTAssertEqual(manifest.tracks.map(\.path), ["a/1.mp3", "a/2.mp3"], "unread songs and songs outside the folder stay out")
        XCTAssertEqual(manifest.playlists.map(\.name), ["Mix"], "playlists that are files on the remote are not republished")
        XCTAssertEqual(manifest.playlists.first?.tracks, ["a/2.mp3", "a/1.mp3"])

        var renamed = playlists
        renamed[0].name = "Changed"
        let changed = try XCTUnwrap(MusicRemoteCache.makeSlice(source: source, tracks: tracks, playlists: renamed, albums: albums))
        XCTAssertNotEqual(changed.generation, first.generation)

        // A Fix Tags edit that touches only the genre must still change the
        // generation, or the user's other devices would never pull it.
        var genreOnly = tracks
        let edited = try XCTUnwrap(genreOnly.firstIndex { $0.tagsRead && source.contains($0) })
        genreOnly[edited].genre = (genreOnly[edited].genre ?? "") + " (edited)"
        let genreSlice = try XCTUnwrap(MusicRemoteCache.makeSlice(source: source, tracks: genreOnly, playlists: playlists, albums: albums))
        XCTAssertNotEqual(genreSlice.generation, first.generation, "a genre-only edit changes the published generation")

        // On another device the remote has another name: ids are rebuilt against it.
        let elsewhere = MusicSource(remote: "home-nas", path: "Media/Music")
        let rebuilt = MusicRemoteCache.track(from: manifest.tracks[0], source: elsewhere)
        XCTAssertEqual(rebuilt.path, "Media/Music/a/1.mp3")
        XCTAssertEqual(rebuilt.id, MusicTrack.makeID(remote: "home-nas", path: "Media/Music/a/1.mp3"))
        let list = MusicRemoteCache.playlist(from: manifest.playlists[0], source: elsewhere)
        XCTAssertEqual(list.trackIDs.first, MusicTrack.makeID(remote: "home-nas", path: "Media/Music/a/2.mp3"))
    }
}

// MARK: - Store

final class MusicPlaylistStoreTests: XCTestCase {
    func testPlaylistsAndPlayCountsPersist() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("music-playlist-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("music.sqlite")
        let playlist = MusicPlaylist(id: "p1", name: "Secret Mix Name", trackIDs: ["nas\u{1F}Music/a.mp3"],
                                     modified: Date(timeIntervalSince1970: 77))
        do {
            let store = try MusicIndexStore(at: url, kekSource: .rotatingPassword({ "k" }))
            await store.savePlaylist(playlist)
            await store.savePlaylist(MusicPlaylist(id: "p2", name: "Gone", trackIDs: [], modified: Date()))
            await store.removePlaylist(id: "p2")
            await store.recordPlay(trackID: "t1", year: 2025, at: Date(timeIntervalSince1970: 10))
            await store.recordPlay(trackID: "t1", year: 2025, at: Date(timeIntervalSince1970: 20))
            await store.recordPlay(trackID: "t1", year: 2026, at: Date(timeIntervalSince1970: 30))
        }
        let reopened = try MusicIndexStore(at: url, kekSource: .rotatingPassword({ "k" }))
        let playlists = await reopened.allPlaylists()
        XCTAssertEqual(playlists, [playlist])
        let counts = await reopened.allPlayCounts().sorted { $0.year < $1.year }
        XCTAssertEqual(counts.map(\.count), [2, 1])
        XCTAssertEqual(counts.map(\.year), [2025, 2026])
        XCTAssertEqual(counts.first?.last, Date(timeIntervalSince1970: 20))
        XCTAssertEqual(counts.first?.id, MusicIndexStore.digest("t1"))

        var raw = Data()
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            raw.append(try Data(contentsOf: directory.appendingPathComponent(name)))
        }
        XCTAssertNil(raw.range(of: Data("Secret Mix Name".utf8)))
    }
}

// MARK: - Apple Watch

final class WatchMusicPlaylistTests: XCTestCase {
    private func entry(_ path: String, kind: WatchMediaKind = .audio) -> WatchManifestEntry {
        WatchManifestEntry(id: WatchManifestEntry.itemID(remote: "nas", path: path), remote: "nas", path: path,
                           name: String(path.split(separator: "/").last ?? ""), folder: "nas:Music", kind: kind, version: "1|1")
    }

    func testPlaylistsAreCutDownToTheSongsOnTheWatchAndKeepTheirOrder() {
        let one = song("One", path: "Music/1.mp3"), two = song("Two", path: "Music/2.mp3"), three = song("Three", path: "Music/3.mp3")
        let entries = [entry("Music/3.mp3"), entry("Music/1.mp3"), entry("Music/photo.jpg", kind: .photo)]
        let lists = WatchMusicPlaylists.build([
            (id: "smart:most-played", name: "Most Played", tracks: [three, two, one], automatic: true),
            (id: "p1", name: "Mix", tracks: [one, two, three], automatic: false),
            (id: "p2", name: "Not Synced", tracks: [two], automatic: false),
        ], entries: entries)

        XCTAssertEqual(lists.map(\.name), ["Most Played", "Mix"], "a playlist with nothing on the watch is left out")
        XCTAssertEqual(lists[0].itemIDs, [entries[0].id, entries[1].id])
        XCTAssertEqual(lists[0].isAutomatic, true)
        XCTAssertEqual(lists[1].itemIDs, [entries[1].id, entries[0].id])
        XCTAssertNil(lists[1].isAutomatic)

        // On the watch: order preserved, and an item hidden from view drops out.
        XCTAssertEqual(WatchMusicPlaylists.entries(of: lists[1], in: entries).map(\.path), ["Music/1.mp3", "Music/3.mp3"])
        XCTAssertEqual(WatchMusicPlaylists.entries(of: lists[1], in: [entries[0]]).map(\.path), ["Music/3.mp3"])
    }

    func testManifestCarriesPlaylistsAndOldManifestsStillDecode() throws {
        let manifest = WatchManifest(rev: 3, generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                     entries: [entry("Music/1.mp3")],
                                     playlists: [WatchPlaylist(id: "p1", name: "Mix", itemIDs: ["x"])])
        let decoded = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: WatchSyncJSON.encoder().encode(manifest))
        XCTAssertEqual(decoded, manifest)

        let old = #"{"rev":1,"generatedAt":"2026-01-01T00:00:00Z","entries":[]}"#
        let legacy = try WatchSyncJSON.decoder().decode(WatchManifest.self, from: Data(old.utf8))
        XCTAssertNil(legacy.playlists)
    }
}
