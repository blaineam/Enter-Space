//
//  MusicPlaylistViews.swift
//  Enter Space
//
//  Playlists in the Music library: the list (automatic playlists, the user's
//  own, and those found as files in a music folder), a playlist's page, and
//  the "Add to Playlist" menu offered on songs and albums.
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - List

struct MusicPlaylistList: View {
    @ObservedObject private var library = MusicLibrary.shared

    /// Filters by name; empty shows everything.
    var query = ""

    @State private var namingNew = false
    @State private var newName = ""
    @State private var importing = false
    @State private var importMessage: String?

    private static let importTypes: [UTType] = {
        var types: [UTType] = [.xml, .propertyList]
        for ext in ["m3u8", "m3u"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }()

    private func matches(_ name: String) -> Bool {
        let needle = MusicLibraryGrouping.normalized(query)
        return needle.isEmpty || MusicLibraryGrouping.normalized(name).contains(needle)
    }

    var body: some View {
        let automatic = library.smartPlaylists.filter { matches($0.name) }
        let mine = library.playlists.filter { matches($0.name) }
        List {
            Section {
                Button {
                    newName = ""
                    namingNew = true
                } label: {
                    Label("New Playlist…", systemImage: "plus")
                }
                Button {
                    importing = true
                } label: {
                    Label("Import Playlist…", systemImage: "square.and.arrow.down")
                }
            } footer: {
                Text("Import an M3U or M3U8 playlist, or a library exported from Apple Music as XML. Playlist files inside your music folders appear here on their own.")
            }
            if !automatic.isEmpty {
                Section("Automatic") {
                    ForEach(automatic) { playlist in
                        NavigationLink(value: MusicRoute.smartPlaylist(playlist.id)) {
                            MusicPlaylistRow(name: playlist.name, systemImage: playlist.systemImage,
                                             count: playlist.tracks.count, fromFile: false)
                        }
                    }
                }
            }
            if !mine.isEmpty {
                Section("Playlists") {
                    ForEach(mine) { playlist in
                        NavigationLink(value: MusicRoute.playlist(playlist.id)) {
                            MusicPlaylistRow(name: playlist.name, systemImage: "music.note.list",
                                             count: library.tracks(in: playlist).count,
                                             fromFile: !playlist.isEditable)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if playlist.isEditable {
                                Button(role: .destructive) {
                                    library.deletePlaylist(id: playlist.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
        .alert("New Playlist", isPresented: $namingNew) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { library.createPlaylist(named: newName) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.importTypes) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                importMessage = String(localized: "That file couldn't be read.")
                return
            }
            let summary = library.importPlaylists(from: data, fileName: url.lastPathComponent)
            importMessage = Self.describe(summary)
        }
        .alert("Import Playlist", isPresented: Binding(
            get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: importMessage ?? "")
        }
    }

    static func describe(_ summary: MusicLibrary.PlaylistImportSummary) -> String {
        if summary.playlists == 0 {
            return String(localized: "None of the songs in that file are in your Music library.")
        }
        var text = String(localized: "Imported \(summary.playlists) playlists with \(summary.songs) songs.")
        if summary.missing > 0 {
            text += " " + String(localized: "\(summary.missing) entries weren't found in your Music library.")
        }
        return text
    }
}

struct MusicPlaylistRow: View {
    let name: String
    let systemImage: String
    let count: Int
    let fromFile: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.pink.gradient))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text("^[\(count) song](inflect: true)")
                    if fromFile {
                        Label("From your music folder", systemImage: "folder")
                            .labelStyle(.titleAndIcon)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Playlist page

struct MusicPlaylistDetailView: View {
    let playlistID: String

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared
    @Environment(\.dismiss) private var dismiss

    @State private var renaming = false
    @State private var newName = ""
    @State private var message: String?
    @State private var saving = false

    var body: some View {
        if let playlist = library.playlist(id: playlistID) {
            let songs = library.tracks(in: playlist)
            List {
                MusicPlaylistHeader(name: playlist.name, tracks: songs,
                                    note: playlist.isEditable ? nil : String(localized: "From a playlist file in your music folder"))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                ForEach(Array(songs.enumerated()), id: \.offset) { offset, track in
                    Button {
                        player.play(songs, startAt: offset, shuffled: false)
                    } label: {
                        MusicSongRow(track: track, leading: .number(offset + 1),
                                     detail: [track.artist, track.album].compactMap { $0 }.joined(separator: " · "),
                                     isCurrent: player.currentTrack?.id == track.id)
                    }
                    .buttonStyle(.plain)
                    .musicTrackMenu([track])
                }
                .onDelete(perform: playlist.isEditable ? { library.removeTracks(at: $0, fromPlaylist: playlistID) } : nil)
                .onMove(perform: playlist.isEditable ? { library.moveTracks(from: $0, to: $1, inPlaylist: playlistID) } : nil)
            }
            .listStyle(.plain)
            .navigationTitle(Text(verbatim: playlist.name))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                if playlist.isEditable, !songs.isEmpty {
                    ToolbarItem(placement: .primaryAction) { EditButton() }
                }
                #endif
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        #if os(iOS)
                        MusicWatchSyncButton(key: MusicWatchSync.playlistKey(playlistID), title: playlist.name,
                                             tracks: songs)
                        #endif
                        if playlist.isEditable {
                            Button {
                                newName = playlist.name
                                renaming = true
                            } label: {
                                Label("Rename…", systemImage: "pencil")
                            }
                            Button {
                                save()
                            } label: {
                                Label("Save to Music Folder", systemImage: "square.and.arrow.up")
                            }
                            .disabled(songs.isEmpty || saving)
                            Button(role: .destructive) {
                                library.deletePlaylist(id: playlistID)
                                dismiss()
                            } label: {
                                Label("Delete Playlist", systemImage: "trash")
                            }
                        } else {
                            Button {
                                library.copyToMyPlaylists(playlist)
                                message = String(localized: "Copied. The copy can be edited.")
                            } label: {
                                Label("Copy to Edit", systemImage: "plus.square.on.square")
                            }
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            .alert("Rename Playlist", isPresented: $renaming) {
                TextField("Name", text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { library.renamePlaylist(id: playlistID, to: newName) }
            }
            .alert("Playlist", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: message ?? "")
            }
        } else {
            ContentUnavailableView("Playlist Not Found", systemImage: "music.note.list")
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                let location = try await library.saveToMusicFolder(playlistID: playlistID)
                message = String(localized: "Saved as \(location). Other players can open it there.")
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

struct MusicSmartPlaylistDetailView: View {
    let playlistID: String

    @ObservedObject private var library = MusicLibrary.shared
    @ObservedObject private var player = MusicPlayer.shared

    var body: some View {
        if let playlist = library.smartPlaylists.first(where: { $0.id == playlistID }) {
            List {
                MusicPlaylistHeader(name: playlist.name, tracks: playlist.tracks,
                                    note: String(localized: "Updates on its own"))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                ForEach(Array(playlist.tracks.enumerated()), id: \.offset) { offset, track in
                    Button {
                        player.play(playlist.tracks, startAt: offset, shuffled: false)
                    } label: {
                        MusicSongRow(track: track, leading: .number(offset + 1),
                                     detail: [track.artist, track.album].compactMap { $0 }.joined(separator: " · "),
                                     isCurrent: player.currentTrack?.id == track.id)
                    }
                    .buttonStyle(.plain)
                    .musicTrackMenu([track])
                }
            }
            .listStyle(.plain)
            .navigationTitle(Text(verbatim: playlist.name))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        } else {
            ContentUnavailableView("Nothing Here Yet", systemImage: "music.note.list",
                                   description: Text("This list fills in as you play music."))
        }
    }
}

private struct MusicPlaylistHeader: View {
    let name: String
    let tracks: [MusicTrack]
    let note: String?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note.list")
                .font(.system(size: 44, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 120, height: 120)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.pink.gradient))
                .shadow(color: .black.opacity(0.2), radius: 10, y: 5)
            Text(verbatim: name)
                .font(.title3.weight(.bold))
                .multilineTextAlignment(.center)
            Text(verbatim: summary)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let note {
                Text(verbatim: note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            MusicPlayButtons(tracks: tracks)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private var summary: String {
        var parts = [String(AttributedString(localized: "^[\(tracks.count) song](inflect: true)").characters)]
        let total = tracks.reduce(0) { $0 + ($1.duration ?? 0) }
        if total > 0 { parts.append(MusicText.time(total)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Add to Playlist

private struct MusicTrackMenu: ViewModifier {
    let tracks: [MusicTrack]

    func body(content: Content) -> some View {
        content.contextMenu {
            MusicAddToPlaylistMenu(tracks: tracks)
            Button {
                MusicPlayer.shared.play(tracks, startAt: 0, shuffled: false)
            } label: {
                Label("Play", systemImage: "play")
            }
        }
    }
}

extension View {
    /// Long-press / right-click menu for one or more songs.
    func musicTrackMenu(_ tracks: [MusicTrack]) -> some View { modifier(MusicTrackMenu(tracks: tracks)) }
}

/// "Add to Playlist ▸ (playlists…) / New Playlist" — usable in any menu.
struct MusicAddToPlaylistMenu: View {
    let tracks: [MusicTrack]

    @ObservedObject private var library = MusicLibrary.shared

    var body: some View {
        Menu {
            ForEach(library.playlists.filter(\.isEditable)) { playlist in
                Button {
                    library.add(tracks, toPlaylist: playlist.id)
                } label: {
                    Text(verbatim: playlist.name)
                }
            }
            if library.playlists.contains(where: \.isEditable) { Divider() }
            Button {
                library.createPlaylist(named: tracks.count == 1 ? tracks[0].title : (tracks.first?.album ?? ""),
                                       tracks: tracks)
            } label: {
                Label("New Playlist", systemImage: "plus")
            }
        } label: {
            Label("Add to Playlist", systemImage: "text.badge.plus")
        }
    }
}
