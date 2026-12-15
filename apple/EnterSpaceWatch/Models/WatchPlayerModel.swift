//
//  WatchPlayerModel.swift
//  EnterSpaceWatch
//
//  The wrist player's controller. Bridges the PURE playback logic
//  (WatchSyncKit/WatchPlaybackLogic.swift) to the watchOS runtime:
//  decrypt-on-display, an AVPlayer for video/audio, embedded cover-art
//  extraction, Digital-Crown scrubbing, and wait-for-end auto-advance.
//
//  Decisions (repeat/shuffle next-index, wait-for-end gating, animated
//  whole-loop duration) are made by the pure layer and unit-tested; this
//  class only performs the I/O and the AVFoundation wiring.
//

import Foundation
import Combine
import AVFoundation
import UIKit

@MainActor
final class WatchPlayerModel: ObservableObject {

    // Playlist
    private let entries: [WatchManifestEntry]
    @Published private(set) var navigator: WatchPlaylistNavigator

    // Current-item display state
    @Published private(set) var displayURL: URL?
    @Published private(set) var isPreparing = false
    @Published private(set) var isDownloading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var isAnimatedImage = false
    @Published private(set) var coverArtwork: UIImage?

    // Transport / playback
    @Published private(set) var isPlaying = false
    @Published private(set) var isSlideshowPlaying = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var currentTime: TimeInterval = 0
    /// True while the current item is a VIDEO (shown via SwiftUI VideoPlayer,
    /// PRIORITY 1 — the surface that renders frames on watchOS). Both video and
    /// audio drive the same AVPlayer; this distinguishes the video stage's
    /// VideoPlayer surface + aspect-gravity handling from audio's cover card.
    @Published private(set) var isVideoItem = false
    /// Aspect FILL (crop to fill the watch) vs FIT (whole frame letterboxed)
    /// for the inline video surface. Toggled by the custom control (PRIORITY
    /// 1b); persisted so the choice sticks across items. With the 886 custom
    /// frame renderer this is a REAL aspect mode (SwiftUI clipping), so FILL now
    /// actually crops to cover the display.
    @Published var videoAspectFill: Bool {
        didSet { UserDefaults.standard.set(videoAspectFill, forKey: Self.aspectFillKey) }
    }
    private static let aspectFillKey = "watch-video-aspect-fill"

    /// 886: scale factor that turns AVKit `VideoPlayer`'s fixed letterbox into a
    /// real crop-to-FILL. watchOS exposes NO frame-extraction API (every one —
    /// AVAssetImageGenerator, AVAssetReader, AVPlayerItemVideoOutput,
    /// AVPlayerLayer.videoGravity — is `API_UNAVAILABLE(watchos)`), so we can't
    /// render frames ourselves; the only way to enlarge the picture past the
    /// letterbox is to `scaleEffect` the whole VideoPlayer view and clip. This
    /// is the exact factor (≥1) at which the video's short side meets the screen
    /// edge, computed from the track's natural size vs the watch aspect; FIT uses
    /// 1.0. Defaults to a mild overscan until the real size loads.
    @Published private(set) var videoFillScale: CGFloat = 1
    /// Approximate watch panel aspect (W/H) used to compute the fill scale; the
    /// modern watches are close enough that an exact per-device value isn't
    /// needed for a visually-full crop.
    private static let watchPanelAspect: CGFloat = 410.0 / 502.0

    /// RETIRED. Kept only so a stored value from an older build cannot come
    /// back and re-apply itself as a hidden gain.
    ///
    /// 888 bound the Digital Crown to the AVPlayer's own `volume` because
    /// disabling AVKit's chrome had also removed its Crown→volume binding. That
    /// worked, but it created a SECOND volume: the crown still moved system
    /// volume too, so the wearer had one control and two levels, the on-screen
    /// indicator tracked the system one while the audio followed ours, and the
    /// app's gain was re-applied on every new item — which is precisely why the
    /// level did not carry from video to video.
    ///
    /// The crown now owns volume outright, the way it does everywhere else on
    /// the watch, and nothing here second-guesses it.
    private static let volumeKey = "watch-video-volume"

