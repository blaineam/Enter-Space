//
//  WatchMusicView.swift
//  EnterSpaceWatch
//
//  Music on the wrist: the synced songs as Artists / Albums / Songs, grouped
//  with the same rules as the Music library on iPhone and Mac. Picking a song
//  hands the album (or list) to the existing watch player, which already does
//  the queue, shuffle, repeat, Now Playing and background audio.
//
//  Songs are sorted by the tags the phone read when it synced them; songs
//  synced before that existed are filed by their file and folder names.
//

import SwiftUI

struct WatchMusicView: View {
    private let library: WatchMusicLibrary
    private let entries: [WatchManifestEntry]
    /// The phone's playlists that still have a song among `entries`.
    private let playlists: [WatchPlaylist]

    init(entries: [WatchManifestEntry], playlists: [WatchPlaylist] = []) {
        library = WatchMusicLibrary(entries: entries)
        self.entries = entries
        self.playlists = playlists.filter { !WatchMusicPlaylists.entries(of: $0, in: entries).isEmpty }
    }

    var body: some View {
        if library.isEmpty {
            // Nothing synced yet (or only hidden songs): say how to add some.
            ScrollView {
                VStack(spacing: 6) {
                    Image(systemName: "music.note")
                        .font(.title2)
                        .foregroundStyle(.pink)
                    Text("No Music Yet")
                        .font(.headline)
                    Text("In Enter Space on your iPhone, open Music, choose an artist, album or playlist, tap More, then Sync to Watch.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Music")
            .accessibilityIdentifier("music-empty")
        } else {
            musicMenu
        }
    }

    private var musicMenu: some View {
        List {
            NavigationLink {
                WatchMusicArtistsView(library: library)
            } label: {
                row("Artists", systemImage: "music.mic", count: library.index.artists.count)
            }
            NavigationLink {
                WatchMusicAlbumsView(title: "Albums", albums: library.index.albums, library: library)
            } label: {
                row("Albums", systemImage: "square.stack", count: library.index.albums.count)
            }
            NavigationLink {
                WatchMusicSongsView(title: "Songs", tracks: library.index.songs, library: library,
                                    showsNumbers: false)
            } label: {
                row("Songs", systemImage: "music.note.list", count: library.index.songs.count)
            }
            if !playlists.isEmpty {
                NavigationLink {
                    WatchMusicPlaylistsView(playlists: playlists, entries: entries)
                } label: {
                    row("Playlists", systemImage: "list.bullet", count: playlists.count)
                }
            }
        }
        .navigationTitle("Music")
    }

    private func row(_ title: LocalizedStringKey, systemImage: String, count: Int) -> some View {
        Label {
            HStack {
                Text(title)
                Spacer()
                Text(verbatim: String(count))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: systemImage)
        }
    }
}

struct WatchMusicArtistsView: View {
    let library: WatchMusicLibrary

    var body: some View {
        List(library.index.artists) { artist in
            NavigationLink {
                if artist.albums.count == 1, let album = artist.albums.first {
                    WatchMusicSongsView(title: album.title, tracks: album.tracks, library: library,
                                        showsNumbers: true, album: album)
                } else {
                    WatchMusicAlbumsView(title: artist.name, albums: artist.albums, library: library)
                }
            } label: {
                HStack(spacing: 8) {
                    WatchMusicCover(data: artist.albums.lazy.compactMap { library.coverData(for: $0) }.first)
                        .frame(width: 34, height: 34)
                        .clipShape(Circle())
                    VStack(alignment: .leading) {
                        Text(verbatim: artist.name)
                            .lineLimit(1)
                        Text("^[\(artist.trackCount) song](inflect: true)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Artists")
    }
}

struct WatchMusicAlbumsView: View {
    let title: String
    let albums: [MusicAlbum]
    let library: WatchMusicLibrary

    var body: some View {
        List(albums) { album in
            NavigationLink {
                WatchMusicSongsView(title: album.title, tracks: album.tracks, library: library,
                                    showsNumbers: true, album: album)
            } label: {
                HStack(spacing: 8) {
                    WatchMusicCover(data: library.coverData(for: album))
                        .frame(width: 34, height: 34)
                    VStack(alignment: .leading) {
                        Text(verbatim: album.title)
                            .lineLimit(1)
                        Text(verbatim: album.artist)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .navigationTitle(Text(verbatim: title))
    }
}

/// A list of songs that plays as one queue from whichever song is picked.
struct WatchMusicSongsView: View {
    let title: String
    let tracks: [MusicTrack]
    let library: WatchMusicLibrary
    let showsNumbers: Bool
    var album: MusicAlbum?

    var body: some View {
        let queue = library.entries(for: tracks)
        List {
            if let album {
                HStack(spacing: 8) {
                    WatchMusicCover(data: library.coverData(for: album))
                        .frame(width: 44, height: 44)
                    VStack(alignment: .leading) {
                        Text(verbatim: album.artist)
                            .font(.footnote.weight(.semibold))
                            .lineLimit(1)
                        if let year = album.year {
                            Text(verbatim: String(year))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(Color.clear)
            }
            ForEach(Array(tracks.enumerated()), id: \.element.id) { _, track in
                if let index = queue.firstIndex(where: { $0.id == track.id }) {
                    NavigationLink {
                        WatchMediaPlayerView(entries: queue, startIndex: index, title: title)
                    } label: {
                        HStack(spacing: 6) {
                            if showsNumbers {
                                Text(verbatim: track.trackNumber.map(String.init) ?? "–")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18, alignment: .trailing)
                            }
                            VStack(alignment: .leading) {
                                Text(verbatim: track.title)
                                    .lineLimit(1)
                                if !showsNumbers, let artist = track.artist {
                                    Text(verbatim: artist)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(Text(verbatim: title))
    }
}

/// The phone's playlists, automatic ones first. A playlist opens straight
/// into the player queue in its own order.
struct WatchMusicPlaylistsView: View {
    let playlists: [WatchPlaylist]
    let entries: [WatchManifestEntry]

    var body: some View {
        List(playlists) { playlist in
            let queue = WatchMusicPlaylists.entries(of: playlist, in: entries)
            NavigationLink {
                WatchPlaylistSongsView(title: playlist.name, queue: queue)
            } label: {
                HStack(spacing: 8) {
                    if let cover = queue.lazy.compactMap(\.thumbnail).first {
                        WatchMusicCover(data: cover)
                            .frame(width: 34, height: 34)
                    } else {
                        Image(systemName: playlist.isAutomatic == true ? "sparkles" : "music.note.list")
                            .frame(width: 34, height: 34)
                    }
                    VStack(alignment: .leading) {
                        Text(verbatim: playlist.name)
                            .lineLimit(1)
                        Text("^[\(queue.count) song](inflect: true)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Playlists")
    }
}

struct WatchPlaylistSongsView: View {
    let title: String
    let queue: [WatchManifestEntry]

    var body: some View {
        List {
            ForEach(Array(queue.enumerated()), id: \.offset) { index, entry in
                NavigationLink {
                    WatchMediaPlayerView(entries: queue, startIndex: index, title: title)
                } label: {
                    HStack(spacing: 8) {
                        WatchMusicCover(data: entry.thumbnail)
                            .frame(width: 30, height: 30)
                        VStack(alignment: .leading) {
                            Text(verbatim: entry.displayTitle)
                                .lineLimit(1)
                            if let artist = entry.music?.artist, !artist.isEmpty {
                                Text(verbatim: artist)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(Text(verbatim: title))
    }
}

/// The small cover the phone sent with the song, or a music glyph.
struct WatchMusicCover: View {
    let data: Data?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(LinearGradient(colors: [.pink.opacity(0.6), .purple.opacity(0.5)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}
