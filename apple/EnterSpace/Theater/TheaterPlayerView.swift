//
//  TheaterPlayerView.swift
//  Enter Space
//
//  The Theater-owned streaming video player. Replaces the old "open the shared
//  media gallery" Play path with a real player that:
//    * streams remote video over the rclone RC HTTPS listener via
//      `AVURLAsset.makeForRCStream` (byte-range, no full download) — the same
//      transport PhotosVideoPlayerView / the media gallery use,
//    * resumes at the saved position from `TheaterWatchStore`,
//    * for TV shows, auto-advances through an ordered episode queue (binge),
//      showing a brief "Up next" overlay with a Cancel option,
//    * remembers playback settings — audio/subtitle track + rate re-applied
//      on every item load (auto-advance included) and captured on the tick
//      (TheaterPlaybackPreferenceApplier + TheaterWatchStore),
//    * enforces a 4-hour idle guard ("Are you still watching?") so a sleeping
//      user doesn't burn through a series and lose their place.
//
//  Built around a single `AVPlayer` so a later task can hand it to an
//  `AVPlaybackCoordinator` for SharePlay without restructuring.
//
//  iOS/macOS only — excluded from the EnterSpaceTV target (membership
//  exception + the `#if !os(tvOS)` guard below).
//

#if !os(tvOS)

import SwiftUI
import AVKit
import Combine
import MediaStream

// (TheaterPlayItem + theaterEpisodeQueue moved to TheaterPlayItem.swift so the
//  pure play-queue model backs the tvOS Theater UI too.)

// MARK: - Player view

/// Full-window (macOS) / full-screen-cover (iOS) streaming player for a Theater
/// play queue. Present it with a queue and a start index.
struct TheaterPlayerView: View {
    /// Ordered queue (1 item for movies, the show's episodes for a binge).
    let queue: [TheaterPlayItem]
    /// Index in `queue` to start on.
    let startIndex: Int
    /// Explicit start position (seconds) for the first item. nil ⇒ start at 0.
    /// The player never implicitly resumes — the CALLER decides (Resume vs
    /// Start Over prompt), so "Start Over" can begin at 0 with no spoiler
    /// timestamp/frame flashing first.
    let startAt: TimeInterval?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: TheaterPlayerModel

    /// Explicit close handler for the macOS full-window overlay presentation
    /// (where `@Environment(\.dismiss)` is a no-op). nil ⇒ use `dismiss`
    /// (the iOS fullScreenCover path).
    var onClose: (() -> Void)?

    init(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval? = nil,
         onClose: (() -> Void)? = nil) {
        self.queue = queue
        self.startIndex = startIndex
        self.startAt = startAt
        self.onClose = onClose
        _model = StateObject(wrappedValue: TheaterPlayerModel(
            queue: queue, startIndex: startIndex, startAt: startAt))
    }

