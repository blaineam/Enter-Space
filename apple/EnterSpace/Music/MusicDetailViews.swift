//
//  MusicDetailViews.swift
//  Enter Space
//
//  Album and artist pages of the Music library.
//

import SwiftUI

struct MusicAlbumDetailView: View {
    let albumID: String

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared
    @State private var fixingTags = false

    var body: some View {
        if let album = library.index.album(id: albumID) {
            List {
                header(album)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                let discs = Dictionary(grouping: album.tracks) { $0.discNumber ?? 1 }
                ForEach(discs.keys.sorted(), id: \.self) { disc in
                    Section {
                        ForEach(discs[disc] ?? []) { track in
                            Button {
                                if let index = album.tracks.firstIndex(where: { $0.id == track.id }) {
                                    player.play(album.tracks, startAt: index, shuffled: false)
                                }
                            } label: {
                                MusicSongRow(
                                    track: track, leading: .number(track.trackNumber),
                                    detail: differs(track.artist, from: album.artist) ? (track.artist ?? "") : "",
                                    isCurrent: player.currentTrack?.id == track.id)
                            }
                            .buttonStyle(.plain)
                            .musicTrackMenu([track])
                        }
                    } header: {
                        if discs.count > 1 { Text("Disc \(disc)") }
                    }
                }
            }
            .listStyle(.plain)
            .navigationTitle(Text(verbatim: album.title))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        MusicAddToPlaylistMenu(tracks: album.tracks)
                        if fixTagsSource(for: album) != nil {
                            Button { fixingTags = true } label: {
                                Label("Fix Tags…", systemImage: "tag")
                            }
                        }
                        #if os(iOS)
                        MusicWatchSyncButton(key: MusicWatchSync.albumKey(album.id), title: album.title,
                                             tracks: album.tracks)
                        #endif
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $fixingTags) {
                if let source = fixTagsSource(for: album) {
                    MusicFixTagsSheet(album: album, source: source)
                }
            }
        } else {
            ContentUnavailableView("Album Not Found", systemImage: "square.stack",
                                   description: Text("It may have been removed from the folder."))
        }
    }

    /// The music folder the album lives in, when its files can be tagged
    /// (MP3 and M4A); nil hides Fix Tags for anything else.
    private func fixTagsSource(for album: MusicAlbum) -> MusicSource? {
        guard album.tracks.contains(where: { MusicTagWriter.canWrite($0.path) }),
              let first = album.tracks.first else { return nil }
        return library.sources.first { $0.contains(first) }
    }

    private func differs(_ artist: String?, from albumArtist: String) -> Bool {
        guard let artist else { return false }
        return MusicLibraryGrouping.normalized(artist) != MusicLibraryGrouping.normalized(albumArtist)
    }

    private func header(_ album: MusicAlbum) -> some View {
        VStack(spacing: 12) {
            MusicArtworkView(album: album, cornerRadius: 14)
                .frame(maxWidth: 240)
                .shadow(color: .black.opacity(0.25), radius: 12, y: 6)
            VStack(spacing: 4) {
                Text(verbatim: album.title)
                    .font(.title3.weight(.bold))
                    .multilineTextAlignment(.center)
                NavigationLink(value: MusicRoute.artist(album.artistID)) {
                    Text(verbatim: album.artist).font(.body).foregroundStyle(.tint)
                }
                .buttonStyle(.plain)
                Text(verbatim: summary(album))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            MusicPlayButtons(tracks: album.tracks)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private func summary(_ album: MusicAlbum) -> String {
        var parts: [String] = []
        if let year = album.year { parts.append(String(year)) }
        // AttributedString applies the plural agreement; a plain String would keep the markup.
        parts.append(String(AttributedString(localized: "^[\(album.tracks.count) song](inflect: true)").characters))
        if album.duration > 0 { parts.append(MusicText.time(album.duration)) }
        return parts.joined(separator: " · ")
    }
}

struct MusicArtistDetailView: View {
    let artistID: String

    @ObservedObject private var library = MusicLibrary.shared

    var body: some View {
        if let artist = library.index.artist(id: artistID) {
            VStack(spacing: 0) {
                MusicPlayButtons(tracks: artist.albums.flatMap(\.tracks))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                MusicAlbumGrid(albums: artist.albums, showsArtist: false)
            }
            .navigationTitle(Text(verbatim: artist.name))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        MusicWatchSyncButton(key: MusicWatchSync.artistKey(artist.id), title: artist.name,
                                             tracks: artist.albums.flatMap(\.tracks))
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            #endif
        } else {
            ContentUnavailableView("Artist Not Found", systemImage: "music.mic",
                                   description: Text("Their music may have been removed from the folder."))
        }
    }
}

/// Play and Shuffle, side by side.
struct MusicPlayButtons: View {
    let tracks: [MusicTrack]

    var body: some View {
        HStack(spacing: 12) {
            Button {
                MusicPlayer.shared.play(tracks, startAt: 0, shuffled: false)
            } label: {
                Label("Play", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
                    // Explicit: the app's accent can match the label color,
                    // which left the icon invisible on its own button.
                    .foregroundStyle(.white)
            }
            .buttonStyle(.borderedProminent)
            .tint(.pink)
            Button {
                MusicPlayer.shared.playShuffled(tracks)
            } label: {
                Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.pink)
        }
        .controlSize(.large)
        .frame(maxWidth: 360)
        .disabled(tracks.isEmpty)
    }
}
