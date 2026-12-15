//
//  MusicWatchSync.swift
//  Enter Space
//
//  "Sync to Watch" from inside Music: an artist, an album or a playlist.
//  Each is a list of songs rather than a folder, so only those songs are
//  kept offline and sent to the watch (WatchSyncManager.syncMusicToWatch).
//

import SwiftUI

/// What Music can put on the watch, and the songs behind each.
enum MusicWatchSync {
    static func artistKey(_ id: String) -> String { "artist:" + id }
    static func albumKey(_ id: String) -> String { "album:" + id }
    static func playlistKey(_ id: String) -> String { "playlist:" + id }

    /// Splits a key into its kind and the artist / album / playlist id.
    static func parse(_ key: String) -> (kind: String, id: String)? {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        return (String(key[..<colon]), String(key[key.index(after: colon)...]))
    }

    static func files(_ tracks: [MusicTrack]) -> [(remote: String, path: String)] {
        tracks.map { (remote: $0.remote, path: $0.path) }
    }

    /// The name and songs of a key in the library as it is now. Nil while the
    /// library is empty (not loaded yet) or when the item no longer exists.
    @MainActor
    static func resolve(key: String) -> (title: String, files: [(remote: String, path: String)])? {
        let library = MusicLibrary.shared
        guard !library.index.isEmpty, let parsed = parse(key) else { return nil }
        switch parsed.kind {
        case "artist":
            guard let artist = library.index.artist(id: parsed.id) else { return nil }
            return (artist.name, files(artist.albums.flatMap(\.tracks)))
        case "album":
            guard let album = library.index.album(id: parsed.id) else { return nil }
            return (album.title, files(album.tracks))
        case "playlist":
            guard let playlist = library.playlist(id: parsed.id) else { return nil }
            return (playlist.name, files(library.tracks(in: playlist)))
        default:
            return nil
        }
    }
}

#if os(iOS)
/// The artist, album or playlist a Sync to Watch sheet is open for.
struct MusicWatchSyncTarget: Identifiable {
    let key: String
    let title: String
    let tracks: [MusicTrack]
    var id: String { key }
}

/// Holds the open watch sheet for the whole Music screen. The sheet hangs off
/// the Music root, not the artist / album / playlist screen that opened it,
/// so nothing that screen does (a library refresh, going back) can close it.
@MainActor
final class MusicWatchSyncPresenter: ObservableObject {
    static let shared = MusicWatchSyncPresenter()
    @Published var target: MusicWatchSyncTarget?
}

/// A menu row that opens the watch sheet for an artist, an album or a
/// playlist: to start syncing it, or to see how far a sync has got.
struct MusicWatchSyncButton: View {
    let key: String
    let title: String
    let tracks: [MusicTrack]

    @ObservedObject private var watch = WatchSyncManager.shared

    var body: some View {
        let synced = watch.isMusicSelected(key)
        Button {
            MusicWatchSyncPresenter.shared.target = MusicWatchSyncTarget(key: key, title: title, tracks: tracks)
        } label: {
            if synced {
                Label("Watch Sync Status", systemImage: "applewatch.radiowaves.left.and.right")
            } else {
                Label("Sync to Watch", systemImage: "applewatch")
            }
        }
        .disabled(tracks.isEmpty && !synced)
    }
}

private struct MusicWatchSyncHost: ViewModifier {
    @ObservedObject private var presenter = MusicWatchSyncPresenter.shared

    func body(content: Content) -> some View {
        content.sheet(item: $presenter.target) { MusicWatchSyncSheet(target: $0) }
    }
}

extension View {
    /// Once, on the Music root: presents the watch sheet for any screen below.
    func musicWatchSyncHost() -> some View { modifier(MusicWatchSyncHost()) }
}

