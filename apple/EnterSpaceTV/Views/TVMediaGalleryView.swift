//
//  TVMediaGalleryView.swift
//  EnterSpaceTV
//
//  Full-screen media viewer for tvOS.
//  - AVPlayerViewController for native video scrubbing/subtitles/audio tracks
//  - Cross-dissolve transitions between images
//  - Preloads next image in background
//  - Smart slideshow: videos wait for end, animated images adjust duration
//  - Playback position memory via iCloud KV Store with resume dialog
//  - Single-tap up = native video controls; double-tap up = slideshow overlay
//

import SwiftUI
import MediaStream
import AVKit

// MARK: - Full-Screen Media Viewer

struct TVMediaGalleryView: View {
    @Environment(\.dismiss) private var dismiss

    let remote: String
    let mediaFiles: [RemoteFile]
    let allFilenames: [String]
    let currentPath: String
    let startIndex: Int
    /// File path to start on — resolved after companion filtering for accurate index
    let startFilePath: String?

    /// Optional caller-supplied item list. When non-nil, the view skips
    /// its normal `mediaFiles → TVRemoteFileMediaItem` conversion step
    /// in `onAppear` and uses these items directly. Used by the comic
    /// gallery (TVRemoteFilesView → CBZ tap) to feed
    /// `EncryptedComicPageMediaItem`s into the same slideshow UI
    /// without having to write decrypted pages to a rclone-served path.
    let prebuiltItems: [any MediaItem]?

    /// Optional callback fired whenever the displayed index changes.
    /// The comic flow uses this to persist `PlaybackPositionStore.saveComicPage`
    /// against the SOURCE archive (rather than the per-session temp folder
    /// that the items themselves point at).
    let onIndexChange: ((Int) -> Void)?

    /// Initial-index resolver for pre-built sessions. Lets the comic
    /// flow honour its iCloud-synced bookmark without piggybacking on
    /// `startFilePath` (which doesn't fit the comic-page-by-index model).
    let initialIndexResolver: (() -> Int)?

    /// Window title shown in the slideshow overlay's title line for
    /// pre-built sessions (e.g. the comic's archive name). Ignored
    /// when items have their own meaningful display filenames.
    let sessionTitle: String?

    /// Standard initializer for the existing remote-files entrypoint.
    /// Keeps backward-compatible behaviour for `TVRemoteFilesView`.
    init(remote: String,
         mediaFiles: [RemoteFile],
         allFilenames: [String],
         currentPath: String,
         startIndex: Int,
         startFilePath: String?) {
        self.remote = remote
        self.mediaFiles = mediaFiles
        self.allFilenames = allFilenames
        self.currentPath = currentPath
        self.startIndex = startIndex
        self.startFilePath = startFilePath
        self.prebuiltItems = nil
        self.onIndexChange = nil
        self.initialIndexResolver = nil
        self.sessionTitle = nil
    }

    /// Pre-built item entrypoint — used by the comic gallery. The
    /// `mediaFiles`/`allFilenames`/`currentPath` fields are populated
    /// with placeholder values that the view never reads when
    /// `prebuiltItems` is non-nil.
    init(items: [any MediaItem],
         sessionTitle: String,
         remoteForStorage: String = "local",
         initialIndexResolver: @escaping () -> Int,
         onIndexChange: @escaping (Int) -> Void) {
        self.remote = remoteForStorage
        self.mediaFiles = []
        self.allFilenames = []
        self.currentPath = ""
        self.startIndex = 0
        self.startFilePath = nil
        self.prebuiltItems = items
        self.onIndexChange = onIndexChange
        self.initialIndexResolver = initialIndexResolver
        self.sessionTitle = sessionTitle
    }

    /// Testability seam: lets a hosted instance start with the controls
    /// overlay open, the slideshow running, loop / shuffle set. The defaults
    /// are exactly the production start state.
    var initialState = TVGalleryInitialState()

    func startingWith(_ state: TVGalleryInitialState) -> TVMediaGalleryView {
        var copy = self
        copy.initialState = state
        return copy
    }

    @State private var mediaItems: [any MediaItem] = []
    @State private var currentIndex: Int = 0
    @State private var showControls = false
    @State private var controlsTimer: Timer?

    // Slideshow
    @State private var slideshowActive = false
    @State private var slideshowTimer: Timer?
    @State private var slideshowInterval: TimeInterval = 5

    // Loop & Shuffle
    @State private var loopMode: LoopMode = .off
    @State private var shuffleEnabled = false
    @State private var shuffledOrder: [Int] = []
    @State private var shufflePosition = 0

    // Video
    @State private var player: AVPlayer?
    @State private var endObserver: NSObjectProtocol?
    @State private var progressObserver: Any?
    @State private var videoProgress: Double = 0
    @State private var videoDuration: Double = 0
    /// True while AVPlayer is `.waitingToPlayAtSpecifiedRate` — i.e.
    /// buffering or stalled. Drives the loading-indicator overlay on
    /// video items.
    @State private var isPlayerBuffering: Bool = false
    /// KVO handle for `player.timeControlStatus` so we can update the
    /// `isPlayerBuffering` flag in real time.
    @State private var timeControlObserver: NSKeyValueObservation?
    /// Why the current video or song is not playing.
    @State private var playbackFailure: TVPlaybackFailure?
    /// It has been loading long enough to say so.
    @State private var playbackSlow = false
    @State private var playbackWatch = TVPlaybackWatch()
    @State private var retrySeek: Double = 0

    // VR Video
    @State private var vrVideoURL: URL?
    @State private var vrAuthHeaders: [String: String] = [:]
    /// Manual VR projection override — keyed by item index
    @State private var vrProjectionOverrides: [Int: VRProjection] = [:]
    /// External seek request for VR player
    @State private var vrSeekRequest: Double?
    /// Scrub mode for VR scrub bar in slideshow controls
    @State private var vrScrubMode = false
    /// Whether auto-loop was applied for the current item (so we don't override user changes)
    @State private var autoLoopApplied = false
    @State private var vrScrubPreviewTime: Double = 0

    // Image preloading
    @State private var currentImage: UIImage?
    @State private var previousImage: UIImage?  // Kept visible during cross-dissolve
    @State private var nextImage: UIImage?
    @State private var isLoadingImage = false

    // Resume dialog
    @State private var showResumeDialog = false
    @State private var savedPosition: Double = 0

    // Hint overlay
    @State private var showControlsHint = false

    // Projection picker open state — prevents controls auto-dismiss and suppresses loop seek
    @State private var projectionPickerOpen = false

    // Focus management for the slideshow controls overlay.
    // Center-click on the touch surface routes through handleSelectPress
    // which opens the controls AND sets focus directly to the scrub bar
    // (when a video is showing), so the next swipe scrubs immediately.
    enum ControlFocus: Hashable { case scrubBar }
    @FocusState private var focusedControl: ControlFocus?

    // Audio / subtitle track selection — populated from
    // AVAsset.mediaSelectionGroup for the current video item.
    @State private var audioTracks: [AVMediaSelectionOption] = []
    @State private var subtitleTracks: [AVMediaSelectionOption] = []
    @State private var audioGroup: AVMediaSelectionGroup?
    @State private var subtitleGroup: AVMediaSelectionGroup?
    /// Currently-selected subtitle option (nil = off).
    /// Tracked locally so the menu can show a checkmark.
    @State private var selectedSubtitle: AVMediaSelectionOption?
    @State private var selectedAudio: AVMediaSelectionOption?

    // Raw audio tracks — fallback for files (typically MKV) whose
    // audio streams aren't tagged as media-selection alternates. When
    // populated we drive audio switching via AVMutableAudioMix volume
    // gating rather than AVPlayerItem.select(_:in:).
    @State private var rawAudioTracks: [AVAssetTrack] = []
    /// Language tag per raw audio track, resolved via the async
    /// `load(.languageCode)` API at track-load time (the synchronous
    /// `AVAssetTrack.languageCode` accessor is deprecated). Index-aligned
    /// with `rawAudioTracks`; empty string when a track has no language.
    @State private var rawAudioTrackLangs: [String] = []
    @State private var selectedRawAudioIndex: Int = 0

    // (Subtitle rendering is handled natively by AVPlayerLayer when
    // the user selects a legible option via AVPlayerItem.select(_:in:);
    // no custom overlay needed.)

    enum LoopMode: String {
        case off = "Off"
        case all = "All"
        case one = "One"
    }

    private var item: (any MediaItem)? {
        guard !mediaItems.isEmpty, currentIndex >= 0, currentIndex < mediaItems.count else { return nil }
        return mediaItems[currentIndex]
    }

