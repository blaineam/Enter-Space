//
//  TVMusicPlaylistViews.swift
//  EnterSpaceTV
//
//  Playlists on Apple TV: the ones made on the user's iPhone or Mac (they
//  arrive with the library saved beside the music), playlist files found in a
//  music folder, and the automatic ones this Apple TV builds from what has
//  been played on it. Playlists are played here, not edited.
//

import SwiftUI

struct TVMusicPlaylistList: View {
    @ObservedObject private var library = MusicLibrary.shared

    var body: some View {
        let automatic = library.smartPlaylists
        let mine = library.playlists
        if automatic.isEmpty, mine.isEmpty {
            VStack(spacing: 16) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 70))
                    .foregroundStyle(.secondary)
                Text("No playlists yet")
                    .font(.title2.weight(.semibold))
                Text("Playlists you make in Enter Space on your iPhone or Mac appear here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 900)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 80)
        } else {
            LazyVStack(alignment: .leading, spacing: 12) {
                if !mine.isEmpty {
                    ForEach(mine) { playlist in
                        NavigationLink(value: TVMusicRoute.playlist(id: playlist.id)) {
                            TVMusicPlaylistRow(name: playlist.name, systemImage: "music.note.list",
                                               count: library.tracks(in: playlist).count)
                        }
                        .accessibilityIdentifier("music.playlist.\(playlist.name)")
                    }
                }
                if !automatic.isEmpty {
                    Text("Automatic")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .padding(.top, mine.isEmpty ? 0 : 28)
                    ForEach(automatic) { playlist in
                        NavigationLink(value: TVMusicRoute.smartPlaylist(id: playlist.id)) {
                            TVMusicPlaylistRow(name: playlist.name, systemImage: playlist.systemImage,
                                               count: playlist.tracks.count)
                        }
                    }
                }
            }
            .focusSection()
        }
    }
}

struct TVMusicPlaylistRow: View {
    let name: String
    let systemImage: String
    let count: Int

    var body: some View {
        HStack(spacing: 20) {
            Image(systemName: systemImage)
                .font(.title3)
                .frame(width: 44)
            Text(verbatim: name)
                .lineLimit(1)
            Spacer()
            Text(verbatim: TVMusicLogic.songCount(count))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One playlist's songs, in its own order, with Play and Shuffle.
struct TVMusicPlaylistView: View {
    let playlistID: String
    let automatic: Bool
    let openNowPlaying: () -> Void

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared

    private var content: (name: String, tracks: [MusicTrack])? {
        if automatic {
            return library.smartPlaylists.first { $0.id == playlistID }.map { ($0.name, $0.tracks) }
        }
        return library.playlist(id: playlistID).map { ($0.name, TVMusicLogic.uniqueTracks(library.tracks(in: $0))) }
    }

    var body: some View {
        ScrollView {
            if let content {
                VStack(alignment: .leading, spacing: 36) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: content.name)
                            .font(.largeTitle.weight(.bold))
                        Text(verbatim: TVMusicLogic.songCount(content.tracks.count))
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 24) {
                        Button {
                            player.play(content.tracks, startAt: 0, shuffled: false)
                            openNowPlaying()
                        } label: {
                            Label("Play", systemImage: "play.fill")
                        }
                        Button {
                            player.playShuffled(content.tracks)
                            openNowPlaying()
                        } label: {
                            Label("Shuffle", systemImage: "shuffle")
                        }
                    }
                    .disabled(content.tracks.isEmpty)
                    .focusSection()
                    TVMusicSongList(tracks: content.tracks, showsNumbers: false, openNowPlaying: openNowPlaying)
                }
                .padding(.horizontal, TVMusicHomeView.margin)
                .padding(.vertical, 40)
            } else {
                Text("This playlist is no longer available.")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .padding(80)
            }
        }
    }
}
