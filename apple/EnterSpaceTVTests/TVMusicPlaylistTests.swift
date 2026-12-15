//
//  TVMusicPlaylistTests.swift
//  EnterSpaceTVTests
//
//  Playlists on Apple TV arrive in the library another device saved beside
//  the music. These pin the tvOS side of that: the tab has a Playlists
//  section, a published playlist is rebuilt against this TV's own name for
//  the remote, and a playlist that lists a song twice shows it once.
//

import Foundation
import Testing
@testable import EnterSpaceTV

@MainActor
struct TVMusicPlaylistTests {

    @Test func theMusicTabHasAPlaylistsSection() {
        #expect(TVMusicSection.allCases.contains(.playlists))
        #expect(TVMusicSection.playlists.title == "Playlists")
    }

    @Test func aPlaylistPublishedByThePhoneIsRebuiltForThisDevice() throws {
        // The phone knows the remote as "nas"; this Apple TV as "home-nas".
        let phone = MusicSource(remote: "nas", path: "Music")
        let path = "Music/Harbor Lights/Low Tide/01 Breakwater.mp3"
        let other = "Music/Harbor Lights/Low Tide/02 Salt Air.mp3"
        let tracks = [path, other].map {
            MusicTrack(id: MusicTrack.makeID(remote: "nas", path: $0), remote: "nas", path: $0,
                       title: String($0.split(separator: "/").last ?? ""), artist: "Harbor Lights",
                       album: "Low Tide", albumArtist: "Harbor Lights", size: 10)
        }
        let made = MusicPlaylist(id: "p1", name: "Evening", trackIDs: [tracks[1].id, tracks[0].id],
                                 modified: Date(timeIntervalSince1970: 100))
        let slice = try #require(MusicRemoteCache.makeSlice(
            source: phone, tracks: tracks, playlists: [made], albums: MusicLibraryGrouping.build(tracks).albums))
        let manifest = try JSONDecoder().decode(MusicCacheManifest.self, from: slice.body)

        let tv = MusicSource(remote: "home-nas", path: "Music")
        let pulledTracks = manifest.tracks.map { MusicRemoteCache.track(from: $0, source: tv) }
        let pulled = MusicRemoteCache.playlist(from: try #require(manifest.playlists.first), source: tv)
        #expect(pulled.name == "Evening")
        #expect(pulled.trackIDs == [MusicTrack.makeID(remote: "home-nas", path: other),
                                    MusicTrack.makeID(remote: "home-nas", path: path)])
        // Every song the playlist names is one the TV now has.
        let matcher = MusicPlaylistMatcher(tracks: pulledTracks)
        #expect(pulled.trackIDs.compactMap { matcher.track(id: $0) }.map(\.title)
                == ["02 Salt Air.mp3", "01 Breakwater.mp3"])
    }

    @Test func aSongListedTwiceShowsOnce() {
        let a = MusicTrack(id: "a", remote: "r", path: "a.mp3", title: "A")
        let b = MusicTrack(id: "b", remote: "r", path: "b.mp3", title: "B")
        #expect(TVMusicLogic.uniqueTracks([a, b, a, b, a]).map(\.id) == ["a", "b"])
        #expect(TVMusicLogic.uniqueTracks([]).isEmpty)
    }
}
