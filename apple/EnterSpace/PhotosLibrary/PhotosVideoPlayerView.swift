//
//  PhotosVideoPlayerView.swift
//  Enter Space
//
//  Inline AVPlayer for video / Live Photo items inside the Photos Library
//  viewer. Reuses the app's remote streaming transport: the rclone RC HTTPS
//  listener + `AVURLAsset.makeForRCStream` (MediaStream), which rewrites the
//  loopback HTTPS URL to the `RCStreamingResourceLoader` sentinel scheme so
//  byte fetches go through the self-signed-cert-pinning session — exactly the
//  same path RemoteThumbnailLoader.fetchVideoThumbnail() and the media gallery
//  use.
//
//  URL construction mirrors RemoteThumbnailLoader.buildHTTPURL/authHeader
//  (those are `private` in an out-of-scope file, so the small amount of logic
//  is replicated here rather than reached across the module boundary).
//
//  iOS/macOS only — excluded from the EnterSpaceTV target (membership
//  exception + the `#if !os(tvOS)` guard below), like the rest of
//  PhotosLibrary/.
//

#if !os(tvOS)

import SwiftUI
import AVKit
import MediaStream

/// A centered, chrome-standard video player for one remote media item. Builds
/// its `AVPlayer` lazily against the RC stream and tears it down when the item
/// changes or the view disappears.
struct PhotosVideoPlayerView: View {
    let item: MediaIndexItem
    /// Autostart playback (true when the viewer opens directly on a video).
    var autoplay: Bool = true
    /// Show the AVPlayer transport controls. false = chrome-less playback used
    /// for Live Photo motion (press-and-hold), which loops silently.
    var showsControls: Bool = true
    /// Hide the built-in "can't play" placeholder. Live-motion playback sets
    /// this so a failed `.mov` reveals the still underneath instead of a black
    /// error card. Failure is reported through `onFailed`.
    var showsUnavailablePlaceholder: Bool = true
    /// Fired once the player item reaches `.readyToPlay` (first real frame is
    /// imminent) — Live motion uses it to cross-fade off the still only when
    /// there's actually something to show.
    var onReady: (() -> Void)?
    /// Fired when the asset can't be played (bad/missing URL, 404, decode
    /// failure). Live motion uses it to stay on the still.
    var onFailed: (() -> Void)?
    /// Chrome-less playback only: play the motion ONCE, with sound, and call
    /// this at the end — the Live Photo badge's "play" (press-and-hold keeps
    /// the silent loop).
    var onPlayedToEnd: (() -> Void)? = nil

    @State private var player: AVPlayer?
    @State private var failed = false
    @State private var loopObserver: NSObjectProtocol?
    @State private var statusObserver: NSKeyValueObservation?

