//
//  TVMusicHomeView.swift
//  EnterSpaceTV
//
//  The Music tab: the library sorted into Albums, Artists and Songs, on the
//  same `MusicLibrary` and `MusicPlayer` the iPhone and Mac use. The list of
//  music folders arrives from the user's other devices through iCloud; the TV
//  reads the songs' tags itself the first time and keeps the result.
//
//  Playback belongs to the shared player, not to this view, so a song keeps
//  playing while the user is in Home, Theater, Search or Settings.
//

import SwiftUI

struct TVMusicHomeView: View {
    static let margin: CGFloat = 90

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared
    @State private var section: TVMusicSection = .albums
    @State private var path = NavigationPath()
    @State private var showingSources = false
    @State private var showingNowPlaying = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 40) {
                    header
                    if library.scanProgress.isActive || library.scanProgress.isError {
                        scanLine
                    }
                    libraryContent
                    footer
                }
                .padding(.horizontal, Self.margin)
                .padding(.vertical, 40)
            }
            .navigationDestination(for: TVMusicRoute.self) { route in
                switch route {
                case .album(let id):
                    TVMusicAlbumView(albumID: id, openNowPlaying: { showingNowPlaying = true })
                case .artist(let id):
                    TVMusicArtistView(artistID: id, openNowPlaying: { showingNowPlaying = true })
                case .playlist(let id):
                    TVMusicPlaylistView(playlistID: id, automatic: false, openNowPlaying: { showingNowPlaying = true })
                case .smartPlaylist(let id):
                    TVMusicPlaylistView(playlistID: id, automatic: true, openNowPlaying: { showingNowPlaying = true })
                }
            }
        }
        .fullScreenCover(isPresented: $showingNowPlaying) { TVMusicNowPlayingView() }
        .sheet(isPresented: $showingSources) { sourcesSheet }
        // Keyed on the folder list so folders that arrive from iCloud after
        // the tab first appears are read too.
        .task(id: library.sources.map(\.id).joined(separator: "|")) {
            await library.awaitLoad()
            // The library and playlists the user's other devices saved beside
            // the music: nothing to read from the songs themselves.
            await library.pullRemoteCaches()
            if TVMusicLogic.shouldScanOnAppear(
                hasLoaded: library.hasLoaded, hasSources: !library.sources.isEmpty,
                hasSongs: !library.index.isEmpty, isScanning: library.isScanning) {
                library.scanAll()
            }
        }
        .onPlayPauseCommand {
            if player.isActive { player.togglePlayPause() }
        }
        // Playlists edited on another device since the tab was last opened.
        .onAppear { Task { await library.pullRemoteCaches() } }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 24) {
            ForEach(TVMusicSection.allCases) { item in
                TVMusicSectionButton(title: item.title, isSelected: item == section) { section = item }
            }
            Spacer()
            if !library.index.isEmpty {
                Button {
                    player.playShuffled(library.index.songs)
                    showingNowPlaying = true
                } label: {
                    Label("Shuffle All", systemImage: "shuffle")
                }
            }
            if let track = player.currentTrack {
                Button {
                    showingNowPlaying = true
                } label: {
                    Label(track.title, systemImage: "waveform")
                        .lineLimit(1)
                        .frame(maxWidth: 360)
                }
                .accessibilityLabel(Text("Now Playing, \(track.title)"))
                .accessibilityIdentifier("music.nowPlaying")
            }
        }
        .focusSection()
    }

    private var scanLine: some View {
        HStack(spacing: 14) {
            if library.scanProgress.isActive {
                if let fraction = library.scanProgress.fraction {
                    ProgressView(value: fraction).frame(width: 220)
                } else {
                    ProgressView()
                }
            }
            Text(library.scanProgress.message)
                .font(.callout)
                .foregroundStyle(library.scanProgress.isError ? .red : .secondary)
        }
    }

    // MARK: Library

    @ViewBuilder
    private var libraryContent: some View {
        switch TVMusicLogic.placeholder(
            hasSongs: !library.index.isEmpty, hasLoaded: library.hasLoaded,
            hasSources: !library.sources.isEmpty, isScanning: library.isScanning,
            scanMessage: library.scanProgress.message, scanFailed: library.scanProgress.isError) {
        case .none:
            switch section {
            case .albums: albumGrid(library.index.albums)
            case .artists: artistGrid
            case .songs: TVMusicSongList(tracks: library.index.songs, showsNumbers: false,
                                         openNowPlaying: { showingNowPlaying = true })
            case .playlists: TVMusicPlaylistList()
            }
        case .loading:
            placeholder(icon: "music.note", title: "Loading your music…", detail: nil)
        case .noFolders:
            placeholder(
                icon: "music.note.house",
                title: "No music folders yet",
                detail: "Choose a music folder in Enter Space on your iPhone or Mac and it appears here, or add one on this Apple TV with Manage Folders.")
        case .scanning(let message):
            placeholder(icon: "music.note", title: "Reading your music…", detail: message.isEmpty ? nil : message)
        case .failed(let message):
            placeholder(icon: "exclamationmark.triangle", title: "Couldn't read your music", detail: message)
        case .empty:
            placeholder(icon: "music.note", title: "No songs found",
                        detail: "The chosen folders hold no music Enter Space can play. Try Scan Now, or choose another folder.")
        }
    }

    private func albumGrid(_ albums: [MusicAlbum]) -> some View {
        LazyVGrid(columns: TVMusicLayout.albumColumns, alignment: .leading, spacing: 56) {
            ForEach(albums) { album in
                NavigationLink(value: TVMusicRoute.album(id: album.id)) {
                    TVMusicAlbumCard(album: album)
                }
                .buttonStyle(.card)
                .accessibilityLabel(Text("\(album.title), \(album.artist)"))
            }
        }
        .focusSection()
    }

    private var artistGrid: some View {
        LazyVGrid(columns: TVMusicLayout.albumColumns, alignment: .leading, spacing: 56) {
            ForEach(library.index.artists) { artist in
                NavigationLink(value: TVMusicRoute.artist(id: artist.id)) {
                    VStack(spacing: 14) {
                        TVMusicArtworkView(album: artist.albums.first, size: TVMusicLayout.cardArt)
                            .clipShape(Circle())
                        Text(artist.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Text(TVMusicLogic.artistSubtitle(artist))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(width: TVMusicLayout.cardArt)
                    .padding(16)
                }
                .buttonStyle(.card)
                .accessibilityLabel(Text("\(artist.name), \(TVMusicLogic.artistSubtitle(artist))"))
            }
        }
        .focusSection()
    }

    private func placeholder(icon: String, title: LocalizedStringKey, detail: String?) -> some View {
        VStack(spacing: 18) {
            Image(systemName: icon)
                .font(.system(size: 64))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title2.weight(.semibold))
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 900)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }

    // MARK: Footer (always focusable, so no state leaves the remote with nothing to land on)

    private var footer: some View {
        HStack(spacing: 20) {
            Button {
                library.dismissScanError()
                if library.sources.isEmpty {
                    showingSources = true
                } else {
                    library.scanAll()
                }
            } label: {
                Label("Scan Now", systemImage: "arrow.clockwise")
            }
            .disabled(library.isScanning)

            Button {
                showingSources = true
            } label: {
                Label("Manage Folders", systemImage: "folder.badge.gearshape")
            }
            Spacer()
        }
        .focusSection()
    }

    private var sourcesSheet: some View {
        TVManageSourcesSheet(
            title: "Music Folders",
            subtitle: "Folders holding your music. Changes sync to your other devices through iCloud.",
            rows: library.sources.map {
                TVMediaSourceRow(id: $0.id, title: $0.displayName, remote: $0.remote, path: $0.path)
            },
            onAdd: { remote, path in
                library.addSource(remote: remote, path: path)
                library.scanAll()
            },
            onRemove: { row in
                guard let source = library.sources.first(where: { $0.id == row.id }) else { return }
                library.removeSource(source)
            })
    }
}

