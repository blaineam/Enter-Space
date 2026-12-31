//
//  MusicRootView.swift
//  Enter Space
//
//  The Music library screen for iPhone, iPad and Mac: Artists / Albums /
//  Songs over the scanned index, search, source management, and a mini player
//  that opens the full Now Playing screen. iOS presents it full screen from
//  the Home card (pass `onDone`); macOS hosts it in its own "music-window".
//

import MediaStream
import SwiftUI

enum MusicRoute: Hashable {
    case album(String)
    case artist(String)
    case playlist(String)
    case smartPlaylist(String)
}

enum MusicText {
    /// "3:05", "1:02:03".
    static func time(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "–:––" }
        let total = Int(seconds.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs)
                         : String(format: "%d:%02d", minutes, secs)
    }
}

struct MusicRootView: View {
    /// iOS: closes the full-screen cover. Nil on macOS (the window closes itself).
    var onDone: (() -> Void)?

    enum Section: String, CaseIterable, Identifiable {
        case artists, albums, songs, playlists
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .artists: return "Artists"
            case .albums: return "Albums"
            case .songs: return "Songs"
            case .playlists: return "Playlists"
            }
        }
    }

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared
    @EnvironmentObject private var rcloneManager: RcloneManager

    @AppStorage("musicLibrarySection") private var sectionRaw = Section.albums.rawValue
    @State private var query = ""
    @State private var path: [MusicRoute] = []
    @State private var showingAddSource = false
    @State private var showingNowPlaying = false

    private var section: Section { Section(rawValue: sectionRaw) ?? .albums }

    var body: some View {
        planContent.requiresPlan(.music)
    }

    @ViewBuilder
    private var planContent: some View {
        MediaLibraryLockdownGate(kind: .music, onClose: onDone) {
            unlockedBody
        }
    }

    @ViewBuilder
    private var unlockedBody: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle("Music")
                .navigationDestination(for: MusicRoute.self) { route in
                    switch route {
                    case .album(let id): MusicAlbumDetailView(albumID: id)
                    case .artist(let id): MusicArtistDetailView(artistID: id)
                    case .playlist(let id): MusicPlaylistDetailView(playlistID: id)
                    case .smartPlaylist(let id): MusicSmartPlaylistDetailView(playlistID: id)
                    }
                }
                .toolbar { toolbar }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
        .sheet(isPresented: $showingAddSource) {
            TheaterAddSourceSheet(
                title: "Add Music Folder",
                footer: "Pick the cloud or drive holding your music, then choose the folder inside it."
            ) { remote, path in
                library.addSource(remote: remote, path: path)
                library.scanAll()
            }
            .environmentObject(rcloneManager)
        }
        .sheet(isPresented: $showingNowPlaying) { MusicNowPlayingView() }
        #if os(iOS)
        .musicWatchSyncHost()
        #endif
        .task {
            await library.reloadIfNeeded()
            library.autoScanIfNeeded()
        }
        // One accent for the whole Music screen, independent of the app's.
        .tint(.pink)
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 480)
        #endif
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if library.sources.isEmpty {
            addSourcePrompt
        } else {
            VStack(spacing: 0) {
                Picker("View", selection: $sectionRaw) {
                    ForEach(Section.allCases) { section in
                        Text(section.title).tag(section.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 520)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                sectionContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            #if os(iOS)
            // Pinned under the title: the default placement on iPhone is the
            // bottom of the screen, exactly where the mini player floats.
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search music")
            #else
            .searchable(text: $query, prompt: "Search music")
            #endif
        }
    }

    private var addSourcePrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "music.note.house")
                .font(.system(size: 54))
                .foregroundStyle(.pink.gradient)
            Text("Add a Music Folder")
                .font(.title2.weight(.semibold))
            Text("Choose a folder on any of your remotes. Enter Space reads each song's own tags to sort it by artist and album. Nothing is downloaded until you play it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button {
                showingAddSource = true
            } label: {
                Label("Choose Folder…", systemImage: "folder").foregroundStyle(.white)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var sectionContent: some View {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let shown = trimmed.isEmpty ? library.index : library.index.search(trimmed)
        if library.index.isEmpty {
            if library.isScanning || !library.hasLoaded {
                ProgressView("Looking for music…")
            } else {
                ContentUnavailableView(
                    "No Songs Found", systemImage: "music.note",
                    description: Text("There are no audio files in the folders you chose."))
            }
        } else if section == .playlists {
            MusicPlaylistList(query: trimmed)
        } else if shown.isEmpty {
            ContentUnavailableView.search(text: trimmed)
        } else {
            switch section {
            case .artists: artistList(shown.artists)
            case .albums: MusicAlbumGrid(albums: shown.albums)
            case .songs: songList(shown.songs)
            case .playlists: MusicPlaylistList(query: trimmed)
            }
        }
    }

    private func artistList(_ artists: [MusicArtist]) -> some View {
        List(artists) { artist in
            NavigationLink(value: MusicRoute.artist(artist.id)) {
                HStack(spacing: 12) {
                    Image(systemName: "music.mic")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.pink.gradient))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: artist.name)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        Text("^[\(artist.albums.count) album](inflect: true) · ^[\(artist.trackCount) song](inflect: true)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .listStyle(.plain)
    }

    private func songList(_ songs: [MusicTrack]) -> some View {
        List {
            Button {
                player.playShuffled(songs)
            } label: {
                Label("Shuffle All", systemImage: "shuffle")
                    .font(.body.weight(.medium))
            }
            ForEach(Array(songs.enumerated()), id: \.element.id) { offset, track in
                Button {
                    player.play(songs, startAt: offset)
                } label: {
                    MusicSongRow(track: track, leading: .none,
                                 detail: [track.artist, track.album].compactMap { $0 }.joined(separator: " · "),
                                 isCurrent: player.currentTrack?.id == track.id)
                }
                .buttonStyle(.plain)
                .musicTrackMenu([track])
            }
        }
        .listStyle(.plain)
    }

    // MARK: Chrome

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        #if os(iOS)
        if let onDone {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { onDone() }
            }
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Menu {
                ForEach(library.sources) { source in
                    Button(role: .destructive) {
                        library.removeSource(source)
                    } label: {
                        Label("Remove \(source.displayName)", systemImage: "minus.circle")
                    }
                }
                if !library.sources.isEmpty { Divider() }
                Button {
                    showingAddSource = true
                } label: {
                    Label("Add Folder…", systemImage: "folder.badge.plus")
                }
                Button {
                    library.scanAll()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .disabled(library.sources.isEmpty || library.isScanning)
            } label: {
                Label("Sources", systemImage: "folder")
            }
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        let progress = library.scanProgress
        if progress.isActive || progress.isError || player.isActive {
            VStack(spacing: 8) {
                if progress.isActive || progress.isError {
                    HStack(spacing: 10) {
                        if progress.isError {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        } else if let fraction = progress.fraction {
                            ProgressView(value: fraction).frame(width: 60)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Text(verbatim: progress.message)
                            .font(.footnote)
                            .lineLimit(1)
                        if progress.isError {
                            Button {
                                library.dismissScanError()
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                }
                if player.isActive {
                    MusicMiniPlayer { showingNowPlaying = true }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }
}

// MARK: - Shared pieces

/// A square album cover that fills in when the embedded image arrives.
struct MusicArtworkView: View {
    let album: MusicAlbum?
    var cornerRadius: CGFloat = 10

    @State private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(LinearGradient(colors: [.pink.opacity(0.55), .purple.opacity(0.45)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                GeometryReader { proxy in
                    Image(systemName: "music.note")
                        .font(.system(size: proxy.size.width * 0.36, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: album?.id) {
            guard let album else { image = nil; return }
            image = MusicLibrary.shared.cachedArtwork(forAlbum: album.id)
            if image == nil { image = await MusicLibrary.shared.artwork(for: album) }
        }
    }
}

struct MusicAlbumGrid: View {
    let albums: [MusicAlbum]
    var showsArtist = true

    private let columns = [GridItem(.adaptive(minimum: 140, maximum: 210), spacing: 16, alignment: .top)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 18) {
                ForEach(albums) { album in
                    NavigationLink(value: MusicRoute.album(album.id)) {
                        VStack(alignment: .leading, spacing: 6) {
                            MusicArtworkView(album: album)
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                            Text(verbatim: album.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            if showsArtist {
                                Text(verbatim: album.artist)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else if let year = album.year {
                                Text(verbatim: String(year))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .musicTrackMenu(album.tracks)
                }
            }
            .padding(16)
        }
    }
}

struct MusicSongRow: View {
    enum Leading { case none, number(Int?) }

    let track: MusicTrack
    let leading: Leading
    let detail: String
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            if case .number(let number) = leading {
                Group {
                    if isCurrent {
                        Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
                    } else {
                        Text(verbatim: number.map(String.init) ?? "–").foregroundStyle(.secondary)
                    }
                }
                .font(.callout.monospacedDigit())
                .frame(width: 28, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: track.title)
                    .font(.body)
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if case .none = leading, isCurrent {
                Image(systemName: "speaker.wave.2.fill").font(.caption).foregroundStyle(.tint)
            }
            Text(verbatim: MusicText.time(track.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}