    /// Save position and dismiss via whichever mechanism is presenting us.
    private func close() {
        model.saveProgress()
        if let onClose { onClose() } else { dismiss() }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let player = model.player {
                // Full-bleed CHROMELESS video + the app's own transport (same
                // control set as the tvOS custom player, same shared applier
                // menus) — see TheaterCustomControls for why AVKit's players
                // are gone.
                TheaterPlayerSurface(player: player)
                    .ignoresSafeArea()
                TheaterCustomControls(model: model, player: player, onClose: close)
                    .ignoresSafeArea(edges: .bottom)
            } else if model.failed {
                unavailable
            } else {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            }

            // No custom close button — the window toolbar shows a "Done"
            // while playing (TheaterRootView) and Escape closes (.onExitCommand
            // below). This avoids stacking a close button on top of
            // AVPlayerView's own top-corner controls.

            if let upNext = model.upNext {
                upNextOverlay(upNext)
            }

            if model.showStillWatching {
                stillWatchingOverlay
            }
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 460)
        #endif
        .task { await model.start() }
        #if os(macOS)
        .onExitCommand { close() }   // Escape closes the player
        #endif
        .onDisappear { model.saveProgress(); model.teardown() }
    }

    // MARK: - Overlays

    private func upNextOverlay(_ item: TheaterPlayItem) -> some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                VStack(alignment: .leading, spacing: 10) {
                    Text("Up next")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.7))
                    Text(upNextTitle(item))
                        .font(.headline)
                        .foregroundStyle(.white)
                    HStack(spacing: 10) {
                        Button {
                            model.playNextNow()
                        } label: {
                            Label("Play Now", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Cancel") {
                            model.cancelAutoAdvance()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(18)
                .frame(width: 320)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(28)
            }
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func upNextTitle(_ item: TheaterPlayItem) -> String {
        if let code = item.episodeCode { return "\(item.title) · \(code)" }
        return item.title
    }

    private var stillWatchingOverlay: some View {
        ZStack {
            Color.black.opacity(0.75).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.white.opacity(0.85))
                Text("Are you still watching?")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
                Text("Playback paused after 4 hours of inactivity. Your place is saved.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                HStack(spacing: 14) {
                    Button {
                        model.resumeFromStillWatching()
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                            .frame(minWidth: 120)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Button {
                        close()
                    } label: {
                        Text("Close").frame(minWidth: 120)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .padding(30)
        }
        .transition(.opacity)
    }

    private var unavailable: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
            Text("Can't play this video")
                .font(.headline)
            Button("Close") { close() }
                .buttonStyle(.bordered)
                .padding(.top, 6)
        }
        .foregroundStyle(.white.opacity(0.85))
    }
}

// MARK: - Player model

/// Owns the single `AVPlayer`, the queue cursor, watch-state persistence, the
/// end-of-item / auto-advance logic, and the 4-hour idle guard.
@MainActor
final class TheaterPlayerModel: ObservableObject {

    @Published private(set) var player: AVPlayer?
    @Published private(set) var failed = false
    /// The item queued to auto-advance to; drives the "Up next" overlay.
    @Published private(set) var upNext: TheaterPlayItem?
    /// True when the 4-hour idle guard has paused playback.
    @Published private(set) var showStillWatching = false

    private let queue: [TheaterPlayItem]
    private var index: Int
    /// The queue index of the item in the player. `index` moves first, so this
    /// keeps one episode's position from being saved against the next.
    private var playingIndex: Int?
    /// Explicit start position for the FIRST loaded item (nil ⇒ 0). Handed in
    /// by the presenter after its Resume-or-Start-Over decision; auto-advanced
    /// episodes always start at 0.
    private let startAt: TimeInterval?
    private let store = TheaterWatchStore.shared
    /// Remembered playback settings (audio / subtitle track, rate): applied
    /// on every item load, user changes captured from the periodic tick.
    private let playbackPreferences = TheaterPlaybackPreferenceApplier()

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var cancellables: Set<AnyCancellable> = []

    /// Idle guard: pause after this long with no interaction while playing.
    private static let idleLimit: TimeInterval = 4 * 60 * 60
    /// How near the end (seconds) we begin the auto-advance overlay.
    private static let advanceLeadSeconds: Double = 15
    private var lastInteraction = Date()
    private var idleTimer: Timer?
    /// Set true once we've triggered the advance overlay for the current item,
    /// so we don't re-fire every tick in the final 15s.
    private var advanceArmed = false
    /// Suppress auto-advance entirely after the user cancels it for this item.
    private var autoAdvanceCancelled = false

    /// When set, supplies the AVPlayerItem for a queue item instead of the
    /// default offline/RC sources (CarPlay hands the car a phone-served URL).
    /// Returning nil falls back to the default sources.
    var playerItemProvider: ((TheaterPlayItem) async -> AVPlayerItem?)?

    /// For a provided item (CarPlay) showing one episode of a file that
    /// holds several: the whole file plays, so the episode starts this many
    /// seconds in and lasts `clockDuration`. Zero / nil otherwise — the
    /// usual path cuts the file down to the episode instead.
    private var clockOffset: Double = 0
    private var clockDuration: Double?

    /// Position and duration of the current episode, on its own clock.
    private func episodeClock() -> (position: Double, duration: Double)? {
        guard let player, let current = player.currentItem else { return nil }
        let position = CMTimeGetSeconds(player.currentTime()) - clockOffset
        let duration = clockDuration ?? CMTimeGetSeconds(current.duration)
        return (position, duration)
    }

    init(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval? = nil) {
        self.queue = queue
        self.index = max(0, min(startIndex, queue.count - 1))
        self.startAt = startAt
    }

    var currentItem: TheaterPlayItem? {
        guard queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    // MARK: Custom-controls surface

    /// The custom transport's audio/subtitle/speed menus read + write
    /// through this (same applier instance `itemLoaded`/the tick use).
    var preferenceApplier: TheaterPlaybackPreferenceApplier { playbackPreferences }
    /// The subtitle line on screen (drawn by the app, not the player).
    let subtitles = TheaterSubtitleRenderer()
    var canSkipToNext: Bool { hasNext }
    func skipToNext() { advanceToNext() }
    var canSkipToPrevious: Bool { index > 0 }
    /// Reload the current item at the current position, re-applying the
    /// remembered audio / subtitle choice BEFORE the item reaches readyToPlay.
    /// For an external-playback receiver (the car) that decodes the stream
    /// itself, a mid-stream track switch on the phone's item isn't honored, but
    /// the selection an item starts with is.
    func reloadCurrentApplyingPreferences() {
        guard let player else { return }
        let position = CMTimeGetSeconds(player.currentTime()) - clockOffset
        let wasPlaying = player.rate > 0
        saveProgress()
        Task { await loadCurrent(startAt: position.isFinite ? position : nil, autoplay: wasPlaying) }
    }

    /// Jump back one queue item (no finished-marking).
    func skipToPrevious() {
        guard index > 0 else { return }
        index -= 1
        withAnimation { upNext = nil }
        Task { await loadCurrent(startAt: nil, autoplay: true) }
    }

    // MARK: - Lifecycle

    func start() async {
        guard !queue.isEmpty else { failed = true; return }
        await loadCurrent(startAt: startAt, autoplay: true)
        startIdleTimer()
    }

    func teardown() {
        // Catch a selection/rate change made in the final seconds before close
        // (the periodic tick may not have run since).
        if let player { playbackPreferences.captureChanges(player: player) }
        playbackPreferences.playerClosing()
        saveProgress()
        stopIdleTimer()
        removeItemObservers()
        subtitles.detach()
        player?.pause()
        player = nil
    }

    // MARK: - Loading an item

    /// Build the player item for the current queue index and (re)configure the
    /// single `AVPlayer`. Resets idle + advance state. `startAt` is the
    /// explicit start position for THIS item (nil ⇒ start at 0 — never
    /// implicitly resume, so Start Over can't flash the resume frame).
    private func loadCurrent(startAt: TimeInterval?, autoplay: Bool) async {
        guard let item = currentItem else { failed = true; return }
        let loading = index
        // Catch a selection/rate change made on the OUTGOING item in the
        // final seconds before an auto-advance replaces it (the periodic
        // tick may not have run since).
        if let player { playbackPreferences.captureChanges(player: player) }
        // Offline first: when this exact file is stored, play the decrypted
        // local copy instead of the RC stream. Checked PER QUEUE ITEM — an
        // auto-advance can cross from a downloaded episode to a streamed one.
        let playerItem: AVPlayerItem
        var prepared: TheaterSubtitleComposition.Prepared?
        var asset: AVAsset?
        var subtitleSource: TheaterSubtitleRenderer.Source?
        clockOffset = 0
        clockDuration = nil
        if let provided = await playerItemProvider?(item) {
            // CarPlay: the car decodes a phone-served stream itself.
            playerItem = provided
            if let segment = item.segment {
                provided.forwardPlaybackEndTime = CMTime(seconds: segment.upperBound, preferredTimescale: 600)
                clockOffset = segment.lowerBound
                clockDuration = segment.upperBound - segment.lowerBound
            }
        } else {
            if let localURL = await TheaterOfflineMedia.offlineFileURL(
                remote: item.remote, path: item.fullPath) {
                asset = AVURLAsset(url: localURL)
                subtitleSource = .local(localURL)
            } else if let streamed = Self.makeStreamAsset(remote: item.remote, path: item.fullPath) {
                asset = streamed
                subtitleSource = Self.streamSource(remote: item.remote, path: item.fullPath)
            }
            guard let asset else {
                failed = true
                return
            }
            // Text subtitles are drawn by the app and the player gets only
            // the video and audio (see TheaterSubtitleRenderer: a subtitle
            // track stored far from the video wrecks the player's buffering).
            // One episode of a file holding several plays as the episode alone.
            prepared = await TheaterSubtitleComposition.prepare(asset, segment: item.segment)
            playerItem = AVPlayerItem(asset: prepared?.composition ?? asset)
            TheaterSubtitleStyle.apply(to: playerItem)
        }
        playbackPreferences.detached = prepared?.selection

        removeItemObservers()

        if let player {
            player.replaceCurrentItem(with: playerItem)
        } else {
            let created = AVPlayer(playerItem: playerItem)
            created.actionAtItemEnd = .pause
            player = created
        }
        playingIndex = loading

        subtitles.timeOffset = item.segment?.lowerBound ?? 0
        if let player, let prepared, let asset, let subtitleSource {
            subtitles.attach(item: playerItem, player: player, asset: asset,
                             selection: prepared.selection, source: subtitleSource)
        } else {
            subtitles.detach()
        }

        advanceArmed = false
        autoAdvanceCancelled = false
        upNext = nil
        registerInteraction()

        // Remembered playback settings: express the stored audio/subtitle/rate
        // preference for this item's scope BEFORE any await — the player-level
        // selection criteria must be in place before the item can reach
        // readyToPlay (the automatic selection pass at item start otherwise
        // stomps early explicit track selects — the on-hardware failure), and
        // defaultRate before play(). Covers every load: initial open, resume,
        // and auto-advance queue transitions alike.
        if let player {
            playbackPreferences.itemLoaded(playerItem, player: player,
                                           scope: item.preferenceScope)
        }

        // Explicit start position (Resume choice / Continue Watching): seek to
        // it once the item is ready. nil ⇒ play from the top.
        let from = (startAt ?? 0) + clockOffset
        if from > 0 {
            await seekWhenReady(to: from)
        }

        addItemObservers(for: playerItem)
        if autoplay { player?.play() }
    }

    /// Seek to `seconds` once the item's duration is known (avoids seeking a
    /// not-yet-ready item, which no-ops).
    private func seekWhenReady(to seconds: Double) async {
        guard let player, let item = player.currentItem else { return }
        // Wait briefly for the status to flip to readyToPlay.
        for _ in 0..<40 { // ~4s max
            if item.status == .readyToPlay { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
    }

    // MARK: - Observers

    private func addItemObservers(for playerItem: AVPlayerItem) {
        guard let player else { return }

        // Periodic position save + end-approach detection (~every 5s).
        let interval = CMTime(seconds: 5, preferredTimescale: 1)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onTick()
            }
        }

        // Hard end-of-item: mark finished + advance.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onPlayedToEnd()
            }
        }
    }

    private func removeItemObservers() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }

    private func onTick() {
        saveProgress()
        // Capture audio/subtitle/rate changes (no AVKit callback exists —
        // polled against the post-apply baseline, so only user changes stick).
        if let player { playbackPreferences.captureChanges(player: player) }
        // Arm the auto-advance overlay when we come within the lead window of
        // the end (only for shows with a next item, and not if cancelled).
        guard !advanceArmed, !autoAdvanceCancelled, hasNext else { return }
        guard let (position, duration) = episodeClock() else { return }
        guard duration.isFinite, duration > 0, position.isFinite else { return }
        if duration - position <= Self.advanceLeadSeconds {
            armAutoAdvance()
        }
    }

    private func onPlayedToEnd() {
        markCurrentFinished()
        if hasNext, !autoAdvanceCancelled {
            advanceToNext()
        } else {
            // Queue finished (or advance was cancelled) — stop.
            upNext = nil
            player?.pause()
        }
    }

    // MARK: - Auto-advance

    private var hasNext: Bool { queue.indices.contains(index + 1) }

    private func armAutoAdvance() {
        guard hasNext else { return }
        advanceArmed = true
        withAnimation { upNext = queue[index + 1] }
    }

    /// User tapped "Play Now" on the Up-next overlay.
    func playNextNow() {
        advanceToNext()
    }

    /// User cancelled the auto-advance — let the current episode finish and stop.
    func cancelAutoAdvance() {
        autoAdvanceCancelled = true
        withAnimation { upNext = nil }
        registerInteraction()
    }

    private func advanceToNext() {
        guard hasNext else { return }
        markCurrentFinished()
        index += 1
        withAnimation { upNext = nil }
        Task { await loadCurrent(startAt: nil, autoplay: true) }
    }

    private func markCurrentFinished() {
        guard playingIndex == index, let item = currentItem else { return }
        store.markFinished(ids: item.watchIDs)
    }

    // MARK: - Progress persistence

    func saveProgress() {
        guard playingIndex == index, let item = currentItem, let (position, duration) = episodeClock() else { return }
        guard position.isFinite, position > 0 else { return }
        store.record(ids: item.watchIDs, position: position,
                     duration: duration.isFinite ? duration : 0)
    }

    // MARK: - Idle guard (4-hour "still watching")

    func registerInteraction() {
        lastInteraction = Date()
        if showStillWatching { showStillWatching = false }
    }

    private func startIdleTimer() {
        stopIdleTimer()
        // Check once a minute — cheap, and the 4h window doesn't need precision.
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkIdle()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private func stopIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    private func checkIdle() {
        guard let player, player.timeControlStatus != .paused, !showStillWatching else { return }
        // Only fires while actually playing.
        guard Date().timeIntervalSince(lastInteraction) >= Self.idleLimit else { return }
        // Pause, stop auto-advancing, save, and prompt.
        saveProgress()
        autoAdvanceCancelled = true
        upNext = nil
        player.pause()
        withAnimation { showStillWatching = true }
    }

    func resumeFromStillWatching() {
        withAnimation { showStillWatching = false }
        autoAdvanceCancelled = false
        registerInteraction()
        player?.play()
    }

    // MARK: - Stream URL construction

    /// Build the RC-streamed asset for a remote file. Mirrors
    /// PhotosVideoPlayerView.makePlayer — loopback HTTPS URL rewritten by
    /// `AVURLAsset.makeForRCStream` to the sentinel scheme so byte-range
    /// fetches go through `RCStreamingResourceLoader` (self-signed-cert-safe).
    static func makeStreamAsset(remote: String, path: String) -> AVURLAsset? {
        guard let url = buildHTTPSURL(remote: remote, path: path) else { return nil }
        var options: [String: Any] = [
            AVURLAssetPreferPreciseDurationAndTimingKey: false
        ]
        if let auth = authHeader() {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": auth]
        }
        return AVURLAsset.makeForRCStream(url: url, options: options)
    }

    /// Where the subtitle renderer reads a streamed file's bytes: the same
    /// loopback URL and auth as the player.
    static func streamSource(remote: String, path: String) -> TheaterSubtitleRenderer.Source? {
        guard let url = buildHTTPSURL(remote: remote, path: path) else { return nil }
        var headers: [String: String] = [:]
        if let auth = authHeader() { headers["Authorization"] = auth }
        return .remote(url, headers: headers)
    }

    /// Loopback HTTPS URL for the rclone RC file server. Mirrors
    /// RemoteThumbnailLoader.buildHTTPURL (private, out of scope) and
    /// PhotosVideoPlayerView.buildHTTPSURL.
    static func buildHTTPSURL(remote: String, path: String) -> URL? {
        let rclone = Rclone.getInstance()
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    /// HTTP Basic header for the RC listener.
    static func authHeader() -> String? {
        let pw = Rclone.getInstance().sharedPassword
        guard !pw.isEmpty,
              let data = "\(defaultUser):\(pw)".data(using: .utf8) else {
            return nil
        }
        return "Basic \(data.base64EncodedString())"
    }
}

// MARK: - Chromeless video surface (AVPlayerLayer hosts)

/// The video pixels, no system chrome. AVKit's standard players are gone on
/// EVERY platform: their audio pickers select through machinery that cannot
/// switch tracks in this library's multi-audio progressive files (the tracks
/// aren't a QuickTime alternate group — device-verified on tvOS, and the
/// same AVFoundation limitation applies to the iOS/macOS pickers), so track
/// choices made in system chrome neither take effect reliably nor persist.
/// The app's own controls select through the shared preference applier
/// (direct track enablement — the decode switch) and capture immediately.
struct TheaterPlayerSurface {
    let player: AVPlayer
}

#if os(iOS)
extension TheaterPlayerSurface: UIViewRepresentable {
    final class HostView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}
#elseif os(macOS)
extension TheaterPlayerSurface: NSViewRepresentable {
    final class HostView: NSView {
        override func makeBackingLayer() -> CALayer { AVPlayerLayer() }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    }

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: HostView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}
#endif

// MARK: - AirPlay route picker

/// System output-route button (AirPlay / speakers), the one piece of system
/// chrome worth keeping.
private struct RoutePickerButton {
}

#if os(iOS)
extension RoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .systemBlue
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
#elseif os(macOS)
extension RoutePickerButton: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.isRoutePickerButtonBordered = false
        return view
    }

    func updateNSView(_ view: AVRoutePickerView, context: Context) {}
}
#endif