    /// Effective VR projection for an item (manual override takes priority over auto-detected).
    /// Comic / non-remote items never have a baseline projection — they're still images.
    private func effectiveVRProjection(for index: Int) -> VRProjection? {
        if let manual = vrProjectionOverrides[index] { return manual }
        guard mediaItems.indices.contains(index) else { return nil }
        return (mediaItems[index] as? TVRemoteFileMediaItem)?.vrProjection
    }

    /// Display name for any item in the gallery. Prefers the
    /// TVRemoteFileMediaItem's `displayFilename` (decoded for crypt
    /// remotes); falls back to other concrete item types' file names,
    /// and finally to the session title for pre-built sessions.
    private func displayName(of item: any MediaItem) -> String {
        if let tv = item as? TVRemoteFileMediaItem { return tv.displayFilename }
        if let comic = item as? EncryptedComicPageMediaItem { return comic.filename }
        return sessionTitle ?? "Untitled"
    }

    /// `(remote, path)` pair for `PlaybackPositionStore` / `VRProjectionStore`
    /// keying. Comic / non-remote items return nil here — the comic
    /// flow uses its own `saveComicPage` bookmark path via the
    /// `onIndexChange` callback rather than the per-item save.
    private func storageKey(for item: any MediaItem) -> (remote: String, path: String)? {
        if let tv = item as? TVRemoteFileMediaItem {
            return (tv.remote, tv.remotePath)
        }
        return nil
    }

    /// Flat crop projection for the current item (SBS/TB/HSBS/HTB — not sphere-based)
    /// Returns nil for .flat (no crop needed) and sphere modes
    private var flatCropProjection: VRProjection? {
        guard let proj = effectiveVRProjection(for: currentIndex), !proj.requiresSphere else { return nil }
        if proj == .flat { return nil }
        return proj
    }

    private var nextItem: (any MediaItem)? {
        let next = nextIndex
        guard next != currentIndex, next >= 0, next < mediaItems.count else { return nil }
        return mediaItems[next]
    }

    private var navState: TVGalleryNavState {
        TVGalleryNavState(
            count: mediaItems.count,
            currentIndex: currentIndex,
            shuffleEnabled: shuffleEnabled,
            shuffledOrder: shuffledOrder,
            shufflePosition: shufflePosition,
            loopMode: loopMode
        )
    }

    private var nextIndex: Int {
        TVGalleryNav.peekNext(navState)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let failure = playbackFailure {
                TVPlaybackErrorView(failure: failure, isAudio: item?.type == .audio,
                                    retry: { retryPlayback() }, close: { dismiss() })
            } else if let item = item {
                // Image content with cross-dissolve
                if item.type == .image || item.type == .animatedImage {
                    imageContentView(for: item)
                        .focusable()
                } else if item.type == .video,
                          let vrProj = effectiveVRProjection(for: currentIndex),
                          vrProj.requiresSphere,
                          let tvItem = item as? TVRemoteFileMediaItem {
                    // VR/360 video: render on interactive sphere. Only
                    // available for true remote items — comic pages
                    // never reach this branch.
                    if let vrURL = vrVideoURL {
                        VRVideoPlayerView(
                            url: vrURL,
                            initialProjection: vrProj,
                            authHeaders: vrAuthHeaders,
                            onVideoComplete: { handlePlaybackEnded() },
                            onProjectionChange: { newProjection in
                                vrProjectionOverrides[currentIndex] = newProjection
                                VRProjectionStore.save(
                                    remote: tvItem.remote,
                                    path: tvItem.remotePath,
                                    projection: newProjection
                                )
                            },
                            externalShowControls: showControls,
                            onNextItem: mediaItems.count > 1 ? { navigateNext() } : nil,
                            onPreviousItem: mediaItems.count > 1 ? { navigatePrevious() } : nil,
                            mediaItem: tvItem,
                            onTimeUpdate: { time, dur in
                                videoProgress = time
                                if videoDuration == 0 && dur > 0 {
                                    applyAutoLoopIfNeeded(duration: dur)
                                }
                                videoDuration = dur
                            },
                            externalSeekRequest: $vrSeekRequest
                        )
                        .ignoresSafeArea()
                    } else {
                        ProgressView()
                    }
                } else if item.type == .video || item.type == .audio {
                    if player != nil {
                        ZStack {
                            if item.type == .audio {
                                audioBackdropView(for: item)
                            }
                            // Always use TVVideoLayerView (never AVPlayerViewController).
                            // AVPlayerVC captures every Siri Remote input and would
                            // prevent the universal slideshow gesture scheme
                            // (left/right = nav, play/pause = toggle slideshow,
                            // Select = open controls) from working on video items.
                            // Scrubbing happens through the slideshow controls
                            // overlay's scrub bar instead.
                            TVVideoLayerView(player: player!, cropProjection: flatCropProjection)
                                .ignoresSafeArea()
                            // NOTE: NO custom subtitle overlay here.
                            // AVPlayerLayer renders the selected legible
                            // track natively on tvOS 17+. Earlier I
                            // added a custom AVPlayerItemLegibleOutput +
                            // SwiftUI overlay assuming AVPlayerLayer
                            // didn't render — it does — which caused
                            // doubled captions.

                            // Loading / buffering indicator. AVPlayer's
                            // timeControlStatus flips to
                            // .waitingToPlayAtSpecifiedRate any time
                            // playback stalls waiting on more data.
                            // Show a spinner over the stalled frame so
                            // the user knows we're not frozen.
                            if isPlayerBuffering || playbackSlow {
                                ZStack {
                                    Color.black.opacity(0.35)
                                        .ignoresSafeArea()
                                    VStack(spacing: 16) {
                                        ProgressView()
                                            .progressViewStyle(.circular)
                                            .controlSize(.large)
                                            .tint(.white)
                                        Text(playbackSlow ? LocalizedStringKey("Still loading…") : LocalizedStringKey("Loading…"))
                                            .font(.headline)
                                            .foregroundStyle(.white.opacity(0.85))
                                    }
                                }
                                .transition(.opacity)
                                .allowsHitTesting(false)
                            }
                        }
                    } else {
                        ProgressView()
                    }
                }

                // Focus catcher — captures Siri Remote input when controls
                // are hidden so the top-level .onMoveCommand /
                // .onPlayPauseCommand / .onLongPressGesture fire.
                // Skipped for VR sphere (VRVideoPlayerView already owns
                // focus) and when controls are visible (so overlay
                // buttons can claim focus instead).
                if !showControls,
                   effectiveVRProjection(for: currentIndex)?.requiresSphere != true {
                    Color.clear
                        .contentShape(Rectangle())
                        .focusable()
                        .onLongPressGesture(minimumDuration: 0.01) {
                            // Select (center click) — pause playback /
                            // slideshow and open the controls overlay.
                            handleSelectPress()
                        }
                }

                // Slideshow controls overlay
                if showControls {
                    slideshowControlsOverlay(for: item)
                        .transition(.opacity)
                }

                // Brief hint on how to open slideshow controls
                if showControlsHint {
                    controlsHintView(for: item)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            } else {
                ProgressView()
            }
        }
        .animation(.easeInOut(duration: 0.5), value: currentIndex)
        .animation(.easeInOut(duration: 0.25), value: showControls)
        .animation(.easeInOut(duration: 0.4), value: showControlsHint)
        .animation(.easeInOut(duration: 0.2), value: isPlayerBuffering)
        .onExitCommand { handleExit() }
        .onPlayPauseCommand { handlePlayPause() }
        .onMoveCommand { direction in
            switch direction {
            case .up: handleMove(.up)
            case .left: handleMove(.left)
            case .right: handleMove(.right)
            case .down: handleMove(.down)
            @unknown default: break
            }
        }
        .onChange(of: currentIndex) { _, newIndex in
            // Notify the owning view (used by the comic gallery to
            // persist the user's current page bookmark in iCloud).
            onIndexChange?(newIndex)
        }
        .onChange(of: projectionPickerOpen) { _, isOpen in
            if !isOpen {
                // Picker closed — restart controls timer and resume playback if paused at end
                resetControlsTimer()
                if let p = player, p.rate == 0, let currentItem = p.currentItem,
                   currentItem.duration.isNumeric && currentItem.currentTime() >= currentItem.duration {
                    // Video was paused at end while picker was open — re-trigger loop
                    handlePlaybackEnded()
                }
            }
        }
        .onAppear {
            // Prevent device sleep while browsing/playing media
            UIApplication.shared.isIdleTimerDisabled = true

            if let prebuilt = prebuiltItems {
                // Pre-built session (comic gallery). Skip the
                // mediaFiles → TVRemoteFileMediaItem conversion since
                // the items are already constructed.
                mediaItems = prebuilt
                currentIndex = TVGalleryNav.clampedStartIndex(
                    resolved: initialIndexResolver?(), count: mediaItems.count)
            } else {
                // Run sidecar resolver to pair thumbnails/JSON companions
                let pairings = MediaSidecarResolver.resolve(filenames: allFilenames)

                mediaItems = mediaFiles.compactMap { file -> (any MediaItem)? in
                    // Skip companion files
                    if pairings[file.name]?.isCompanionFile == true { return nil }

                    let pairing = pairings[file.name]

                    // Build companion URLs using rclone HTTP serving
                    let thumbURL: URL? = pairing?.thumbnailFilename.flatMap { thumbName in
                        buildCompanionURL(filename: thumbName, basePath: currentPath, remote: remote)
                    }
                    let sidecar: URL? = pairing?.sidecarFilename.flatMap { sidecarName in
                        buildCompanionURL(filename: sidecarName, basePath: currentPath, remote: remote)
                    }

                    // Detect VR projection for video files
                    let ext = (file.name as NSString).pathExtension.lowercased()
                    let isVideo = tvVideoExtensions.contains(ext)
                    let vr: VRProjection? = isVideo ? VRFilenameDetector.detect(filename: file.name) : nil

                    // Check for confirmed animation via thumbnail pairing
                    let confirmedAnimated = ["webp", "heic", "heif"].contains(ext) && pairing?.thumbnailFilename != nil

                    return TVRemoteFileMediaItem(
                        remote: remote, file: file, basePath: currentPath,
                        thumbnailURL: thumbURL, sidecarURL: sidecar,
                        vrProjection: vr, hasConfirmedAnimation: confirmedAnimated
                    )
                }
                // Load saved VR projection overrides from iCloud (only
                // for real remote items — pre-built items don't have a
                // stable remote/path key for VRProjectionStore).
                for (i, item) in mediaItems.enumerated() {
                    if item.type == .video,
                       let tvItem = item as? TVRemoteFileMediaItem,
                       let saved = VRProjectionStore.load(remote: tvItem.remote, path: tvItem.remotePath) {
                        vrProjectionOverrides[i] = saved
                    }
                }

                currentIndex = TVGalleryNav.startIndex(
                    requested: startIndex,
                    startFilename: startFilePath,
                    filenames: mediaItems.map { ($0 as? TVRemoteFileMediaItem)?.filename ?? "" })
            }
            loadCurrentItem()
            applyInitialState()
            // Show controls hint briefly
            showControlsHintBriefly()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            saveCurrentPosition()
            stopSlideshow()
            stopPlayer()
            controlsTimer?.invalidate()
            controlsTimer = nil
            controlsHintTimer?.invalidate()
            controlsHintTimer = nil
        }
        .alert("Resume Playback", isPresented: $showResumeDialog) {
            Button("Resume") {
                startPlayer(seekTo: savedPosition)
            }
            Button("Start from Beginning") {
                startPlayer(seekTo: 0)
            }
        } message: {
            Text("You were at \(formatTime(savedPosition)) of \(formatTime(videoDuration > 0 ? videoDuration : savedPosition + 60))")
        }
    }

