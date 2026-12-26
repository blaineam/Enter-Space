//
//  TVPhotosViewerView.swift
//  EnterSpaceTV
//
//  Full-screen photo/video viewer and slideshow for the tvOS Photos tab.
//    * It pages through the WHOLE library for the current filter (or a
//      fixed list from Search), loading items a page at a time, so the
//      counter reads "184 of 35,000", not the handful of rows the grid had
//      loaded.
//    * Left/right moves between items, also while a slideshow is running.
//    * Photos: the thumbnail shows at once while the original streams from
//      the loopback rclone server and is downsampled off-main.
//    * Play/Pause starts or stops the slideshow on a photo, and plays a
//      video in the native player (system transport bar) outside one.
//    * Slideshow: the chosen transition (Cross Dissolve, Ken Burns, Slide,
//      Zoom, None), interval and shuffle. A video plays inline, in full,
//      before the show moves on. The next photo is loaded ahead so the
//      transition lands on a sharp image.
//    * Select opens the options bar (slideshow, transition, interval,
//      shuffle, play video).
//    * Audio: photos never touch the audio session, so music already
//      playing keeps playing. A slideshow video mixes with it and ducks it
//      for as long as the video plays.
//    * Menu closes the options bar, then the viewer.
//

import SwiftUI
import AVFoundation
import AVKit
import MediaStream

// MARK: - Items

/// What the viewer pages through: a fixed list, or the library by ordinal
/// (pages loaded on demand and a few kept).
@MainActor
final class TVPhotosViewerSource {
    let count: Int
    private let fixed: [MediaIndexItem]?
    private let layout: TVPhotosGridLayout?
    private let loader: ((_ sectionID: String, _ offset: Int, _ limit: Int) async -> [MediaIndexItem])?
    private var pages: [TVPhotosPageKey: [MediaIndexItem]] = [:]
    private var lru = TVPhotosPageLRU()

    init(items: [MediaIndexItem]) {
        fixed = items
        layout = nil
        loader = nil
        count = items.count
    }

    init(layout: TVPhotosGridLayout,
         loader: @escaping (_ sectionID: String, _ offset: Int, _ limit: Int) async -> [MediaIndexItem]) {
        fixed = nil
        self.layout = layout
        self.loader = loader
        count = layout.totalItems
    }

    var residentPageCount: Int { pages.count }

    func item(at index: Int) async -> MediaIndexItem? {
        guard index >= 0, index < count else { return nil }
        if let fixed { return fixed[index] }
        guard let layout, let loader, let place = layout.locate(ordinal: index) else { return nil }
        let key = TVPhotosPageKey(sectionID: place.sectionID, page: place.itemIndex / TVPhotosPaging.pageSize)
        if pages[key] == nil {
            pages[key] = await loader(key.sectionID, key.page * TVPhotosPaging.pageSize, TVPhotosPaging.pageSize)
        }
        lru.touch(key)
        for old in lru.evict(keeping: [key], maxSpare: 2) { pages[old] = nil }
        let offset = place.itemIndex % TVPhotosPaging.pageSize
        guard let page = pages[key], offset < page.count else { return nil }
        return page[offset]
    }
}

/// fullScreenCover payload: what to page through and where to start.
struct TVPhotosViewerContext: Identifiable {
    let id = UUID()
    let source: TVPhotosViewerSource
    let startIndex: Int

    @MainActor
    init(items: [MediaIndexItem], startIndex: Int) {
        source = TVPhotosViewerSource(items: items)
        self.startIndex = startIndex
    }

    init(source: TVPhotosViewerSource, startIndex: Int) {
        self.source = source
        self.startIndex = startIndex
    }
}

// MARK: - Slideshow settings