/// Before syncing: what goes to the watch and at which quality. Once it is
/// synced the same sheet stays up and shows, song by song, how far it has
/// got, so starting a sync is never followed by silence.
private struct MusicWatchSyncSheet: View {
    let target: MusicWatchSyncTarget

    @State private var quality: WatchSyncQuality = .balanced
    /// Start Syncing was tapped and nothing was saved: say why.
    @State private var startFailed = false
    @ObservedObject private var watch = WatchSyncManager.shared
    @ObservedObject private var offline = OfflinePinManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if watch.isMusicSelected(target.key) {
                    progress
                } else {
                    confirm
                }
            }
            .navigationTitle("Sync to Watch")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var confirm: some View {
        Form {
            Section {
                Text(verbatim: target.title).font(.headline)
                Text("^[\(target.tracks.count) song](inflect: true)")
                    .foregroundColor(.secondary)
            } footer: {
                Text("Only these songs are kept offline on this iPhone, re-encoded for the watch, encrypted, and delivered through your private iCloud.")
            }
            Section("Quality") {
                Picker("Quality", selection: $quality) {
                    ForEach(WatchSyncQuality.allCases) { tier in
                        Text(tier.displayName).tag(tier)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if startFailed {
                Section {
                    Label {
                        Text(verbatim: watch.lastErrorMessage ?? offline.lastPinError
                             ?? String(localized: "The sync could not be started. Try again."))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .foregroundColor(.red)
                    .font(.footnote)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Start Syncing") {
                    // The sheet stays open and turns into the progress view.
                    watch.syncMusicToWatch(
                        key: target.key, title: target.title,
                        files: MusicWatchSync.files(target.tracks), quality: quality)
                    startFailed = !watch.isMusicSelected(target.key)
                }
            }
        }
    }

    /// The watch app is absent (or no watch is paired), so nothing can arrive.
    private var watchAppMissing: Bool {
        watch.watchLinkStatus == "watch app not installed" || watch.watchLinkStatus == "no watch paired"
    }

    /// The songs being synced, named from the library where it knows them
    /// and from the file name otherwise (the library may still be loading).
    private func songRows(states: [String: WatchSyncManager.MusicFileState]) -> [(key: String, title: String, itemID: String)] {
        var titles: [String: String] = [:]
        for track in target.tracks {
            titles[WatchSyncManager.musicFileKey(remote: track.remote, path: track.path)] = track.title
        }
        return watch.musicFiles(key: target.key).map { file in
            let key = WatchSyncManager.musicFileKey(remote: file.remote, path: file.path)
            let name = ((file.path as NSString).lastPathComponent as NSString).deletingPathExtension
            return (key, titles[key] ?? name, WatchManifestEntry.itemID(remote: file.remote, path: file.path))
        }
    }

    private var progress: some View {
        // The download half is not all published state, so look once a second.
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let status = watch.musicStatus(key: target.key) ?? .init()
            let states = watch.musicFileStates(key: target.key)
            let waitingForWiFi = states.values.contains(.waitingForWiFi)
            let paused = states.values.contains(.paused)
            Form {
                Section {
                    Text(verbatim: target.title).font(.headline)
                    ProgressView(value: status.fraction)
                        .accessibilityIdentifier("music.watchSync.progress")
                    MusicWatchSyncStep(
                        title: "Downloading to this iPhone", systemImage: "arrow.down.circle",
                        done: status.downloaded, total: status.total,
                        active: status.stage == .downloading && !waitingForWiFi && !paused)
                    MusicWatchSyncStep(
                        title: "Preparing for Apple Watch", systemImage: "wand.and.sparkles",
                        done: status.onWatch, total: status.total,
                        active: watch.isSyncing && status.onWatch < status.downloaded)
                    if let received = status.received {
                        // The watch's own count of what it holds.
                        MusicWatchSyncStep(
                            title: "Received by Apple Watch", systemImage: "applewatch",
                            done: received, total: status.total,
                            active: status.stage == .waitingForWatch)
                        if status.stage == .done {
                            Label("On your Apple Watch", systemImage: "checkmark.circle.fill")
                                .foregroundColor(.green)
                        }
                    } else if status.stage == .done {
                        // Prepared, but this watch app has not said what it has.
                        Label("Ready for your Apple Watch. Open Enter Space on the watch to receive it.",
                              systemImage: "applewatch.radiowaves.left.and.right")
                            .foregroundColor(.secondary)
                            .font(.footnote)
                    }
                    if watchAppMissing {
                        Label("Enter Space is not installed on your Apple Watch. Install it from the Watch app on this iPhone.",
                              systemImage: "exclamationmark.applewatch")
                            .foregroundColor(.orange)
                            .font(.footnote)
                    }
                    if waitingForWiFi {
                        Label("Waiting for Wi-Fi. Songs download for the watch on Wi-Fi only.", systemImage: "wifi.exclamationmark")
                            .foregroundColor(.orange)
                            .font(.footnote)
                    }
                    if paused {
                        Label("Offline downloads are paused. Turn Sync Offline Folders back on in Settings.", systemImage: "pause.circle")
                            .foregroundColor(.orange)
                            .font(.footnote)
                    }
                    if status.downloadFailed > 0 {
                        Label("Some songs could not be downloaded. Check the connection; they are tried again on the next sync.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundColor(.orange)
                            .font(.footnote)
                    }
                    if let error = status.error {
                        Label { Text(verbatim: error) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .foregroundColor(.red)
                            .font(.footnote)
                    }
                } footer: {
                    if status.stage != .done || status.received == nil {
                        Text("You can close this. Syncing carries on in the background, and the watch picks the songs up when it is nearby or through iCloud.")
                    }
                }
                let songs = songRows(states: states)
                if !songs.isEmpty {
                    Section("Songs") {
                        ForEach(songs, id: \.key) { song in
                            MusicWatchSyncSongRow(
                                title: song.title, state: states[song.key],
                                onWatch: watch.watchHeldItems?.contains(song.itemID) ?? false)
                        }
                    }
                }
                Section {
                    Button(role: .destructive) {
                        watch.removeMusicFromWatch(key: target.key)
                        dismiss()
                    } label: {
                        Label("Remove from Watch", systemImage: "applewatch.slash")
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

private struct MusicWatchSyncStep: View {
    let title: LocalizedStringKey
    let systemImage: String
    let done: Int
    let total: Int
    let active: Bool

    var body: some View {
        HStack {
            Label(title, systemImage: done >= total && total > 0 ? "checkmark.circle" : systemImage)
            Spacer()
            if active { ProgressView().controlSize(.small) }
            Text("\(done) of \(total)")
                .foregroundColor(.secondary)
                .monospacedDigit()
        }
    }
}

/// One song in the live list: where it is right now.
private struct MusicWatchSyncSongRow: View {
    let title: String
    let state: WatchSyncManager.MusicFileState?
    /// The watch itself reports holding this song.
    let onWatch: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text(verbatim: title).lineLimit(1)
            Spacer(minLength: 8)
            if onWatch {
                Image(systemName: "applewatch").foregroundColor(.green)
                    .accessibilityLabel("On your Apple Watch")
            } else {
                switch state {
                case .onPhone:
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                        .accessibilityLabel("Downloaded")
                case .downloading:
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Downloading")
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        .accessibilityLabel("Failed")
                case .waitingForWiFi:
                    Image(systemName: "wifi.exclamationmark").foregroundColor(.orange)
                        .accessibilityLabel("Waiting for Wi-Fi")
                case .paused:
                    Image(systemName: "pause.circle").foregroundColor(.orange)
                        .accessibilityLabel("Paused")
                case .waiting, .none:
                    Image(systemName: "clock").foregroundColor(.secondary)
                        .accessibilityLabel("Waiting")
                }
            }
        }
    }
}
#endif