    /// D-pad handling. With the controls up, the focused overlay element
    /// consumes the move and only the auto-hide timer is refreshed; the VR
    /// sphere owns its own pan-via-swipe; otherwise left/right navigate and up
    /// reveals the controls (down has no default action).
    private func handleMove(_ move: TVGalleryMove) {
        // On the error screen Left and Right still leave the broken item;
        // Up and Down belong to its buttons.
        if playbackFailure != nil, move == .up || move == .down { return }
        if showControls {
            resetControlsTimer()
            return
        }
        if effectiveVRProjection(for: currentIndex)?.requiresSphere == true {
            return
        }
        switch move {
        case .up:
            handleUpPress()
        case .left:
            navigatePrevious()
        case .right:
            navigateNext()
        case .down:
            break
        }
    }

    /// Runs one scripted remote input through the same handlers the Siri
    /// Remote drives. Only the testability seam calls this.
    private func perform(_ input: TVGalleryRemoteInput) {
        switch input {
        case .move(let move): handleMove(move)
        case .select: handleSelectPress()
        case .playPause: handlePlayPause()
        case .menu: handleExit()
        }
    }

    private func applyInitialState() {
        guard initialState != TVGalleryInitialState() else { return }
        loopMode = initialState.loopMode
        if initialState.shuffle {
            shuffleEnabled = true
            buildShuffledOrder()
        }
        if initialState.slideshowActive { startSlideshow() }
        if initialState.showControls {
            hasOpenedControls = true
            showControls = true
        }
        for input in initialState.script { perform(input) }
    }

    // MARK: - Image Content