    var body: some View {
        ZStack {
            if let player {
                if showsControls {
                    #if os(macOS)
                    // FLOATING controls (QuickTime-style, bottom-centered),
                    // NOT SwiftUI VideoPlayer: that wraps AVPlayerView's
                    // .inline style, which pins a volume strip to the view's
                    // TOP-RIGHT on hover — directly under the viewer's glass
                    // top bar (same collision Theater hit; same fix).
                    MacFloatingPlayerView(player: player)
                        .background(Color.black)
                    #else
                    VideoPlayer(player: player)
                        .background(Color.black)
                    #endif
                } else {
                    // Chrome-less surface for Live-motion playback.
                    ChromelessPlayerView(player: player)
                }
            } else if failed && showsUnavailablePlaceholder {
                unavailable
            } else if !failed {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
            }
        }
        .task(id: item.id) {
            failed = false
            teardown()
            // AVURLAsset creation + AVPlayerItem observation happen here off the
            // main render pass; property loading is async (see loadPlayable) so
            // opening a video never blocks the main thread (the beachball bug).
            guard let made = await Self.makePlayer(for: item) else {
                if Task.isCancelled { return }
                failed = true
                onFailed?()
                return
            }
            // View was reused/dismissed while the player warmed up — drop it.
            if Task.isCancelled {
                made.pause()
                return
            }
            // Live motion loops back to the start while held — or, when the
            // caller wants a single play-through, plays once with sound.
            if !showsControls {
                if let onPlayedToEnd {
                    made.actionAtItemEnd = .pause
                    loopObserver = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime,
                        object: made.currentItem,
                        queue: .main
                    ) { _ in
                        Task { @MainActor in onPlayedToEnd() }
                    }
                } else {
                    made.actionAtItemEnd = .none
                    loopObserver = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime,
                        object: made.currentItem,
                        queue: .main
                    ) { _ in
                        made.seek(to: .zero)
                        made.play()
                    }
                    made.isMuted = true
                }
            }
            // Observe item status so a 404/decode failure surfaces as `onFailed`
            // (Live motion falls back to the still) and readiness cross-fades.
            if let currentItem = made.currentItem {
                statusObserver = currentItem.observe(\.status, options: [.new]) { obsItem, _ in
                    Task { @MainActor in
                        switch obsItem.status {
                        case .readyToPlay:
                            onReady?()
                        case .failed:
                            failed = true
                            onFailed?()
                        default:
                            break
                        }
                    }
                }
            }
            player = made
            if autoplay { made.play() }
        }
        .onDisappear { teardown() }
    }

    private func teardown() {
        statusObserver?.invalidate()
        statusObserver = nil
        player?.pause()
        player = nil
        if let loopObserver {
            NotificationCenter.default.removeObserver(loopObserver)
            self.loopObserver = nil
        }
    }

    private var unavailable: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
            Text("Can't play this video")
                .font(.headline)
        }
        .foregroundStyle(.white.opacity(0.85))
    }

    // MARK: - Streaming player construction

    /// Build an `AVPlayer` streaming `item` over the RC HTTPS listener.
    ///
    /// ASYNC so the heavy AVFoundation setup — asset creation and the
    /// `load(.isPlayable)` key fetch — runs off the main actor. Opening a video
    /// used to build the asset and let AVPlayer synchronously fault in playable
    /// state on the main thread, which beach-balled the window for a few
    /// seconds. We now pre-load `.isPlayable` in the background and only build
    /// the player once that resolves; a non-playable asset returns nil so the
    /// caller shows the fallback (still for Live motion, placeholder for video).
    static func makePlayer(for item: MediaIndexItem) async -> AVPlayer? {
        // OFFLINE-FIRST: a downloaded video plays from its decrypted scratch
        // file (OfflineMediaStore.fileURL) — no RC listener, no network.
        if let offlineURL = await PhotosOfflineMedia.fileURLIfStored(item) {
            let asset = AVURLAsset(url: offlineURL)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            if playable {
                let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player.actionAtItemEnd = .pause
                return player
            }
        }
        guard let url = PhotosRCStream.url(remote: item.remote, path: item.path) else {
            return nil
        }
        var options: [String: Any] = [
            AVURLAssetPreferPreciseDurationAndTimingKey: false
        ]
        if let auth = PhotosRCStream.authHeader() {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": auth]
        }
        // makeForRCStream rewrites the loopback HTTPS URL to the sentinel
        // scheme so RCStreamingResourceLoader handles the self-signed TLS.
        let asset = AVURLAsset.makeForRCStream(url: url, options: options)

        // Pre-warm playability off the main thread. If the asset can't play
        // (bad path / 404 / unsupported), bail early — the item-status observer
        // in the view would also catch it, but resolving here keeps the main
        // thread free and lets callers fall back immediately.
        let playable = (try? await asset.load(.isPlayable)) ?? false
        guard playable else { return nil }

        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.actionAtItemEnd = .pause
        return player
    }

    /// Is `item` a Live Photo's motion movie? true = it carries Apple's
    /// content identifier (`com.apple.quicktime.content.identifier`), false =
    /// it's an ordinary video, nil = it couldn't be opened (missing file, or a
    /// case variant of the name that isn't there).
    static func liveMotionCheck(for item: MediaIndexItem) async -> Bool? {
        guard let asset = await makePlayer(for: item)?.currentItem?.asset else { return nil }
        let common = (try? await asset.load(.metadata)) ?? []
        if !AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .quickTimeMetadataContentIdentifier).isEmpty {
            return true
        }
        let quickTime = (try? await asset.loadMetadata(for: .quickTimeMetadata)) ?? []
        return !AVMetadataItem.metadataItems(from: quickTime,
                                             filteredByIdentifier: .quickTimeMetadataContentIdentifier).isEmpty
    }

    // URL + Basic-auth construction lives in `PhotosRCStream`
    // (PhotosVideoInfo.swift) — one definition for the player, the EXIF
    // loader, and the video info loader.
}

// MARK: - Chrome-less player (Live Photo motion)

/// An `AVPlayerLayer`-backed surface with no transport controls, used for Live
/// Photo motion playback (press-and-hold). `VideoPlayer` always draws its own
/// controls, so Live motion uses this bare layer instead.
private struct ChromelessPlayerView {
    let player: AVPlayer
}

#if os(macOS)
/// AVPlayerView with FLOATING transport controls (QuickTime-style,
/// bottom-centered) for the Photos viewer's videos. SwiftUI's `VideoPlayer`
/// uses the `.inline` style whose hover volume strip pins to the view's
/// top-right — directly under the viewer's glass top bar (the exact
/// collision `TheaterVideoPlayer` already solved the same way).
struct MacFloatingPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.allowsPictureInPicturePlayback = true
        view.showsFullScreenToggleButton = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

extension ChromelessPlayerView: NSViewRepresentable {
    func makeNSView(context: Context) -> PlayerNSView {
        let v = PlayerNSView()
        v.playerLayer.player = player
        return v
    }
    func updateNSView(_ nsView: PlayerNSView, context: Context) {
        nsView.playerLayer.player = player
    }

    final class PlayerNSView: NSView {
        let playerLayer = AVPlayerLayer()
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            // Fill, not fit: Live motion is laid over its still and must
            // cover the still's frame exactly (see LivePhotoView).
            playerLayer.videoGravity = .resizeAspectFill
            layer?.masksToBounds = true
            layer?.addSublayer(playerLayer)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layout() {
            super.layout()
            playerLayer.frame = bounds
        }
    }
}
#else
extension ChromelessPlayerView: UIViewRepresentable {
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        return v
    }
    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.playerLayer.player = player
    }

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        override init(frame: CGRect) {
            super.init(frame: frame)
            // Fill, not fit: Live motion is laid over its still and must
            // cover the still's frame exactly (see LivePhotoView).
            playerLayer.videoGravity = .resizeAspectFill
            clipsToBounds = true
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}
#endif

#endif
