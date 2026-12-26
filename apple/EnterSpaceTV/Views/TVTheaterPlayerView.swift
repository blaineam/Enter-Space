//
//  TVTheaterPlayerView.swift
//  EnterSpaceTV
//
//  Native tvOS Theater player. Wraps `AVPlayerViewController`
//  (UIViewControllerRepresentable) so the Siri Remote gets the system
//  transport UI, scrubbing, info panel, and audio/subtitle pickers for free.
//
//  Streaming mirrors the other Enter Space tvOS players: a loopback rclone RC
//  HTTPS URL rewritten by `AVURLAsset.makeForRCStream` (sentinel scheme →
//  RCStreamingResourceLoader, self-signed-cert-safe) with an HTTP Basic
//  Authorization header. Playback wiring reuses the SAME `TheaterWatchStore`
//  the iOS/macOS player uses:
//    * resume — seek to the saved position on load,
//    * progress — periodic `record` writes + mark-finished at the end,
//    * auto-advance — an ordered episode queue binges to the next episode,
//    * remembered playback settings — audio/subtitle track + rate re-applied
//      on every item load (auto-advance included) and captured on the tick
//      (TheaterPlaybackPreferenceApplier, same store as iOS/macOS),
//    * 4-hour idle guard — pause + save if left unattended.
//

import SwiftUI
import Combine
import AVKit
import MediaPlayer
import MediaStream

struct TVTheaterPlayerView: View {
    let queue: [TheaterPlayItem]
    let startIndex: Int
    /// Explicit start position (seconds) for the first item. nil ⇒ start at 0.
    /// The player never implicitly resumes — the presenting view decides
    /// (Resume-or-Start-Over prompt), so "Start Over" begins at 0 directly.
    let startAt: TimeInterval?

    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: TVTheaterPlayerModel

    init(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval? = nil) {
        self.queue = queue
        self.startIndex = startIndex
        self.startAt = startAt
        _model = StateObject(wrappedValue: TVTheaterPlayerModel(
            queue: queue, startIndex: startIndex, startAt: startAt))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let failure = model.failure {
                TVPlaybackErrorView(failure: failure,
                                    retry: { model.retry() }, close: { dismiss() })
            } else if let player = model.player {
                TVTheaterCustomPlayer(model: model, player: player, onDismiss: { dismiss() })
                    .ignoresSafeArea()
            } else {
                ProgressView().tint(.white)
            }
            if model.isSlow, model.failure == nil {
                TVStillLoadingCaption()
            }
        }
        .task { await model.start() }
        .onDisappear { model.teardown() }
        // Menu routing for the loading/failed states only. While the custom
        // player is up it reads Menu straight from the remote
        // (TVRemotePressReader): panel → controls → dismiss.
        .onExitCommand(perform: model.player == nil || model.failure != nil ? { dismiss() } : nil)
        // Playback is full-screen: hide ALL surrounding chrome. Without
        // this the TabView's top tab bar stayed visible over the video.
        // Applied here (not at the navigationDestination) so every stack
        // that pushes the player — Theater home AND Search — gets it.
        .toolbar(.hidden, for: .tabBar)
        .toolbar(.hidden, for: .navigationBar)
    }
}

// MARK: - Custom playback surface + controls
//
// AVPlayerViewController is GONE on tvOS. Its transport UI's audio picker is
// non-functional for this library's multi-audio progressive files (the
// tracks aren't a QuickTime alternate group, so AVKit's selection machinery
// no-ops — device-verified: picks land nowhere in either criteria mode),
// its menus can't be hidden or corrected, and shipping a second, truthful
// menu beside a lying system one was rightly rejected. The custom controls
// below drive the SAME model + preference applier as the iOS/macOS player:
// exactly one audio menu, wired to track ENABLEMENT (the decode switch that
// actually works), plus subtitles (selection API — works for legible),
// speed, ±10s, and Next Episode.
//
// Input model (standard tvOS player conventions):
//   chrome hidden — select/up/down: show controls; left/right: ±10s (and
//     show); select or down pressed twice quickly: toggle the stream info
//     readout; play/pause button: toggle; Menu: exit the player.
//   chrome visible — focus drives the buttons; Menu: close panel → hide
//     controls; auto-hide after 5s of playback without interaction.

/// A button press on the remote.
nonisolated enum TVRemotePress: Sendable {
    case menu, playPause, select, left, right, up, down
}

/// What the player does with a press, given what is on screen.
nonisolated enum TVPlayerRemoteRules {
    nonisolated enum MenuAction: Equatable, Sendable { case closePanel, hideControls, exitPlayer }

    /// Menu backs out one level at a time and never leaves the app.
    static func menuAction(panelOpen: Bool, controlsVisible: Bool) -> MenuAction {
        if panelOpen { return .closePanel }
        return controlsVisible ? .hideControls : .exitPlayer
    }

    /// With the controls hidden the player takes the d-pad itself; with
    /// them showing, the d-pad belongs to the focus engine (scrub bar and
    /// buttons). Menu and Play/Pause are the player's in both states.
    static func playerTakes(_ press: TVRemotePress, controlsVisible: Bool) -> Bool {
        switch press {
        case .menu, .playPause: return true
        case .select, .left, .right, .up, .down: return !controlsVisible
        }
    }
}

/// Reads button presses from the remote at the WINDOW, so they arrive
/// whichever view has the focus, or when none does. The player used to
/// depend on a focused SwiftUI view for Menu and Play/Pause; on a real
/// Apple TV the focus could be elsewhere, and then Menu fell through to the
/// system (closing the app) and Play/Pause did nothing.
private struct TVRemotePressReader: UIViewRepresentable {
    /// Also take select and the d-pad (the controls are hidden).
    var takesDirectionalPresses: Bool
    var onPress: (TVRemotePress) -> Void