nonisolated enum TVSlideshowTransition: String, CaseIterable, Sendable {
    case crossDissolve
    case kenBurns
    case slide
    case zoom
    case none

    var title: String {
        switch self {
        case .crossDissolve: return "Cross Dissolve"
        case .kenBurns: return "Ken Burns"
        case .slide: return "Slide"
        case .zoom: return "Zoom"
        case .none: return "None"
        }
    }

    /// Seconds the change from one slide to the next takes.
    var duration: Double {
        switch self {
        case .crossDissolve, .kenBurns: return 1.2
        case .slide, .zoom: return 0.7
        case .none: return 0
        }
    }

    var next: TVSlideshowTransition {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// Order, timing and motion rules of the slideshow.
nonisolated enum TVSlideshowRules {
    static let intervals = [4, 6, 10, 15, 30]
    static let defaultInterval = 6

    static func nextInterval(after seconds: Int) -> Int {
        guard let i = intervals.firstIndex(of: seconds) else { return defaultInterval }
        return intervals[(i + 1) % intervals.count]
    }

    /// The item after `index`, wrapping. With shuffle, a different item
    /// chosen by `random` (injected so the choice can be tested).
    static func nextIndex(after index: Int, count: Int, shuffle: Bool,
                          random: (Range<Int>) -> Int = { Int.random(in: $0) }) -> Int {
        guard count > 1 else { return 0 }
        guard shuffle else { return (index + 1) % count }
        // Pick among the other items: skip over `index`.
        let pick = random(0..<(count - 1))
        return pick >= index ? pick + 1 : pick
    }

    /// The item before `index`, wrapping.
    static func previousIndex(before index: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        return (index - 1 + count) % count
    }

    /// The items worth loading ahead of time: the one after and the one
    /// before, next first. None when the next slide is picked at random.
    static func neighbours(of index: Int, count: Int, shuffling: Bool) -> [Int] {
        guard count > 1, !shuffling else { return [] }
        let next = nextIndex(after: index, count: count, shuffle: false)
        let previous = previousIndex(before: index, count: count)
        return previous == next ? [next] : [next, previous]
    }

    /// Start and end of a Ken Burns move for a slide: alternates zooming in
    /// and out, and pans a little in a direction that varies by slide.
    static func kenBurns(sequence: Int) -> (startScale: CGFloat, endScale: CGFloat,
                                            startOffset: CGSize, endOffset: CGSize) {
        let zoomIn = sequence % 2 == 0
        let directions: [CGSize] = [
            CGSize(width: 1, height: 0), CGSize(width: 0, height: 1),
            CGSize(width: -1, height: 0), CGSize(width: 0, height: -1),
        ]
        let d = directions[abs(sequence) % directions.count]
        let travel: CGFloat = 36
        let from = CGSize(width: -d.width * travel, height: -d.height * travel)
        let to = CGSize(width: d.width * travel, height: d.height * travel)
        return zoomIn ? (1.04, 1.16, from, to) : (1.16, 1.04, from, to)
    }
}

/// Decides, from samples of a slideshow video's playhead, when the show
/// should move on. It moves on when the video reaches its end, fails, sits
/// paused after having played (the player stopped at the end without
/// saying so), or makes no progress for too long.
nonisolated struct TVSlideshowVideoMonitor: Sendable {
    nonisolated enum Verdict: Equatable, Sendable { case playing, finished }

    /// Seconds without progress before giving up on a video that started.
    static let stallLimit: Double = 25
    /// Seconds to wait for a video that has not started at all.
    static let startLimit: Double = 30
    /// Seconds paused with no progress, after playing, that count as ended.
    static let pausedLimit: Double = 1.5

    private var lastPosition: Double = -1
    private var idle: Double = 0
    private var started = false

    mutating func sample(position: Double, duration: Double?, failed: Bool, paused: Bool,
                         interval: Double) -> Verdict {
        if failed { return .finished }
        let position = position.isFinite ? position : 0
        if let duration, duration > 0, position >= duration - 0.3 { return .finished }
        if position > lastPosition + 0.05 {
            if lastPosition >= 0 { started = true }
            idle = 0
        } else {
            idle += interval
        }
        lastPosition = position
        if started, paused, idle >= Self.pausedLimit { return .finished }
        if idle >= (started ? Self.stallLimit : Self.startLimit) { return .finished }
        return .playing
    }
}

// MARK: - Audio

/// Audio session handling for slideshow videos. Showing photos never calls
/// this, so music that is already playing is left alone.
@MainActor
enum TVPhotosSlideshowAudio {
    /// True while this helper holds the audio session for a video.
    private static var holdsSession = false

    /// Enter Space's own Music player is the one making sound.
    private static var enterSpaceMusicPlaying: Bool {
        MusicPlayer.shared.isActive && MusicPlayer.shared.service.isPlaying
    }

    /// A slideshow video is about to play. Enter Space music drops to
    /// almost silent (its own volume ramp). Music from another app keeps
    /// playing and the system lowers it while this session is active. The
    /// audio session is left alone when Enter Space music is playing:
    /// changing it would interrupt that music.
    static func beginVideo() {
        TVSlideshowMusic.duck()
        guard !enterSpaceMusicPlaying else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers, .duckOthers])
        try? session.setActive(true)
        holdsSession = true
    }

    /// The video ended: Enter Space music ramps back up, and the session is
    /// released so other apps' audio comes back up.
    static func endVideo() {
        TVSlideshowMusic.restore()
        guard holdsSession else { return }
        holdsSession = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The native full-screen player: ordinary exclusive playback, with
    /// Enter Space music lowered underneath it.
    static func prepareForFullPlayer() {
        TVSlideshowMusic.duck()
        guard !enterSpaceMusicPlaying else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
    }

    static func fullPlayerClosed() {
        TVSlideshowMusic.restore()
    }
}

// MARK: - Viewer

struct TVPhotosViewerView: View {
    private let source: TVPhotosViewerSource

    @Environment(\.dismiss) private var dismiss

    /// One thing on screen. `sequence` changes when the item changes (that
    /// is what transitions key on); a sharper image for the same item does
    /// not change it.
    private struct Slide: Equatable {
        let sequence: Int
        let item: MediaIndexItem
        var image: UIImage?
        /// Plays inline (slideshow video).
        var playsInline: Bool
    }

    @State private var index: Int
    @State private var slide: Slide?
    @State private var sequence = 0
    /// Direction of the last move, for the Slide transition.
    @State private var movingForward = true
    @State private var isLoadingFull = false
    /// The video playing in the full-screen native player.
    @State private var presentedVideo: TVPhotosVideoSession?
    @State private var slideshowActive = false
    @State private var slideshowTask: Task<Void, Never>?
    /// A photo loaded ahead for the next slide.
    /// Full photos loaded ahead: the one after and the one before the photo
    /// on screen, so moving either way shows the full image at once.
    @State private var preloaded: [Int: UIImage] = [:]
    @State private var preloadTasks: [Int: Task<Void, Never>] = [:]
    /// Videos either side, made ready but PAUSED: a player that has its
    /// stream open and the first seconds buffered. One is only ever played
    /// once its slide is fully on screen.
    @State private var preloadedVideos: [Int: AVPlayer] = [:]
    /// The ready, paused player for the video now on screen (if it is one).
    @State private var currentVideoPlayer: AVPlayer?
    /// Where the slideshow has been, for going back while shuffling.
    @State private var history: [Int] = []
    @State private var overlayVisible = true
    @State private var overlayHideTask: Task<Void, Never>?
    @State private var optionsVisible = false
    @State private var showingMusicPicker = false
    @State private var musicSelection = TVSlideshowMusic.selection
    @ObservedObject private var libraryGate = TVLibraryGate.shared

    /// Slideshow music is offered when the Music library has songs and is
    /// not hidden or locked on this Apple TV.
    private var musicAvailable: Bool {
        libraryGate.isOpen(.music) && TVSlideshowMusic.isAvailable
    }

    private func startSlideshowMusic() {
        guard musicAvailable else { return }
        TVSlideshowMusic.start(musicSelection)
    }

    @AppStorage("tvPhotosSlideshowTransition") private var transitionRaw = TVSlideshowTransition.crossDissolve.rawValue
    @AppStorage("tvPhotosSlideshowInterval") private var interval = TVSlideshowRules.defaultInterval
    @AppStorage("tvPhotosSlideshowShuffle") private var shuffle = false

    private var transition: TVSlideshowTransition {
        TVSlideshowTransition(rawValue: transitionRaw) ?? .crossDissolve
    }

    init(items: [MediaIndexItem], startIndex: Int) {
        self.init(source: TVPhotosViewerSource(items: items), startIndex: startIndex)
    }

    init(source: TVPhotosViewerSource, startIndex: Int) {
        self.source = source
        _index = State(initialValue: min(max(startIndex, 0), max(source.count - 1, 0)))
    }

    private var currentItem: MediaIndexItem? { slide?.item }
    private var currentIsVideo: Bool { slide?.item.kind == .video }

    var body: some View {
        // The options bar is a SIBLING of the slide layer, not inside it:
        // inside the layer that handles the remote's moves, Left and Right
        // never reached the bar's buttons.
        ZStack(alignment: .bottom) {
            slideLayer
            if optionsVisible {
                // Select brings up the item's details together with the
                // controls. During a slideshow this is the only time the
                // details show.
                VStack(spacing: 0) {
                    if let item = currentItem {
                        infoOverlay(item, backdrop: false)
                    }
                    optionsBar
                }
                // ONE backdrop behind the details and the controls, running
                // to the bottom edge of the screen. Each used to draw its
                // own gradient, which left a hard line between them.
                .background(
                    LinearGradient(
                        stops: [.init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.7), location: 0.35),
                                .init(color: .black.opacity(0.88), location: 1)],
                        startPoint: .top, endPoint: .bottom)
                    .padding(.top, -60)
                    .ignoresSafeArea()
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        // Menu always does something, also in the moment the focus is
        // between the options bar and the slide.
        .onExitCommand {
            if optionsVisible {
                optionsVisible = false
            } else {
                stopSlideshow()
                dismiss()
            }
        }
        .task(id: index) { await loadCurrent() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            dropPreloaded()
        }
        .onAppear { scheduleOverlayHide() }
        .onDisappear { teardown() }
        .animation(.easeInOut(duration: 0.25), value: overlayVisible)
        .animation(.easeInOut(duration: 0.25), value: optionsVisible)
        // Native transport controls for a video outside a slideshow:
        // presented, not embedded, so it never fights the pager's focus.
        .fullScreenCover(item: $presentedVideo, onDismiss: {
            TVPhotosSlideshowAudio.fullPlayerClosed()
        }) { session in
            TVPhotosVideoPlayerView(item: session.item, preparedPlayer: currentVideoPlayer) {
                presentedVideo = nil
            }
        }
        .sheet(isPresented: $showingMusicPicker) {
            NavigationStack {
                TVSlideshowMusicPicker(selection: $musicSelection)
            }
        }
        .onChange(of: musicSelection) { _, _ in
            // A new choice during a running show takes over at once.
            guard slideshowActive else { return }
            TVSlideshowMusic.stop()
            startSlideshowMusic()
        }
    }

    private var slideLayer: some View {
        // A Button, so ONE press of Select opens the options. (A focusable
        // view with a tap gesture needed two presses on a real Apple TV,
        // the same as the grid rows did.)
        Button {
            showOptions()
        } label: {
            slideContent
        }
        .buttonStyle(TVPhotosRowButtonStyle())
        .focusEffectDisabled()
        .disabled(optionsVisible)
        // VoiceOver hears what is on screen even when the details are hidden.
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("photos-viewer-slide")
        .accessibilityLabel(currentItem?.name ?? "")
        .accessibilityValue("\(index + 1) of \(source.count)")
        .onMoveCommand { direction in
            switch direction {
            case .left: step(forward: false)
            case .right: step(forward: true)
            default: break
            }
        }
        .onPlayPauseCommand { handlePlayPause() }
        .onExitCommand {
            stopSlideshow()
            dismiss()
        }
    }

    private var slideContent: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let slide {
                TVPhotosSlideView(
                    item: slide.item,
                    image: slide.image,
                    sequence: slide.sequence,
                    kenBurns: slideshowActive && transition == .kenBurns && !slide.playsInline,
                    dwell: Double(interval) + transition.duration,
                    playsInline: slide.playsInline,
                    preparedPlayer: currentVideoPlayer,
                    // The video starts once its slide has finished arriving.
                    videoStartDelay: slideshowActive ? transition.duration : 0,
                    onVideoFinished: { videoFinished(sequence: slide.sequence) }
                )
                .id(slide.sequence)
                .transition(slideTransition)
            } else {
                ProgressView().tint(.white)
            }

            // A video outside a slideshow waits on its poster frame.
            if let slide, slide.item.kind == .video, !slide.playsInline {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 96))
                    .foregroundStyle(.white.opacity(0.85))
                    .shadow(radius: 12)
            }

            if isLoadingFull && slide?.image != nil && !slideshowActive {
                VStack {
                    HStack {
                        ProgressView()
                            .tint(.white.opacity(0.7))
                            .padding(36)
                        Spacer()
                    }
                    Spacer()
                }
            }
        }
        .animation(slideAnimation, value: slide?.sequence)
        .overlay(alignment: .bottom) {
            // Never during a slideshow: the show is just the pictures.
            if !optionsVisible, !slideshowActive, overlayVisible, let item = currentItem {
                infoOverlay(item)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Transitions

    private var slideTransition: AnyTransition {
        guard slideshowActive else { return .opacity }
        switch transition {
        case .crossDissolve, .kenBurns:
            return .opacity
        case .slide:
            return .asymmetric(
                insertion: .move(edge: movingForward ? .trailing : .leading),
                removal: .move(edge: movingForward ? .leading : .trailing))
        case .zoom:
            return .asymmetric(
                insertion: .scale(scale: 1.2).combined(with: .opacity),
                removal: .scale(scale: 0.85).combined(with: .opacity))
        case .none:
            return .identity
        }
    }

    private var slideAnimation: Animation? {
        guard slideshowActive else { return .easeInOut(duration: 0.2) }
        return transition == .none ? nil : .easeInOut(duration: transition.duration)
    }

    // MARK: - Info overlay

    private func infoOverlay(_ item: MediaIndexItem, backdrop: Bool = true) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 12) {
                    Text(item.name)
                        .font(.headline)
                        .lineLimit(1)
                    if item.favorite {
                        Image(systemName: "heart.fill")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                    if slideshowActive {
                        Label("Slideshow", systemImage: "play.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if let date = item.captureDate {
                    Text(date.formatted(date: .long, time: .shortened))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(index + 1) of \(source.count)")
                    .font(.subheadline.monospacedDigit())
                Text("Select for options")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 60)
        .padding(.vertical, 28)
        .background {
            if backdrop {
                LinearGradient(
                    colors: [.black.opacity(0.75), .clear],
                    startPoint: .bottom, endPoint: .top)
                .ignoresSafeArea()
            }
        }
        .foregroundStyle(.white)
    }

    private func scheduleOverlayHide() {
        guard !slideshowActive else {
            overlayVisible = false
            return
        }
        overlayVisible = true
        overlayHideTask?.cancel()
        overlayHideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if Task.isCancelled { return }
            overlayVisible = false
        }
    }

    // MARK: - Options bar

    private enum OptionFocus: Hashable { case slideshow, playVideo, transition, interval, shuffle, music }
    @FocusState private var optionFocus: OptionFocus?

    private var optionsBar: some View {
        HStack(spacing: 28) {
            if currentIsVideo, !slideshowActive {
                Button {
                    optionsVisible = false
                    if let item = currentItem { presentVideo(item) }
                } label: {
                    Label("Play Video", systemImage: "play.fill")
                }
                .focused($optionFocus, equals: .playVideo)
            }
            Button {
                optionsVisible = false
                if slideshowActive { stopSlideshow() } else { startSlideshow() }
            } label: {
                Label(slideshowActive ? "Stop Slideshow" : "Start Slideshow",
                      systemImage: slideshowActive ? "stop.fill" : "play.rectangle")
            }
            .focused($optionFocus, equals: .slideshow)
            Button {
                transitionRaw = transition.next.rawValue
            } label: {
                Label(tvLocalized(transition.title), systemImage: "rectangle.on.rectangle")
            }
            .focused($optionFocus, equals: .transition)
            .accessibilityIdentifier("photos-slideshow-transition")
            Button {
                interval = TVSlideshowRules.nextInterval(after: interval)
            } label: {
                Label("\(interval) seconds", systemImage: "timer")
            }
            .focused($optionFocus, equals: .interval)
            .accessibilityIdentifier("photos-slideshow-interval")
            Button {
                shuffle.toggle()
            } label: {
                Label(shuffle ? "Shuffle On" : "Shuffle Off", systemImage: "shuffle")
            }
            .focused($optionFocus, equals: .shuffle)
            .accessibilityIdentifier("photos-slideshow-shuffle")
            if musicAvailable {
                Button {
                    showingMusicPicker = true
                } label: {
                    Label(TVSlideshowMusic.title(for: musicSelection), systemImage: "music.note")
                }
                .focused($optionFocus, equals: .music)
                .accessibilityIdentifier("photos-slideshow-music")
            }
        }
        .font(.callout.weight(.medium))
        .padding(.horizontal, 60)
        .padding(.top, 36)
        .padding(.bottom, 48)
        .frame(maxWidth: .infinity)
        .focusSection()
        .defaultFocus($optionFocus, preferredOption)
        .onExitCommand { optionsVisible = false }
    }

    private var preferredOption: OptionFocus {
        currentIsVideo && !slideshowActive ? .playVideo : .slideshow
    }

    private func showOptions() {
        // A Select press on one of the bar's own buttons also reaches the
        // viewer's tap handler. Without this guard it moved the focus back
        // to the first button under the press.
        guard !optionsVisible else { return }
        optionsVisible = true
        // The bar's default focus is not always honored when the focus
        // arrives from the viewer itself, so ask for it once the bar exists.
        let preferred = preferredOption
        Task { @MainActor in
            await Task.yield()
            optionFocus = preferred
        }
    }

    // MARK: - Navigation

    /// Left / right. In a slideshow the show carries on from the new item.
    private func step(forward: Bool) {
        guard source.count > 0 else { return }
        movingForward = forward
        if forward {
            history.append(index)
            if history.count > 200 { history.removeFirst(history.count - 200) }
            index = TVSlideshowRules.nextIndex(after: index, count: source.count,
                                               shuffle: slideshowActive && shuffle)
        } else if slideshowActive, shuffle, let previous = history.popLast() {
            index = previous
        } else {
            index = TVSlideshowRules.previousIndex(before: index, count: source.count)
        }
        scheduleOverlayHide()
    }

    // MARK: - Play/Pause + slideshow

    private func handlePlayPause() {
        if optionsVisible { return }
        if currentIsVideo, !slideshowActive, let item = currentItem {
            presentVideo(item)
            return
        }
        if slideshowActive {
            stopSlideshow()
        } else {
            startSlideshow()
        }
        scheduleOverlayHide()
    }

    private func startSlideshow() {
        slideshowActive = true
        startSlideshowMusic()
        overlayHideTask?.cancel()
        overlayVisible = false
        presentedVideo = nil
        if var current = slide, current.item.kind == .video {
            // Start with this video, inline, from the top.
            sequence += 1
            current = Slide(sequence: sequence, item: current.item, image: current.image, playsInline: true)
            slide = current
        } else {
            scheduleAdvance()
            preloadNeighbours()
        }
    }

    private func stopSlideshow() {
        if slideshowActive { TVSlideshowMusic.stop() }
        slideshowActive = false
        slideshowTask?.cancel()
        slideshowTask = nil
        if var current = slide, current.playsInline {
            // Back to the poster frame; the inline player goes away.
            sequence += 1
            current = Slide(sequence: sequence, item: current.item, image: current.image, playsInline: false)
            slide = current
        }
    }

    /// Move on after the interval. Videos move on when they finish instead.
    private func scheduleAdvance() {
        slideshowTask?.cancel()
        guard slideshowActive else { return }
        let seconds = interval
        slideshowTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            if Task.isCancelled { return }
            step(forward: true)
        }
    }

    private func videoFinished(sequence finished: Int) {
        guard slideshowActive, slide?.sequence == finished else { return }
        step(forward: true)
    }

    /// Load the photos either side of the one on screen, so Left, Right
    /// and the slideshow land on a full image, not a thumbnail that then
    /// sharpens. Only those two are kept; anything else loaded ahead is
    /// dropped. Not possible when the next slide is picked at random.
    private func preloadNeighbours() {
        let wanted = TVSlideshowRules.neighbours(of: index, count: source.count,
                                                 shuffling: slideshowActive && shuffle)
        for (stale, task) in preloadTasks where !wanted.contains(stale) {
            task.cancel()
            preloadTasks[stale] = nil
        }
        for stale in preloaded.keys where !wanted.contains(stale) {
            preloaded[stale] = nil
        }
        for stale in preloadedVideos.keys where !wanted.contains(stale) {
            preloadedVideos.removeValue(forKey: stale)?.pause()
        }
        for neighbour in wanted
        where preloaded[neighbour] == nil && preloadedVideos[neighbour] == nil && preloadTasks[neighbour] == nil {
            preloadTasks[neighbour] = Task {
                defer { preloadTasks[neighbour] = nil }
                guard let item = await source.item(at: neighbour), !Task.isCancelled else { return }
                func stillNeighbour() -> Bool {
                    TVSlideshowRules.neighbours(of: index, count: source.count,
                                                shuffling: slideshowActive && shuffle).contains(neighbour)
                }
                if item.kind == .video {
                    // Ready, never started: it plays when it is presented.
                    guard stillNeighbour(), let player = Self.makePausedPlayer(for: item) else { return }
                    preloadedVideos[neighbour] = player
                    return
                }
                // Photos of every kind, RAW included.
                guard let image = await Self.loadFullImage(for: item), !Task.isCancelled, stillNeighbour() else { return }
                preloaded[neighbour] = image
            }
        }
    }

    /// A player with the video's stream opened and nothing playing.
    private static func makePausedPlayer(for item: MediaIndexItem) -> AVPlayer? {
        guard let playerItem = makePlayerItem(remote: item.remote, path: item.path) else { return nil }
        let player = AVPlayer(playerItem: playerItem)
        player.actionAtItemEnd = .pause
        player.pause()
        return player
    }

    private func dropPreloaded() {
        for task in preloadTasks.values { task.cancel() }
        preloadTasks.removeAll()
        preloaded.removeAll()
        for player in preloadedVideos.values { player.pause() }
        preloadedVideos.removeAll()
        currentVideoPlayer?.pause()
        currentVideoPlayer = nil
    }

    // MARK: - Item loading

    private func loadCurrent() async {
        let target = index
        guard let item = await source.item(at: target), !Task.isCancelled, target == index else { return }
        sequence += 1
        let mine = sequence

        if item.kind == .video {
            isLoadingFull = false
            // In a slideshow the video plays inline and the show waits for
            // it. Outside one it waits on its poster frame for Select or
            // Play/Pause.
            slideshowTask?.cancel()
            // The player made ready while this video was a neighbour, or a
            // new one now. Either way it stays paused until it is played.
            currentVideoPlayer?.pause()
            currentVideoPlayer = preloadedVideos.removeValue(forKey: target) ?? Self.makePausedPlayer(for: item)
            slide = Slide(sequence: mine, item: item, image: nil, playsInline: slideshowActive)
            if let thumb = await TVPhotosCoordinator.shared.thumbnail(for: item),
               !Task.isCancelled, slide?.sequence == mine {
                slide?.image = thumb
            }
            preloadNeighbours()
            return
        }
        currentVideoPlayer?.pause()
        currentVideoPlayer = nil

        // Photo already loaded ahead.
        if let ready = preloaded[target] {
            isLoadingFull = false
            slide = Slide(sequence: mine, item: item, image: ready, playsInline: false)
            scheduleAdvance()
            preloadNeighbours()
            return
        }

        // Thumbnail first (instant when mirrored), then full-res.
        let thumb = await TVPhotosCoordinator.shared.thumbnail(for: item)
        if Task.isCancelled || target != index { return }
        slide = Slide(sequence: mine, item: item, image: thumb, playsInline: false)
        scheduleAdvance()

        isLoadingFull = true
        defer { isLoadingFull = false }
        if let full = await Self.loadFullImage(for: item) {
            if Task.isCancelled || slide?.sequence != mine { return }
            slide?.image = full
        }
        preloadNeighbours()
    }

    private func presentVideo(_ item: MediaIndexItem) {
        guard presentedVideo?.item.id != item.id else { return }
        TVPhotosSlideshowAudio.prepareForFullPlayer()
        presentedVideo = TVPhotosVideoSession(item: item)
    }

    private func teardown() {
        stopSlideshow()
        dropPreloaded()
        overlayHideTask?.cancel()
        overlayHideTask = nil
        presentedVideo = nil
    }

    // MARK: - Full-res photo fetch

    /// Originals larger than this stay on the thumbnail (a 4K TV gains
    /// nothing from decoding a multi-hundred-MB file).
    private static let maxFullResBytes: Int64 = 256 * 1024 * 1024

    private static func loadFullImage(for item: MediaIndexItem) async -> UIImage? {
        guard item.size <= maxFullResBytes,
              let url = buildHTTPSURL(remote: item.remote, path: item.path) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if let auth = authHeader() {
            request.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        let started = ContinuousClock.now
        guard let (data, response) = try? await RCStreamRouting.data(for: request, session: CertificateTrustHelper.sharedTrustingSession),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            // Moving on before a photo arrives cancels it; that is not a failure.
            TVPhotosLoadStats.shared.record(Task.isCancelled ? .fullImageCancelled : .fullImageFailed, since: started)
            return nil
        }
        TVPhotosLoadStats.shared.record(.fullImage, since: started, bytes: data.count)
        let payload = data
        return await Task.detached(priority: .userInitiated) {
            downsampledImage(data: payload, maxPixelSize: 3840)
        }.value
    }

    /// ImageIO downsample so RAW/huge originals decode to a TV-sized bitmap
    /// instead of a full-resolution one (memory discipline on tvOS).
    private nonisolated static func downsampledImage(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }

    // MARK: - RC stream plumbing (mirrors TVTheaterPlayerModel)

    /// RC-streamed `AVPlayerItem` for a remote video: loopback HTTPS URL
    /// rewritten by `AVURLAsset.makeForRCStream` (sentinel scheme →
    /// self-signed-cert-safe resource loader) + HTTP Basic auth header.
    /// fileprivate: also constructed by TVPhotosVideoPlayerView below.
    fileprivate static func makePlayerItem(remote: String, path: String) -> AVPlayerItem? {
        guard let url = buildHTTPSURL(remote: remote, path: path) else { return nil }
        var options: [String: Any] = [:]
        if let auth = authHeader() {
            options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": auth]
        }
        let asset = AVURLAsset.makeForRCStream(url: url, options: options)
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 30
        return playerItem
    }

    private static func buildHTTPSURL(remote: String, path: String) -> URL? {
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

    private static func authHeader() -> String? {
        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty,
              let data = "\(defaultUser):\(password)".data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }
}

// MARK: - One slide

/// The image (or inline video) for one item. Its own view so a Ken Burns
/// move belongs to the slide and starts when the slide appears.
private struct TVPhotosSlideView: View {
    let item: MediaIndexItem
    let image: UIImage?
    let sequence: Int
    let kenBurns: Bool
    /// Seconds the slide stays up, transition included.
    let dwell: Double
    let playsInline: Bool
    let preparedPlayer: AVPlayer?
    let videoStartDelay: Double
    let onVideoFinished: () -> Void

    @State private var moved = false

    var body: some View {
        let move = TVSlideshowRules.kenBurns(sequence: sequence)
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(kenBurns ? (moved ? move.endScale : move.startScale) : 1)
                    .offset(kenBurns ? (moved ? move.endOffset : move.startOffset) : .zero)
            } else if !playsInline {
                ProgressView().tint(.white)
            }
            if playsInline {
                TVPhotosInlineVideo(item: item, preparedPlayer: preparedPlayer,
                                    startDelay: videoStartDelay, onFinished: onVideoFinished)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onAppear {
            guard kenBurns else { return }
            withAnimation(.linear(duration: dwell + 1)) { moved = true }
        }
    }
}

// MARK: - Inline slideshow video

/// A slideshow video: plays once, in full, with no transport bar, so the
/// remote stays with the viewer (left/right still move through the show).
/// Reports when it finishes or cannot play.
private struct TVPhotosInlineVideo: View {
    let item: MediaIndexItem
    /// A player already opened for this video (paused), if there is one.
    let preparedPlayer: AVPlayer?
    /// Seconds to wait before playing: the slide's transition.
    let startDelay: Double
    let onFinished: () -> Void

    @State private var player: AVPlayer?
    @State private var endObserver: NSObjectProtocol?
    @State private var failObserver: NSObjectProtocol?
    @State private var watchdog: Task<Void, Never>?
    @State private var finished = false

    var body: some View {
        ZStack {
            if let player {
                TVPhotosPlayerLayerView(player: player)
                    .ignoresSafeArea()
            }
        }
        .onAppear { start() }
        .onDisappear { teardown() }
    }

    private func start() {
        guard player == nil else { return }
        let created: AVPlayer
        if let preparedPlayer, let ready = preparedPlayer.currentItem, ready.status != .failed {
            created = preparedPlayer
        } else if let fresh = TVPhotosViewerView.makePlayerItem(remote: item.remote, path: item.path) {
            created = AVPlayer(playerItem: fresh)
        } else {
            finishSoon()
            return
        }
        guard let playerItem = created.currentItem else {
            finishSoon()
            return
        }
        created.actionAtItemEnd = .pause
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: playerItem, queue: .main
        ) { _ in
            MainActor.assumeIsolated { finish() }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: playerItem, queue: .main
        ) { _ in
            MainActor.assumeIsolated { finish() }
        }
        player = created
        // Not before the slide is fully presented: the picture is already
        // there (first frame), the sound and motion start when it has
        // finished arriving. The music is lowered at that moment too.
        let delay = startDelay
        Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard player === created, !finished else { return }
            TVPhotosSlideshowAudio.beginVideo()
            await created.seek(to: .zero)
            created.play()
        }
        // The end-of-item notification is not enough on its own: on a real
        // Apple TV a streamed video reached its end and the show stopped.
        // Watch the playhead as well, so the show moves on when the video
        // ends, fails, or stops making progress, whatever the player says.
        watchdog = Task {
            var monitor = TVSlideshowVideoMonitor()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                let duration = playerItem.duration.seconds
                let verdict = monitor.sample(
                    position: created.currentTime().seconds,
                    duration: duration.isFinite ? duration : nil,
                    failed: playerItem.status == .failed,
                    paused: created.timeControlStatus == .paused,
                    interval: 0.5)
                if verdict == .finished {
                    finish()
                    return
                }
            }
        }
    }

    /// Report the end exactly once.
    private func finish() {
        guard !finished else { return }
        finished = true
        onFinished()
    }

    private func finishSoon() {
        watchdog = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
            finish()
        }
    }

    private func teardown() {
        watchdog?.cancel()
        watchdog = nil
        for observer in [endObserver, failObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        endObserver = nil
        failObserver = nil
        if player != nil {
            player?.pause()
            player = nil
            TVPhotosSlideshowAudio.endVideo()
        }
    }
}