    @ViewBuilder
    private func imageContentView(for item: any MediaItem) -> some View {
        ZStack {
            // Previous image stays visible behind for cross-dissolve
            if let prev = previousImage, currentImage == nil {
                if prev.images != nil {
                    TVAnimatedImageView(image: prev)
                        .aspectRatio(contentMode: .fit)
                } else {
                    Image(uiImage: prev)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                }
            }

            if let image = currentImage {
                if image.images != nil {
                    // Animated image — use UIImageView for native animation
                    TVAnimatedImageView(image: image)
                        .aspectRatio(contentMode: .fit)
                        .transition(.opacity)
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .transition(.opacity)
                }
            } else if isLoadingImage {
                // Show spinner only if no previous image to hold
                if previousImage == nil {
                    ProgressView()
                }
            } else if previousImage == nil {
                VStack {
                    Image(systemName: "photo")
                        .font(.system(size: 60))
                        .foregroundStyle(.secondary)
                    Text("Failed to load image")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Audio Backdrop

    @ViewBuilder
    private func audioBackdropView(for item: any MediaItem) -> some View {
        TVAudioMetadataView(player: player, filename: displayName(of: item))
    }

    // MARK: - Controls Hint

    @ViewBuilder
    private func controlsHintView(for item: any MediaItem) -> some View {
        VStack {
            HStack {
                Spacer()
                HStack(spacing: 12) {
                    // Remote icon (chevron up)
                    VStack(spacing: 2) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 14, weight: .bold))
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.white.opacity(0.2))
                            .frame(width: 36, height: 28)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.white.opacity(0.4), lineWidth: 1)
                            )
                    }
                    Text(isSingleTapUp ? "Press Up for slideshow controls" : "Double-tap Up for slideshow controls")
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.trailing, 48)
                .padding(.top, 40)
            }
            Spacer()
        }
    }

    // MARK: - Slideshow Controls Overlay

    @ViewBuilder
    private func slideshowControlsOverlay(for item: any MediaItem) -> some View {
        VStack {
            Spacer()
            VStack(spacing: 0) {
                // File info
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        if let sessionTitle = sessionTitle, prebuiltItems != nil {
                            Text(sessionTitle)
                                .font(.headline)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Text("Page \(currentIndex + 1) of \(mediaItems.count) — \(displayName(of: item))")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text(displayName(of: item))
                                .font(.headline)
                                .lineLimit(3)
                                .truncationMode(.middle)
                            Text("\(currentIndex + 1) of \(mediaItems.count)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 40)
                .padding(.top, 16)
                .padding(.bottom, 12)

                // Scrub bar — shown for any video (regular OR VR) with
                // a known duration. The VR sphere path seeks via
                // vrSeekRequest into VRVideoPlayerView; the regular
                // path seeks the AVPlayer directly.
                if item.type == .video && videoDuration > 0 {
                    HStack(spacing: 8) {
                        Text(formatTime(vrScrubMode ? vrScrubPreviewTime : videoProgress))
                            .font(.caption)
                            .foregroundColor(.white)
                            .monospacedDigit()

                        VRSlideshowScrubBar(
                            currentTime: videoProgress,
                            duration: videoDuration,
                            scrubMode: $vrScrubMode,
                            scrubPreviewTime: $vrScrubPreviewTime,
                            onSeek: { time in
                                if effectiveVRProjection(for: currentIndex)?.requiresSphere == true {
                                    // VR sphere: route through external
                                    // seek request bound into VRVideoPlayerView.
                                    vrSeekRequest = time
                                } else if let p = player {
                                    p.seek(to: CMTime(seconds: time, preferredTimescale: 600),
                                           toleranceBefore: .zero,
                                           toleranceAfter: .zero)
                                    videoProgress = time
                                }
                                resetControlsTimer()
                            }
                        )
                        .focused($focusedControl, equals: .scrubBar)

                        Text(formatTime(videoDuration))
                            .font(.caption)
                            .foregroundColor(.white)
                            .monospacedDigit()
                    }
                    .padding(.horizontal, 40)
                    .padding(.bottom, 12)
                }

                // Control buttons — no backgrounds, just scale
                HStack(spacing: 20) {
                    // Previous
                    TVSlideBtn(icon: "backward.end.fill") {
                        navigatePrevious()
                        resetControlsTimer()
                    }

                    // Play / Pause slideshow
                    TVSlideBtn(icon: slideshowActive ? "pause.fill" : "play.fill") {
                        if slideshowActive { stopSlideshow() } else { startSlideshow() }
                        resetControlsTimer()
                    }

                    // Next
                    TVSlideBtn(icon: "forward.end.fill") {
                        navigateNext()
                        resetControlsTimer()
                    }

                    Spacer().frame(width: 12)

                    // Loop
                    TVSlideBtn(
                        icon: loopIcon,
                        tint: loopMode != .off ? .accentColor : nil
                    ) {
                        cycleLoopMode()
                        resetControlsTimer()
                    }

                    // Shuffle
                    TVSlideBtn(
                        icon: "shuffle",
                        tint: shuffleEnabled ? .accentColor : nil
                    ) {
                        toggleShuffle()
                        resetControlsTimer()
                    }

                    // Interval picker
                    TVIntervalPicker(interval: $slideshowInterval) {
                        if slideshowActive {
                            stopSlideshow()
                            startSlideshow()
                        }
                        resetControlsTimer()
                    }

                    // Audio-track picker (5.1 / stereo / per-language).
                    // Only shown when the asset advertises a choice.
                    if item.type == .video && audioTracks.count > 1 {
                        TVTrackPickerButton(
                            icon: "speaker.wave.2.fill",
                            title: "Audio",
                            options: audioTracks,
                            includeOff: false,
                            includeAuto: true,
                            currentSelection: selectedAudio,
                            label: { label(for: $0) },
                            onSelectOption: { opt in
                                selectAudio(opt)
                                resetControlsTimer()
                            },
                            onSelectAuto: {
                                selectAutomaticMediaTracks()
                                resetControlsTimer()
                            },
                            onSelectOff: nil
                        )
                    } else if item.type == .video && rawAudioTracks.count > 1 {
                        // Raw-track fallback for MKV / containers that
                        // don't expose audio tracks as media-selection
                        // alternates. Driven by AVMutableAudioMix.
                        TVRawAudioPickerButton(
                            icon: "speaker.wave.2.fill",
                            title: "Audio",
                            tracks: rawAudioTracks,
                            trackLangs: rawAudioTrackLangs,
                            selectedIndex: selectedRawAudioIndex,
                            onSelect: { idx in
                                selectRawAudio(idx)
                                resetControlsTimer()
                            }
                        )
                    }

                    // Subtitle / closed-caption picker. Off / Auto /
                    // per-language. Always shown for video items so
                    // the user can turn subs on even if the asset only
                    // advertises a single language.
                    if item.type == .video && !subtitleTracks.isEmpty {
                        TVTrackPickerButton(
                            icon: "captions.bubble.fill",
                            title: "Subtitles",
                            options: subtitleTracks,
                            includeOff: true,
                            includeAuto: true,
                            currentSelection: selectedSubtitle,
                            label: { label(for: $0) },
                            onSelectOption: { opt in
                                selectSubtitle(opt)
                                resetControlsTimer()
                            },
                            onSelectAuto: {
                                selectAutomaticMediaTracks()
                                resetControlsTimer()
                            },
                            onSelectOff: {
                                selectSubtitle(nil)
                                resetControlsTimer()
                            }
                        )
                    }

                    // VR mode toggle (video items only — requires a
                    // remote-file item with an `(remote, path)` key for
                    // VRProjectionStore. Comic / pre-built items skip
                    // this section entirely.)
                    if item.type == .video, let tvItem = item as? TVRemoteFileMediaItem {
                        Spacer().frame(width: 12)

                        TVSlideBtn(
                            icon: "view.3d",
                            tint: effectiveVRProjection(for: currentIndex) != nil ? .accentColor : nil
                        ) {
                            let isActive = effectiveVRProjection(for: currentIndex) != nil
                            if isActive {
                                // VR is active — turn it off
                                if tvItem.vrProjection != nil {
                                    // Auto-detected as VR — force off with .flat override
                                    vrProjectionOverrides[currentIndex] = .flat
                                    VRProjectionStore.save(remote: tvItem.remote, path: tvItem.remotePath, projection: .flat)
                                } else {
                                    // Manually enabled — just clear the override
                                    vrProjectionOverrides.removeValue(forKey: currentIndex)
                                    VRProjectionStore.remove(remote: tvItem.remote, path: tvItem.remotePath)
                                }
                                stopPlayer()
                                vrVideoURL = nil
                                loadCurrentItem()
                            } else {
                                // VR is off — enable with default 360
                                vrProjectionOverrides[currentIndex] = .equirectangular360
                                VRProjectionStore.save(remote: tvItem.remote, path: tvItem.remotePath, projection: .equirectangular360)
                                stopPlayer()
                                loadCurrentItem()
                            }
                            resetControlsTimer()
                        }

                        // Projection picker (when in VR mode)
                        if effectiveVRProjection(for: currentIndex) != nil {
                            TVVRProjectionPicker(
                                currentProjection: effectiveVRProjection(for: currentIndex) ?? .equirectangular360,
                                isPickerOpen: $projectionPickerOpen
                            ) { newProj in
                                vrProjectionOverrides[currentIndex] = newProj
                                VRProjectionStore.save(remote: tvItem.remote, path: tvItem.remotePath, projection: newProj)
                                // Reload video with new projection
                                stopPlayer()
                                vrVideoURL = nil
                                loadCurrentItem()
                                resetControlsTimer()
                            }
                        }
                    }

                    Spacer()

                    // Close
                    TVSlideBtn(icon: "xmark") {
                        dismiss()
                    }
                }
                .padding(.horizontal, 40)
                .padding(.bottom, 16)
            }
            .background(.ultraThinMaterial)
        }
        .focusSection()
    }

    // MARK: - Up Button

    /// All media types now use the custom slideshow controls (we dropped
    /// AVPlayerViewController), so up is always a single-tap reveal.
    /// Kept as a computed property for the controls-hint copy.
    private var isSingleTapUp: Bool { true }

    private func handleUpPress() {
        toggleControls()
    }

    /// Select (center click on the Siri Remote) — pause whatever is
    /// playing, reveal the slideshow controls overlay, and (for video
    /// items) jump focus straight to the scrub bar so the next swipe
    /// scrubs immediately. This is distinct from the up-D-pad reveal,
    /// which lets the system pick the default focused button.
    private func handleSelectPress() {
        if showControls { return }
        if slideshowActive {
            stopSlideshow()
        }
        player?.pause()
        toggleControls()
        // Jump to scrub bar for video items. Async hop gives SwiftUI
        // time to render the overlay before focus is requested.
        if item?.type == .video {
            DispatchQueue.main.async {
                focusedControl = .scrubBar
            }
        }
    }

    private func toggleControls() {
        if showControls {
            withAnimation { showControls = false }
            controlsTimer?.invalidate()
        } else {
            hasOpenedControls = true
            showControlsHint = false
            controlsHintTimer?.invalidate()
            withAnimation { showControls = true }
            resetControlsTimer()
        }
    }

    // MARK: - Input Handling

    private func handleExit() {
        if vrScrubMode {
            vrScrubMode = false
        } else if showControls {
            withAnimation { showControls = false }
        } else {
            saveCurrentPosition()
            dismiss()
        }
    }

    /// Play/Pause button — universal slideshow toggle for every media
    /// type. Slideshow active = images auto-advance via timer AND any
    /// video/audio player is playing. Slideshow inactive = timer
    /// stopped AND player paused. Keeps the user's mental model
    /// consistent across mixed-media galleries.
    private func handlePlayPause() {
        guard playbackFailure == nil else { return }
        if slideshowActive {
            stopSlideshow()
            player?.pause()
        } else {
            startSlideshow()
            player?.play()
        }
    }

    // MARK: - Loop

    private var loopIcon: String {
        TVGalleryNav.loopIcon(loopMode)
    }

    private func cycleLoopMode() {
        loopMode = TVGalleryNav.nextLoopMode(loopMode)
    }

    // MARK: - Shuffle

    private func toggleShuffle() {
        shuffleEnabled.toggle()
        if shuffleEnabled {
            buildShuffledOrder()
        }
    }

    private func buildShuffledOrder() {
        let built = TVGalleryNav.shuffle(count: mediaItems.count, currentIndex: currentIndex)
        shuffledOrder = built.order
        shufflePosition = built.position
    }

    // MARK: - Item Loading

    private func loadCurrentItem() {
        playbackFailure = nil
        guard let item = item else { return }

        // VR sphere videos use VRVideoPlayerView instead of AVPlayer
        if item.type == .video, let vrProj = effectiveVRProjection(for: currentIndex), vrProj.requiresSphere {
            vrVideoURL = nil
            vrAuthHeaders = [:]
            Task {
                if let url = await item.loadVideoURL() {
                    let password = Rclone.getInstance().sharedPassword
                    let loginString = "\(defaultUser):\(password)"
                    let headers: [String: String]
                    if let loginData = loginString.data(using: .utf8) {
                        let base64 = loginData.base64EncodedString()
                        headers = ["Authorization": "Basic \(base64)"]
                    } else {
                        headers = [:]
                    }
                    await MainActor.run {
                        vrAuthHeaders = headers
                        vrVideoURL = url
                    }
                }
            }
            return
        }

        if item.type == .video || item.type == .audio {
            // Check for saved position (skip dialog during slideshow — just start over)
            if !slideshowActive,
               let key = storageKey(for: item),
               let saved = PlaybackPositionStore.load(remote: key.remote, path: key.path) {
                savedPosition = saved
                // Get duration estimate for dialog
                videoDuration = 0
                showResumeDialog = true
            } else {
                startPlayer(seekTo: 0)
            }
        } else {
            // Load image
            loadImage(for: item) { img in
                withAnimation(.easeInOut(duration: 0.5)) {
                    currentImage = img
                    previousImage = nil
                }
                isLoadingImage = false
            }
            isLoadingImage = true
            // Preload next
            preloadNextImage()
        }
    }

    /// Extensions that might be animated — always load via data to detect animation
    private static let maybeAnimatedExtensions: Set<String> = ["gif", "apng", "webp", "heic", "heif"]

    private func loadImage(for item: any MediaItem, completion: @escaping (UIImage?) -> Void) {
        Task {
            // Dispatch by concrete type. Remote-file items still need
            // the HTTP-fetch + animated-image detection path; everything
            // else (comic pages) just calls `MediaItem.loadImage()`,
            // which decrypts in-memory.
            if let tv = item as? TVRemoteFileMediaItem {
                let ext = (tv.filename as NSString).pathExtension.lowercased()
                if tv.type == .animatedImage || Self.maybeAnimatedExtensions.contains(ext) {
                    let img = await loadAnimatedImage(for: tv)
                    await MainActor.run { completion(img) }
                } else {
                    let img = await tv.loadImage()
                    await MainActor.run { completion(img) }
                }
                return
            }

            // Comic / non-remote items: prefer animated-data path for
            // GIF/APNG so the actual frames animate; otherwise fall back
            // to the plain `loadImage()`.
            if item.type == .animatedImage, let data = await item.loadAnimatedImageData() {
                let img = AnimatedImageHelper.createAnimatedImage(from: data) ?? UIImage(data: data)
                await MainActor.run { completion(img) }
            } else {
                let img = await item.loadImage()
                await MainActor.run { completion(img) }
            }
        }
    }

    private func loadAnimatedImage(for item: TVRemoteFileMediaItem) async -> UIImage? {
        guard let url = item.sourceURL ?? buildMediaURL(for: item) else { return nil }
        let headers = buildAuthHeaders()
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return nil }
            return AnimatedImageHelper.createAnimatedImage(from: data) ?? UIImage(data: data)
        } catch {
            return nil
        }
    }

    private func preloadNextImage() {
        guard let next = nextItem, (next.type == .image || next.type == .animatedImage) else {
            nextImage = nil
            return
        }
        loadImage(for: next) { img in
            nextImage = img
        }
    }

    // MARK: - Navigation

    private func navigatePrevious() {
        var state = navState
        let target = TVGalleryNav.backward(&state)
        shufflePosition = state.shufflePosition
        if let target { setIndex(target) }
    }

    private func navigateNext() {
        var state = navState
        let action = TVGalleryNav.forward(&state)
        shufflePosition = state.shufflePosition
        shuffledOrder = state.shuffledOrder
        switch action {
        case .restart: restartCurrent()
        case .stop: stopSlideshow()
        case .move(let index): setIndex(index)
        }
    }

    private func setIndex(_ index: Int) {
        saveCurrentPosition()
        stopPlayer()
        // A preloaded image skips loadCurrentItem, so leave the error here.
        playbackFailure = nil
        vrVideoURL = nil
        vrScrubMode = false
        autoLoopApplied = false
        slideshowTimer?.invalidate()
        slideshowTimer = nil

        // Use preloaded image if available
        let targetItem = mediaItems[index]
        if (targetItem.type == .image || targetItem.type == .animatedImage), nextImage != nil, index == nextIndex {
            previousImage = nil
            withAnimation(.easeInOut(duration: 0.5)) {
                currentImage = nextImage
            }
            nextImage = nil
            currentIndex = index
            preloadNextImage()
        } else {
            // Keep current image visible as background during load
            previousImage = currentImage
            currentImage = nil
            currentIndex = index
            loadCurrentItem()
        }

        // Schedule next slide timer if slideshow is running
        if slideshowActive {
            scheduleSlideshowTimer()
        }

        // Re-show hint if user hasn't opened controls yet
        if !showControls {
            showControlsHintBriefly()
        }
    }

    private func restartCurrent() {
        if let item = item, (item.type == .video || item.type == .audio) {
            player?.seek(to: .zero)
            player?.play()
        } else {
            // Reload same image (restart slideshow timer)
            if slideshowActive {
                scheduleSlideshowTimer()
            }
        }
    }

    // MARK: - Video Playback (AVPlayer for AVPlayerViewController)

    private func startPlayer(seekTo: Double) {
        playbackFailure = nil
        retrySeek = seekTo
        guard let item = item else { return }
        guard let url = buildMediaURL(for: item) else {
            failPlayback(.cannotOpen)
            return
        }
        let headers = buildAuthHeaders()
        let asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let playerItem = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: playerItem)
        player = newPlayer

        // Reset prior track state and load fresh audio + subtitle tracks
        // for this asset so the overlay menus reflect what's available.
        audioTracks = []
        subtitleTracks = []
        audioGroup = nil
        subtitleGroup = nil
        selectedAudio = nil
        selectedSubtitle = nil
        rawAudioTracks = []
        selectedRawAudioIndex = 0
        loadMediaTracks(for: playerItem, asset: asset)

        // Buffer hints — tvOS hardware over a localhost rclone HTTPS
        // server stalls without these. ~30 seconds of forward buffer
        // smooths out the freeze-frame-while-audio-keeps-playing
        // glitch the user was seeing. `automaticallyWaitsToMinimizeStalling`
        // stays true (default) so playback waits for the buffer to
        // fill before starting.
        playerItem.preferredForwardBufferDuration = 30
        newPlayer.automaticallyWaitsToMinimizeStalling = true

        // Observe timeControlStatus so the loading indicator can
        // appear whenever AVPlayer transitions to
        // .waitingToPlayAtSpecifiedRate (buffering / stalled).
        // Seed the initial flag synchronously; the observer keeps it
        // current as the player oscillates between waiting/playing.
        isPlayerBuffering = (newPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        timeControlObserver = newPlayer.observe(
            \.timeControlStatus,
            options: [.new, .initial]
        ) { observedPlayer, _ in
            let buffering = (observedPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate)
            DispatchQueue.main.async {
                isPlayerBuffering = buffering
            }
        }

        if seekTo > 0 {
            newPlayer.seek(to: CMTime(seconds: seekTo, preferredTimescale: 600))
        }

        newPlayer.play()

        let streamURL = asset.url
        playbackWatch.start(subject: {
            TVPlaybackWatch.Subject(item: playerItem, player: newPlayer,
                                    streamURL: streamURL, playRequested: true)
        }, onSlow: { slow in
            playbackSlow = slow
        }, onFailure: { reason, error, status in
            failPlayback(reason, error: error, status: status)
        })

        // Progress observer for position saving
        let interval = CMTime(seconds: 5, preferredTimescale: 600)
        progressObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            videoProgress = time.seconds
            if let duration = newPlayer.currentItem?.duration, duration.isNumeric {
                let dur = duration.seconds
                if videoDuration == 0 && dur > 0 {
                    applyAutoLoopIfNeeded(duration: dur)
                }
                videoDuration = dur
            }
        }

        // End-of-playback observer (for slideshow advancement)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { _ in
            handlePlaybackEnded()
        }
    }

    /// Auto-enable loop for short videos (under 2 minutes) so they repeat until the user navigates away
    private func applyAutoLoopIfNeeded(duration: Double) {
        guard TVGalleryNav.shouldAutoLoop(duration: duration, alreadyApplied: autoLoopApplied) else { return }
        autoLoopApplied = true
        if loopMode == .off {
            loopMode = .one
        }
    }

    private func handlePlaybackEnded() {
        // Save position 0 to mark as completed but keep in recently played
        if let item = item, let key = storageKey(for: item) {
            PlaybackPositionStore.save(remote: key.remote, path: key.path, position: 0)
        }

        // (The projection picker being open pauses instead of looping so the
        // video doesn't restart and dismiss the dialog — see `.pause`.)
        switch TVGalleryNav.playbackEnd(
            loopMode: loopMode,
            slideshowActive: slideshowActive,
            projectionPickerOpen: projectionPickerOpen
        ) {
        case .pause:
            player?.pause()
        case .replay:
            // Use precise seek with completion handler to avoid piling up seek
            // operations that can freeze the app after many loop iterations
            let currentPlayer = player
            currentPlayer?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                guard finished else { return }
                Task { @MainActor in
                    currentPlayer?.play()
                }
            }
        case .advance:
            navigateNext()
        case .none:
            break
        }
    }

    private func failPlayback(_ reason: TVPlaybackFailure, error: Error? = nil, status: Int = -1) {
        print(TVPlaybackWatch.logLine(surface: "files", failure: reason, status: status, error: error))
        if let now = player?.currentTime().seconds, now.isFinite, now > 0 { retrySeek = now }
        // Keep a real position; never overwrite the saved one with zero.
        if videoProgress > 5 { saveCurrentPosition() }
        stopSlideshow()
        stopPlayer()
        showControls = false
        playbackFailure = reason
    }

    private func retryPlayback() {
        startPlayer(seekTo: retrySeek)
    }

    private func stopPlayer() {
        playbackWatch.stop()
        playbackSlow = false
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
        if let observer = progressObserver, let player = player {
            player.removeTimeObserver(observer)
            progressObserver = nil
        }
        timeControlObserver?.invalidate()
        timeControlObserver = nil
        isPlayerBuffering = false
        player?.pause()
        player?.currentItem?.asset.cancelLoading()
        player?.replaceCurrentItem(with: nil)
        player = nil
        videoProgress = 0
        videoDuration = 0
    }

    private func saveCurrentPosition() {
        // A failed item has no position; keep the one saved before.
        guard playbackFailure == nil else { return }
        guard let item = item, let key = storageKey(for: item) else {
            // Pre-built / comic items don't use PlaybackPositionStore.
            // The owning view persists its own bookmark via onIndexChange.
            return
        }
        if item.type == .video || item.type == .audio {
            // For video/audio: save current playback position for resume
            let position = videoProgress > 5 ? videoProgress : 0
            PlaybackPositionStore.save(remote: key.remote, path: key.path, position: position)
        } else {
            // For images/animated images: save position 0 (just track as recently viewed)
            PlaybackPositionStore.save(remote: key.remote, path: key.path, position: 0)
        }
    }

    // MARK: - Slideshow

    private func startSlideshow() {
        slideshowActive = true
        scheduleSlideshowTimer()
    }

    private func stopSlideshow() {
        slideshowActive = false
        slideshowTimer?.invalidate()
        slideshowTimer = nil
    }

    private func scheduleSlideshowTimer() {
        slideshowTimer?.invalidate()

        guard let item = item else { return }

        // Videos/audio handle their own completion via endObserver
        if item.type == .video || item.type == .audio {
            return
        }

        let duration = slideshowInterval

        // Animated images: adjust duration to complete full animation cycles
        if item.type == .animatedImage {
            Task {
                if let animDuration = await item.getAnimatedImageDuration(), animDuration > 0 {
                    let adjusted = AnimatedImageHelper.calculateSlideshowDuration(
                        animationDuration: animDuration,
                        minimumDuration: slideshowInterval
                    )
                    await MainActor.run {
                        scheduleTimer(interval: adjusted)
                    }
                } else {
                    await MainActor.run {
                        scheduleTimer(interval: duration)
                    }
                }
            }
            return
        }

        scheduleTimer(interval: duration)
    }

    private func scheduleTimer(interval: TimeInterval) {
        slideshowTimer?.invalidate()
        slideshowTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
            Task { @MainActor in
                guard slideshowActive else { return }
                navigateNext()
            }
        }
    }

    // MARK: - Controls Auto-Hide

    private func resetControlsTimer() {
        controlsTimer?.invalidate()
        // Don't start auto-dismiss timer while projection picker or scrub mode is active
        guard !projectionPickerOpen, !vrScrubMode else { return }
        controlsTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { _ in
            Task { @MainActor in
                guard !vrScrubMode, !projectionPickerOpen else { return }
                withAnimation { showControls = false }
            }
        }
    }

    // MARK: - Controls Hint

    @State private var controlsHintTimer: Timer?
    /// Whether the user has opened controls at least once this session
    @State private var hasOpenedControls = false

    private func showControlsHintBriefly() {
        guard mediaItems.count > 1, !hasOpenedControls else { return }
        controlsHintTimer?.invalidate()
        showControlsHint = true
        controlsHintTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { _ in
            Task { @MainActor in
                showControlsHint = false
            }
        }
    }

    // MARK: - Audio / Subtitle Track Selection

    /// Async-load `.audible` and `.legible` media selection groups from
    /// the asset. Populates `audioTracks` / `subtitleTracks` so the
    /// slideshow overlay can show track-picker menus. For files that
    /// don't expose audio tracks as media-selection alternates (very
    /// common in MKV containers from x264/HandBrake), we fall back to
    /// enumerating raw `AVAssetTrack`s and drive selection via
    /// `AVMutableAudioMix` volume gating.
    private func loadMediaTracks(for playerItem: AVPlayerItem, asset: AVAsset) {
        Task {
            // Audible (5.1 / stereo / different languages)
            if let aGroup = try? await asset.loadMediaSelectionGroup(for: .audible),
               aGroup.options.count > 1 {
                let opts = aGroup.options
                let current = playerItem.currentMediaSelection.selectedMediaOption(in: aGroup)
                await MainActor.run {
                    audioGroup = aGroup
                    audioTracks = opts
                    selectedAudio = current
                }
            } else if let tracks = try? await asset.load(.tracks) {
                // Raw-track fallback. AVAsset.tracks returns every
                // physical track; filter for audio and only expose the
                // menu when there's a genuine choice (>1).
                let rawAudio = tracks.filter { $0.mediaType == .audio }
                if rawAudio.count > 1 {
                    // Resolve each track's language tag up-front via the
                    // async loader so the picker's synchronous `body` never
                    // touches the deprecated `languageCode` accessor.
                    var langs: [String] = []
                    for track in rawAudio {
                        let code = try? await track.load(.languageCode)
                        let ext = try? await track.load(.extendedLanguageTag)
                        langs.append((code ?? ext) ?? "")
                    }
                    await MainActor.run {
                        rawAudioTracks = rawAudio
                        rawAudioTrackLangs = langs
                        selectedRawAudioIndex = 0
                        // Apply default mix (track 0 audible, rest muted)
                        applyRawAudioMix(playerItem: playerItem, selectedIndex: 0)
                    }
                }
            }

            // Legible (subtitles / CC)
            if let sGroup = try? await asset.loadMediaSelectionGroup(for: .legible) {
                let opts = sGroup.options
                let current = playerItem.currentMediaSelection.selectedMediaOption(in: sGroup)
                await MainActor.run {
                    subtitleGroup = sGroup
                    subtitleTracks = opts
                    selectedSubtitle = current
                }
            }
        }
    }

    /// Build an `AVMutableAudioMix` that enables the selected raw
    /// audio track at full volume and mutes every other track.
    private func applyRawAudioMix(playerItem: AVPlayerItem, selectedIndex: Int) {
        let mix = AVMutableAudioMix()
        mix.inputParameters = rawAudioTracks.enumerated().map { idx, track in
            let params = AVMutableAudioMixInputParameters(track: track)
            params.setVolume(idx == selectedIndex ? 1.0 : 0.0, at: .zero)
            return params
        }
        playerItem.audioMix = mix
    }

    /// Switch to a raw audio track by index.
    private func selectRawAudio(_ index: Int) {
        guard rawAudioTracks.indices.contains(index),
              let playerItem = player?.currentItem else { return }
        selectedRawAudioIndex = index
        applyRawAudioMix(playerItem: playerItem, selectedIndex: index)
    }

    /// Apply an audio track selection. Pass nil for the "automatic"
    /// system default.
    private func selectAudio(_ option: AVMediaSelectionOption?) {
        guard let group = audioGroup,
              let playerItem = player?.currentItem else { return }
        playerItem.select(option, in: group)
        selectedAudio = option
    }

    /// Apply a subtitle selection. nil = off.
    private func selectSubtitle(_ option: AVMediaSelectionOption?) {
        guard let group = subtitleGroup,
              let playerItem = player?.currentItem else { return }
        playerItem.select(option, in: group)
        selectedSubtitle = option
    }

    /// Switch on system "automatic" selection — lets AVPlayer pick
    /// audio + subtitles based on user device preferences.
    private func selectAutomaticMediaTracks() {
        guard let playerItem = player?.currentItem else { return }
        if let aGroup = audioGroup {
            playerItem.selectMediaOptionAutomatically(in: aGroup)
            selectedAudio = playerItem.currentMediaSelection.selectedMediaOption(in: aGroup)
        }
        if let sGroup = subtitleGroup {
            playerItem.selectMediaOptionAutomatically(in: sGroup)
            selectedSubtitle = playerItem.currentMediaSelection.selectedMediaOption(in: sGroup)
        }
    }

    /// Human-readable label for a media-selection option. Prefers
    /// `displayName` (locale-aware), falls back to language tag.
    private func label(for option: AVMediaSelectionOption) -> String {
        let name = option.displayName
        if !name.isEmpty { return name }
        if let lang = option.extendedLanguageTag { return lang.uppercased() }
        return "Track"
    }

    // MARK: - Helpers

    private func formatTime(_ seconds: Double) -> String {
        TVGalleryNav.formatTime(seconds)
    }

    private func buildMediaURL(for item: any MediaItem) -> URL? {
        // Only true remote files have an rclone-served URL. Comic /
        // pre-built items are encrypted and have no HTTP equivalent —
        // their consumer is the image path, never AVPlayer.
        guard let tv = item as? TVRemoteFileMediaItem else { return nil }
        return buildMediaURL(for: tv)
    }

    private func buildMediaURL(for item: TVRemoteFileMediaItem) -> URL? {
        // Drop user:password from URL — auth flows via the Authorization
        // header attached to AVURLAsset / URLRequest. Embedding it
        // breaks AVPlayer's resource-loader sentinel rewrite on tvOS.
        let rclone = Rclone.getInstance()
        let port = rclone.httpsPort

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/[\(item.remote):]/\(item.remotePath)"

        return components.url
    }

    private func buildAuthHeaders() -> [String: String] {
        let password = Rclone.getInstance().sharedPassword
        let loginString = "\(defaultUser):\(password)"
        guard let loginData = loginString.data(using: .utf8) else { return [:] }
        return ["Authorization": "Basic \(loginData.base64EncodedString())"]
    }
}