    final class Coordinator: NSObject {
        var parent: TVRemotePressReader
        init(_ parent: TVRemotePressReader) { self.parent = parent }

        @objc func menu() { parent.onPress(.menu) }
        @objc func playPause() { parent.onPress(.playPause) }
        @objc func select() { parent.onPress(.select) }
        @objc func left() { parent.onPress(.left) }
        @objc func right() { parent.onPress(.right) }
        @objc func up() { parent.onPress(.up) }
        @objc func down() { parent.onPress(.down) }
    }

    final class HostView: UIView {
        weak var coordinator: Coordinator?
        private var always: [UIGestureRecognizer] = []
        private var directional: [UIGestureRecognizer] = []

        var takesDirectionalPresses = false {
            didSet { directional.forEach { $0.isEnabled = takesDirectionalPresses } }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            for recognizer in always + directional {
                recognizer.view?.removeGestureRecognizer(recognizer)
            }
            always = []
            directional = []
            guard let window, let coordinator else { return }
            func add(_ type: UIPress.PressType, _ action: Selector) -> UIGestureRecognizer {
                let tap = UITapGestureRecognizer(target: coordinator, action: action)
                tap.allowedPressTypes = [NSNumber(value: type.rawValue)]
                tap.allowedTouchTypes = []
                window.addGestureRecognizer(tap)
                return tap
            }
            always = [add(.menu, #selector(Coordinator.menu)),
                      add(.playPause, #selector(Coordinator.playPause))]
            directional = [add(.select, #selector(Coordinator.select)),
                           add(.leftArrow, #selector(Coordinator.left)),
                           add(.rightArrow, #selector(Coordinator.right)),
                           add(.upArrow, #selector(Coordinator.up)),
                           add(.downArrow, #selector(Coordinator.down))]
            directional.forEach { $0.isEnabled = takesDirectionalPresses }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        view.takesDirectionalPresses = takesDirectionalPresses
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        context.coordinator.parent = self
        if view.takesDirectionalPresses != takesDirectionalPresses {
            view.takesDirectionalPresses = takesDirectionalPresses
        }
    }
}

/// Follows finger movement on the Siri Remote's touch surface. SwiftUI only
/// reports a swipe as one discrete move command; a pan recogniser on the
/// window gets the continuous translation and velocity, whichever view has
/// focus. Reports only while `isEnabled`, and only mostly-horizontal motion.
private struct TVRemoteSwipeReader: UIViewRepresentable {
    var isEnabled: Bool
    var onChanged: (_ deltaX: CGFloat, _ velocityX: CGFloat) -> Void
    var onEnded: () -> Void
    /// A swipe that was mostly up or down ended.
    var onVerticalSwipe: () -> Void = {}

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TVRemoteSwipeReader
        private var lastX: CGFloat = 0
        private var tracking = false
        init(_ parent: TVRemoteSwipeReader) { self.parent = parent }

        @objc func pan(_ recognizer: UIPanGestureRecognizer) {
            let translation = recognizer.translation(in: recognizer.view)
            switch recognizer.state {
            case .began:
                lastX = translation.x
                tracking = parent.isEnabled
            case .changed:
                guard tracking, parent.isEnabled else { return }
                // Up/down swipes move focus; leave them alone.
                guard abs(translation.x) >= abs(translation.y) * 0.8 else { lastX = translation.x; return }
                let delta = translation.x - lastX
                lastX = translation.x
                if delta != 0 { parent.onChanged(delta, recognizer.velocity(in: recognizer.view).x) }
            case .ended, .cancelled, .failed:
                if tracking { parent.onEnded() }
                if recognizer.state == .ended, parent.isEnabled,
                   abs(translation.y) > 120, abs(translation.y) > abs(translation.x) * 1.5 {
                    parent.onVerticalSwipe()
                }
                tracking = false
            default:
                break
            }
        }

        // The focus engine keeps handling the same touches.
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    final class HostView: UIView {
        weak var coordinator: Coordinator?
        private var recognizer: UIPanGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let recognizer { recognizer.view?.removeGestureRecognizer(recognizer) }
            recognizer = nil
            guard let window, let coordinator else { return }
            let pan = UIPanGestureRecognizer(target: coordinator, action: #selector(Coordinator.pan(_:)))
            pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
            pan.cancelsTouchesInView = false
            pan.delegate = coordinator
            window.addGestureRecognizer(pan)
            recognizer = pan
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        context.coordinator.parent = self
    }
}

/// Chromeless video surface (AVPlayerLayer host).
private struct TVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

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

private struct TVTheaterCustomPlayer: View {
    @ObservedObject var model: TVTheaterPlayerModel
    let player: AVPlayer
    let onDismiss: () -> Void

    enum Panel { case audio, subtitles }

    @State private var controlsVisible = true
    @State private var activePanel: Panel?
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isPlaying = false
    @State private var isBuffering = false
    /// Bumping invalidates any pending auto-hide sleep.
    @State private var hideGeneration = 0
    /// Re-renders the option panel after a pick (isCurrent is read live).
    @State private var panelRefresh = 0
    @State private var timeObserver: Any?
    /// Pending scrub position (seconds) while the user swipes the focused
    /// time bar — committed (one seek) 0.6s after the last step, or on
    /// select. nil = not scrubbing.
    @State private var scrubTarget: Double?
    @State private var scrubCommitGeneration = 0
    @FocusState private var scrubBarFocused: Bool
    /// Network readout for a streamed item (nil when playing a local copy).
    @State private var streamInfo: String?
    /// The readout is shown only after a double press (select or down)
    /// while the controls are hidden, and starts hidden every time the
    /// player opens (it is a diagnostic, not a setting).
    @State private var showStreamInfo = false
    @State private var lastDormantPress: (kind: DormantPress, at: Date)?
    @State private var pendingDormantShow: Task<Void, Never>?
    /// A swipe on the remote is in progress (or just ended): its move
    /// command is part of the swipe, not a separate ±10s step.
    @State private var swipeActive = false
    @State private var lastSwipeAt = Date.distantPast

    var body: some View {
        ZStack {
            TVPlayerLayerView(player: player)
                .ignoresSafeArea()
            TheaterSubtitleOverlay(renderer: model.subtitles, bottom: 90, raisedBottom: 320,
                                   raised: controlsVisible)
            if controlsVisible {
                controlsOverlay
                    .transition(.opacity)
            } else {
                dormantInputCatcher
            }
        }
        .overlay(alignment: .topLeading) {
            if showStreamInfo, let streamInfo {
                Label(streamInfo, systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.45), in: Capsule())
                    .padding(.top, 40)
                    .padding(.leading, 64)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: controlsVisible)
        .animation(.easeInOut(duration: 0.2), value: showStreamInfo)
        .background(
            TVRemotePressReader(takesDirectionalPresses: !controlsVisible) { press in
                handle(press)
            }
        )
        // Swiping scrubs whenever the scrub bar has the focus, and also with
        // the controls hidden (they come up on the scrub bar as you swipe).
        .background(
            TVRemoteSwipeReader(
                isEnabled: scrubBarFocused || !controlsVisible,
                onChanged: { dx, velocity in scrubSwipe(deltaX: dx, velocityX: velocity) },
                onEnded: { endScrubSwipe() },
                onVerticalSwipe: { if !controlsVisible { showControls() } })
        )
        .onAppear {
            attachTimeObserver()
            showControls()
            TVStreamDiagnosticsLog.setEnabled(showStreamInfo)
        }
        .onDisappear {
            detachTimeObserver()
            TVStreamDiagnosticsLog.setEnabled(false)
        }
        .onChange(of: showStreamInfo) { _, on in TVStreamDiagnosticsLog.setEnabled(on) }
    }

    // MARK: Dormant input (chrome hidden)

    /// Invisible full-screen focus holder while the chrome is hidden. A
    /// plain focusable view, deliberately NOT a Button: a full-screen
    /// .plain button drew the system focus lift — the "translucent but
    /// mostly opaque white overlay" over the whole video.
    private var dormantInputCatcher: some View {
        // Holds the focus so nothing behind the player has it. Input does
        // not depend on it: presses come from TVRemotePressReader.
        Color.clear
            .contentShape(Rectangle())
            .focusable(true)
            .focusEffectDisabled()
    }

    // MARK: Remote presses

    private func handle(_ press: TVRemotePress) {
        guard TVPlayerRemoteRules.playerTakes(press, controlsVisible: controlsVisible) else { return }
        model.noteUserInteraction()
        switch press {
        case .menu:
            switch TVPlayerRemoteRules.menuAction(panelOpen: activePanel != nil,
                                                  controlsVisible: controlsVisible) {
            case .closePanel:
                activePanel = nil
                scheduleAutoHide()
            case .hideControls:
                if scrubTarget != nil { commitScrubNow() }
                hideControls()
            case .exitPlayer:
                onDismiss()
            }
        case .playPause:
            togglePlayback()
            if !controlsVisible { showControls() } else { scheduleAutoHide() }
        case .select:
            dormantPress(.select)
        case .down:
            dormantPress(.down)
        case .up:
            showControls()
        case .left:
            seek(by: -10)
            showControls()
        case .right:
            seek(by: 10)
            showControls()
        }
    }

    enum DormantPress { case select, down }

    /// A press while the controls are hidden. Pressed twice quickly (select
    /// or down), it toggles the stream info readout; once, it shows the
    /// controls as before, a moment later so a second press can arrive.
    private func dormantPress(_ press: DormantPress) {
        let now = Date()
        if lastDormantPress?.kind == press, now.timeIntervalSince(lastDormantPress!.at) < Self.doublePressWindow {
            lastDormantPress = nil
            pendingDormantShow?.cancel()
            showStreamInfo.toggle()
            if showStreamInfo { refreshStreamInfo() }
            return
        }
        lastDormantPress = (press, now)
        pendingDormantShow?.cancel()
        pendingDormantShow = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(Self.doublePressWindow * 1_000_000_000))
            guard !Task.isCancelled else { return }
            lastDormantPress = nil
            showControls()
        }
    }

    private static let doublePressWindow: TimeInterval = 0.35

    // MARK: Controls overlay

    private var controlsOverlay: some View {
        VStack {
            Spacer()
            VStack(alignment: .leading, spacing: 18) {
                titleBlock
                progressBar
                if let panel = activePanel {
                    panelRow(panel)
                } else {
                    controlsRow
                }
            }
            .padding(.horizontal, 64)
            .padding(.top, 48)
            .padding(.bottom, 40)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.8)],
                               startPoint: .top, endPoint: .bottom)
            )
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.currentTitle ?? "")
                .font(.title3.weight(.semibold))
                .lineLimit(1)
            if let episode = model.currentEpisodeLabel {
                Text(episode)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .foregroundStyle(.white)
    }

    private var progressBar: some View {
        // A Button, so one press of Select acts (a focusable view with a tap
        // gesture needed two on a real Apple TV). Select commits a pending
        // scrub, or plays/pauses, as on a standard player.
        Button {
            if scrubTarget != nil {
                commitScrubNow()
            } else {
                togglePlayback()
                scheduleAutoHide()
            }
        } label: {
            TVScrubBar(
                currentTime: scrubTarget ?? currentTime,
                duration: duration,
                isBuffering: isBuffering,
                isScrubbing: scrubTarget != nil
            )
        }
        .buttonStyle(TVPhotosRowButtonStyle())
        .focusEffectDisabled()
        .focused($scrubBarFocused)
        .accessibilityIdentifier("theater-scrub-bar")
        .accessibilityLabel("Playback position")
        .accessibilityValue(Self.timestamp(scrubTarget ?? currentTime))
        // A click on the left or right edge of the clickpad steps ±10s.
        // Swipes are followed continuously by the swipe reader on the
        // player. Either way the pending target commits as one seek shortly
        // after input stops, or at once on Select.
        .onMoveCommand { direction in
            // A swipe also produces a move command; it's already counted.
            guard !swipeActive, Date().timeIntervalSince(lastSwipeAt) > 0.35 else { return }
            switch direction {
            case .left: scrubStep(-10)
            case .right: scrubStep(10)
            default: break
            }
        }
    }

    /// Seconds moved per point of finger travel, before acceleration: a
    /// slow swipe across the whole touch surface (~1000 pt) covers 2% of the
    /// title, at least 30s. Speed multiplies that, up to 25×, so a quick
    /// flick crosses a large part of a movie and a slow drag fine-tunes.
    nonisolated static func scrubSeconds(deltaX: Double, velocityX: Double, duration: Double) -> Double {
        let perPoint = max(30, duration * 0.02) / 1000
        let speed = abs(velocityX) / 1000
        let acceleration = min(1 + 3 * pow(speed, 1.6), 25)
        return deltaX * perPoint * acceleration
    }

    private func scrubSwipe(deltaX: CGFloat, velocityX: CGFloat) {
        guard duration > 1 else { return }
        if !controlsVisible { showControls() }
        swipeActive = true
        lastSwipeAt = Date()
        let delta = Self.scrubSeconds(deltaX: Double(deltaX), velocityX: Double(velocityX), duration: duration)
        let base = scrubTarget ?? currentTime
        scrubTarget = min(max(0, base + delta), duration - 1)
        bumpHideOnly()
        // No commit mid-swipe: the finger is still choosing.
        scrubCommitGeneration += 1
    }

    private func endScrubSwipe() {
        guard swipeActive else { return }
        swipeActive = false
        lastSwipeAt = Date()
        guard scrubTarget != nil else { return }
        scheduleScrubCommit()
    }

    private func scheduleScrubCommit() {
        scrubCommitGeneration += 1
        let generation = scrubCommitGeneration
        Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard generation == scrubCommitGeneration, !swipeActive else { return }
            commitScrubNow()
        }
    }

    private func scrubStep(_ delta: Double) {
        let base = scrubTarget ?? currentTime
        var target = base + delta
        if duration > 1 { target = min(target, duration - 1) }
        scrubTarget = max(0, target)
        bumpHideOnly()
        scheduleScrubCommit()
    }

    private func commitScrubNow() {
        guard let target = scrubTarget else { return }
        scrubCommitGeneration += 1
        scrubTarget = nil
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        model.noteUserInteraction()
        scheduleAutoHide()
    }

    /// Reset the auto-hide clock WITHOUT scheduling (scrub steps arrive in
    /// bursts; the commit schedules the next hide).
    private func bumpHideOnly() {
        hideGeneration += 1
    }

    private var controlsRow: some View {
        HStack(spacing: 22) {
            if model.canSkipToPrevious {
                controlButton("backward.end.fill", "Previous episode") { model.skipToPrevious() }
            }
            controlButton(isPlaying ? "pause.fill" : "play.fill", "Play or pause") {
                togglePlayback()
            }
            if model.canSkipToNext {
                controlButton("forward.end.fill", "Next episode") { model.skipToNext() }
            }
            controlButton("waveform", "Audio track") { activePanel = .audio }
            controlButton("captions.bubble", "Subtitles") { activePanel = .subtitles }
            Spacer()
        }
    }

    private func controlButton(_ symbol: String, _ label: String,
                               action: @escaping () -> Void) -> some View {
        Button {
            action()
            scheduleAutoHide()
        } label: {
            Image(systemName: symbol)
                .font(.title3)
        }
        .buttonStyle(TVGlassButtonStyle(shape: .circle))
        .accessibilityLabel(label)
    }

    // MARK: Option panels

    @ViewBuilder
    private func panelRow(_ panel: Panel) -> some View {
        HStack(spacing: 16) {
            Button {
                activePanel = nil
                scheduleAutoHide()
            } label: {
                Image(systemName: "chevron.left").font(.title3)
            }
            .buttonStyle(TVGlassButtonStyle(shape: .circle))
            .accessibilityLabel("Back to playback controls")

            switch panel {
            case .audio:
                let options = model.preferenceApplier.audioMenuOptions()
                if options.isEmpty {
                    Text("This video has a single audio track.")
                        .font(.callout).foregroundStyle(.white.opacity(0.7))
                } else {
                    ForEach(options, id: \.index) { option in
                        panelButton(option.title, isCurrent: option.isCurrent) {
                            model.preferenceApplier.userPickAudio(
                                index: option.index, player: player)
                        }
                    }
                }
            case .subtitles:
                let options = model.preferenceApplier.legibleMenuOptions(player: player)
                if options.isEmpty {
                    Text("No subtitles in this video.")
                        .font(.callout).foregroundStyle(.white.opacity(0.7))
                } else {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                        panelButton(option.title, isCurrent: option.isCurrent) {
                            model.preferenceApplier.userPickLegible(
                                index: option.index, player: player)
                        }
                    }
                }
            }
            Spacer()
        }
        .id(panelRefresh)
        .onAppear {
            print("[TheaterPrefs] menu-query custom-controls panel=\(panel)")
        }
    }

    private func panelButton(_ title: String, isCurrent: Bool,
                             action: @escaping () -> Void) -> some View {
        Button {
            action()
            panelRefresh += 1
            scheduleAutoHide()
        } label: {
            HStack(spacing: 8) {
                if isCurrent { Image(systemName: "checkmark") }
                Text(title)
            }
            .font(.callout)
        }
        .buttonStyle(TVGlassButtonStyle(shape: .capsule))
    }

    // MARK: Actions

    private func togglePlayback() {
        if player.timeControlStatus == .paused {
            player.play()
            isPlaying = true
        } else {
            player.pause()
            isPlaying = false
        }
        model.noteUserInteraction()
    }

    private func seek(by delta: Double) {
        var target = currentTime + delta
        if duration > 1 { target = min(target, duration - 1) }
        target = max(0, target)
        currentTime = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
        model.noteUserInteraction()
        scheduleAutoHide()
    }

    private func showControls() {
        refreshPlaybackState(time: player.currentTime())
        let wasHidden = !controlsVisible
        withAnimation { controlsVisible = true }
        scheduleAutoHide()
        // The controls come up on the scrub bar, so Left and Right (and a
        // swipe) scrub straight away; Down goes to the buttons.
        guard wasHidden || !scrubBarFocused else { return }
        Task { @MainActor in
            await Task.yield()
            if controlsVisible, activePanel == nil { scrubBarFocused = true }
        }
    }

    private func hideControls() {
        hideGeneration += 1
        withAnimation { controlsVisible = false }
    }

    /// Hide 5s after the last interaction — but never while paused or while
    /// an option panel is open.
    private func scheduleAutoHide() {
        hideGeneration += 1
        let generation = hideGeneration
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard generation == hideGeneration, activePanel == nil, isPlaying else { return }
            withAnimation { controlsVisible = false }
        }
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
        if seconds.isFinite { currentTime = max(0, seconds) }
        if let item = player.currentItem {
            let total = CMTimeGetSeconds(item.duration)
            duration = total.isFinite ? max(total, 0) : 0
        }
        isPlaying = player.timeControlStatus == .playing
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if showStreamInfo { refreshStreamInfo() }
    }

    private func refreshStreamInfo() {
        guard let item = player.currentItem, let url = model.streamAssetURL,
              let stats = RCStreamingResourceLoader.shared.stats(for: url) else {
            streamInfo = nil
            return
        }
        let buffered = TVStreamInfo.bufferedSeconds(item: item, stats: stats,
                                                     currentTime: currentTime, duration: duration)
        streamInfo = TVStreamInfo.line(stats: stats, duration: duration, bufferedSeconds: buffered)
        TVStreamDiagnosticsLog.append(String(
            format: "player pos=%.1f buffered=%.1f status=%d likelyToKeepUp=%d | %@",
            currentTime, buffered ?? -1, player.timeControlStatus.rawValue,
            item.isPlaybackLikelyToKeepUp ? 1 : 0, streamInfo ?? ""))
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

// MARK: - Stream info

/// One line describing a streamed video's network side: which copy it plays
/// from, how fast the network delivers against what the video needs, how
/// many connections, and how much is buffered. When playback keeps pausing
/// it tells whether the network is simply slower than the file.
enum TVStreamInfo {
    static func line(stats: RCStreamStats, duration: Double, bufferedSeconds: Double?) -> String {
        var parts: [String] = []
        if let url = stats.servingURL, let (remote, _) = MediaMirrorRouter.parseLoopback(url) {
            parts.append(DeviceIdentifier.shared.removePrefix(from: remote) ?? remote)
        }
        parts.append(String(format: tvLocalized("Network %@"), mbps(stats.throughputBitsPerSecond)))
        if let length = stats.contentLength, duration > 1 {
            parts.append(String(format: tvLocalized("Video %@"), mbps(Double(length) * 8 / duration)))
        }
        parts.append(String(format: tvLocalized(stats.activeConnections == 1 ? "%d connection" : "%d connections"),
                            stats.activeConnections))
        if let buffered = bufferedSeconds {
            parts.append(String(format: tvLocalized("%d s buffered"), Int(buffered.rounded())))
        }
        return parts.joined(separator: " · ")
    }

    /// Seconds of video ready ahead of the playhead. A composition reports
    /// the whole movie as loaded, so for one it is the stream engine's bytes
    /// fetched ahead at the file's average bitrate.
    static func bufferedSeconds(item: AVPlayerItem, stats: RCStreamStats,
                                currentTime: Double, duration: Double) -> Double? {
        if item.asset is AVComposition {
            guard let length = stats.contentLength, length > 0, duration > 1 else { return nil }
            return Double(stats.bufferedAheadBytes) / (Double(length) / duration)
        }
        return item.loadedTimeRanges
            .map { CMTimeRangeGetEnd($0.timeRangeValue).seconds }
            .filter { $0 >= currentTime }
            .max()
            .map { max(0, $0 - currentTime) }
    }

    static func mbps(_ bitsPerSecond: Double) -> String {
        let value = bitsPerSecond / 1_000_000
        return value < 10 ? String(format: "%.1f Mbps", value) : String(format: "%.0f Mbps", value)
    }
}

// MARK: - Glass control chrome

/// Glass circle/pill buttons for the custom transport, using the system
/// Liquid Glass material (`.glassEffect`) — the hand-rolled material
/// backgrounds read as "not the proper glass" next to the rest of the app.
/// Focus = white-tinted glass with dark content + a gentle lift; press dips.
private struct TVGlassButtonStyle: ButtonStyle {
    enum Shape { case circle, capsule }
    let shape: Shape

    func makeBody(configuration: Configuration) -> some View {
        TVGlassButtonBody(shape: shape, configuration: configuration)
    }

    private struct TVGlassButtonBody: View {
        let shape: Shape
        let configuration: ButtonStyle.Configuration
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            let label = configuration.label
                .foregroundStyle(isFocused ? AnyShapeStyle(.black) : AnyShapeStyle(.white))
            Group {
                switch shape {
                case .circle:
                    label
                        .frame(width: 68, height: 68)
                        .glassEffect(glass, in: .circle)
                case .capsule:
                    label
                        .padding(.horizontal, 24)
                        .padding(.vertical, 14)
                        .glassEffect(glass, in: .capsule)
                }
            }
            .scaleEffect(configuration.isPressed ? 0.95 : (isFocused ? 1.08 : 1.0))
            .animation(.easeOut(duration: 0.15), value: isFocused)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
        }

        private var glass: Glass {
            isFocused
                ? .regular.tint(.white.opacity(0.92)).interactive()
                : .regular.interactive()
        }
    }
}

/// The time bar: track + played fill + thumb, elapsed/remaining labels, and
/// a floating time bubble while scrubbing. Focus brightens the bar (it is
/// the focusable scrub surface).
private struct TVScrubBar: View {
    let currentTime: Double
    let duration: Double
    let isBuffering: Bool
    let isScrubbing: Bool

    @Environment(\.isFocused) private var isFocused

    private var fraction: CGFloat {
        duration > 0 ? CGFloat(min(max(currentTime / duration, 0), 1)) : 0
    }

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { geo in
                let barHeight: CGFloat = isFocused ? 12 : 6
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(isFocused ? 0.32 : 0.2))
                    Capsule().fill(.white)
                        .frame(width: max(barHeight, geo.size.width * fraction))
                    if isScrubbing {
                        Text(timestamp(currentTime))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.white, in: Capsule())
                            .fixedSize()
                            .offset(x: min(max(geo.size.width * fraction - 42, 0),
                                           geo.size.width - 96),
                                    y: -44)
                    }
                }
                .frame(height: barHeight)
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 24)
            HStack(spacing: 12) {
                Text(timestamp(currentTime))
                if isBuffering {
                    ProgressView().tint(.white).scaleEffect(0.6)
                }
                Spacer()
                Text("-" + timestamp(max(duration - currentTime, 0)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.white.opacity(0.85))
        }
        .animation(.easeOut(duration: 0.15), value: isFocused)
    }

