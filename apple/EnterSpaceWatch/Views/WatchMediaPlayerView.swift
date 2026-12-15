//
//  WatchMediaPlayerView.swift
//  EnterSpaceWatch
//
//  The wrist media PLAYER — Phase 1, MediaStream parity. Opens on a
//  playlist (the visible, non-hidden, downloaded list for a folder /
//  Recents / Favorites) at a chosen start item and drives:
//
//    1. WAIT-FOR-END auto-advance — video / audio / animated images play
//       to their END before progressing; static images dwell for the
//       chosen slideshow duration. (WatchAdvanceGate + WatchPlaylistNavigator)
//    2. ANIMATED images — shown for a whole-loop-aligned window that covers
//       the dwell (≥ one full loop). (WatchAnimatedImage.displayDuration)
//    3. SCRUBBING for video / audio — drag-to-seek with elapsed / remaining
//       readouts. The Digital Crown is VOLUME (WatchVolumeControl).
//    4. REPEAT modes — off / all / one (cycle control).
//    5. SHUFFLE — stable randomized order for the session.
//    6. AUDIO — embedded cover artwork (else the synced poster thumbnail)
//       and next / previous transport.
//
//  Decrypt-on-display is preserved: each item is downloaded on demand and
//  decrypted to a per-display temp that is reaped when the player moves
//  off it (or closes). Hidden-item exclusion + offline-cache playback keep
//  working because the player operates on the entries handed to it.
//

import SwiftUI
import UIKit
import AVFoundation
import Combine

struct WatchMediaPlayerView: View {
    let entries: [WatchManifestEntry]
    let startIndex: Int
    let title: String

    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator
    @EnvironmentObject private var reveal: WatchHiddenReveal
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var model: WatchPlayerModel
    @State private var showingDurationPicker = false
    /// A2: the transport controls AUTO-HIDE. They show on tap and hide after
    /// ~3s of inactivity (standard player behavior); a tap re-reveals them.
    @State private var controlsVisible = true
    @State private var hideWorkItem: DispatchWorkItem?
    /// F: the per-item diagnostic is now GESTURE-activated (long-press) rather
    /// than an always-visible button.
    @State private var showingDiagnostic = false
    /// 886: opaque scrim shown for a beat on play/pause to mask AVKit's native
    /// chrome flash (which has no public hide API on watchOS).
    @State private var chromeMaskVisible = false
    @State private var chromeMaskWorkItem: DispatchWorkItem?
    /// The overlay menu, and whether playback was running when it opened.
    ///
    /// `resumeAfterMenu` is the whole reason this is two properties: closing
    /// the menu must never START something the user had deliberately paused.
    @State private var showingMenu = false
    @State private var resumeAfterMenu = false

    /// 888: Digital-Crown volume binding.
    /// PHOTO zoom (Digital Crown, 1×–4×) + drag-to-pan offset. Reset on every
    /// item change. Pan is only honoured while zoomed in.
    @State private var photoZoom: Double = 1.0
    @State private var photoPan: CGSize = .zero
    @State private var panAccumulated: CGSize = .zero

    init(entries: [WatchManifestEntry], startIndex: Int, title: String) {
        self.entries = entries
        self.startIndex = startIndex
        self.title = title
        _model = StateObject(wrappedValue: WatchPlayerModel(entries: entries, startIndex: startIndex))
    }