// MARK: - Video Layer

struct TVGalleryInitialState: Equatable {
    var showControls = false
    var slideshowActive = false
    var loopMode: TVMediaGalleryView.LoopMode = .off
    var shuffle = false
    /// Remote inputs replayed once after the gallery appears (tests only).
    var script: [TVGalleryRemoteInput] = []
}

enum TVGalleryMove: Equatable { case up, down, left, right }

/// One Siri Remote input, as the gallery's handlers see it.
enum TVGalleryRemoteInput: Equatable {
    case move(TVGalleryMove)
    case select
    case playPause
    case menu
}

/// Plain AVPlayerLayer view — no focus capture, no controls.
/// Used when the slideshow overlay is open so it doesn't steal focus.
private struct TVVideoLayerView: UIViewRepresentable {
    let player: AVPlayer
    var cropProjection: VRProjection?

    func makeUIView(context: Context) -> TVVideoUIView {
        let view = TVVideoUIView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = cropProjection != nil ? .resize : .resizeAspect
        view.cropProjection = cropProjection
        view.clipsToBounds = true
        return view
    }

    func updateUIView(_ uiView: TVVideoUIView, context: Context) {
        uiView.playerLayer.player = player
        if uiView.cropProjection != cropProjection {
            uiView.cropProjection = cropProjection
            uiView.playerLayer.videoGravity = cropProjection != nil ? .resize : .resizeAspect
            uiView.setNeedsLayout()
        }
    }
}

