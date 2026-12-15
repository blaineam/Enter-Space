//
//  TVSlideshowMusic.swift
//  EnterSpaceTV
//
//  What a Photos slideshow needs from the Music library, and nothing else:
//
//      TVSlideshowMusic.isAvailable            is there any music to offer
//      TVSlideshowMusic.selection              the saved choice (get / set)
//      TVSlideshowMusic.choices()              what to list in a picker
//      TVSlideshowMusicPicker(selection:)      a ready-made picker view
//      TVSlideshowMusic.start()                slideshow begins
//      TVSlideshowMusic.duck()                 a video starts playing
//      TVSlideshowMusic.restore()              the video ended
//      TVSlideshowMusic.stop()                 slideshow ends
//
//  `duck` takes the music to almost silent in under half a second; `restore`
//  brings it back over a couple of seconds. The song keeps playing meanwhile.
//  `stop` only silences music the slideshow itself started: a song the user
//  was already listening to carries on.
//

import Foundation
import MediaStream
import SwiftUI

/// What plays during a slideshow.
nonisolated enum TVSlideshowMusicSelection: Codable, Hashable, Sendable {
    /// No music; anything already playing is left alone.
    case off
    /// Every song in the library, shuffled.
    case shuffleLibrary
    /// One album, in order. The id is `MusicAlbum.id`.
    case album(id: String)
    /// Everything by one artist, shuffled. The id is `MusicArtist.id`.
    case artist(id: String)
}

/// One row of a slideshow music picker.
nonisolated struct TVSlideshowMusicChoice: Identifiable, Hashable, Sendable {
    var selection: TVSlideshowMusicSelection
    var title: String
    var subtitle: String?

    var id: TVSlideshowMusicSelection { selection }
}

@MainActor
enum TVSlideshowMusic {
    nonisolated private static let selectionKey = "tvSlideshowMusicSelection"
    private static let duckOwner = "slideshow"
    /// True while music started by `start` is the music playing.
    private static var startedQueue: [String]?

    /// True when the Music library has songs to offer.
    static var isAvailable: Bool { !MusicLibrary.shared.index.isEmpty }

    /// The saved choice. `.off` until the user picks something.
    static var selection: TVSlideshowMusicSelection {
        get { storedSelection(in: .standard) }
        set { store(newValue, in: .standard) }
    }

    /// Off, Shuffle All, then every album by title. Empty library: Off only.
    static func choices() -> [TVSlideshowMusicChoice] {
        choices(in: MusicLibrary.shared.index)
    }

    /// The name of a choice, for a settings row ("Music: Low Tide").
    static func title(for selection: TVSlideshowMusicSelection) -> String {
        title(for: selection, in: MusicLibrary.shared.index)
    }

    /// Starts the slideshow's music at full volume. Returns false when there
    /// is nothing to play (`.off`, an empty library, an album that is gone).
    /// If Music is already playing, it is left as it is and this returns true.
    /// `selection` nil means the saved choice.
    @discardableResult
    static func start(_ selection: TVSlideshowMusicSelection? = nil) -> Bool {
        let selection = selection ?? TVSlideshowMusic.selection
        TVMusicDucker.shared.restore(for: duckOwner)
        guard selection != .off else { return false }
        let player = MusicPlayer.shared
        if player.isActive, player.service.isPlaying { return true }
        let tracks = tracks(for: selection, in: MusicLibrary.shared.index)
        guard !tracks.isEmpty else { return false }
        if shuffles(selection) {
            player.playShuffled(tracks)
        } else {
            player.play(tracks, startAt: 0, shuffled: false)
        }
        startedQueue = tracks.map(\.id)
        return true
    }

    /// Ends the slideshow's music: full volume again, and paused if the
    /// slideshow was what started it.
    static func stop() {
        TVMusicDucker.shared.restore(for: duckOwner)
        defer { startedQueue = nil }
        guard let startedQueue, MusicPlayer.shared.queue.map(\.id) == startedQueue else { return }
        MusicPlayer.shared.pause()
    }

    /// Takes the music to almost silent (a slideshow video is playing).
    static func duck() { TVMusicDucker.shared.duck(for: duckOwner) }

    /// Brings the music back up gradually.
    static func restore() { TVMusicDucker.shared.restore(for: duckOwner) }

    // MARK: Rules (no shared state; unit-tested)

    nonisolated static func shuffles(_ selection: TVSlideshowMusicSelection) -> Bool {
        switch selection {
        case .shuffleLibrary, .artist: return true
        case .off, .album: return false
        }
    }

    nonisolated static func tracks(for selection: TVSlideshowMusicSelection,
                                   in index: MusicLibraryIndex) -> [MusicTrack] {
        switch selection {
        case .off: return []
        case .shuffleLibrary: return index.songs
        case .album(let id): return index.album(id: id)?.tracks ?? []
        case .artist(let id): return index.artist(id: id)?.albums.flatMap(\.tracks) ?? []
        }
    }

    nonisolated static func choices(in index: MusicLibraryIndex) -> [TVSlideshowMusicChoice] {
        var result = [TVSlideshowMusicChoice(selection: .off, title: String(localized: "Off"), subtitle: nil)]
        guard !index.isEmpty else { return result }
        result.append(TVSlideshowMusicChoice(
            selection: .shuffleLibrary, title: String(localized: "Shuffle All Songs"),
            subtitle: TVMusicLogic.songCount(index.songs.count)))
        for album in index.albums {
            result.append(TVSlideshowMusicChoice(
                selection: .album(id: album.id), title: album.title, subtitle: album.artist))
        }
        return result
    }

    nonisolated static func title(for selection: TVSlideshowMusicSelection,
                                  in index: MusicLibraryIndex) -> String {
        switch selection {
        case .off: return String(localized: "Off")
        case .shuffleLibrary: return String(localized: "Shuffle All Songs")
        case .album(let id): return index.album(id: id)?.title ?? String(localized: "Off")
        case .artist(let id): return index.artist(id: id)?.name ?? String(localized: "Off")
        }
    }

    nonisolated static func storedSelection(in defaults: UserDefaults) -> TVSlideshowMusicSelection {
        guard let data = defaults.data(forKey: selectionKey),
              let decoded = try? JSONDecoder().decode(TVSlideshowMusicSelection.self, from: data) else { return .off }
        return decoded
    }

    nonisolated static func store(_ selection: TVSlideshowMusicSelection, in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(selection) else { return }
        defaults.set(data, forKey: selectionKey)
    }
}

/// A list of the slideshow music choices. Selecting a row sets `selection`
/// and saves it as the default for next time.
struct TVSlideshowMusicPicker: View {
    @Binding var selection: TVSlideshowMusicSelection
    @ObservedObject private var library = MusicLibrary.shared

    var body: some View {
        List {
            ForEach(TVSlideshowMusic.choices(in: library.index)) { choice in
                Button {
                    selection = choice.selection
                    TVSlideshowMusic.selection = choice.selection
                } label: {
                    HStack(spacing: 20) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(choice.title)
                            if let subtitle = choice.subtitle {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if choice.selection == selection {
                            Image(systemName: "checkmark")
                                .accessibilityLabel(Text("Selected"))
                        }
                    }
                }
            }
        }
        .navigationTitle("Slideshow Music")
    }
}