/// Bare AVPlayerLayer host.
private struct TVPhotosPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}

// MARK: - Native video player (full transport controls)

/// fullScreenCover payload for a playing video.
private struct TVPhotosVideoSession: Identifiable {
    let id = UUID()
    let item: MediaIndexItem
}

/// Full-screen native video player for one Photos item: wraps
/// `AVPlayerViewController` (the same bridge TVTheaterPlayerView uses) so
/// the Siri Remote gets the system transport bar, scrubbing, and the
/// audio/subtitle panel. Menu dismisses back to the pager's poster frame;
/// `onPlayedToEnd` fires when the video finishes so the pager can advance a
/// running slideshow.
private struct TVPhotosVideoPlayerView: View {
    let item: MediaIndexItem
    /// A player already opened for this video (paused), if there is one.
    var preparedPlayer: AVPlayer?
    let onPlayedToEnd: () -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer?
    @State private var endObserver: NSObjectProtocol?
    @State private var failure: TVPlaybackFailure?
    @State private var slow = false
    @State private var watch = TVPlaybackWatch()
    @State private var retrySeek: Double = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let failure {
                TVPlaybackErrorView(failure: failure,
                                    retry: { start(reusingPrepared: false) }, close: { dismiss() })
            } else if let player {
                TVPhotosPlayerControllerView(player: player)
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
            if slow, failure == nil {
                TVStillLoadingCaption()
            }
        }
        .onAppear { start() }
        .onDisappear { teardown() }
    }

    private func start(reusingPrepared: Bool = true) {
        guard player == nil else { return }
        failure = nil
        let created: AVPlayer
        if reusingPrepared, let preparedPlayer, let ready = preparedPlayer.currentItem,
           ready.status != .failed {
            created = preparedPlayer
        } else if let fresh = TVPhotosViewerView.makePlayerItem(remote: item.remote, path: item.path) {
            created = AVPlayer(playerItem: fresh)
        } else {
            fail(.cannotOpen, error: nil, status: -1)
            return
        }
        guard let playerItem = created.currentItem else {
            fail(.cannotOpen, error: nil, status: -1)
            return
        }
        created.actionAtItemEnd = .pause
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem, queue: .main
        ) { _ in
            MainActor.assumeIsolated { onPlayedToEnd() }
        }
        player = created
        // From the start (or where it failed), and only now that the player
        // is on screen. The seek is queued, not awaited: it can stay pending
        // for as long as the item does.
        created.seek(to: CMTime(seconds: retrySeek, preferredTimescale: 600))
        created.play()
        let streamURL = (playerItem.asset as? AVURLAsset)?.url
        watch.start(subject: {
            TVPlaybackWatch.Subject(item: playerItem, player: created,
                                    streamURL: streamURL, playRequested: true)
        }, onSlow: { isSlow in
            slow = isSlow
        }, onFailure: { reason, error, status in
            fail(reason, error: error, status: status)
        })
    }

    private func fail(_ reason: TVPlaybackFailure, error: Error?, status: Int) {
        print(TVPlaybackWatch.logLine(surface: "photos", failure: reason, status: status, error: error))
        if let now = player?.currentTime().seconds, now.isFinite, now > 0 { retrySeek = now }
        let failedPlayer = player
        teardown()
        failedPlayer?.currentItem?.asset.cancelLoading()
        failedPlayer?.replaceCurrentItem(with: nil)
        failure = reason
    }

    private func teardown() {
        watch.stop()
        slow = false
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
        player?.pause()
        player = nil
    }
}

/// AVPlayerViewController bridge (mirrors TVTheaterPlayerContainer).
private struct TVPhotosPlayerControllerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}