private class TVVideoUIView: UIView {
    let playerLayer = AVPlayerLayer()
    var cropProjection: VRProjection?
    private var statusObserver: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        layer.addSublayer(playerLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let crop = cropProjection else {
            playerLayer.videoGravity = .resizeAspect
            playerLayer.frame = bounds
            playerLayer.mask = nil
            return
        }

        playerLayer.videoGravity = .resize
        let naturalSize = playerLayer.player?.currentItem?.presentationSize
        let cropFrame = tvCropLayerFrame(crop: crop, viewBounds: bounds, naturalSize: naturalSize == .zero ? nil : naturalSize)
        playerLayer.frame = cropFrame

        // Mask the player layer to show only the single eye region.
        let eyeSize: CGSize
        switch crop {
        case .sbs, .hsbs:
            eyeSize = CGSize(width: cropFrame.width / 2, height: cropFrame.height)
        case .tb, .htb:
            eyeSize = CGSize(width: cropFrame.width, height: cropFrame.height / 2)
        default:
            eyeSize = cropFrame.size
        }
        let maskLayer = CALayer()
        maskLayer.backgroundColor = CGColor(gray: 1, alpha: 1)
        maskLayer.frame = CGRect(origin: .zero, size: eyeSize)
        playerLayer.mask = maskLayer

        // Observe player item status to relayout once video size is known
        if statusObserver == nil, let item = playerLayer.player?.currentItem {
            statusObserver = item.observe(\.status, options: [.new]) { [weak self] _, _ in
                DispatchQueue.main.async { self?.setNeedsLayout() }
            }
        }
    }
}

