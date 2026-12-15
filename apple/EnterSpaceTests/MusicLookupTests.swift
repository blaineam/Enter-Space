//
//  MusicLookupTests.swift
//  EnterSpaceTests
//
//  Album tag lookup over canned JSON — the network is never touched. Covers
//  both providers' decoding, key handling (the user's own, never baked in),
//  and the aligner that decides which looked-up track belongs to which file.
//

import XCTest
@testable import EnterSpace

final class MusicLookupTests: XCTestCase {

    private static let musicBrainzSearch = #"{"releases":[{"id":"rel-1"},{"id":"rel-2"}]}"#

    private static func musicBrainzRelease(id: String, title: String) -> String {
        """
        {"id":"\(id)","title":"\(title)","date":"1999-03-02",
         "artist-credit":[{"name":"Some Band"}],
         "genres":[{"name":"post-rock","count":2},{"name":"ambient","count":9}],
         "label-info":[{"label":{"name":"A Label"}}],
         "media":[
          {"position":1,"tracks":[
            {"position":1,"title":"Opening","artist-credit":[{"name":"Some Band"}]},
            {"position":2,"title":"Duet","artist-credit":[{"name":"Some Band"},{"name":"A Guest"}]}]},
          {"position":2,"tracks":[{"position":1,"title":"Encore","artist-credit":[{"name":"Some Band"}]}]}
         ]}
        """
    }

    func testMusicBrainzDecodesTracklistsAndPicksTheMostVotedGenre() async throws {
        let transport = TheaterCannedTransport()
        // The canned transport tries the newest route first, so the broad
        // search route goes in first and the specific releases after it.
        transport.route("/ws/2/release", Self.musicBrainzSearch)   // no trailing slash: URL.path drops it
        transport.route("/ws/2/release/rel-2", Self.musicBrainzRelease(id: "rel-2", title: "Second"))
        transport.route("/ws/2/release/rel-1", Self.musicBrainzRelease(id: "rel-1", title: "First"))

        let service = MusicBrainzService(transport: transport, gate: TMDBRequestGate(maxConcurrent: 1, minSpacing: .milliseconds(1)))
        let matches = try await service.search(album: "First", artist: "Some Band", limit: 5)

        XCTAssertEqual(matches.map(\.providerID), ["rel-1", "rel-2"])
        let first = try XCTUnwrap(matches.first)
        XCTAssertEqual(first.title, "First")
        XCTAssertEqual(first.albumArtist, "Some Band")
        XCTAssertEqual(first.year, 1999)
        XCTAssertEqual(first.genre, "Ambient")
        XCTAssertEqual(first.label, "A Label")
        XCTAssertEqual(first.tracks.count, 3)
        XCTAssertEqual(first.tracks[2].disc, 2)
        XCTAssertEqual(first.tracks[1].artist, "Some Band, A Guest", "a featured artist is kept; the album artist alone is not repeated")
        XCTAssertNil(first.tracks[0].artist)
        XCTAssertEqual(first.artworkURL?.absoluteString, "https://coverartarchive.org/release/rel-1/front-500")
    }

