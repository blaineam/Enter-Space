//
//  CarPlayTheaterPlayer.swift
//  Enter Space
//
//  Owns the Theater playback session started from CarPlay (iOS 26.4+ CarPlay
//  video, parked only). It drives the SAME `TheaterPlayerModel` the in-app
//  player uses — streaming/offline source selection, resume, watch-store
//  progress, binge auto-advance — and publishes Now Playing + remote commands
//  so the car (and Control Center) can control it.
//

#if os(iOS)
import AVFoundation
import UIKit
import Combine
import Foundation
import MediaPlayer
import os

@MainActor
final class CarPlayTheaterPlayer {

    nonisolated private static let log = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "CarPlay")

    nonisolated static func note(_ message: String) {
        log.notice("\(message)")
    }

    static let shared = CarPlayTheaterPlayer()

    private(set) var model: TheaterPlayerModel?
    private var infoTimer: Timer?
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var diagnostics: [NSKeyValueObservation] = []
    /// 2×2 pt AVPlayerLayer host in the phone window. CarPlay video leaves the
    /// phone over AirPlay external playback, which needs the player attached
    /// to a video layer, the same as an AirPlay-capable in-app player.
    private var layerHost: CarPlayPlayerLayerView?

    private var activePlayer: AVPlayer? { model?.player }

    /// Cover art shown on the car's Now Playing screen.
    private var artwork: MPMediaItemArtwork?

    /// Wraps the source of the item now playing, so an audio pick can change
    /// which track the served file presents to the car.
    fileprivate(set) var currentSelectingSource: CarPlayAudioSelectingSource?

    /// The streaming window closed: end playback if it is a streamed title.
    func stopStreamedPlaybackIfAny() {
        guard isActive else { return }
        if let source = currentSelectingSource, source.isStreamed { stop() }
    }

    /// The audio track chosen per item. A reload builds a NEW source wrapper
    /// for the same item, so the choice has to outlive any one wrapper.
    private var audioChoiceByItem: [String: Int] = [:]

    func selectAudioTrackForCar(_ index: Int) {
        if let id = model?.currentItem?.id { audioChoiceByItem[id] = index }
        currentSelectingSource?.selectAudioTrack(index)
    }

    private init() {}

    var isActive: Bool { model != nil }

    /// True while a title plays as sound only: the car has no video support,
    /// so the phone plays it and the car hears it like any other audio.
    private(set) var isAudioOnly = false

    /// A queue item as an AVPlayerItem whose URL is served BY THE PHONE, at its
    /// CarPlay-link address. The car fetches AirPlay video URLs itself, so
    /// loopback (rclone) and encrypted local files can't be handed over
    /// directly. nil falls back to the normal sources (phone-only playback).
    @MainActor
    private static func phoneServedItem(for item: TheaterPlayItem) async -> AVPlayerItem? {
        let ext = (item.fullPath as NSString).pathExtension.lowercased()
        let contentType = ext == "mov" ? "video/quicktime" : (ext == "m4v" ? "video/x-m4v" : "video/mp4")
        let source: CarPlayRangeSource
        if let stored = await TheaterOfflineMedia.storedHandle(remote: item.remote, path: item.fullPath) {
            source = CarPlayOfflineRangeSource(store: stored.store, id: stored.id, contentType: contentType)
            note("source: offline blob \(stored.id)")
        } else if CarPlayStreamingAccess.isWindowOpen, await rcServerReady(),
                  let url = TheaterPlayerModel.buildHTTPSURL(remote: item.remote, path: item.fullPath) {
            source = CarPlayRCRangeSource(url: url, authorization: TheaterPlayerModel.authHeader(),
                                          contentType: contentType)
            note("source: rclone stream")
        } else {
            note("source: none available")
            return nil
        }
        let id = String(item.id.unicodeScalars.map { $0.properties.isAlphabetic || $0.properties.numericType != nil ? Character($0) : "-" })
        let selecting = CarPlayAudioSelectingSource(inner: source)
        selecting.selectAudioTrack(shared.audioChoiceByItem[item.id])
        shared.currentSelectingSource = selecting
        guard let url = await CarPlayMediaServer.shared.url(for: selecting, id: id, fileExtension: ext) else {
            note("media server unavailable (no CarPlay link address)")
            return nil
        }
        note("serving to car at \(url.host ?? "?"):\(url.port ?? 0)")
        return AVPlayerItem(url: url)
    }

    /// CarPlay can launch the app with no phone UI, so nothing else has started
    /// the local rclone server that streamed titles come from. `ensureServerRunning`
    /// kicks off the start but only waits one second; starting takes longer, so
    /// wait here for it to answer — never call it again, which would restart it.
    @MainActor
    private static func rcServerReady() async -> Bool {
        let started = Date()
        let rclone = Rclone.getInstance()
        let url = await rclone.getRcUrl()
        note("rclone: appState=\(UIApplication.shared.applicationState.rawValue) protectedData=\(UIApplication.shared.isProtectedDataAvailable) passwordEmpty=\(rclone.sharedPassword.isEmpty) url=\(url.absoluteString) httpsPort=\(rclone.httpsPort)")
        if await rclone.ensureServerRunning() {
            note("rclone server up after \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            return true
        }
        note("rclone: ensureServerRunning=false, now url=\((await rclone.getRcUrl()).absoluteString)")
        for attempt in 1...30 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let (up, detail) = await rcServerResponds()
            if up {
                note("rclone server up after \(Int(Date().timeIntervalSince(started) * 1000)) ms (waited)")
                return true
            }
            if attempt == 1 || attempt % 10 == 0 { note("rclone poll #\(attempt): \(detail)") }
        }
        note("rclone server did not come up in 30 s")
        return false
    }

    private static func rcServerResponds() async -> (Bool, String) {
        let base = await Rclone.getInstance().getRcUrl()
        var request = URLRequest(url: base.appendingPathComponent("core/version"))
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        if let auth = TheaterPlayerModel.authHeader() { request.setValue(auth, forHTTPHeaderField: "Authorization") }
        do {
            let (_, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (status == 200, "http \(status) at \(base.absoluteString)")
        } catch {
            return (false, "\(error.localizedDescription) at \(base.absoluteString)")
        }
    }

    /// Start (or replace) the CarPlay playback session.
    ///
    /// `audioOnly`: for a car that cannot show video. Nothing is served to the
    /// car and no video layer is attached; the phone plays the title from its
    /// usual sources and only the sound reaches the car.
    func play(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval?,
              posterPath: String? = nil, audioOnly: Bool = false) {
        stop()
        guard !queue.isEmpty else { return }
        isAudioOnly = audioOnly
        Self.note("play requested: \(queue[startIndex].title) startAt=\(startAt ?? 0)")

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        try? session.setActive(true)

        let created = TheaterPlayerModel(queue: queue, startIndex: startIndex, startAt: startAt)
        if !audioOnly {
            created.playerItemProvider = { item in await Self.phoneServedItem(for: item) }
        }
        model = created
        loadArtwork(posterPath: posterPath)
        installRemoteCommands()
        Task { [weak self] in
            await created.start()
            guard let self, self.model === created else { return }
            Self.note("model started, player=\(created.player != nil) failed=\(created.failed)")
            if !audioOnly { self.attachVideoLayer() }
            self.updateNowPlaying()
            self.startInfoTimer()
        }
    }

    /// Stops the car-screen session only when one exists, so starting a song
    /// does not clear another player's Now Playing info for nothing.
    func stopIfPlaying() {
        if model != nil { stop() }
    }

    func stop() {
        artwork = nil
        CarPlayMediaServer.shared.stop()
        diagnostics.removeAll()
        layerHost?.removeFromSuperview()
        layerHost = nil
        infoTimer?.invalidate()
        infoTimer = nil
        removeRemoteCommands()
        model?.teardown()
        model = nil
        isAudioOnly = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Video layer

    private func attachVideoLayer() {
        guard let player = activePlayer else { return }
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true

        let host = CarPlayPlayerLayerView()
        host.playerLayer.player = player
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.session.role == .windowApplication }?
            .windows.first
        if let window {
            host.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
            host.alpha = 0.01
            window.addSubview(host)
            layerHost = host
        } else {
            Self.note("no phone window to host the video layer")
        }

        diagnostics = [
            player.observe(\.timeControlStatus, options: [.initial, .new]) { p, _ in
                Self.note("timeControlStatus=\(p.timeControlStatus.rawValue) reason=\(p.reasonForWaitingToPlay?.rawValue ?? "-")")
            },
            player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { p, _ in
                Self.note("externalPlaybackActive=\(p.isExternalPlaybackActive)")
            },
            player.observe(\.currentItem?.status, options: [.initial, .new]) { p, _ in
                let item = p.currentItem
                Self.note("itemStatus=\(item?.status.rawValue ?? -1) error=\(String(describing: item?.error))")
            },
        ]
    }

    // MARK: - Now Playing

    private func loadArtwork(posterPath: String?) {
        guard let posterPath else { return }
        let library = TheaterLibrary.shared
        Task { [weak self] in
            var cg = await library.artworkCache.cgImage(forPath: posterPath, size: .w780)
            if cg == nil { cg = await library.artworkCache.cgImage(forPath: posterPath, size: .w342) }
            if cg == nil {
                _ = try? await library.artworkCache.fetch(path: posterPath, size: .w342,
                                                          transport: library.transport)
                cg = await library.artworkCache.cgImage(forPath: posterPath, size: .w342)
            }
            guard let cg, let self, self.isActive else { return }
            let image = UIImage(cgImage: cg)
            self.artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            self.updateNowPlaying()
        }
    }

    private func startInfoTimer() {
        infoTimer?.invalidate()
        infoTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateNowPlaying() }
        }
    }

    private func updateNowPlaying() {
        guard let player = activePlayer else { return }
        var title = ""
        if let item = model?.currentItem {
            title = item.title
            if let code = item.episodeCode { title += " · \(code)" }
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: (isAudioOnly ? MPNowPlayingInfoMediaType.audio
                                                            : MPNowPlayingInfoMediaType.video).rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: Double(player.rate),
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        let elapsed = CMTimeGetSeconds(player.currentTime())
        if elapsed.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed }
        if let duration = player.currentItem.map({ CMTimeGetSeconds($0.duration) }),
           duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - Remote commands

    private func installRemoteCommands() {
        removeRemoteCommands()
        let center = MPRemoteCommandCenter.shared()

        func add(_ command: MPRemoteCommand,
                 _ handler: @escaping @MainActor (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
            command.isEnabled = true
            let token = command.addTarget { event in
                MainActor.assumeIsolated { handler(event) }
            }
            commandTokens.append((command, token))
        }

        add(center.playCommand) { [weak self] _ in self?.activePlayer?.play(); return .success }
        add(center.pauseCommand) { [weak self] _ in self?.activePlayer?.pause(); return .success }
        add(center.togglePlayPauseCommand) { [weak self] _ in
            guard let player = self?.activePlayer else { return .commandFailed }
            if player.rate == 0 { player.play() } else { player.pause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        add(center.skipForwardCommand) { [weak self] _ in self?.skip(by: 15); return .success }
        add(center.skipBackwardCommand) { [weak self] _ in self?.skip(by: -15); return .success }
        add(center.nextTrackCommand) { [weak self] _ in
            guard let model = self?.model, model.canSkipToNext else { return .noActionableNowPlayingItem }
            model.skipToNext()
            return .success
        }
        add(center.previousTrackCommand) { [weak self] _ in
            guard let model = self?.model, model.canSkipToPrevious else { return .noActionableNowPlayingItem }
            model.skipToPrevious()
            return .success
        }
        add(center.changePlaybackPositionCommand) { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent,
                  let player = self?.activePlayer else { return .commandFailed }
            player.seek(to: CMTime(seconds: event.positionTime, preferredTimescale: 600))
            return .success
        }
    }

    private func removeRemoteCommands() {
        for (command, token) in commandTokens { command.removeTarget(token) }
        commandTokens.removeAll()
    }

    private func skip(by seconds: Double) {
        guard let player = activePlayer else { return }
        let target = max(0, CMTimeGetSeconds(player.currentTime()) + seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }
}

final class CarPlayPlayerLayerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}
#endif