// MARK: - Slideshow Control Button (no background, just scale)

private struct TVSlideBtn: View {
    let icon: String
    var tint: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            TVSlideBtnLabel(icon: icon, tint: tint)
        }
        .buttonStyle(TVSlideBtnStyle())
    }
}

/// Custom button style that uses subtle color/scale instead of the large tvOS focus chrome
private struct TVSlideBtnStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(isFocused ? 1.15 : (configuration.isPressed ? 0.9 : 1.0))
            .animation(.easeInOut(duration: 0.15), value: isFocused)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

private struct TVSlideBtnLabel: View {
    let icon: String
    var tint: Color?
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Image(systemName: icon)
            .font(.title3)
            .foregroundColor(isFocused ? (tint ?? .white) : (tint?.opacity(0.7) ?? Color.white.opacity(0.5)))
            .frame(width: 50, height: 44)
    }
}

// MARK: - VR Slideshow Scrub Bar

/// Scrub bar for VR videos inside the slideshow controls overlay.
/// Click to enter scrub mode, left/right to scrub, click to confirm, Menu to cancel.
private struct VRSlideshowScrubBar: View {
    let currentTime: Double
    let duration: Double
    @Binding var scrubMode: Bool
    @Binding var scrubPreviewTime: Double
    let onSeek: (Double) -> Void

    @Environment(\.isFocused) private var isFocused

    /// Timestamp of the last left/right move event — used to scale step
    /// size by inter-event velocity. A fast continuous Siri Remote
    /// swipe fires events ~20–40ms apart; a slow swipe fires them
    /// ~150–300ms apart; a discrete D-pad press has >300ms gaps. We
    /// scale step size off THIS event's interval (no accumulated
    /// "consecutive count" — that required tons of repeated flicks
    /// before kicking in).
    @State private var lastMoveTime: Date = .distantPast

    private var displayTime: Double {
        scrubMode ? scrubPreviewTime : currentTime
    }

    private var progress: Double {
        TVGalleryNav.scrubProgress(displayTime: displayTime, duration: duration)
    }

    /// Variable scrub-step in seconds based purely on time since the
    /// previous move event. Fast swipes generate rapid events and each
    /// one gets a big multiplier — so a single fast flick can scrub
    /// minutes at a time without requiring 16 separate flicks.
    /// Capped at 50% of total duration per step.
    private func scrubStep() -> Double {
        let now = Date()
        let interval = now.timeIntervalSince(lastMoveTime)
        lastMoveTime = now
        return TVGalleryNav.scrubStep(interval: interval, duration: duration)
    }

    var body: some View {
        Button {
            if scrubMode {
                onSeek(scrubPreviewTime)
                scrubMode = false
            } else {
                scrubPreviewTime = currentTime
                scrubMode = true
            }
        } label: {
            VStack(spacing: 4) {
                if scrubMode {
                    Text(formatTime(scrubPreviewTime))
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .foregroundColor(.cyan)
                        .monospacedDigit()
                        .transition(.opacity)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.3))
                            .frame(height: scrubMode ? 10 : 6)
                        Capsule().fill(scrubMode ? Color.cyan : (isFocused ? Color.white : Color.white.opacity(0.7)))
                            .frame(width: max(0, geo.size.width * progress), height: scrubMode ? 10 : 6)
                    }
                }
                .frame(height: scrubMode ? 10 : 6)
            }
            .animation(.easeInOut(duration: 0.2), value: scrubMode)
        }
        .buttonStyle(TVScrubBarBtnStyle())
        .onMoveCommand { direction in
            guard scrubMode else { return }
            let step = scrubStep()
            switch direction {
            case .left:
                scrubPreviewTime = max(0, scrubPreviewTime - step)
            case .right:
                scrubPreviewTime = min(duration, scrubPreviewTime + step)
            default:
                break
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        TVGalleryNav.formatScrubTime(seconds)
    }
}

/// Opacity-only button style for scrub bar — no scale to prevent overflow beyond screen edges
private struct TVScrubBarBtnStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isFocused ? 1.0 : 0.7)
            .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}

// MARK: - Track Picker (audio / subtitles)