    private func timestamp(_ seconds: Double) -> String {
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

// MARK: - Player model

/// Owns the single `AVPlayer`, the queue cursor, watch-state persistence, the
/// end-of-item / auto-advance logic, and the 4-hour idle guard. tvOS mirror of
/// the iOS/macOS `TheaterPlayerModel` (custom overlays dropped — the native
/// AVPlayerViewController transport handles the UI).
@MainActor
final class TVTheaterPlayerModel: ObservableObject {

    @Published private(set) var player: AVPlayer?
    /// Why the current item is not playing; the player is gone when set.
    @Published private(set) var failure: TVPlaybackFailure?
    /// The current item has been loading long enough to say so.
    @Published private(set) var isSlow = false
    /// The streamed file's URL (as the stream engine knows it), nil when
    /// playing a local copy: the player's asset may be a composition.
    @Published private(set) var streamAssetURL: URL?

    private let queue: [TheaterPlayItem]
    private var index: Int
    /// Explicit start position for the FIRST loaded item (nil ⇒ 0). Handed in
    /// by the presenter after its Resume-or-Start-Over decision; auto-advanced
    /// episodes always start at 0.
    private let startAt: TimeInterval?
    private let store = TheaterWatchStore.shared
    /// Remembered playback settings (audio / subtitle track, rate): applied
    /// on every item load, user changes captured from the periodic tick.
    private let playbackPreferences = TheaterPlaybackPreferenceApplier()
    /// The transport bar's in-app audio menu reads/writes through this.
    var preferenceApplier: TheaterPlaybackPreferenceApplier { playbackPreferences }
    /// The subtitle line on screen (drawn by the app, not the player).
    let subtitles = TheaterSubtitleRenderer()

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    /// The one load in flight. A newer load, a failure or closing the player
    /// cancels it and moves `generation`, which it checks after every await.
    private var loadTask: Task<Void, Never>?
    private var generation = 0
    private let watch = TVPlaybackWatch()
    private var pendingAsset: AVAsset?
    private var pendingItem: AVPlayerItem?
    private var playRequested = false
    /// The queue index of the item in the player, nil while another loads, so
    /// one item's position is never saved against another.
    private var playingIndex: Int?
    private var requestedStart: TimeInterval?
    private var lastTickPosition: TimeInterval?
    private var retryPosition: TimeInterval?

    /// Idle guard: pause after this long with no interaction while playing.
    private static let idleLimit: TimeInterval = 4 * 60 * 60
    private var lastInteraction = Date()
    private var idleTimer: Timer?

    init(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval? = nil) {
        self.queue = queue
        self.index = max(0, min(startIndex, max(queue.count - 1, 0)))
        self.startAt = startAt
    }

    private var currentItem: TheaterPlayItem? {
        guard queue.indices.contains(index) else { return nil }
        return queue[index]
    }

    private var hasNext: Bool { queue.indices.contains(index + 1) }

    // MARK: Custom-controls surface

    var canSkipToNext: Bool { hasNext }
    func skipToNext() { advanceToNext() }
    var canSkipToPrevious: Bool { index > 0 }
    /// Jump back one queue item (no finished-marking — going BACK is not
    /// completing anything).
    func skipToPrevious() {
        guard index > 0 else { return }
        index -= 1
        load(startAt: nil, autoplay: true)
    }
    /// Seeks/toggles from the custom controls count as interaction for the
    /// 4-hour idle guard.
    func noteUserInteraction() { lastInteraction = Date() }
    var currentTitle: String? { currentItem?.title }
    /// "S01E04"-style line under the title, for episodes.
    var currentEpisodeLabel: String? {
        guard let item = currentItem, let season = item.season,
              let episode = item.episode else { return nil }
        return String(format: "S%02dE%02d", season, episode)
    }

    // MARK: - Lifecycle

    func start() async {
        guard !queue.isEmpty else { failure = .cannotOpen; return }
        // One thing plays at a time: a song from the Music tab stops for a film.
        MusicPlayer.shared.pause()
        Self.setMusicRemoteCommands(enabled: false)
        // Before the await: the player can close while the item loads.
        startIdleTimer()
        await load(startAt: startAt, autoplay: true).value
    }

    /// Try Again on the error screen.
    func retry() {
        load(startAt: retryPosition, autoplay: true)
    }

    func teardown() {
        // Catch a selection/rate change made in the final seconds before close
        // (the periodic tick may not have run since).
        if let player { playbackPreferences.captureChanges(player: player) }
        playbackPreferences.playerClosing()
        saveProgress()
        cancelLoad()
        stopIdleTimer()
        removeItemObservers()
        subtitles.detach()
        pendingAsset?.cancelLoading()
        pendingAsset = nil
        pendingItem = nil
        playingIndex = nil
        isSlow = false
        player?.pause()
        player = nil
        Self.setMusicRemoteCommands(enabled: true)
    }

    /// The Music player registers system play/pause commands. While a film
    /// is up they must not answer the remote's Play/Pause: it belongs to
    /// the film, and answering it would start a song over the picture.
    private static func setMusicRemoteCommands(enabled: Bool) {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = enabled
        center.pauseCommand.isEnabled = enabled
        center.togglePlayPauseCommand.isEnabled = enabled
    }

    // MARK: - Loading

    private func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
        generation += 1
        watch.stop()
    }

    /// Replace whatever is loading or playing with the item at `index`.
    @discardableResult
    private func load(startAt: TimeInterval?, autoplay: Bool) -> Task<Void, Never> {
        cancelLoad()
        // Catch a selection/rate change made on the OUTGOING item in the
        // final seconds before an auto-advance replaces it (the periodic
        // tick may not have run since).
        if let player {
            playbackPreferences.captureChanges(player: player)
            player.pause()
        }
        removeItemObservers()
        pendingAsset?.cancelLoading()
        pendingAsset = nil
        pendingItem = nil
        playingIndex = nil
        playRequested = false
        streamAssetURL = nil
        requestedStart = startAt
        lastTickPosition = nil
        failure = nil
        isSlow = false
        startWatch()
        let started = generation
        let task = Task { await loadCurrent(startAt: startAt, autoplay: autoplay, generation: started) }
        loadTask = task
        return task
    }

    private func startWatch() {
        watch.start(subject: { [weak self] in
            guard let self else { return nil }
            return TVPlaybackWatch.Subject(item: pendingItem, player: player,
                                           streamURL: streamAssetURL, playRequested: playRequested)
        }, onSlow: { [weak self] slow in
            self?.isSlow = slow
        }, onFailure: { [weak self] reason, error, status in
            self?.fail(reason, error: error, status: status)
        })
    }

    /// Stop everything for the current item and show why.
    private func fail(_ reason: TVPlaybackFailure, error: Error? = nil, status: Int = -1) {
        print(TVPlaybackWatch.logLine(surface: "theater", failure: reason, status: status, error: error))
        var position = lastTickPosition ?? requestedStart
        if playingIndex == index, let now = player?.currentTime().seconds, now.isFinite, now > 0 {
            position = now
        }
        retryPosition = position
        cancelLoad()
        removeItemObservers()
        playbackPreferences.playerClosing()
        subtitles.detach()
        pendingAsset?.cancelLoading()
        pendingAsset = nil
        pendingItem = nil
        playingIndex = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        isSlow = false
        failure = reason
        player = nil
    }

    /// `startAt` is the explicit start position for THIS item (nil ⇒ start at
    /// 0 — never implicitly resume, so Start Over can't flash the resume frame).
    private func loadCurrent(startAt: TimeInterval?, autoplay: Bool, generation: Int) async {
        // A superseded load must not touch the player.
        guard generation == self.generation else { return }
        guard let item = currentItem else { fail(.cannotOpen); return }
        // Offline first: when this exact file is stored, play the decrypted
        // local copy instead of the RC stream. Checked PER QUEUE ITEM — an
        // auto-advance can cross from a downloaded episode to a streamed one.
        let asset: AVAsset
        let subtitleSource: TheaterSubtitleRenderer.Source?
        var streamURL: URL?
        if let overridden = Self.testItem(for: item) {
            asset = overridden.asset
            subtitleSource = ((overridden.asset as? AVURLAsset)?.url).flatMap { $0.isFileURL ? .local($0) : nil }
        } else if let localURL = await TheaterOfflineMedia.offlineFileURL(
            remote: item.remote, path: item.fullPath) {
            guard generation == self.generation else { return }
            asset = AVURLAsset(url: localURL)
            subtitleSource = .local(localURL)
        } else if let streamed = Self.makeStreamAsset(remote: item.remote, path: item.fullPath) {
            guard generation == self.generation else { return }
            // Streams are HTTPS only: without it nothing would ever arrive.
            guard Self.serverIsSecure else { fail(.serverNotSecure); return }
            asset = streamed
            subtitleSource = Self.streamSource(remote: item.remote, path: item.fullPath)
            streamURL = streamed.url
        } else {
            guard generation == self.generation else { return }
            fail(.cannotOpen)
            return
        }
        // Before the awaits below, so the watch can see the bytes arriving.
        pendingAsset = asset
        streamAssetURL = streamURL
        // Text subtitles are drawn by the app and the player gets only the
        // video and audio (see TheaterSubtitleRenderer: a subtitle track stored
        // far from the video wrecks the player's buffering).
        // One episode of a file holding several plays as the episode alone.
        let prepared = subtitleSource == nil && item.segment == nil
            ? nil : await TheaterSubtitleComposition.prepare(asset, segment: item.segment)
        guard generation == self.generation else { return }
        let playerItem = AVPlayerItem(asset: prepared?.composition ?? asset)
        playbackPreferences.detached = prepared?.selection

        TheaterSubtitleStyle.apply(to: playerItem)
        removeItemObservers()

        if let player {
            player.replaceCurrentItem(with: playerItem)
        } else {
            let created = AVPlayer(playerItem: playerItem)
            created.actionAtItemEnd = .pause
            player = created
        }
        pendingItem = playerItem
        playingIndex = index

        // tvOS over a localhost rclone HTTPS server benefits from a forward
        // buffer (same as TVMediaGalleryView) to smooth out stalls.
        playerItem.preferredForwardBufferDuration = 30
        player?.automaticallyWaitsToMinimizeStalling = true
        subtitles.timeOffset = item.segment?.lowerBound ?? 0
        if let player, let prepared, let subtitleSource {
            subtitles.attach(item: playerItem, player: player, asset: asset,
                             selection: prepared.selection, source: subtitleSource)
        } else {
            subtitles.detach()
        }

        lastInteraction = Date()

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

        if let startAt, startAt > 0 {
            await seekWhenReady(to: startAt, generation: generation)
            guard generation == self.generation else { return }
        }

        addItemObservers(for: playerItem)
        if autoplay { player?.play() }
        playRequested = true
    }

    private func seekWhenReady(to seconds: Double, generation: Int) async {
        guard let player, let item = player.currentItem else { return }
        for _ in 0..<40 { // ~4s max
            if item.status == .readyToPlay { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard generation == self.generation else { return }
        }
        await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                          toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
    }

    // MARK: - Observers

    private func addItemObservers(for playerItem: AVPlayerItem) {
        guard let player else { return }
        let interval = CMTime(seconds: 5, preferredTimescale: 1)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTick() }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.onPlayedToEnd() }
        }
    }