// MARK: - Pieces

nonisolated enum TVMusicLayout {
    static let cardArt: CGFloat = 260
    static var albumColumns: [GridItem] {
        [GridItem(.adaptive(minimum: cardArt + 32, maximum: cardArt + 60), spacing: 44, alignment: .top)]
    }
}

/// A section chip. The chosen one is filled.
struct TVMusicSectionButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        if isSelected {
            // Bold and in the text colour: on tvOS a prominent button looks
            // like a plain one until it has focus.
            Button(action: action) {
                Text(title)
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityAddTraits(.isSelected)
        } else {
            Button(title, action: action)
                .buttonStyle(.bordered)
        }
    }
}

struct TVMusicAlbumCard: View {
    let album: MusicAlbum

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TVMusicArtworkView(album: album, size: TVMusicLayout.cardArt)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(album.title)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            Text(TVMusicLogic.albumSubtitle(album))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: TVMusicLayout.cardArt, alignment: .leading)
        .padding(16)
    }
}

/// An album's cover, or a placeholder until it loads (and for albums that
/// carry none).
struct TVMusicArtworkView: View {
    let album: MusicAlbum?
    let size: CGFloat

    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(colors: [Color.pink.opacity(0.55), Color.purple.opacity(0.55)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.32, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .accessibilityHidden(true)
        .task(id: album?.id) {
            guard let album else {
                image = nil
                return
            }
            image = MusicLibrary.shared.cachedArtwork(forAlbum: album.id)
            if image == nil { image = await MusicLibrary.shared.artwork(for: album) }
        }
    }
}

/// Song rows. Selecting one plays the whole list from that song.
struct TVMusicSongList: View {
    let tracks: [MusicTrack]
    /// Album pages number their rows; the Songs section shows the artist.
    let showsNumbers: Bool
    let openNowPlaying: () -> Void

    @ObservedObject private var player = MusicPlayer.shared

    var body: some View {
        LazyVStack(spacing: 12) {
            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                Button {
                    player.play(tracks, startAt: index, shuffled: false)
                    openNowPlaying()
                } label: {
                    HStack(spacing: 20) {
                        if player.currentTrack?.id == track.id {
                            Image(systemName: "waveform")
                                .frame(width: 48)
                                .accessibilityLabel(Text("Now Playing"))
                        } else if showsNumbers {
                            Text(track.trackNumber.map(String.init) ?? "")
                                .foregroundStyle(.secondary)
                                .frame(width: 48)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.title)
                                .lineLimit(1)
                            if !showsNumbers {
                                let subtitle = TVMusicLogic.songSubtitle(track)
                                if !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer()
                        Text(TVMusicLogic.time(track.duration))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.card)
                .accessibilityLabel(Text(track.title))
            }
        }
        .focusSection()
    }
}