/// Slideshow-control button that opens a confirmation dialog listing
/// `AVMediaSelectionOption`s plus optional Off / Auto entries. Used
/// for both the audio-track and subtitle pickers — what AVPlayerVC
/// surfaced natively before we dropped it.
private struct TVTrackPickerButton: View {
    let icon: String
    let title: String
    let options: [AVMediaSelectionOption]
    let includeOff: Bool
    let includeAuto: Bool
    let currentSelection: AVMediaSelectionOption?
    let label: (AVMediaSelectionOption) -> String
    let onSelectOption: (AVMediaSelectionOption) -> Void
    let onSelectAuto: () -> Void
    let onSelectOff: (() -> Void)?

    @State private var showPicker = false

    var body: some View {
        Button { showPicker = true } label: {
            TVTrackPickerLabel(icon: icon, hasSelection: currentSelection != nil)
        }
        .buttonStyle(TVSlideBtnStyle())
        .confirmationDialog(title, isPresented: $showPicker) {
            if includeOff, let onOff = onSelectOff {
                Button("Off\(currentSelection == nil ? "  ✓" : "")") { onOff() }
            }
            if includeAuto {
                Button("Automatic") { onSelectAuto() }
            }
            ForEach(options, id: \.self) { opt in
                let mark = (opt == currentSelection) ? "  ✓" : ""
                Button("\(label(opt))\(mark)") { onSelectOption(opt) }
            }
            Button("Cancel", role: .cancel) { }
        }
    }
}

private struct TVTrackPickerLabel: View {
    let icon: String
    let hasSelection: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Image(systemName: icon)
            .font(.title3)
            .foregroundColor(
                hasSelection
                ? (isFocused ? .accentColor : Color.accentColor.opacity(0.7))
                : (isFocused ? .white : Color.white.opacity(0.5))
            )
            .frame(width: 50, height: 44)
    }
}

/// Raw-track audio picker — fallback when the asset doesn't expose
/// audio as media-selection alternates. Lists each `AVAssetTrack` by
/// "Track N + language + format" and switches via AVMutableAudioMix.
private struct TVRawAudioPickerButton: View {
    let icon: String
    let title: String
    let tracks: [AVAssetTrack]
    /// Pre-resolved language tag per track, index-aligned with `tracks`.
    /// Resolved by the parent via the async `load(.languageCode)` API so
    /// this view never reads the deprecated synchronous accessor.
    let trackLangs: [String]
    let selectedIndex: Int
    let onSelect: (Int) -> Void

    @State private var showPicker = false

    var body: some View {
        Button { showPicker = true } label: {
            TVTrackPickerLabel(icon: icon, hasSelection: true)
        }
        .buttonStyle(TVSlideBtnStyle())
        .confirmationDialog(title, isPresented: $showPicker) {
            ForEach(Array(tracks.enumerated()), id: \.offset) { idx, track in
                let mark = (idx == selectedIndex) ? "  ✓" : ""
                Button("\(rawTrackLabel(idx: idx, track: track))\(mark)") {
                    onSelect(idx)
                }
            }
            Button("Cancel", role: .cancel) { }
        }
    }

    /// Human label for a raw `AVAssetTrack`. Combines its ordinal,
    /// language tag (if any), and a hint of channel count from the
    /// format descriptions.
    private func rawTrackLabel(idx: Int, track: AVAssetTrack) -> String {
        TVGalleryNav.rawTrackLabel(index: idx, language: idx < trackLangs.count ? trackLangs[idx] : nil)
    }
}

// MARK: - Interval Picker

private struct TVIntervalPicker: View {
    @Binding var interval: TimeInterval
    let onChange: () -> Void

    @State private var showPicker = false

    var body: some View {
        Button {
            showPicker = true
        } label: {
            TVIntervalLabel(interval: interval)
        }
        .buttonStyle(TVSlideBtnStyle())
        .confirmationDialog("Slideshow Interval", isPresented: $showPicker) {
            ForEach([3, 5, 7, 10, 20, 30], id: \.self) { sec in
                Button("\(sec) seconds") {
                    interval = TimeInterval(sec)
                    onChange()
                }
            }
            Button("Cancel", role: .cancel) { }
        }
    }
}

private struct TVIntervalLabel: View {
    let interval: TimeInterval
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "timer")
            Text("\(Int(interval))s")
                .font(.caption)
        }
        .foregroundColor(isFocused ? .white : Color.white.opacity(0.5))
        .frame(height: 44)
        .padding(.horizontal, 12)
        .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}

// MARK: - VR Projection Picker

private struct TVVRProjectionPicker: View {
    let currentProjection: VRProjection
    @Binding var isPickerOpen: Bool
    let onSelect: (VRProjection) -> Void

    @State private var showPicker = false

    var body: some View {
        Button {
            showPicker = true
        } label: {
            TVVRProjectionLabel(projection: currentProjection)
        }
        .buttonStyle(TVSlideBtnStyle())
        .confirmationDialog("VR Projection", isPresented: $showPicker) {
            ForEach(VRProjection.allCases, id: \.self) { proj in
                Button(proj.displayName) {
                    onSelect(proj)
                }
            }
            Button("Cancel", role: .cancel) { }
        }
        .onChange(of: showPicker) { _, newValue in
            isPickerOpen = newValue
        }
    }
}

private struct TVVRProjectionLabel: View {
    let projection: VRProjection
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        Text(projection.displayName)
            .font(.caption)
            .fontWeight(.semibold)
            .foregroundColor(isFocused ? .white : Color.white.opacity(0.5))
            .frame(height: 44)
            .padding(.horizontal, 12)
            .animation(.easeInOut(duration: 0.15), value: isFocused)
    }
}

// MARK: - Companion URL Builder

/// Build an HTTP URL for a companion file in the same directory via rclone serve
func buildCompanionURL(filename: String, basePath: String, remote: String) -> URL? {
    let rclone = Rclone.getInstance()
    let port = rclone.httpsPort

    let remotePath: String
    if basePath == "/" || basePath.isEmpty {
        remotePath = filename
    } else {
        let clean = basePath.hasPrefix("/") ? String(basePath.dropFirst()) : basePath
        remotePath = "\(clean)/\(filename)"
    }

    // Auth via Authorization header on the request, not URL credentials.
    var components = URLComponents()
    components.scheme = "https"
    components.host = "127.0.0.1"
    components.port = Int(port)
    components.path = "/[\(remote):]/\(remotePath)"

    return components.url
}

// MARK: - Animated Image View (tvOS)

/// UIViewRepresentable that wraps UIImageView for native GIF/APNG/WebP animation
private struct TVAnimatedImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        configureAnimation(imageView)
        return imageView
    }

    func updateUIView(_ imageView: UIImageView, context: Context) {
        configureAnimation(imageView)
    }

    private func configureAnimation(_ imageView: UIImageView) {
        if let frames = image.images {
            imageView.animationImages = frames
            imageView.animationDuration = image.duration
            imageView.animationRepeatCount = 0 // Loop forever
            imageView.image = frames.first
            imageView.startAnimating()
        } else {
            imageView.image = image
        }
    }

    static func dismantleUIView(_ imageView: UIImageView, coordinator: ()) {
        imageView.stopAnimating()
        imageView.animationImages = nil
    }
}

// MARK: - Audio Metadata View

/// Displays album artwork from audio file metadata with title/artist info.
/// Falls back to a music note icon if no artwork is available.
struct TVAudioMetadataView: View {
    let player: AVPlayer?
    let filename: String

    @State private var artwork: UIImage?
    @State private var title: String?
    @State private var artist: String?
    @State private var album: String?

    var body: some View {
        VStack(spacing: 24) {
            if let artwork = artwork {
                Image(uiImage: artwork)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 400, maxHeight: 400)
                    .cornerRadius(16)
                    .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
            } else {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.white.opacity(0.08))
                    .frame(width: 300, height: 300)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: 80))
                            .foregroundStyle(.secondary)
                    )
            }

            VStack(spacing: 8) {
                Text(title ?? filename)
                    .font(.title2)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)

                if let artist = artist {
                    Text(artist)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                if let album = album {
                    Text(album)
                        .font(.body)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .task(id: filename) {
            await loadMetadata()
        }
    }

    private func loadMetadata() async {
        guard let asset = player?.currentItem?.asset else { return }
        do {
            let metadata = try await asset.load(.commonMetadata)
            for item in metadata {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    title = try await item.load(.stringValue)
                case .commonKeyArtist:
                    artist = try await item.load(.stringValue)
                case .commonKeyAlbumName:
                    album = try await item.load(.stringValue)
                case .commonKeyArtwork:
                    if let data = try await item.load(.dataValue) {
                        artwork = UIImage(data: data)
                    }
                default:
                    break
                }
            }
        } catch {
            print("Failed to load audio metadata: \(error.localizedDescription)")
        }
    }
}