// MARK: - Custom transport controls (iOS/macOS)

/// Touch/pointer twin of the tvOS custom player: bottom gradient panel with
/// title, a DRAGGABLE scrubber, ±10s, play/pause, audio/subtitle/speed menus
/// (SwiftUI `Menu` — available on these platforms), Next Episode, AirPlay,
/// and a macOS volume slider. Chrome shows on tap (iOS) / pointer movement
/// (macOS) and auto-hides after a few seconds of playback.
/// Known trade-off vs AVKit chrome: no PiP button (PiP requires
/// AVPictureInPictureController wiring — future work if missed).
private struct TheaterCustomControls: View {
    @ObservedObject var model: TheaterPlayerModel
    let player: AVPlayer
    let onClose: () -> Void

    @State private var chromeVisible = true
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isPlaying = false
    @State private var isBuffering = false
    /// Fraction while the user is dragging the scrubber (nil = not dragging).
    @State private var dragFraction: Double?
    @State private var hideGeneration = 0
    @State private var timeObserver: Any?
    #if os(macOS)
    @State private var hoveringControls = false
    @State private var volume: Float = 1.0
    #endif

    private static let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        ZStack(alignment: .bottom) {
            // Chrome-toggle surface: tap (iOS) / any pointer move (macOS).
            Color.clear
                .contentShape(Rectangle())
                #if os(iOS)
                .onTapGesture { toggleChrome() }
                #endif

            TheaterSubtitleOverlay(renderer: model.subtitles, bottom: 28, raisedBottom: 150,
                                   raised: chromeVisible)

            if chromeVisible {
                controlsPanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if isBuffering {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: chromeVisible)
        #if os(macOS)
        .onContinuousHover { phase in
            if case .active = phase { showChrome() }
        }
        .background(keyboardShortcuts)
        #endif
        .onAppear {
            attachTimeObserver()
            #if os(macOS)
            volume = player.volume
            #endif
            showChrome()
        }
        .onDisappear { detachTimeObserver() }
    }

    // MARK: Panel

    private var controlsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                #if os(iOS)
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close player")
                #endif
                Text(titleLine)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
            }
            .foregroundStyle(.white)