    // Repeat / shuffle (mirrors navigator for the UI)
    var repeatMode: WatchRepeatMode { navigator.repeatMode }
    var isShuffled: Bool { navigator.isShuffled }

    // Slideshow dwell preference (per-static-image)
    static let slideshowChoices: [TimeInterval] = [3, 5, 7, 10, 20, 30, 60]
    private static let dwellDefaultsKey = "watch-slideshow-duration"
    @Published var slideshowDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(slideshowDuration, forKey: Self.dwellDefaultsKey)
            // Re-arm the dwell timer if a static image is showing.
            if isSlideshowPlaying, currentNature == .staticImage {
                armDwellTimer()
            }
        }
    }

    private weak var store: WatchLibraryStore?
    private weak var coordinator: WatchSyncCoordinator?
    /// Recently-played + resume-position store (iCloud KVS, cross-device).
    private let progressStore = WatchPlaybackProgressStore.shared

    /// The item id the player OPENED with (the tapped `startIndex` item, or a
    /// recently-played row the user explicitly tapped). Resume-on-prepare
    /// applies ONLY to this item — once the slideshow auto-advances to a fresh
    /// item, that item starts at 0 (we don't fight auto-advance). Cleared after
    /// the first prepare so a manual back-navigation to it doesn't force a
    /// stale resume.
    private var resumeItemID: String?
    /// Throttle for periodic progress writes (the time observer fires ~4×/s;
    /// we only persist every few seconds).
    private var lastProgressWrite: Date = .distantPast
    private static let progressWriteInterval: TimeInterval = 4

    private var avPlayerStorage: AVPlayer?
    var avPlayer: AVPlayer? { avPlayerStorage }
    /// Drives the system Now Playing card / face complication / remote
    /// commands. Wired only for play-to-end AV items (video/audio); this is
    /// also the supported path to watchOS's system output-route control.
    private let nowPlaying = WatchNowPlayingController()
    private var nowPlayingActive = false
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failedToPlayObserver: NSObjectProtocol?
    private var dwellTimer: Timer?
    private var animatedTimer: Timer?
    private var scrubCommitTimer: Timer?
    private var isScrubbing = false

    init(entries: [WatchManifestEntry], startIndex: Int) {
        self.entries = entries
        self.navigator = WatchPlaylistNavigator(count: entries.count, startIndex: startIndex, repeatMode: .all)
        let saved = UserDefaults.standard.object(forKey: Self.dwellDefaultsKey) as? Double
        self.slideshowDuration = saved.map { max(1, $0) } ?? 5.0
        self.videoAspectFill = UserDefaults.standard.bool(forKey: Self.aspectFillKey)
        // Clear any gain a previous build stored, so it can never be applied
        // again as an invisible second volume the crown cannot reach.
        UserDefaults.standard.removeObject(forKey: Self.volumeKey)
        // Resume-on-open applies ONLY to the item the player opened with — the
        // tapped start item (a folder row, a grid cell, or an explicitly tapped
        // recently-played row). Auto-advanced items start fresh.
        if entries.indices.contains(startIndex) {
            self.resumeItemID = entries[startIndex].id
        }
    }

    func attach(store: WatchLibraryStore, coordinator: WatchSyncCoordinator) {
        self.store = store
        self.coordinator = coordinator
        // Let the progress store learn item identities (for the cross-device
        // KVS keys) and prune any recents whose item left the manifest.
        progressStore.bind(manifest: store.manifest)
    }

    var currentEntry: WatchManifestEntry? {
        guard entries.indices.contains(navigator.index) else { return nil }
        return entries[navigator.index]
    }

    private var currentNature: WatchPlaybackNature {
        guard let entry = currentEntry else { return .staticImage }
        switch entry.kind {
        case .video, .audio: return .playsToEnd
        case .photo: return isAnimatedImage ? .playsToEnd : .staticImage
        }
    }

    // MARK: Prepare current item (download + decrypt-on-display)

    func prepareCurrent() async {
        guard let entry = currentEntry, let store, let coordinator else { return }
        tearDownPlayback()
        displayURL = nil
        errorMessage = nil
        coverArtwork = nil
        isAnimatedImage = false
        duration = 0
        currentTime = 0
        isPreparing = true
        defer { isPreparing = false }

        if !store.isDownloaded(id: entry.id) {
            isDownloading = true
            await coordinator.download(entry: entry)
            isDownloading = false
        }
        // The download can take a while; meanwhile the player may have been
        // dismissed or the user may have swiped to another item (either cancels
        // this `.task`). Suppress the auto-play-after-download ONLY when it would
        // be wrong/unsafe:
        //   • the item is HIDDEN (passcode-gated) — playing it in the background
        //     after the player was dismissed is a privacy leak, OR
        //   • the displayed item has changed (a swipe) — don't let a stale item
        //     hijack the player now showing a different one.
        // For ordinary, non-hidden media that's still the current item, finishing
        // the download and starting playback is fine and helpful (esp. audio).
        if Task.isCancelled, (entry.hidden || entry.id != currentEntry?.id) { return }
        guard store.isDownloaded(id: entry.id) else {
            let reason = coordinator.statusMessage ?? "Could not download this item."
            errorMessage = reason
            coordinator.lastError[entry.id] = "not delivered: \(reason)"
            return
        }
        guard let key = coordinator.currentKey() else {
            errorMessage = "The media key is not available yet."
            coordinator.lastError[entry.id] = "media key unavailable"
            return
        }
        let url: URL
        do {
            url = try store.decryptToTemporaryFile(entry: entry, key: key)
        } catch {
            errorMessage = error.localizedDescription
            coordinator.lastError[entry.id] = "decrypt: \(error.localizedDescription)"
            return
        }
        // Decrypt succeeded — clear any stale per-item error for this item.
        coordinator.lastError[entry.id] = nil
        // Final gate before committing to playback (covers a swipe / dismiss
        // during the decrypt) — same hidden-or-superseded rule as above.
        if Task.isCancelled, (entry.hidden || entry.id != currentEntry?.id) { return }
        displayURL = url

        isVideoItem = false
        switch entry.kind {
        case .photo:
            isAnimatedImage = WatchAnimatedImageProbe.isAnimated(url)
            if isAnimatedImage, isSlideshowPlaying {
                armAnimatedTimer(url: url)
            } else if isSlideshowPlaying {
                armDwellTimer()
            }
        case .video:
            // PRIORITY 1 (884): video plays through the SAME AVPlayer path as
            // audio and is shown by SwiftUI `VideoPlayer` (AVKit) — the surface
            // that ACTUALLY renders frames on watchOS. The 883 inline-movie
            // surface rendered black (WKInterfaceInlineMovie doesn't decode
            // frames outside a live WKInterfaceController). Going through
            // AVPlayer also gives real currentTime/seek/wait-for-end instead of
            // the wall-clock estimate.
            await startAVPlayback(url: url, isAudio: false, entry: entry)
        case .audio:
            await startAVPlayback(url: url, isAudio: true, entry: entry)
        }
    }

    // MARK: AVPlayer (video / audio)

    private func startAVPlayback(url: URL, isAudio: Bool, entry: WatchManifestEntry) async {
        if isAudio { configureAudioSession() } else { configureVideoAudioSession() }
        isVideoItem = !isAudio

        let asset = AVURLAsset(url: url)
        if isAudio {
            coverArtwork = await Self.extractArtwork(from: asset) ?? entry.thumbnail.flatMap(UIImage.init(data:))
        }

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        // FULL GAIN, ALWAYS — the WATCH's volume is the volume.
        //
        // This used to apply a stored app-level gain to every new player, which
        // is what made the level "not persist from video to video": the Digital
        // Crown moves SYSTEM volume, the stored gain never moved with it, and
        // each new item came back at whatever gain had last been saved —
        // undoing the adjustment the user had just made. Two quantities, one
        // control, and the one the user was turning was not the one being
        // remembered.
        //
        // Leaving this at 1.0 makes the crown the single volume control, and
        // system volume persists across items (and across launches) by itself,
        // which is the behaviour asked for.
        player.volume = 1.0
        avPlayerStorage = player

        if let d = try? await asset.load(.duration), d.isNumeric {
            duration = max(0, CMTimeGetSeconds(d))
        }

        // 886: compute the crop-to-FILL scale from the video track's natural
        // size so the aspect-FILL toggle actually covers the watch display
        // (VideoPlayer otherwise only ever letterboxes — no videoGravity on
        // watchOS). The factor is how much we must enlarge the fitted picture so
        // its short side reaches the screen edge.
        if !isAudio {
            videoFillScale = await Self.fillScale(for: asset)
        }

        // Now Playing: wire the system card + remote commands for this AV
        // item, then publish initial metadata with artwork. This is what
        // surfaces background-audio controls and the system output-route
        // control (watchOS has no public route-picker to present directly).
        wireNowPlayingCommands()
        publishNowPlaying(replaceArtwork: true)

        // Periodic time updates for the scrub readout.
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            let me = self
            let seconds = CMTimeGetSeconds(t)
            Task { @MainActor in
                guard let me, !me.isScrubbing else { return }
                me.currentTime = seconds
                me.publishNowPlaying(replaceArtwork: false)
                me.recordProgressThrottled(entry: entry)
            }
        }

        // Wait-for-end: advance only when playback reaches its natural end.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            let me = self
            Task { @MainActor in me?.handlePlaybackEnded() }
        }

        // Surface AVPlayer/AVAsset failures into the per-item diagnostic so a
        // blank/dead video screen reads "Play error: …" instead of silence.
        failedToPlayObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let me = self
            let reason = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?
                .localizedDescription ?? "playback failed"
            Task { @MainActor in me?.recordPlayError(entry: entry, reason: reason) }
        }

        // RESUME: if this is the item the player OPENED with (not an
        // auto-advanced one) and there's a sensible saved mid-point, seek there
        // before playing so the user picks up where they left off. Consumes the
        // resume token so a later re-prepare of the same item doesn't re-seek.
        if resumeItemID == entry.id {
            resumeItemID = nil
            if let resume = progressStore.resumePosition(for: entry),
               duration == 0 || resume < duration {
                let target = CMTime(seconds: resume, preferredTimescale: 600)
                await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                currentTime = resume
            }
        }

        player.play()
        isPlaying = true

        // A failed AVPlayerItem won't post DidPlayToEnd — capture its error.
        if let err = item.error {
            recordPlayError(entry: entry, reason: err.localizedDescription)
        }
    }

    private func recordPlayError(entry: WatchManifestEntry, reason: String) {
        errorMessage = reason
        coordinator?.lastError[entry.id] = "play: \(reason)"
    }

    // MARK: Recently-played + resume-position recording

    /// Throttled progress write driven by the periodic time observer — persists
    /// the current position to the iCloud KVS store every few seconds while
    /// playing (hidden items are dropped inside the store for privacy).
    private func recordProgressThrottled(entry: WatchManifestEntry) {
        guard isPlaying, duration > 0, currentTime > 0 else { return }
        let now = Date()
        guard now.timeIntervalSince(lastProgressWrite) >= Self.progressWriteInterval else { return }
        lastProgressWrite = now
        progressStore.record(entry: entry, position: currentTime, duration: duration)
    }

    /// Flush the current position immediately (pause / leaving the item /
    /// teardown). Records nothing useful for a fresh-at-start item, and the
    /// store ignores hidden items.
    private func flushProgress() {
        guard let entry = currentEntry, entry.kind != .photo,
              duration > 0, currentTime > 0 else { return }
        lastProgressWrite = Date()
        progressStore.record(entry: entry, position: currentTime, duration: duration)
    }

    /// 886: the crop-to-FILL scale for `asset` — how much to enlarge the fitted
    /// VideoPlayer so the video's short side reaches the watch screen edge (the
    /// only way to fake aspect-fill without a frame API). Returns 1 (no overscan)
    /// when the size can't be read.
    private static func fillScale(for asset: AVURLAsset) async -> CGFloat {
        guard
            let track = try? await asset.loadTracks(withMediaType: .video).first,
            let size = try? await track.load(.naturalSize),
            let transform = try? await track.load(.preferredTransform),
            size.width > 0, size.height > 0
        else { return 1 }
        let oriented = size.applying(transform)
        let videoAspect = abs(oriented.width) / max(1, abs(oriented.height))
        guard videoAspect > 0 else { return 1 }
        let screenAspect = watchPanelAspect
        // Fit fills one axis; fill needs to also cover the other. The ratio of
        // the two aspects is exactly that overscan (always ≥ 1).
        let scale = max(videoAspect / screenAspect, screenAspect / videoAspect)
        // Clamp so a wildly off aspect can't zoom absurdly.
        return min(max(scale, 1), 3)
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        // activate(options:) was watchOS-only; iOS 27 introduces it with 27.0
        // availability, which breaks this shared file against the 26.0 target.
        #if os(watchOS)
        session.activate(options: []) { _, _ in }
        #else
        if #available(iOS 27.0, *) {
            session.activate(options: []) { _, _ in }
        } else {
            try? session.setActive(true)
        }
        #endif
    }

    /// Video uses a movie-playback session (PRIORITY 1c best-effort keep-awake):
    /// an active .playback / .moviePlayback session marks the app as active
    /// media so the screen stays on longer than idle while the inline movie
    /// plays. There is no public watchOS API to FORCE the display fully on for
    /// arbitrary video (WKExtendedRuntimeSession needs a self-care/workout
    /// session type + entitlement and rejects media), so this is the best
    /// feasible keep-awake.
    private func configureVideoAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, policy: .default)
        // activate(options:) was watchOS-only; iOS 27 introduces it with 27.0
        // availability, which breaks this shared file against the 26.0 target.
        #if os(watchOS)
        session.activate(options: []) { _, _ in }
        #else
        if #available(iOS 27.0, *) {
            session.activate(options: []) { _, _ in }
        } else {
            try? session.setActive(true)
        }
        #endif
    }

    // MARK: Now Playing (system card + remote commands + route control)

    private func wireNowPlayingCommands() {
        nowPlayingActive = true
        nowPlaying.attachCommands(
            play: { [weak self] in self?.remotePlay() },
            pause: { [weak self] in self?.remotePause() },
            toggle: { [weak self] in self?.togglePlayPause() },
            next: { [weak self] in self?.next() },
            previous: { [weak self] in self?.previous() },
            seek: { [weak self] t in self?.remoteSeek(to: t) }
        )
    }

    private func currentNowPlayingState() -> WatchNowPlayingState {
        let entry = currentEntry
        let isAudio = entry?.kind == .audio
        return WatchNowPlayingState(
            title: entry?.displayTitle ?? "",
            albumTitle: isAudio ? (entry?.music?.album ?? Self.folderTail(entry?.folder)) : nil,
            duration: duration,
            elapsed: currentTime,
            isPlaying: isPlaying,
            isAudio: isAudio
        )
    }

    private func publishNowPlaying(replaceArtwork: Bool) {
        guard nowPlayingActive else { return }
        nowPlaying.update(
            state: currentNowPlayingState(),
            artwork: replaceArtwork ? coverArtwork : nil,
            replaceArtwork: replaceArtwork)
    }

    private static func folderTail(_ folder: String?) -> String? {
        guard let folder, !folder.isEmpty else { return nil }
        if let last = folder.split(separator: "/").last, !last.contains(":") {
            return String(last)
        }
        return folder.hasSuffix(":") ? String(folder.dropLast()) : folder
    }

    private func remotePlay() {
        guard let player = avPlayerStorage else { return }
        player.play(); isPlaying = true
        publishNowPlaying(replaceArtwork: false)
    }

    private func remotePause() {
        guard let player = avPlayerStorage else { return }
        player.pause(); isPlaying = false
        flushProgress()   // persist resume point on pause
        publishNowPlaying(replaceArtwork: false)
    }

    private func remoteSeek(to seconds: TimeInterval) {
        guard let player = avPlayerStorage, duration > 0 else { return }
        let target = CMTime(seconds: max(0, min(seconds, duration)), preferredTimescale: 600)
        currentTime = CMTimeGetSeconds(target)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            let me = self
            Task { @MainActor in me?.publishNowPlaying(replaceArtwork: false) }
        }
    }

    /// Pull embedded cover art (ID3 / iTunes / common metadata).
    private static func extractArtwork(from asset: AVURLAsset) async -> UIImage? {
        guard let common = try? await asset.load(.commonMetadata) else { return nil }
        let artworkItems = AVMetadataItem.metadataItems(
            from: common, filteredByIdentifier: .commonIdentifierArtwork)
        for item in artworkItems {
            if let data = try? await item.load(.dataValue), let img = UIImage(data: data) {
                return img
            }
            if let data = (try? await item.load(.value)) as? Data, let img = UIImage(data: data) {
                return img
            }
        }
        return nil
    }

    // MARK: Auto-advance gating (wait-for-end)

    /// Called when a play-to-end item finishes (video/audio natural end, or
    /// the animated whole-loop window elapses, or a static dwell fires).
    private func handlePlaybackEnded() {
        // Natural end → mark the item complete so its resume is cleared (it
        // stays in recents at position 0 but won't resume a finished item).
        if let entry = currentEntry, entry.kind != .photo {
            progressStore.markComplete(entry: entry)
        }
        guard isSlideshowPlaying else {
            // Not in slideshow: honour repeat-one by replaying, else stop at end.
            if navigator.repeatMode == .one { replayCurrent() }
            else { isPlaying = false }
            return
        }
        let mayAdvance = WatchAdvanceGate.mayAdvance(
            nature: currentNature, dwellElapsed: true, playbackCompleted: true)
        guard mayAdvance else { return }
        advanceAuto()
    }

    private func handleDwellFired() {
        guard isSlideshowPlaying else { return }
        let mayAdvance = WatchAdvanceGate.mayAdvance(
            nature: .staticImage, dwellElapsed: true, playbackCompleted: false)
        guard mayAdvance else { return }
        advanceAuto()
    }

    private func advanceAuto() {
        switch navigator.advance() {
        case .stop:
            stopSlideshow()
        case .repeatCurrent:
            replayCurrent()
        case .move:
            objectWillChange.send()  // navigator.index changed → currentEntry/task id changes
        }
    }

    private func replayCurrent() {
        if let player = avPlayerStorage {
            // Video + audio both run through AVPlayer now — seek to start + play.
            player.seek(to: .zero)
            player.play()
            isPlaying = true
        } else if isAnimatedImage, let url = displayURL {
            // Re-arm the animated whole-loop window for another pass.
            armAnimatedTimer(url: url)
        } else if currentNature == .staticImage {
            armDwellTimer()
        }
    }

    // MARK: Timers

    private func armDwellTimer() {
        dwellTimer?.invalidate()
        dwellTimer = Timer.scheduledTimer(withTimeInterval: slideshowDuration, repeats: false) { [weak self] _ in
            let me = self
            Task { @MainActor in me?.handleDwellFired() }
        }
    }

    private func armAnimatedTimer(url: URL) {
        animatedTimer?.invalidate()
        let loop = WatchAnimatedImageProbe.loopDuration(of: url)
        let window = WatchAnimatedImage.displayDuration(
            loopDuration: loop ?? 0, slideshowDuration: slideshowDuration)
        animatedTimer = Timer.scheduledTimer(withTimeInterval: window, repeats: false) { [weak self] _ in
            let me = self
            Task { @MainActor in me?.handlePlaybackEnded() }
        }
    }

    // MARK: Transport controls

    func togglePlayPause() {
        if let player = avPlayerStorage {
            // Video + audio: drive the shared AVPlayer.
            if isPlaying {
                player.pause()
                isPlaying = false
                flushProgress()   // persist resume point on pause
            } else {
                player.play()
                isPlaying = true
                // Pressing play engages continuous play-through: when this track
                // reaches its end, advance to the next item in the folder /
                // favorites instead of stopping dead. Previously only the
                // separate "Slideshow" button set this, so pressing play on a
                // video in the slideshow view left it freezing at the end.
                isSlideshowPlaying = true
            }
            publishNowPlaying(replaceArtwork: false)
        } else {
            // For images, play/pause toggles the slideshow.
            toggleSlideshow()
        }
    }

    func next() {
        applyManualStep(navigator.advance())
    }

    func previous() {
        applyManualStep(navigator.back())
    }

    private func applyManualStep(_ step: WatchPlaylistNavigator.Step) {
        switch step {
        case .stop:
            stopSlideshow()
        case .repeatCurrent:
            replayCurrent()
        case .move:
            objectWillChange.send()  // index changed → .task(id:) re-prepares
        }
    }

    func cycleRepeatMode() {
        navigator.cycleRepeatMode()
    }

    func toggleShuffle() {
        navigator.setShuffled(!navigator.isShuffled)
    }

    func toggleSlideshow() {
        if isSlideshowPlaying { stopSlideshow() } else { startSlideshow() }
    }

    private func startSlideshow() {
        isSlideshowPlaying = true
        switch currentNature {
        case .staticImage:
            armDwellTimer()
        case .playsToEnd:
            if let player = avPlayerStorage {
                if player.currentItem?.currentTime() == player.currentItem?.duration {
                    player.seek(to: .zero)
                }
                player.play()
                isPlaying = true
            } else if isAnimatedImage, let url = displayURL {
                armAnimatedTimer(url: url)
            }
        }
    }

    private func stopSlideshow() {
        isSlideshowPlaying = false
        dwellTimer?.invalidate(); dwellTimer = nil
        animatedTimer?.invalidate(); animatedTimer = nil
    }

    // MARK: Scrubbing

    var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(1, max(0, currentTime / duration))
    }

    var elapsedText: String { Self.timeText(currentTime) }
    var remainingText: String { "-" + Self.timeText(max(0, duration - currentTime)) }

    func beginScrub() {
        isScrubbing = true
    }

    func scrub(toFraction frac: Double) {
        guard duration > 0 else { return }
        currentTime = frac * duration
    }

    func endScrub() {
        commitScrub()
    }

    /// Debounced commit for the Digital Crown (which fires continuously).
    func scheduleScrubCommit() {
        scrubCommitTimer?.invalidate()
        scrubCommitTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
            let me = self
            Task { @MainActor in me?.commitScrub() }
        }
    }

    private func commitScrub() {
        guard let player = avPlayerStorage, duration > 0 else { isScrubbing = false; return }
        let target = CMTime(seconds: currentTime, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            let me = self
            Task { @MainActor in me?.isScrubbing = false }
        }
    }

    private static func timeText(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: Teardown

    private func tearDownPlayback() {
        dwellTimer?.invalidate(); dwellTimer = nil
        animatedTimer?.invalidate(); animatedTimer = nil
        scrubCommitTimer?.invalidate(); scrubCommitTimer = nil
        isVideoItem = false
        if let timeObserver { avPlayerStorage?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        videoFillScale = 1
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let failedToPlayObserver { NotificationCenter.default.removeObserver(failedToPlayObserver) }
        failedToPlayObserver = nil
        avPlayerStorage?.pause()
        avPlayerStorage = nil
        isPlaying = false
        if nowPlayingActive {
            nowPlaying.clear()
            nowPlayingActive = false
        }
        // Reap the plaintext temp for the item we're leaving.
        if let url = displayURL {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    func teardown() {
        // Persist the resume point for the item we're leaving BEFORE tearing the
        // player down (flushProgress is a no-op for hidden items / photos).
        flushProgress()
        stopSlideshow()
        tearDownPlayback()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