    func testMusicBrainzSendsAUserAgentAndNoKey() async throws {
        let transport = RecordingTransport(answer: Self.musicBrainzSearch)
        let service = MusicBrainzService(transport: transport, gate: TMDBRequestGate(maxConcurrent: 1, minSpacing: .milliseconds(1)),
                                         userAgent: "TestAgent/1")
        _ = try? await service.search(album: "A \"quoted\" title", artist: nil, limit: 1)
        let first = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(first.value(forHTTPHeaderField: "User-Agent"), "TestAgent/1")
        XCTAssertNil(first.value(forHTTPHeaderField: "Authorization"))
        let query = try XCTUnwrap(first.url?.query?.removingPercentEncoding)
        XCTAssertTrue(query.contains(#"release:"A \"quoted\" title""#), query)
    }

    func testDiscogsNeedsTheUsersOwnTokenAndSendsItAsAHeader() async throws {
        let transport = RecordingTransport(answer: #"{"results":[]}"#)
        let without = DiscogsService(transport: transport, gate: TMDBRequestGate(maxConcurrent: 1, minSpacing: .milliseconds(1)),
                                     tokenProvider: { nil })
        do {
            _ = try await without.search(album: "x", artist: nil, limit: 1)
            XCTFail("a lookup with no key must not go out")
        } catch let error as MusicLookupError {
            XCTAssertEqual(error, .missingKey(.discogs))
        }
        XCTAssertTrue(transport.requests.isEmpty, "nothing is sent without a key")

        let service = DiscogsService(transport: transport, gate: TMDBRequestGate(maxConcurrent: 1, minSpacing: .milliseconds(1)),
                                     tokenProvider: { "abc123" })
        _ = try await service.search(album: "x", artist: "y", limit: 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Discogs token=abc123")
        XCTAssertFalse(request.url?.absoluteString.contains("abc123") ?? true, "the token is never put in the URL")
    }

    func testDiscogsDecodesDiscAndVinylPositionsAndStripsArtistNumbers() async throws {
        let json = """
        {"id":42,"title":"Record","year":1984,"artists":[{"name":"The Band (2)"}],
         "genres":["Rock"],"labels":[{"name":"Label"}],
         "tracklist":[
           {"position":"1-1","title":"One","type_":"track"},
           {"position":"1-2","title":"Two","type_":"track","artists":[{"name":"The Band (2)"},{"name":"Friend"}]},
           {"position":"","title":"Side break","type_":"heading"},
           {"position":"2-1","title":"Three","type_":"track"}],
         "images":[{"type":"secondary","uri":"https://img/b.jpg"},{"type":"primary","uri":"https://img/a.jpg"}]}
        """
        let transport = TheaterCannedTransport()
        transport.route("/releases/42", json)
        transport.route("/database/search", #"{"results":[{"id":42}]}"#)
        let service = DiscogsService(transport: transport, gate: TMDBRequestGate(maxConcurrent: 1, minSpacing: .milliseconds(1)),
                                     tokenProvider: { "t" })
        let found = try await service.search(album: "Record", artist: nil, limit: 1)
        let match = try XCTUnwrap(found.first)
        XCTAssertEqual(match.albumArtist, "The Band")
        XCTAssertEqual(match.year, 1984)
        XCTAssertEqual(match.genre, "Rock")
        XCTAssertEqual(match.tracks.map(\.title), ["One", "Two", "Three"], "headings are not tracks")
        XCTAssertEqual(match.tracks.map(\.disc), [1, 1, 2])
        XCTAssertEqual(match.tracks[1].artist, "The Band, Friend")
        XCTAssertEqual(match.artworkURL?.absoluteString, "https://img/a.jpg")
    }

    func testDiscogsHTTPErrorsSurface() async throws {
        let transport = RecordingTransport(answer: "{}", status: 401)
        let service = DiscogsService(transport: transport, gate: TMDBRequestGate(maxConcurrent: 1, minSpacing: .milliseconds(1)),
                                     tokenProvider: { "bad" })
        do {
            _ = try await service.search(album: "x", artist: nil, limit: 1)
            XCTFail("a 401 must throw")
        } catch let error as MusicLookupError {
            XCTAssertEqual(error, .http(status: 401))
        }
    }

    // MARK: Aligner

    private let release = MusicAlbumMatch(
        provider: .musicBrainz, providerID: "r", title: "Album", albumArtist: "Artist",
        tracks: [MusicMatchTrack(number: 1, title: "Intro"),
                 MusicMatchTrack(number: 2, title: "Song Two (Remastered 2011)"),
                 MusicMatchTrack(number: 3, title: "Outro")])

    func testAlignerPairsByTitleBeforeNumber() {
        // Files renumbered and one retitled with a suffix: the titles still win.
        let local = [
            MusicLocalTrack(id: "a", title: "Outro", number: 1),
            MusicLocalTrack(id: "b", title: "Song Two", number: 2),
            MusicLocalTrack(id: "c", title: "Intro", number: 3),
        ]
        let pairs = MusicMatchAligner.align(local: local, to: release)
        XCTAssertEqual(pairs.map { $0.remote?.title }, ["Outro", "Song Two (Remastered 2011)", "Intro"])
        XCTAssertEqual(MusicMatchAligner.fit(pairs), 1, accuracy: 0.001)
    }

    func testAlignerLeavesAnUnknownFileUnpairedRatherThanGuessing() {
        let local = [MusicLocalTrack(id: "a", title: "Hidden Track", number: 4)]
        let pair = MusicMatchAligner.align(local: local, to: release)[0]
        XCTAssertNil(pair.remote)
        XCTAssertEqual(pair.confidence, 0)
    }

    func testAlignerUsesTheTrackNumberOnlyWhenTheTitleIsClose() {
        let close = MusicMatchAligner.align(local: [MusicLocalTrack(id: "a", title: "Intro Part", number: 1)], to: release)[0]
        XCTAssertEqual(close.remote?.title, "Intro", "a close title at the same number pairs, with reduced confidence")
        XCTAssertLessThan(close.confidence, 1)
        let far = MusicMatchAligner.align(local: [MusicLocalTrack(id: "b", title: "Something Else", number: 1)], to: release)[0]
        XCTAssertNil(far.remote, "the same number with an unrelated title is not a match")
    }

    func testAlignerUsesEachRemoteTrackOnce() {
        let local = [MusicLocalTrack(id: "a", title: "Intro", number: 1),
                     MusicLocalTrack(id: "b", title: "Intro", number: 1)]
        let pairs = MusicMatchAligner.align(local: local, to: release)
        XCTAssertEqual(pairs.compactMap(\.remote).count, 1)
    }

    func testNormalizedDropsBracketsAccentsAndPunctuation() {
        XCTAssertEqual(MusicMatchAligner.normalized("Café – Del Mar [Live]"), "cafedelmar")
        XCTAssertEqual(MusicMatchAligner.normalized("Don't Stop (Remastered)"), "dontstop")
    }
}

/// Answers every request the same way and remembers them.
private final class RecordingTransport: TMDBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let answer: String
    private let status: Int

    init(answer: String, status: Int = 200) {
        self.answer = answer
        self.status = status
    }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    private func record(_ request: URLRequest) {
        lock.lock(); _requests.append(request); lock.unlock()
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        record(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(answer.utf8), response)
    }
}
