//
//  CarPlayMusicBrowser.swift
//  Enter Space
//
//  The Music tab on the car screen: Artists / Albums / Songs from the Music
//  library, and the standard CarPlay Now Playing screen for the song that is
//  playing. Unlike Theater video this is usable while driving.
//
//  Template depth is kept shallow on purpose (CarPlay allows five levels for
//  audio apps, the tab bar's root included): an artist opens straight onto
//  their songs grouped by album rather than onto a separate album list.
//

#if os(iOS)
import CarPlay
import Combine
import UIKit

@MainActor
final class CarPlayMusicBrowser {
    let rootTemplate: CPListTemplate

    private weak var interfaceController: CPInterfaceController?
    private let presentInfo: (String) -> Void
    private let onPlaybackStarted: () -> Void
    private var cancellables: Set<AnyCancellable> = []
    private var artworkTask: Task<Void, Never>?

    private var library: MusicLibrary { MusicLibrary.shared }

    init(interfaceController: CPInterfaceController,
         presentInfo: @escaping (String) -> Void,
         onPlaybackStarted: @escaping () -> Void) {
        self.interfaceController = interfaceController
        self.presentInfo = presentInfo
        self.onPlaybackStarted = onPlaybackStarted

        rootTemplate = CPListTemplate(title: "Music", sections: [])
        rootTemplate.tabTitle = "Music"
        rootTemplate.tabImage = UIImage(systemName: "music.note")
        rootTemplate.emptyViewTitleVariants = ["No Music Yet"]
        rootTemplate.emptyViewSubtitleVariants = ["Add a Music folder in Enter Space on your iPhone."]
        refreshRoot()

        library.$index
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshRoot() }
            .store(in: &cancellables)
        library.$playlists
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshRoot() }
            .store(in: &cancellables)
    }

    func disconnect() {
        cancellables.removeAll()
        artworkTask?.cancel()
        interfaceController = nil
    }

    // MARK: Root

    /// Lockdown locked or unlocked something.
    func lockStateChanged() {
        refreshRoot()
    }

    private func refreshRoot() {
        let index = library.index
        guard !index.isEmpty, !MediaLibraryLockdown.isLocked(.music) else {
            rootTemplate.updateSections([])
            return
        }
        let shuffle = CPListItem(text: "Shuffle All", detailText: nil,
                                 image: UIImage(systemName: "shuffle"))
        shuffle.handler = { [weak self] _, completion in
            Task { @MainActor in
                if let self {
                    let songs = self.library.index.songs
                    if !songs.isEmpty {
                        self.play(songs, at: Int.random(in: 0..<songs.count), shuffled: true)
                    }
                }
                completion()
            }
        }
        let artists = row("Artists", count: index.artists.count, symbol: "music.mic") { [weak self] in
            self?.showArtists()
        }
        let albums = row("Albums", count: index.albums.count, symbol: "square.stack") { [weak self] in
            guard let self else { return }
            self.showAlbums(self.library.index.albums, title: "Albums")
        }
        let songs = row("Songs", count: index.songs.count, symbol: "music.note.list") { [weak self] in
            self?.showSongs()
        }
        var items = [shuffle, artists, albums, songs]
        let playlistCount = library.playlists.count + library.smartPlaylists.count
        if playlistCount > 0 {
            items.append(row("Playlists", count: playlistCount, symbol: "music.note.list") { [weak self] in
                self?.showPlaylists()
            })
        }
        rootTemplate.updateSections([CPListSection(items: items)])
    }

    private func row(_ title: String, count: Int, symbol: String, action: @escaping () -> Void) -> CPListItem {
        let item = CPListItem(text: title, detailText: String(count), image: UIImage(systemName: symbol))
        item.accessoryType = .disclosureIndicator
        item.handler = { _, completion in
            Task { @MainActor in
                action()
                completion()
            }
        }
        return item
    }

    private func push(_ template: CPTemplate) {
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    // MARK: Lists

    private func showArtists() {
        let items: [CPListItem] = library.index.artists.prefix(CPListTemplate.maximumItemCount).map { artist in
            let item = CPListItem(text: artist.name, detailText: Self.songCount(artist.trackCount))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.showArtist(artist.id)
                    completion()
                }
            }
            return item
        }
        push(CPListTemplate(title: "Artists", sections: [CPListSection(items: items)]))
    }

    /// An artist's songs, one section per album.
    private func showArtist(_ id: String) {
        guard let artist = library.index.artist(id: id) else { return }
        let queue = artist.albums.flatMap(\.tracks)
        var remaining = CPListTemplate.maximumItemCount
        var sections: [CPListSection] = []
        var position = 0
        for album in artist.albums.prefix(CPListTemplate.maximumSectionCount) {
            let tracks = album.tracks.prefix(max(remaining, 0))
            remaining -= tracks.count
            let start = position
            let items: [CPListItem] = tracks.enumerated().map { offset, track in
                songItem(track, detail: nil, queue: queue, index: start + offset)
            }
            position += album.tracks.count
            if !items.isEmpty {
                sections.append(CPListSection(items: items, header: album.title, sectionIndexTitle: nil))
            }
            if remaining <= 0 { break }
        }
        push(CPListTemplate(title: artist.name, sections: sections))
    }

    private func showAlbums(_ albums: [MusicAlbum], title: String) {
        let shown = Array(albums.prefix(CPListTemplate.maximumItemCount))
        let items: [CPListItem] = shown.map { album in
            let item = CPListItem(text: album.title, detailText: album.artist,
                                  image: library.cachedArtwork(forAlbum: album.id).map { UIImage(cgImage: $0) }
                                      ?? UIImage(systemName: "square.stack"))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.showAlbum(album.id)
                    completion()
                }
            }
            return item
        }
        push(CPListTemplate(title: title, sections: [CPListSection(items: items)]))
        loadArtwork(for: shown, into: items)
    }

    /// Fills in covers one at a time; each uncached one costs a ranged read.
    private func loadArtwork(for albums: [MusicAlbum], into items: [CPListItem]) {
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            for (album, item) in zip(albums, items) {
                guard !Task.isCancelled, let self else { return }
                if self.library.cachedArtwork(forAlbum: album.id) != nil { continue }
                if let image = await self.library.artwork(for: album) {
                    item.setImage(UIImage(cgImage: image))
                }
            }
        }
    }

    private func showAlbum(_ id: String) {
        guard let album = library.index.album(id: id) else { return }
        let tracks = Array(album.tracks.prefix(CPListTemplate.maximumItemCount))
        let items: [CPListItem] = tracks.enumerated().map { offset, track in
            let number = track.trackNumber.map { "\($0). " } ?? ""
            let differs = track.artist.map {
                MusicLibraryGrouping.normalized($0) != MusicLibraryGrouping.normalized(album.artist)
            } ?? false
            return songItem(track, title: number + track.title, detail: differs ? track.artist : nil,
                            queue: album.tracks, index: offset)
        }
        push(CPListTemplate(title: album.title, sections: [CPListSection(items: items)]))
    }

    /// Automatic playlists first, then the user's.
    private func showPlaylists() {
        var remaining = CPListTemplate.maximumItemCount
        func rows(_ lists: [(name: String, tracks: [MusicTrack])]) -> [CPListItem] {
            let shown = lists.prefix(max(remaining, 0))
            remaining -= shown.count
            return shown.map { list in
                let item = CPListItem(text: list.name, detailText: Self.songCount(list.tracks.count))
                item.accessoryType = .disclosureIndicator
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        self?.showSongs(list.tracks, title: list.name)
                        completion()
                    }
                }
                return item
            }
        }
        var sections: [CPListSection] = []
        let automatic = rows(library.smartPlaylists.map { ($0.name, $0.tracks) })
        if !automatic.isEmpty {
            sections.append(CPListSection(items: automatic, header: "Automatic", sectionIndexTitle: nil))
        }
        let mine = rows(library.playlists.map { ($0.name, library.tracks(in: $0)) })
        if !mine.isEmpty {
            sections.append(CPListSection(items: mine, header: "Playlists", sectionIndexTitle: nil))
        }
        push(CPListTemplate(title: "Playlists", sections: sections))
    }

    private func showSongs(_ tracks: [MusicTrack], title: String) {
        let items: [CPListItem] = tracks.prefix(CPListTemplate.maximumItemCount).enumerated().map { offset, track in
            songItem(track, detail: track.artist, queue: tracks, index: offset)
        }
        push(CPListTemplate(title: title, sections: [CPListSection(items: items)]))
    }

    private func showSongs() {
        let songs = library.index.songs
        let items: [CPListItem] = songs.prefix(CPListTemplate.maximumItemCount).enumerated().map { offset, track in
            songItem(track, detail: track.artist, queue: songs, index: offset)
        }
        push(CPListTemplate(title: "Songs", sections: [CPListSection(items: items)]))
    }

    private func songItem(_ track: MusicTrack, title: String? = nil, detail: String?,
                          queue: [MusicTrack], index: Int) -> CPListItem {
        let item = CPListItem(text: title ?? track.title, detailText: detail)
        item.isPlaying = MusicPlayer.shared.currentTrack?.id == track.id
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                self?.play(queue, at: index, shuffled: false)
                completion()
            }
        }
        return item
    }

    private static func songCount(_ count: Int) -> String {
        count == 1 ? "1 song" : "\(count) songs"
    }

    // MARK: Playback

    /// Songs are streamed, and the secrets that needs cannot be read while the
    /// iPhone is locked. Starting a song therefore follows the same rule as a
    /// streamed Theater title: fine while the phone is unlocked, otherwise
    /// only inside the streaming window the owner opted into.
    private func streamingAllowed() -> Bool {
        if CarPlayStreamingAccess.isWindowOpen || CarPlayStreamingAccess.shared.isUnlocked { return true }
        return CarPlayStreamingAccess.shared.openWindowIfUnlocked()
    }

    private func play(_ tracks: [MusicTrack], at index: Int, shuffled: Bool) {
        guard streamingAllowed() else {
            presentInfo(CarPlayStreamingAccess.shared.isEnabled
                ? "Open Enter Space on your iPhone to start a streaming window"
                : "Streaming from CarPlay is off. Turn it on in Enter Space ▸ Settings ▸ CarPlay")
            return
        }
        MusicPlayer.shared.play(tracks, startAt: index, shuffled: shuffled)
        onPlaybackStarted()
        guard let interfaceController, !(interfaceController.topTemplate is CPNowPlayingTemplate) else { return }
        interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }
}
#endif