            scrubber

            HStack(spacing: 18) {
                if model.canSkipToPrevious {
                    transportButton("backward.end.fill", "Previous episode") {
                        model.skipToPrevious()
                        bumpAutoHide()
                    }
                }
                transportButton(isPlaying ? "pause.fill" : "play.fill", "Play or pause") {
                    togglePlayback()
                }
                if model.canSkipToNext {
                    transportButton("forward.end.fill", "Next episode") {
                        model.skipToNext()
                        bumpAutoHide()
                    }
                }
                transportButton("gobackward.10", "Back 10 seconds") { seek(by: -10) }
                transportButton("goforward.10", "Forward 10 seconds") { seek(by: 10) }

                Spacer()

                audioMenu
                subtitleMenu
                speedMenu
                RoutePickerButton()
                    .frame(width: 28, height: 28)
                #if os(macOS)
                HStack(spacing: 6) {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.caption)
                    Slider(value: Binding(
                        get: { volume },
                        set: { newValue in
                            volume = newValue
                            player.volume = newValue
                            bumpAutoHide()
                        }
                    ), in: 0...1)
                    .frame(width: 90)
                }
                .foregroundStyle(.white.opacity(0.9))
                #endif
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 14)
        .padding(.bottom, 18)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.85)],
                           startPoint: .top, endPoint: .bottom)
        )
        #if os(macOS)
        .onHover { hoveringControls = $0 }
        #endif
    }

    private var titleLine: String {
        guard let item = model.currentItem else { return "" }
        if let code = item.episodeCode { return "\(item.title) · \(code)" }
        return item.title
    }

    // MARK: Scrubber

    private var scrubber: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let fraction = dragFraction ?? playbackFraction
                // Just the pill track + fill — a separate thumb dot riding
                // the bar was explicit user feedback ("looks vulgar"). The
                // bar itself thickens while dragging as the affordance.
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white)
                        .frame(width: max(0, geo.size.width * fraction))
                }
                .frame(height: dragFraction != nil ? 9 : 5)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            dragFraction = min(max(value.location.x / geo.size.width, 0), 1)
                            bumpAutoHide()
                        }
                        .onEnded { value in
                            let fraction = min(max(value.location.x / geo.size.width, 0), 1)
                            dragFraction = nil
                            guard duration > 0 else { return }
                            seek(to: fraction * duration)
                        }
                )
            }
            .frame(height: 22)

            HStack {
                Text(Self.timestamp((dragFraction ?? playbackFraction) * max(duration, 0)))
                Spacer()
                Text("-" + Self.timestamp(max(duration - ((dragFraction ?? playbackFraction) * max(duration, 0)), 0)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
        }
    }

    private var playbackFraction: Double {
        duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
    }

    // MARK: Menus

    private var audioMenu: some View {
        Menu {
            let options = model.preferenceApplier.audioMenuOptions()
            if options.isEmpty {
                Text("Single audio track")
            } else {
                ForEach(options, id: \.index) { option in
                    Button {
                        model.preferenceApplier.userPickAudio(index: option.index, player: player)
                        bumpAutoHide()
                    } label: {
                        if option.isCurrent {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "waveform")
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .font(.title3)
        .foregroundStyle(.white)
        .accessibilityLabel("Audio track")
    }

    private var subtitleMenu: some View {
        Menu {
            let options = model.preferenceApplier.legibleMenuOptions(player: player)
            if options.isEmpty {
                Text("No subtitles")
            } else {
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    Button {
                        model.preferenceApplier.userPickLegible(index: option.index, player: player)
                        bumpAutoHide()
                    } label: {
                        if option.isCurrent {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "captions.bubble")
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .font(.title3)
        .foregroundStyle(.white)
        .accessibilityLabel("Subtitles")
    }

    private var speedMenu: some View {
        Menu {
            ForEach(Self.speeds, id: \.self) { speed in
                Button {
                    model.preferenceApplier.userPickRate(speed, player: player)
                    bumpAutoHide()
                } label: {
                    let title = speed == 1.0 ? "Normal" : String(format: "%g×", speed)
                    if abs(player.defaultRate - speed) < 0.001 {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
            }
        } label: {
            Image(systemName: "speedometer")
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .font(.title3)
        .foregroundStyle(.white)
        .accessibilityLabel("Playback speed")
    }

    private func transportButton(_ symbol: String, _ label: String,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .accessibilityLabel(label)
    }

    // MARK: macOS keyboard

    #if os(macOS)
    /// Space = play/pause, ←/→ = ±10s. Invisible buttons so the shortcuts
    /// work whatever has focus inside the player window.
    private var keyboardShortcuts: some View {
        ZStack {
            Button("") { togglePlayback() }
                .keyboardShortcut(.space, modifiers: [])
            Button("") { seek(by: -10) }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("") { seek(by: 10) }
                .keyboardShortcut(.rightArrow, modifiers: [])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
    #endif

    // MARK: Actions

    private func toggleChrome() {
        if chromeVisible {
            hideGeneration += 1
            chromeVisible = false
        } else {
            showChrome()
        }
    }

    private func showChrome() {
        if !chromeVisible {
            refreshPlaybackState(time: player.currentTime())
            chromeVisible = true
        }
        bumpAutoHide()
    }

    private func bumpAutoHide() {
        hideGeneration += 1
        let generation = hideGeneration
        Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard generation == hideGeneration, isPlaying, dragFraction == nil else { return }
            #if os(macOS)
            guard !hoveringControls else { return }
            #endif
            chromeVisible = false
        }
    }

    private func togglePlayback() {
        if player.timeControlStatus == .paused {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        model.registerInteraction()
        bumpAutoHide()
    }

    private func seek(by delta: Double) {
        var target = currentTime + delta
        if duration > 1 { target = min(target, duration - 1) }
        seek(to: max(0, target))
    }

    private func seek(to target: Double) {
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        model.registerInteraction()
        bumpAutoHide()
    }

    // MARK: Playback-state mirror

    private func attachTimeObserver() {
        guard timeObserver == nil else { return }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 10)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            MainActor.assumeIsolated { refreshPlaybackState(time: time) }
        }
        refreshPlaybackState(time: player.currentTime())
    }

    private func detachTimeObserver() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }

    private func refreshPlaybackState(time: CMTime) {
        let seconds = CMTimeGetSeconds(time)
        if seconds.isFinite, dragFraction == nil { currentTime = max(0, seconds) }
        if let item = player.currentItem {
            let total = CMTimeGetSeconds(item.duration)
            duration = total.isFinite ? max(total, 0) : 0
        }
        isPlaying = player.timeControlStatus == .playing
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    private static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

#endif