    var body: some View {
        crownLayer
            .contentShape(Rectangle())
            .onTapGesture { toggleControls() }
            // F: long-press anywhere on the player opens the per-item diagnostic
            // (replaces the always-visible stethoscope button).
            .onLongPressGesture(minimumDuration: 0.6) { showingDiagnostic = true }
            // SWIPE TO NAVIGATE. The media fills the screen, so the media is the
            // control surface: left/right move through the list the way every
            // photo viewer does, and up reaches the menu without hunting for a
            // target. Attached AFTER the tap so a tap still toggles chrome.
            // Suppressed while a photo is zoomed, where a drag means pan.
            .gesture(photoZoom > 1.01 ? nil : mediaGestures)
            // Reset zoom/pan whenever the displayed item changes.
            .onChange(of: model.currentEntry?.id) { _, _ in resetZoom() }
            // The controls menu, over everything, pausing while it is up.
            .overlay {
                if showingMenu {
                    WatchPlayerMenu(
                        model: model,
                        store: store,
                        isVisualMedia: isVisualMedia,
                        onRequestDurationPicker: {
                            showingMenu = false
                            showingDurationPicker = true
                        },
                        onClose: { closeMenu() })
                }
            }
        .navigationTitle(model.currentEntry?.displayTitle ?? title)
        .navigationBarTitleDisplayMode(.inline)
        // PRIORITY 3: the system nav bar (back chevron + title marquee) hides
        // and shows TOGETHER with our auto-hiding transport — one tap toggles
        // ALL chrome, and it all auto-hides together after ~5s.
        // While the menu is up the nav bar is hidden, so its back chevron
        // cannot take the user out of the player when what they meant was
        // "close this menu". Reported as exactly that. The menu carries its own
        // Close, and a downward swipe dismisses it.
        .toolbar(showingMenu ? .hidden : (controlsVisible ? .visible : .hidden), for: .navigationBar)
        .animation(.easeInOut(duration: 0.2), value: controlsVisible)
        .onAppear {
            model.attach(store: store, coordinator: coordinator)
            scheduleHide()
        }
        .onDisappear {
            hideWorkItem?.cancel()
            model.teardown()
        }
        // SECURITY: if the hidden session locks (which now happens the instant
        // the app is backgrounded), tear down + leave a HIDDEN item immediately
        // so returning to the app can't expose it. Also bail on background
        // directly, in case the player is showing a hidden item.
        .onChange(of: reveal.isRevealed) { _, revealed in
            if !revealed, model.currentEntry?.hidden == true {
                model.teardown()
                dismiss()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, model.currentEntry?.hidden == true {
                model.teardown()
                dismiss()
            }
        }
        .task(id: model.currentEntry?.id) { await model.prepareCurrent() }
        .navigationDestination(isPresented: $showingDiagnostic) {
            if let entry = model.currentEntry {
                WatchItemDiagnosticView(entry: entry)
            }
        }
        .sheet(isPresented: $showingDurationPicker) {
            NavigationStack {
                List {
                    Picker("Slideshow Duration", selection: $model.slideshowDuration) {
                        ForEach(WatchPlayerModel.slideshowChoices, id: \.self) { secs in
                            Text("\(Int(secs)) seconds").tag(secs)
                        }
                    }
                    .pickerStyle(.inline)
                }
                .navigationTitle("Per-Image Time")
            }
        }
    }

    // MARK: Crown layer (per-kind Digital Crown binding)

    private var isPhotoItem: Bool { model.currentEntry?.kind == .photo }

    /// The media surface + transport, with the Digital Crown bound per item
    /// kind: VIDEO and AUDIO → volume, PHOTO → zoom (1×–4×; drag to pan when
    /// zoomed).
    @ViewBuilder
    private var crownLayer: some View {
        if isPhotoItem {
            playerStack
                // Crown = PHOTO zoom; drag pans once zoomed in.
                .focusable(true)
                // The crown is watchOS-only; this file also compiles into iOS.
                #if os(watchOS)
                .digitalCrownRotation(
                    $photoZoom, from: 1, through: 4, by: 0.05,
                    sensitivity: .medium, isContinuous: false, isHapticFeedbackEnabled: true)
                #endif
                .onChange(of: photoZoom) { _, z in if z <= 1.001 { resetPan() } }
                .gesture(photoPanGesture)
        } else if model.currentEntry != nil {
            // VIDEO + AUDIO: THE CROWN IS VOLUME, THROUGH THE SYSTEM'S CONTROL.
            //
            // The crown used to be left unbound during video "so it stays on
            // system volume". watchOS does not do that for a third-party app:
            // the crown reaches volume only through a focused volume control,
            // and the disabled AVKit `VideoPlayer` is not one. So the crown did
            // nothing. Audio had it bound to scrubbing instead, where nobody
            // looks for it. `WatchVolumeControl` is Apple's own control, moving
            // the watch's one output volume with the system's own level ring —
            // still exactly one volume, now one the crown actually reaches.
            playerStack
                #if os(watchOS)
                .overlay(alignment: .trailing) {
                    WatchVolumeControl(focused: !showingMenu && !showingDurationPicker)
                        .frame(width: 36, height: 36)
                        // Beside the crown, above the scrub bar and its
                        // remaining-time readout, clear of the curved edge.
                        .padding(.trailing, 10)
                        .offset(y: -40)
                        .opacity(controlsVisible && !showingMenu ? 1 : 0)
                        .accessibilityLabel("Volume")
                }
                // A crown turn while the chrome is hidden brings it back, so
                // the level ring is on screen while the volume changes.
                .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume).dropFirst()) { _ in
                    if !showingMenu { holdControls(); releaseControls() }
                }
                #endif
        } else {
            playerStack
        }
    }

    /// The media surface + transport, minus the Crown/gesture wiring (which
    /// `crownLayer` applies per item kind).
    private var playerStack: some View {
        ZStack(alignment: .bottom) {
            // FOREGROUND (safe area): non-video media (images / audio / loading /
            // error) + our transport. Video itself is NOT here — it renders as a
            // full-bleed BACKGROUND below, so aspect-FILL can cover the whole
            // display WITHOUT dragging the transport into the curved screen edges.
            stage
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // PRIORITY 1: the transport is OUR custom chrome — auto-hides after
            // ~5s, reappears on tap. The native AVKit chrome can't receive taps
            // (the VideoPlayer is non-interactive). It stays INSIDE the safe area
            // (it's a foreground sibling of the safe `stage`, never of the
            // bleeding video), and its contents are sized to fit the watch width.
            if controlsVisible {
                transport
                    .padding(.bottom, 6)
                    .background(.black.opacity(0.001)) // keep the tap target solid
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // FULL-BLEED VIDEO BACKGROUND: ONLY the video surface ignores the safe
        // area (and only in FILL), so the picture covers the display edge-to-edge
        // while the foreground transport stays safely inset — the fix for both
        // "fill doesn't cover" and "controls spill past the edges".
        .background {
            if showsVideoBackground {
                videoBackground
                    .ignoresSafeArea(edges: model.videoAspectFill ? .all : [])
            } else if showsPhotoFillBackground {
                // FILL-mode photos cover the WHOLE screen behind the controls,
                // exactly like fill-mode video — rendered as a full-bleed
                // background so the foreground transport still stays inset.
                photoFillBackground
                    .ignoresSafeArea()
            }
        }
    }

    /// Drag-to-pan a zoomed-in photo. minimumDistance keeps small touches as
    /// taps (which toggle the controls). Clamped so the image can't be dragged
    /// entirely off-screen, and ignored at 1× (not zoomed).
    private var photoPanGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                guard photoZoom > 1.001 else { return }
                photoPan = clampedPan(CGSize(
                    width: panAccumulated.width + value.translation.width,
                    height: panAccumulated.height + value.translation.height))
            }
            .onEnded { _ in panAccumulated = photoPan }
    }

    private func clampedPan(_ s: CGSize) -> CGSize {
        let limit = CGFloat(photoZoom - 1) * 110
        return CGSize(width: min(limit, max(-limit, s.width)),
                      height: min(limit, max(-limit, s.height)))
    }

    private func resetPan() {
        photoPan = .zero
        panAccumulated = .zero
    }

    private func resetZoom() {
        photoZoom = 1
        resetPan()
    }

    // MARK: Stage (the media surface)

    @ViewBuilder
    private var stage: some View {
        if let error = model.errorMessage {
            VStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                Text("Can’t Open This Item")
                    .font(.footnote.weight(.semibold))
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                WatchSyncStatusLine()
                if let entry = model.currentEntry {
                    NavigationLink {
                        WatchItemDiagnosticView(entry: entry)
                    } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                            .font(.caption2)
                    }
                    .accessibilityIdentifier("player-error-diagnostics")
                }
            }
            .padding(.horizontal, 6)
        } else if model.isPreparing {
            VStack(spacing: 8) {
                ProgressView()
                Text(model.isDownloading ? "Downloading…" : "Loading…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } else if let entry = model.currentEntry, let url = model.displayURL {
            switch entry.kind {
            case .photo:
                if model.videoAspectFill {
                    // FILL: the image renders as the full-bleed background (see
                    // body); the foreground slot stays clear so taps toggle.
                    Color.clear
                } else if model.isAnimatedImage {
                    WatchAnimatedImageStage(url: url, aspectFill: false)
                        .scaleEffect(photoZoom)
                        .offset(photoPan)
                } else {
                    WatchStaticImageStage(url: url, aspectFill: false)
                        .scaleEffect(photoZoom)
                        .offset(photoPan)
                }
            case .video:
                // Video renders as the full-bleed background (see body); the
                // foreground slot stays clear so taps fall through to toggle.
                Color.clear
            case .audio:
                audioStage(entry: entry)
            }
        } else {
            ProgressView()
        }
    }

    /// Show the full-bleed video background only once a video item is actually
    /// ready to render (not while preparing / errored — those use the foreground
    /// stage).
    private var showsVideoBackground: Bool {
        model.isVideoItem
            && model.avPlayer != nil
            && model.errorMessage == nil
            && !model.isPreparing
    }

    /// FILL-mode PHOTO renders as a full-bleed background (covers the whole
    /// screen behind the controls), mirroring the video path.
    private var showsPhotoFillBackground: Bool {
        model.currentEntry?.kind == .photo
            && model.videoAspectFill
            && model.displayURL != nil
            && model.errorMessage == nil
            && !model.isPreparing
    }

    @ViewBuilder
    private var photoFillBackground: some View {
        if let url = model.displayURL {
            Group {
                if model.isAnimatedImage {
                    WatchAnimatedImageStage(url: url, aspectFill: true)
                } else {
                    WatchStaticImageStage(url: url, aspectFill: true)
                }
            }
            .scaleEffect(photoZoom)
            .offset(photoPan)
        }
    }

    @ViewBuilder
    private var videoBackground: some View {
        if let player = model.avPlayer {
            // PRIORITY 1 (886): AVKit `VideoPlayer` is the ONLY watchOS surface
            // that displays video frames (every frame-extraction API is
            // unavailable). It's non-interactive so its native chrome can never
            // receive a tap, scaled+clipped for a REAL aspect-FILL, and masked by
            // a paused cover / brief scrim. Rendered as the full-bleed BACKGROUND
            // of the player (see body) so FILL covers the display.
            ZStack {
                WatchInlineVideoPlayer(
                    player: player,
                    aspectFill: model.videoAspectFill,
                    fillScale: model.videoFillScale)

                // PAUSED COVER (886): AVKit draws a giant centre play button when
                // the player is paused, and there is no API to hide it. While
                // paused we lay an OPAQUE cover over the whole surface — the
                // synced poster if we have one, else black — so the native paused
                // chrome is never visible. It clears the moment playback resumes.
                if !model.isPlaying {
                    pausedCover
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                // Chrome-flash mask: an opaque scrim shown for a beat after a
                // play tap so any native chrome flash on resume is hidden.
                if chromeMaskVisible {
                    Color.black
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                // NO CUSTOM VOLUME HUD.
                //
                // AVKit's `VideoPlayer` draws its own volume readout when the
                // level changes (see this file's header on its native chrome),
                // and that one cannot be turned off. Drawing a second one on
                // top meant two different indicators moving at once while the
                // Crown turned. The system's is the one that stays.
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The paused cover is INTENTIONALLY un-animated — it must pop in fully
            // opaque the instant we pause, or AVKit's giant play would show
            // through a fade. (Resume is masked by flashChromeMask.)
        } else {
            Color.black
        }
    }

    /// Cover shown while a video is paused (886/888) — hides AVKit's native giant
    /// centre play button. A heavily BLURRED, darkened poster reads as an
    /// intentional frosted pause state (no jarring pop, and the blur hides the
    /// low-res poster's pixelation the user disliked); black when there's no
    /// poster. watchOS has no frame-grab API, so the exact paused frame can't be
    /// shown.
    @ViewBuilder
    private var pausedCover: some View {
        ZStack {
            Color.black
            if let data = model.currentEntry?.thumbnail, let poster = UIImage(data: data) {
                // Heavily BLURRED, full-opacity frame — reads as the paused video
                // softly blurred (no AVKit chrome, no symbols), and the blur hides
                // the low-res poster's pixelation. watchOS has no frame-grab API,
                // so this is the representative poster rather than the exact frame.
                Image(uiImage: poster)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .blur(radius: 22)
                    .clipped()
            }
        }
    }

    /// Briefly show the volume HUD after a Crown change.
    /// Open the controls menu, pausing whatever is playing.
    ///
    /// The menu covers the screen. Media that keeps running underneath is media
    /// the user misses while reading it — and on a watch this is open for
    /// seconds, not milliseconds. Requested as: "pauses media when the menu
    /// opens so that the user doesnt miss anything when the screen is covered".
    private func openMenu() {
        resumeAfterMenu = isActivePlaying
        if isActivePlaying { model.togglePlayPause() }
        withAnimation(.easeOut(duration: 0.18)) { showingMenu = true }
    }

    /// Close the menu, resuming ONLY if we were the one who paused.
    private func closeMenu() {
        withAnimation(.easeIn(duration: 0.18)) { showingMenu = false }
        if resumeAfterMenu, !isActivePlaying { model.togglePlayPause() }
        resumeAfterMenu = false
    }

    /// Swipe and tap over the media itself.
    ///
    /// A watch face is mostly media and barely any chrome, so the media IS the
    /// control surface. Horizontal swipes move through the list the way every
    /// photo viewer on every platform does; an upward swipe reaches the menu
    /// without hunting for a 44pt target in the corner.
    ///
    /// The 40pt threshold and the horizontal/vertical comparison keep a lazy
    /// diagonal from firing both — and keep a scrub drag on the progress bar
    /// from being read as navigation, since that gesture lives on its own view.
    private var mediaGestures: some Gesture {
        DragGesture(minimumDistance: 20)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                if abs(dx) > abs(dy), abs(dx) > 40 {
                    if dx < 0 { model.next() } else { model.previous() }
                } else if dy < -40 {
                    openMenu()
                }
            }
    }

    /// Briefly mask the AVKit surface to hide the native chrome flash that fires
    /// on a play/pause state change (886). Called by the play/pause control.
    private func flashChromeMask() {
        chromeMaskWorkItem?.cancel()
        withAnimation(.linear(duration: 0.05)) { chromeMaskVisible = true }
        let work = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.25)) { chromeMaskVisible = false }
        }
        chromeMaskWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    // MARK: Auto-hide controls (A2)

    /// Run a control's action and KEEP the chrome up.
    ///
    /// Reported directly: "no button presses should immediately dismiss any
    /// chrome". Pressing a control is the strongest possible signal that the
    /// user is still using the controls, so it re-arms the idle timeout rather
    /// than racing it.
    private func act(_ action: () -> Void) {
        action()
        scheduleHide()
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible { scheduleHide() } else { hideWorkItem?.cancel() }
    }

    /// Hide the transport after ~5s of inactivity (886: the user wanted a longer
    /// window — 3s hid the controls before they could finish reading a scrub).
    private func scheduleHide() {
        // Screenshot runs pin the transport up (production unaffected: the flag
        // is false whenever -ESScreenshotScene is absent).
        if WatchScreenshotDemo.pinsPlayerControls { return }
        hideWorkItem?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = false }
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// 886: while the user is actively dragging a control (the scrub bar), the
    /// auto-hide must NOT fire — otherwise the controls vanish mid-scrub and you
    /// can't see where the playhead lands. Hold cancels the pending hide and
    /// keeps the controls up; release re-arms the normal timeout.
    private func holdControls() {
        hideWorkItem?.cancel()
        if !controlsVisible {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        }
    }
    private func releaseControls() { scheduleHide() }

    @ViewBuilder
    private func audioStage(entry: WatchManifestEntry) -> some View {
        VStack(spacing: 8) {
            WatchCoverArtwork(image: model.coverArtwork)
            Text(entry.displayTitle)
                .font(.footnote)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let artist = entry.music?.artist, !artist.isEmpty {
                Text(artist)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if model.duration > 0 {
                WatchScrubControl(model: model)
            }
        }
        .padding(.horizontal, 8)
    }

    // MARK: Transport

    private var isVideo: Bool { model.currentEntry?.kind == .video }
    /// Video OR photo — both honour the aspect FILL/FIT toggle.
    private var isVisualMedia: Bool {
        let k = model.currentEntry?.kind
        return k == .video || k == .photo
    }
    /// Whether playback is actively running: images use the slideshow timer,
    /// video/audio use the AVPlayer. Drives the play/pause button icon.
    private var isActivePlaying: Bool {
        model.currentEntry?.kind == .photo ? model.isSlideshowPlaying : model.isPlaying
    }

    @ViewBuilder
    private var transport: some View {
        VStack(spacing: 6) {
            if isVideo && model.duration > 0 {
                // VIDEO (886): a DRAGGABLE scrub bar. The model drives a real
                // AVPlayer, so dragging the bar seeks the clip. The Digital Crown
                // is VOLUME (WatchVolumeControl in `crownLayer`), not scrub. While dragging we HOLD the controls visible so the user
                // can see where the playhead lands, then re-arm auto-hide.
                WatchVideoProgressBar(
                    model: model,
                    onScrubChanged: { holdControls() },
                    onScrubEnded: { releaseControls() })
            }

            // THREE CONTROLS, AT A SIZE A FINGER CAN ACTUALLY HIT.
            //
            // This was ten buttons in two rows — seven at 13pt in one HStack
            // with 6pt spacing, then three more at .caption2. Apple's minimum
            // comfortable target is 44pt; on a 49mm Ultra those were still
            // under a third of it, sitting ON the media, with "previous item"
            // as the neighbour a miss lands on. Reported as "way too tiny to be
            // useful on even an apple watch ultra".
            //
            // Everything else lives in `WatchPlayerMenu`, where a row can be
            // 44pt tall and say what it does in words.
            HStack(spacing: 10) {
                Button { act { model.previous() } } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("player-previous")
                .accessibilityLabel("Previous")

                Button {
                    act {
                        if isVideo { flashChromeMask() }
                        model.togglePlayPause()
                    }
                } label: {
                    // For IMAGES this is the PRIMARY slideshow indicator — it
                    // reflects whether the slideshow is running, because images
                    // do not drive `isPlaying`.
                    Image(systemName: isActivePlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .frame(width: 52, height: 52)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("player-playpause")
                .accessibilityLabel(isActivePlaying ? "Pause" : "Play")

                Button { act { model.next() } } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("player-next")
                .accessibilityLabel("Next")

                Button { act { openMenu() } } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 20, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("player-menu")
                .accessibilityLabel("More controls")
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            // Taps that land on the transport belong to the transport. Without
            // this the parent's tap-to-toggle sees them too, so pressing a
            // control could hide the very controls being pressed.
            .contentShape(Rectangle())
            .onTapGesture { scheduleHide() }
        }
        // 891: keep the ENTIRE transport inside the watch's rounded screen so no
        // control (trackbar or button row) spills past the curved left/right
        // edges — in either aspect mode.
        .padding(.horizontal, 8)
    }
}

// MARK: - Video progress (display-only)

/// A DRAGGABLE scrub bar for inline video (886). The model drives a real
/// AVPlayer, so a drag seeks the clip (and previews the frame live). It is
/// CROWN-FREE on purpose — the Digital Crown is VOLUME during video (via
/// `WatchVolumeControl`); only touch-drag scrubs. Audio's `WatchScrubControl`
/// is touch-only for the same reason.
private struct WatchVideoProgressBar: View {
    @ObservedObject var model: WatchPlayerModel
    var onScrubChanged: () -> Void = {}
    var onScrubEnded: () -> Void = {}

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(2, geo.size.width * model.progressFraction))
                }
                .frame(height: 6)
                // Taller than it looks: 6pt of drawn bar is not a draggable
                // target. The hit area is the full 14pt row.
                .contentShape(Rectangle())
                // HIGH PRIORITY, or the parent never lets go.
                //
                // The player's swipe-to-navigate gesture lives on the whole
                // media stack, and a plain `.gesture` here loses the race to it
                // — which is why the thumb would not move while playing, and
                // appeared to "work" only when paused (the parent's swipe had
                // nothing to do, so the drag fell through). The scrub bar owns
                // drags that start on the scrub bar.
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let frac = min(1, max(0, value.location.x / geo.size.width))
                            onScrubChanged()
                            model.beginScrub()
                            model.scrub(toFraction: frac)
                        }
                        .onEnded { _ in
                            model.endScrub()
                            onScrubEnded()
                        }
                )
            }
            .frame(height: 14)
            HStack {
                Text(model.elapsedText).font(.system(size: 10, design: .monospaced))
                Spacer()
                Text(model.remainingText).font(.system(size: 10, design: .monospaced))
            }
            .foregroundStyle(.secondary)
        }
        // The watch screen is round-cornered: a bar drawn to the full width
        // runs its ends — and the timecodes under them — into the curve, where
        // they are clipped and hard to read.
        .padding(.horizontal, 6)
        .accessibilityIdentifier("player-video-progress")
    }
}