    private func removeItemObservers() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }

    private func onTick() {
        // Any forward progress counts as interaction for the idle guard.
        lastInteraction = Date()
        if let now = player?.currentTime().seconds, now.isFinite, now > 0 { lastTickPosition = now }
        saveProgress()
        // Capture audio/subtitle/rate changes (no AVKit callback exists —
        // polled against the post-apply baseline, so only user changes stick).
        if let player { playbackPreferences.captureChanges(player: player) }
    }

    private func onPlayedToEnd() {
        if let item = currentItem { store.markFinished(ids: item.watchIDs) }
        if hasNext {
            advanceToNext()
        } else {
            player?.pause()
        }
    }

    private func advanceToNext() {
        guard hasNext else { return }
        index += 1
        load(startAt: nil, autoplay: true)
    }

    // MARK: - Progress persistence

    func saveProgress() {
        guard playingIndex == index,
              let player, let item = currentItem, let current = player.currentItem else { return }
        let position = CMTimeGetSeconds(player.currentTime())
        let duration = CMTimeGetSeconds(current.duration)
        guard position.isFinite, position > 0 else { return }
        store.record(ids: item.watchIDs, position: position,
                     duration: duration.isFinite ? duration : 0)
    }

    // MARK: - Idle guard

    private func startIdleTimer() {
        stopIdleTimer()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIdle() }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private func stopIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    private func checkIdle() {
        guard let player, player.timeControlStatus != .paused else { return }
        guard Date().timeIntervalSince(lastInteraction) >= Self.idleLimit else { return }
        saveProgress()
        player.pause()
    }

    // MARK: - Test seams (DEBUG only)

    #if DEBUG
    /// Unit tests feed a local multi-track fixture through the PRODUCTION
    /// load / observer / tick path without an rclone remote or offline store.
    static var itemSourceOverride: ((TheaterPlayItem) -> AVPlayerItem?)?
    private static func testItem(for item: TheaterPlayItem) -> AVPlayerItem? {
        itemSourceOverride?(item)
    }
    /// Lets tests observe when the post-ready apply pass has armed capture.
    var testPlaybackPreferences: TheaterPlaybackPreferenceApplier { playbackPreferences }
    /// Lets tests stand in for the local server's scheme.
    static var rcSchemeOverride: String?
    private static var serverIsSecure: Bool {
        (rcSchemeOverride ?? Rclone.getInstance().appRcUrl.scheme) == "https"
    }
    #else
    private static var serverIsSecure: Bool { Rclone.getInstance().appRcUrl.scheme == "https" }
    private static func testItem(for item: TheaterPlayItem) -> AVPlayerItem? { nil }
    #endif

    // MARK: - Stream URL construction

    /// Build the RC-streamed `AVPlayerItem` for a remote file. Mirrors
    /// TVMediaGalleryView.startPlayer / TheaterPlayerModel.makePlayerItem:
    /// loopback HTTPS URL rewritten by `AVURLAsset.makeForRCStream` so
    /// byte-range fetches go through the self-signed-cert-safe resource loader,
    /// with an HTTP Basic auth header.
    static func makeStreamAsset(remote: String, path: String) -> AVURLAsset? {
        guard let url = buildHTTPSURL(remote: remote, path: path) else { return nil }
        // Precise timing makes AVFoundation read further into the file
        // before it can start, a round trip or more to a cloud remote.
        // Same as the iOS/macOS player.
        var options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: false]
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
        let pw = Rclone.getInstance().sharedPassword
        guard !pw.isEmpty,
              let data = "\(defaultUser):\(pw)".data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }
}
