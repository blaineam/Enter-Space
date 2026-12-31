//
//  CarPlaySceneDelegate.swift
//  Enter Space
//
//  The CarPlay scene: a tab bar with Music (browse and play the Music library,
//  usable while driving — see CarPlayMusicBrowser) and Theater. Both run under
//  the CarPlay audio entitlement, which also covers video with an audio
//  component; Apple does not allow it to be combined with the video one.
//
//  Theater (iOS 26.4+): browse the library on the car screen and play it
//  while parked. The list
//  templates mirror the Theater shelves (Continue Watching, Recently Added,
//  Downloaded, …); selecting a title starts `CarPlayTheaterPlayer`, which
//  drives the same `TheaterPlayerModel` as the in-app player.
//
//  Whether the car can show video is a fixed property of the car
//  (`CPSessionConfiguration.supportsVideoPlayback`), not of being parked. In a
//  car that can, a title plays on the car screen (the car itself blanks the
//  picture while moving). In a car that cannot, the title plays as sound only
//  — listening to it — rather than telling the driver to park for a picture
//  that will never appear.
//

#if os(iOS)
import AVFoundation
import CarPlay
import Combine
import UIKit

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate,
                                  CPSessionConfigurationDelegate {

    private var interfaceController: CPInterfaceController?
    private var sessionConfiguration: CPSessionConfiguration?
    private var rootTemplate: CPListTemplate?
    private var musicBrowser: CarPlayMusicBrowser?
    private var trackPickerTemplate: CPListTemplate?
    private var cancellables: Set<AnyCancellable> = []

    // MARK: - Scene lifecycle

    nonisolated func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        MainActor.assumeIsolated {
            self.interfaceController = interfaceController
            // Theater and Music are paid.
            if FreeAccess.isFree {
                let locked = CPListTemplate(title: "Enter Space", sections: [])
                locked.emptyViewTitleVariants = [String(localized: "Paid Feature")]
                locked.emptyViewSubtitleVariants = [String(localized: "Theater and Music are part of a paid plan.")]
                interfaceController.setRootTemplate(locked, animated: false, completion: nil)
                return
            }
            CarPlayStreamingAccess.shared.openWindowIfUnlocked()
            let configuration = CPSessionConfiguration(delegate: self)
            self.sessionConfiguration = configuration

            let root = CPListTemplate(title: "Theater", sections: self.sections(from: TheaterLibrary.shared.shelves))
            root.emptyViewTitleVariants = ["No Library Yet"]
            root.emptyViewSubtitleVariants = ["Add a Theater source in Enter Space on your iPhone."]
            root.tabTitle = "Theater"
            root.tabImage = UIImage(systemName: "popcorn")
            self.rootTemplate = root

            let music = CarPlayMusicBrowser(
                interfaceController: interfaceController,
                presentInfo: { [weak self] message in self?.presentInfo(message) },
                onPlaybackStarted: { [weak self] in self?.useMusicNowPlayingButtons() })
            self.musicBrowser = music
            interfaceController.setRootTemplate(
                CPTabBarTemplate(templates: [music.rootTemplate, root]), animated: false, completion: nil)

            if MusicPlayer.shared.isActive {
                self.useMusicNowPlayingButtons()
            } else {
                self.useTheaterNowPlayingButtons()
            }

            // Locking and unlocking redraw both tabs, from their top level.
            NotificationCenter.default.publisher(for: .remoteLockdownEnforced)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, let root = self.rootTemplate else { return }
                    if MediaLibraryLockdown.isLocked(.theater) || MediaLibraryLockdown.isLocked(.music) {
                        self.interfaceController?.popToRootTemplate(animated: false, completion: nil)
                    }
                    root.updateSections(self.sections(from: self.latestShelves))
                    self.musicBrowser?.lockStateChanged()
                }
                .store(in: &self.cancellables)

            TheaterLibrary.shared.$shelves
                .receive(on: DispatchQueue.main)
                .sink { [weak self] shelves in
                    guard let self, let root = self.rootTemplate else { return }
                    root.updateSections(self.sections(from: shelves))
                }
                .store(in: &self.cancellables)
        }
    }

    nonisolated func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        MainActor.assumeIsolated {
            self.cancellables.removeAll()
            self.musicBrowser?.disconnect()
            self.musicBrowser = nil
            self.rootTemplate = nil
            self.interfaceController = nil
            self.sessionConfiguration = nil
            CarPlayTheaterPlayer.shared.stop()
        }
    }

    // MARK: - Library → templates

    private var videoSupported: Bool {
        if #available(iOS 26.4, *) { return sessionConfiguration?.supportsVideoPlayback ?? false }
        return false
    }

    /// Poster art by entry id, decoded at card size. Filled in the background;
    /// cards show a monogram until their poster lands.
    private var posters: [String: UIImage] = [:]
    private var posterTasks: [String: Task<Void, Never>] = [:]
    private var refreshTask: Task<Void, Never>?
    private var latestShelves: [TheaterShelf] = []

    private static let cardCount = 8

    private func sections(from shelves: [TheaterShelf]) -> [CPListSection] {
        latestShelves = shelves
        // Locked storage in the library locks it on the car screen too.
        if MediaLibraryLockdown.isLocked(.theater) { return [] }
        return shelves
            .filter { !$0.entries.isEmpty }
            .prefix(CPListTemplate.maximumSectionCount)
            .map { shelf in
                let entries = Array(shelf.entries.prefix(min(Self.cardCount, CPMaximumNumberOfGridImages)))
                entries.forEach(loadPoster(for:))
                let cards = entries.map(card(for:))
                let row = CPListImageRowItem(text: shelf.title, cardElements: cards, allowsMultipleLines: false)
                row.listImageRowHandler = { [weak self] _, index, completion in
                    Task { @MainActor in
                        if entries.indices.contains(index) { self?.select(entries[index]) }
                        completion()
                    }
                }
                return CPListSection(items: [row])
            }
    }

    private func card(for entry: TheaterEntry) -> CPListImageRowItemCardElement {
        var detail: [String] = []
        if entry.kind == .show { detail.append("Series") }
        if let year = entry.year { detail.append(String(year)) }
        let image = posters[entry.id] ?? Self.monogram(for: entry.title)
        return CPListImageRowItemCardElement(
            image: image, showsImageFullHeight: true, title: entry.title,
            subtitle: detail.isEmpty ? nil : detail.joined(separator: " · "), tintColor: nil)
    }

    // MARK: - Posters

    private func loadPoster(for entry: TheaterEntry) {
        guard posters[entry.id] == nil, posterTasks[entry.id] == nil,
              let path = entry.posterPath else { return }
        let library = TheaterLibrary.shared
        posterTasks[entry.id] = Task { [weak self] in
            var cg = await library.artworkCache.cgImage(forPath: path, size: .w342)
            if cg == nil {
                _ = try? await library.artworkCache.fetch(path: path, size: .w342,
                                                          transport: library.transport)
                cg = await library.artworkCache.cgImage(forPath: path, size: .w342)
            }
            guard let cg, let self else { return }
            self.posters[entry.id] = Self.fitted(UIImage(cgImage: cg))
            self.scheduleRefresh()
        }
    }

    /// Posters arrive one by one; coalesce them into a single template update.
    private func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let self, let root = self.rootTemplate else { return }
            root.updateSections(self.sections(from: self.latestShelves))
        }
    }

    private static func fitted(_ image: UIImage) -> UIImage {
        let max = CPListImageRowItemCardElement.maximumFullHeightImageSize
        let scale = min(max.width / image.size.width, max.height / image.size.height, 1)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        return UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// Placeholder poster: dark gradient with the title's first letter.
    private static func monogram(for title: String) -> UIImage {
        let size = CPListImageRowItemCardElement.maximumFullHeightImageSize
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let colors = [UIColor(white: 0.22, alpha: 1).cgColor, UIColor(white: 0.1, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil) {
                ctx.cgContext.drawLinearGradient(gradient, start: .zero,
                                                 end: CGPoint(x: 0, y: size.height), options: [])
            }
            let letter = String(title.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: size.height * 0.35, weight: .bold),
                .foregroundColor: UIColor(white: 1, alpha: 0.5),
            ]
            let textSize = (letter as NSString).size(withAttributes: attrs)
            (letter as NSString).draw(at: CGPoint(x: (size.width - textSize.width) / 2,
                                                  y: (size.height - textSize.height) / 2),
                                      withAttributes: attrs)
        }
    }

    private func applyPlayback(to item: CPListItem) {
        guard #available(iOS 26.4, *), videoSupported else { return }
        item.playbackConfiguration = CPPlaybackConfiguration(
            preferredPresentation: .video, playbackAction: .play,
            elapsedTime: .zero, duration: .zero)
    }

    // MARK: - Now Playing buttons

    /// Audio / subtitle picker on the Now Playing screen: the car's own video
    /// player doesn't offer track menus for our titles.
    private func useTheaterNowPlayingButtons() {
        let glyph = UIImage(systemName: "captions.bubble")?
            .withTintColor(.black, renderingMode: .alwaysOriginal) ?? UIImage()
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([
            CPNowPlayingImageButton(image: glyph) { [weak self] _ in
                Task { @MainActor in self?.showTrackPicker() }
            }
        ])
    }

    /// Shuffle and repeat while a Music library song is playing.
    private func useMusicNowPlayingButtons() {
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([
            CPNowPlayingShuffleButton { _ in
                Task { @MainActor in MusicPlayer.shared.toggleShuffle() }
            },
            CPNowPlayingRepeatButton { _ in
                Task { @MainActor in MusicPlayer.shared.cycleRepeat() }
            },
        ])
    }

    // MARK: - Audio & subtitles

    private func showTrackPicker() {
        guard let model = CarPlayTheaterPlayer.shared.model, let player = model.player else {
            presentInfo("Nothing is playing")
            return
        }
        Task { @MainActor in
            let source = CarPlayTheaterPlayer.shared.currentSelectingSource
            let audio = await source?.audioTrackSummaries() ?? []
            let current = await source?.currentAudioIndex() ?? 0
            let template = CPListTemplate(title: "Audio & Subtitles",
                                          sections: self.trackSections(model: model, player: player, audio: audio, currentAudio: current))
            self.interfaceController?.pushTemplate(template, animated: true, completion: nil)
            self.trackPickerTemplate = template
        }
    }

    private func trackSections(model: TheaterPlayerModel, player: AVPlayer,
                               audio: [CarPlayAudioSelectingSource.TrackSummary],
                               currentAudio: Int) -> [CPListSection] {
        let applier = model.preferenceApplier
        var sections: [CPListSection] = []

        // Audio rows come from the FILE's own tracks, not the phone player: the
        // car decodes the file itself, and the phone player resets on reload.
        let audioItems: [CPListItem] = audio.count < 2
            ? [CPListItem(text: "Only one audio track", detailText: nil)]
            : audio.enumerated().map { index, track in
                let item = CPListItem(text: track.language ?? "Audio \(index + 1)",
                                      detailText: index == currentAudio ? "Selected" : nil)
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        CarPlayTheaterPlayer.note("audio pick #\(index) of \(audio.count) (was #\(currentAudio))")
                        CarPlayTheaterPlayer.shared.selectAudioTrackForCar(index)
                        // Restart the item so the car re-reads the file with the choice applied.
                        model.reloadCurrentApplyingPreferences()
                        self?.refreshTrackPicker(model: model, player: player)
                        completion()
                    }
                }
                return item
            }
        sections.append(CPListSection(items: audioItems, header: "Audio", sectionIndexTitle: nil))

        let legible = applier.legibleMenuOptions(player: player)
        if legible.count > 1 {
            let items: [CPListItem] = legible.map { option in
                let item = CPListItem(text: option.title, detailText: option.isCurrent ? "Selected" : nil)
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        applier.userPickLegible(index: option.index, player: player)
                        self?.refreshTrackPicker(model: model, player: player)
                        completion()
                    }
                }
                return item
            }
            sections.append(CPListSection(items: items, header: "Subtitles", sectionIndexTitle: nil))
        } else {
            sections.append(CPListSection(items: [CPListItem(text: "No subtitles", detailText: nil)],
                                          header: "Subtitles", sectionIndexTitle: nil))
        }
        return sections
    }

    /// Re-read the selection after a pick (the player applies it asynchronously).
    private func refreshTrackPicker(model: TheaterPlayerModel, player: AVPlayer) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let source = CarPlayTheaterPlayer.shared.currentSelectingSource
            let audio = await source?.audioTrackSummaries() ?? []
            let current = await source?.currentAudioIndex() ?? 0
            self.trackPickerTemplate?.updateSections(self.trackSections(model: model, player: player, audio: audio, currentAudio: current))
        }
    }

    private func presentInfo(_ title: String) {
        let ok = CPAlertAction(title: "OK", style: .default) { [weak self] _ in
            self?.interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        interfaceController?.presentTemplate(CPAlertTemplate(titleVariants: [title], actions: [ok]),
                                             animated: true, completion: nil)
    }

    // MARK: - Selection

    private func select(_ entry: TheaterEntry) {
        switch entry.kind {
        case .movie:
            guard let item = TheaterPlayItem.movie(from: entry) else { return }
            start(queue: [item], startIndex: 0, posterPath: entry.posterPath)
        case .show:
            showEpisodes(of: entry)
        }
    }

    private func showEpisodes(of entry: TheaterEntry) {
        let queue = theaterEpisodeQueue(for: entry)
        guard !queue.isEmpty else { return }
        let resume = TheaterLibrary.shared.resumeIndex(in: queue)

        let bySeason = Dictionary(grouping: queue.indices, by: { queue[$0].season ?? -1 })
        let seasons = bySeason.keys.sorted { lhs, rhs in
            // Specials (0) and unnumbered (-1) last, like the play-queue order.
            func rank(_ s: Int) -> Int { s <= 0 ? Int.max - (s == 0 ? 1 : 0) : s }
            return rank(lhs) < rank(rhs)
        }
        var remaining = CPListTemplate.maximumItemCount
        var sections: [CPListSection] = []
        for season in seasons.prefix(CPListTemplate.maximumSectionCount) {
            let indices = (bySeason[season] ?? []).prefix(remaining)
            remaining -= indices.count
            let items: [CPListItem] = indices.map { index in
                let play = queue[index]
                let label = play.episode.map { "Episode \($0)" } ?? "Episode"
                let record = TheaterWatchStore.shared.record(for: play.watchIDs)
                // A watched episode starts from its beginning, so it is "next", not "resume".
                let detail = index == resume ? (record == nil || record?.finished == true ? "Up next" : "Resume") : (record?.finished == true ? "Watched" : nil)
                let row = CPListItem(text: label, detailText: detail)
                if let record, !record.finished { row.playbackProgress = CGFloat(min(max(record.progressFraction, 0), 1)) }
                row.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        self?.start(queue: queue, startIndex: index, posterPath: entry.posterPath)
                        completion()
                    }
                }
                return row
            }
            let header = season > 0 ? "Season \(season)" : (season == 0 ? "Specials" : "Episodes")
            sections.append(CPListSection(items: items, header: header, sectionIndexTitle: nil))
            if remaining <= 0 { break }
        }
        let template = CPListTemplate(title: entry.title, sections: sections)
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func start(queue: [TheaterPlayItem], startIndex: Int, posterPath: String?) {
        let audioOnly = !videoSupported
        let id = queue[startIndex].id
        let queued = queue[startIndex]
        Task { @MainActor in
            let isOffline = await TheaterOfflineMedia.storedHandle(remote: queued.remote, path: queued.fullPath) != nil
            if !isOffline && !CarPlayStreamingAccess.isWindowOpen {
                if CarPlayStreamingAccess.shared.openWindowIfUnlocked() == false {
                    self.presentInfo(CarPlayStreamingAccess.shared.isEnabled
                        ? "Open Enter Space on your iPhone to start a streaming window, or download this title"
                        : "Streaming from CarPlay is off. Turn it on in Enter Space ▸ Settings ▸ CarPlay, or download this title")
                    return
                }
            }
            self.beginPlayback(queue: queue, startIndex: startIndex, id: id, posterPath: posterPath,
                               audioOnly: audioOnly)
        }
    }

    private func beginPlayback(queue: [TheaterPlayItem], startIndex: Int, id: String, posterPath: String?,
                               audioOnly: Bool) {
        let resumeAt = TheaterWatchStore.shared.promptResumePosition(for: queue[startIndex].watchIDs)
        // The CarPlay system can re-send a selection; don't restart what is already loading.
        if let current = CarPlayTheaterPlayer.shared.model?.currentItem, current.id == id { return }
        // One thing plays at a time: the video takes over from a playing song.
        MusicPlayer.shared.pause()
        useTheaterNowPlayingButtons()
        CarPlayTheaterPlayer.shared.play(queue: queue, startIndex: startIndex, startAt: resumeAt,
                                         posterPath: posterPath, audioOnly: audioOnly)
        // A video-capable car brings up its own player. Sound-only playback
        // has no such screen, so show Now Playing like any other audio.
        if audioOnly, let interfaceController, !(interfaceController.topTemplate is CPNowPlayingTemplate) {
            interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
        }
    }

    // MARK: - CPSessionConfigurationDelegate

    nonisolated func sessionConfiguration(_ sessionConfiguration: CPSessionConfiguration,
                                          limitedUserInterfacesChanged limitedUserInterfaces: CPLimitableUserInterface) {
        MainActor.assumeIsolated {
            // Video no longer possible → stop a video session (a sound-only one
            // carries on); rebuild so playback badges follow support.
            if !self.videoSupported, !CarPlayTheaterPlayer.shared.isAudioOnly {
                CarPlayTheaterPlayer.shared.stop()
            }
            if let root = self.rootTemplate {
                root.updateSections(self.sections(from: TheaterLibrary.shared.shelves))
            }
        }
    }
}
#endif