// MARK: - Static image stage

private struct WatchStaticImageStage: View {
    let url: URL
    var aspectFill: Bool = false
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: aspectFill ? .fill : .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else {
                ProgressView()
            }
        }
        .task(id: url) {
            let path = url.path
            image = await Task.detached(priority: .userInitiated) {
                UIImage(contentsOfFile: path)
            }.value
        }
    }
}

// MARK: - Animated image stage

/// Plays a GIF / APNG / animated HEIC on watchOS (no UIImageView there) by
/// extracting the frames + per-frame delays with ImageIO and cycling them
/// on a frame timer. Each loop runs cleanly start→end so it never freezes
/// mid-frame; the player's whole-loop window decides how many loops show.
private struct WatchAnimatedImageStage: View {
    let url: URL
    var aspectFill: Bool = false

    @State private var frames: [WatchAnimatedImageProbe.Frame] = []
    @State private var frameIndex = 0
    @State private var elapsedInFrame: TimeInterval = 0

    var body: some View {
        Group {
            if frames.isEmpty {
                // Fall back to a static decode while frames load (or if the
                // file turns out to be single-frame).
                WatchStaticImageStage(url: url, aspectFill: aspectFill)
            } else {
                TimelineView(.animation) { context in
                    Image(uiImage: frames[min(frameIndex, frames.count - 1)].image)
                        .resizable()
                        .aspectRatio(contentMode: aspectFill ? .fill : .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .onChange(of: context.date) { _, _ in advanceIfNeeded() }
                }
            }
        }
        .task(id: url) {
            frameIndex = 0
            elapsedInFrame = 0
            lastTick = nil
            let path = url.path
            frames = await Task.detached(priority: .userInitiated) {
                WatchAnimatedImageProbe.frames(of: URL(fileURLWithPath: path))
            }.value
        }
    }

    @State private var lastTick: Date?

    private func advanceIfNeeded() {
        guard !frames.isEmpty else { return }
        let now = Date()
        defer { lastTick = now }
        guard let last = lastTick else { return }
        elapsedInFrame += now.timeIntervalSince(last)
        var delay = frames[frameIndex].delay
        // Step through as many frames as the elapsed time covers (handles
        // slow tick callbacks without drifting).
        while elapsedInFrame >= delay {
            elapsedInFrame -= delay
            frameIndex = (frameIndex + 1) % frames.count
            delay = frames[frameIndex].delay
        }
    }
}

// MARK: - Cover artwork

private struct WatchCoverArtwork: View {
    let image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.quaternary)
                    Image(systemName: "music.note")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 72, height: 72)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Scrub control

/// Draggable seek bar for audio; elapsed / remaining are shown beneath. Touch
/// only — the Digital Crown is volume during playback (`WatchVolumeControl`).
private struct WatchScrubControl: View {
    @ObservedObject var model: WatchPlayerModel

    var body: some View {
        VStack(spacing: 2) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(2, geo.size.width * model.progressFraction))
                }
                .frame(height: 4)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let frac = min(1, max(0, value.location.x / geo.size.width))
                            model.beginScrub()
                            model.scrub(toFraction: frac)
                        }
                        .onEnded { _ in model.endScrub() }
                )
            }
            .frame(height: 14)

            HStack {
                Text(model.elapsedText).font(.system(size: 10, design: .monospaced))
                Spacer()
                Text(model.remainingText).font(.system(size: 10, design: .monospaced))
            }
            .foregroundStyle(.secondary)
        }
    }
}
