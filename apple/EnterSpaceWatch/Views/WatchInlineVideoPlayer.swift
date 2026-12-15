//
//  WatchInlineVideoPlayer.swift
//  EnterSpaceWatch
//
//  Video surface for the wrist player (PRIORITY 1).
//
//  THE WATCHOS VIDEO WALL (verified against the watchOS 26.5 SDK headers):
//  there is NO public way to render video frames ourselves on watchOS. EVERY
//  frame-extraction / gravity API is `API_UNAVAILABLE(watchos)` —
//  `AVPlayerLayer` (and its `videoGravity`), `AVPlayerItemVideoOutput`,
//  `AVAssetImageGenerator`, `AVAssetReader`/`AVAssetReaderTrackOutput` — and the
//  whole VideoToolbox framework is absent from the SDK. `WKInterfaceInlineMovie`
//  only decodes inside a live WKInterfaceController (it renders BLACK when hosted
//  through SwiftUI — the 883 finding). So AVKit's SwiftUI `VideoPlayer` is the
//  ONLY surface that actually displays video frames on watchOS.
//
//  Consequences we live with, and the 886 mitigations:
//    • CHROME: `VideoPlayer` draws its own native controls (Done / orange
//      trackbar / giant play) and briefly FLASHES them on a play/pause state
//      change. There is no API to hide them. We (1) make the player itself
//      non-interactive — `.allowsHitTesting(false)` + `.disabled(true)` — and
//      overlay a transparent tap-catcher so a tap can NEVER reach the native
//      controls (only our own transport responds), and (2) the player view adds
//      a brief opaque SCRIM over the surface on each play/pause to mask the
//      flash. Taps never land on native chrome; the flash is hidden behind the
//      scrim.
//    • ASPECT FILL: `VideoPlayer` has no `videoGravity`, so it only ever
//      letterboxes. To honour the user's FILL toggle we `scaleEffect` the whole
//      VideoPlayer up by the model-computed `fillScale` (the factor at which the
//      video's short side meets the screen edge) and CLIP — cropping the
//      letterbox bars off so the picture truly covers the display. FIT uses 1.0.
//

import SwiftUI
import AVKit
import AVFoundation

// (890 EXPERIMENT REMOVED) The chrome-free WKInterfaceInlineMovie surface was
// re-tested on-device and confirmed the 883 finding: it renders BLACK when
// bridged through WKInterfaceObjectRepresentable. AVKit `VideoPlayer` remains
// the only surface that draws frames on watchOS.

/// AVKit `VideoPlayer` (the only watchOS surface that shows video frames),
/// wrapped so its native chrome can never receive taps and its fixed letterbox
/// can be cropped to a real aspect-FILL via `scaleEffect` + clip.
struct WatchInlineVideoPlayer: View {

    /// The model's live AVPlayer for the current video item.
    let player: AVPlayer?

    /// FILL crops to cover the display (scale up + clip); FIT letterboxes.
    let aspectFill: Bool

    /// Crop-to-fill overscan factor (≥1) computed from the video's natural size;
    /// only applied in FILL mode.
    let fillScale: CGFloat

    /// 886: a small base overscan applied in BOTH fit and fill so AVKit's
    /// EDGE-anchored chrome (the top Done button + the bottom orange trackbar) is
    /// scaled past the screen edge and clipped away. `scaleEffect` enlarges from
    /// the centre, so edge chrome moves off-screen while the centre stays put.
    /// (The centre giant-play, which is scale-invariant, is hidden separately by
    /// the paused cover in WatchMediaPlayerView.) ~1.18 pushes the chrome ~9%
    /// off each edge — enough to clear it with minimal crop in fit mode.
    private let chromeEdgeOverscan: CGFloat = 1.18

    var body: some View {
        if let player {
            ZStack {
                Color.black
                // Frame-rendering surface — non-interactive so AVKit's native
                // controls never receive a tap; scaled + clipped to push the
                // edge chrome off-screen (and, in FILL, to crop-to-cover).
                VideoPlayer(player: player)
                    .allowsHitTesting(false)   // chrome can never receive a tap
                    .disabled(true)
                    .controlSize(.mini)
                    .scaleEffect(aspectFill ? max(fillScale, chromeEdgeOverscan) : chromeEdgeOverscan)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
            .clipped()
        } else {
            Color.black
        }
    }
}
