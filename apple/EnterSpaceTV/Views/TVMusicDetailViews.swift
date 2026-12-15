//
//  TVMusicDetailViews.swift
//  EnterSpaceTV
//
//  An album's page (cover, Play, Shuffle, numbered songs) and an artist's
//  page (their albums). Both look the album or artist up by id each time they
//  draw, so a scan that finishes while the page is open updates it in place.
//

import SwiftUI

struct TVMusicAlbumView: View {
    let albumID: String
    let openNowPlaying: () -> Void

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared

    var body: some View {
        Group {
            if let album = library.index.album(id: albumID) {
                HStack(alignment: .top, spacing: 70) {
                    summary(album)
                    ScrollView {
                        TVMusicSongList(tracks: album.tracks, showsNumbers: true, openNowPlaying: openNowPlaying)
                            .padding(.vertical, 20)
                            .padding(.horizontal, 30)
                    }
                }
                .padding(.horizontal, TVMusicHomeView.margin)
                .padding(.top, 40)
            } else {
                TVMusicGoneView(message: "This album is no longer in your library.")
            }
        }
        .onPlayPauseCommand {
            if player.isActive { player.togglePlayPause() }
        }
    }

    private func summary(_ album: MusicAlbum) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            TVMusicArtworkView(album: album, size: 440)
                .clipShape(RoundedRectangle(cornerRadius: 18))
            Text(album.title)
                .font(.title2.weight(.bold))
                .lineLimit(2)
            Text(TVMusicLogic.albumSubtitle(album))
                .font(.headline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(TVMusicLogic.albumDetail(album))
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Button {
                    player.play(album.tracks, startAt: 0, shuffled: false)
                    openNowPlaying()
                } label: {
                    Label("Play", systemImage: "play.fill")
                }
                Button {
                    player.playShuffled(album.tracks)
                    openNowPlaying()
                } label: {
                    Label("Shuffle", systemImage: "shuffle")
                }
            }
            .padding(.top, 8)
        }
        .frame(width: 520, alignment: .leading)
        .focusSection()
    }
}

struct TVMusicArtistView: View {
    let artistID: String
    let openNowPlaying: () -> Void

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared

    var body: some View {
        Group {
            if let artist = library.index.artist(id: artistID) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 40) {
                        HStack(spacing: 30) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(artist.name)
                                    .font(.title.weight(.bold))
                                Text(TVMusicLogic.artistSubtitle(artist))
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                player.playShuffled(artist.albums.flatMap(\.tracks))
                                openNowPlaying()
                            } label: {
                                Label("Shuffle", systemImage: "shuffle")
                            }
                        }
                        .focusSection()

                        LazyVGrid(columns: TVMusicLayout.albumColumns, alignment: .leading, spacing: 56) {
                            ForEach(artist.albums) { album in
                                NavigationLink(value: TVMusicRoute.album(id: album.id)) {
                                    TVMusicAlbumCard(album: album)
                                }
                                .buttonStyle(.card)
                                .accessibilityLabel(Text("\(album.title), \(album.artist)"))
                            }
                        }
                        .focusSection()
                    }
                    .padding(.horizontal, TVMusicHomeView.margin)
                    .padding(.vertical, 40)
                }
            } else {
                TVMusicGoneView(message: "This artist is no longer in your library.")
            }
        }
        .onPlayPauseCommand {
            if player.isActive { player.togglePlayPause() }
        }
    }
}

/// Shown when a page's album or artist left the library while it was open.
/// Holds a focusable button so the remote always has somewhere to land.
struct TVMusicGoneView: View {
    let message: LocalizedStringKey
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "music.note")
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text(message)
                .font(.title3)
            Button("Back") { dismiss() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
