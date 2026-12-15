//
//  TheaterPlaybackSelection.swift
//  Enter Space
//
//  Remembered playback settings (audio track / subtitle track / playback
//  rate) for the Theater players. AVKit exposes no "selection changed"
//  callback, so both player models drive this from hooks they already have:
//
//    * `itemLoaded` — after a queue item is installed (initial open, resume,
//      AND every auto-advance transition) and BEFORE `play()`:
//
//        1. SYNCHRONOUSLY keep the player in AUTOMATIC selection mode
//           (`appliesMediaSelectionCriteriaAutomatically = true` — the
//           AVPlayer default, set explicitly because one shipped build set it
//           false and the player instance persists across queue items) and
//           set `defaultRate`. MANUAL mode was tried and is a trap on real
//           Apple TV hardware: the transport bar's AUDIO picker evidently
//           expresses the user's pick through the criteria machinery that
//           manual mode disables, so the pick lands NOWHERE — device logs
//           showed no currentMediaSelection change AND no enablement flip in
//           `playerItem.tracks` on any tick while the user repeatedly picked
//           a track; the menu snapped back to the container default every
//           time ("selecting #1 always switches back to #2"). Subtitles kept
//           working (the legible picker uses plain `select()`). In automatic
//           mode the user's audio pick does take effect audibly; capture sees
//           it through the TRACKS channel below. The automatic pass runs as
//           an item becomes ready and would stomp EARLY explicit selects —
//           which is why the apply pass waits for readiness + determinate
//           enablement before selecting, and re-asserts once if the pass
//           still flips the applied track right after (guard window).
//        2. ASYNCHRONOUSLY apply the stored `TheaterPlaybackPreferences` for
//           the item's scope (series → global → system default) as explicit
//           `select(option,in:)` calls once the selection groups have loaded
//           AND the item has left `.unknown` status. Only THEN is the selection baselined
//           for change capture — baselining earlier would mis-capture the
//           asset's default pick as a "user change" and clobber the stored
//           preference on every launch.
//
//    * `captureChanges` — from the existing ~5s periodic progress observer:
//      snapshot the current selection, diff it against the post-apply
//      baseline, and persist any user change to BOTH scopes (series/movie +
//      global) via `TheaterWatchStore.recordPlaybackPreferences`. Also logs a
//      rate-limited "[TheaterPrefs] tick armed=…" heartbeat so a device log
//      always says whether — and WHY NOT — capture is currently live.
//
//  AUDIO OBSERVATION — TWO channels, diffed independently, because the two
//  player surfaces express a user pick in DIFFERENT places:
//    * the SELECTION channel (`currentMediaSelection.selectedMediaOption(in:
//      audibleGroup)`) — moves on programmatic `select(option,in:)` and on
//      the tvOS SIMULATOR's picker, but on real Apple TV hardware it NEVER
//      reflects the transport picker's audio choice (device heartbeats showed
//      `now=audio=` empty on every tick while the user's picked track was
//      audibly playing — LEGIBLE reads fine through the same API);
//    * the TRACKS channel (`playerItem.tracks` — the enabled audio
//      `AVPlayerItemTrack`) — how the hardware picker evidently expresses the
//      pick; conversely the sim keeps ALL audio item tracks enabled and
//      `select()` doesn't move enablement there (test-proven), so this
//      channel is inert in the sim.
//  A snapshot therefore carries BOTH: `audioSelection` (option identity via
//  the selection API) and `audioTrack` (first-enabled audio track as index
//  among the item's audio tracks in asset order + language tag + trackID).
//  Capture fires when EITHER side moved against the baseline; when both
//  moved the tracks channel wins (it's the one grounded in what's audibly
//  playing). `audioTrack == nil` means the channel is indeterminate (no
//  audio asset tracks — HLS; or no enabled track resolved yet) and that side
//  is excluded from the diff — diffing "none yet" against the later-resolved
//  default would record the asset default as a user preference. Track
//  metadata is loaded ONCE per item into `audioTracks` during the post-ready
//  pass (async loads), so the 5s tick stays cheap and synchronous. LEGIBLE
//  capture stays on the selection channel alone — it works on hardware.
//  Baseline and tick snapshots always go through the SAME `snapshot(of:)`
//  path, so both sides of the capture diff use the same channels per item.
//  Applying still uses `select(option,in:)` on the audible group
//  (programmatic selects DO land — sim-proven); the post-apply pass then
//  reads BACK through the tracks channel and logs `readback=trk:#i/n` in the
//  apply line so order correspondence is verifiable in device logs.
//
//  Matching is by language tag — exact match first, then base-language
//  prefix (stored "en" matches "en-US" and vice versa) — refined by the
//  accessibility characteristics of interest (audio description / SDH).
//  If an item doesn't carry the preferred language the asset default plays
//  and the stored preference is left untouched: per-FIELD diffing against
//  the post-apply baseline means fallbacks and asset defaults are never
//  captured as new preferences — only actual user changes are.
//
//  UNTAGGED tracks (no extendedLanguageTag/locale, or "und" — they render as
//  bare numbers in the system players' menus) can't be matched by language,
//  so selecting one captures a `TheaterTrackFingerprint` instead: the
//  option's position in its selection group + displayName + the group's
//  option count. A fingerprint is re-applied in the post-ready pass, by
//  index, guarded by the group shape (same option count, displayName
//  refinement):
//  if the shape differs the asset default plays and the stored fingerprint
//  is left untouched. Language and fingerprint are mutually exclusive per
//  characteristic — the user's LAST explicit choice wins (a tagged pick
//  clears the fingerprint and vice versa).
//
//  Rate is read from / applied to `AVPlayer.defaultRate` (what the system
//  players' speed menus set), never `rate`, so transient states — pause,
//  scrubbing, Siri-Remote scanning at 2x/4x — can't be captured as a
//  preference.
//
//  Device-verifiable logging (via the shared file logger → EnterSpace.log):
//    [TheaterPrefs] apply …    — once per item load: what was applied/matched
//    [TheaterPrefs] capture …  — only when a user change was persisted
//    [TheaterPrefs] store …    — TheaterWatchStore preference write/load
//    [TheaterPrefs] tick …     — ≥60s-apart heartbeat: capture armed or why not
//
//  Shared by TheaterPlayerModel (iOS/macOS) and TVTheaterPlayerModel (tvOS) —
//  a member of all three targets. Offline (local-file) items work the same:
//  media-selection groups load identically for local assets.
//

import Foundation
import AVFoundation

/// Per-player-model helper owning the applied-selection baseline for the
/// current queue item. Create one per player model; call `itemLoaded` on every
/// item load and `captureChanges` from the periodic tick.
@MainActor
final class TheaterPlaybackPreferenceApplier {

    private let store: TheaterWatchStore

    /// Set (before `itemLoaded`) when the player plays a composition of the
    /// item's video and audio while the app draws its subtitles (see
    /// `TheaterDetachedSelection`); nil for an ordinary item.
    var detached: TheaterDetachedSelection?

    /// Media-selection groups of the CURRENT player item (loaded once per item).
    private var audibleGroup: AVMediaSelectionGroup?
    private var legibleGroup: AVMediaSelectionGroup?
    /// Pre-loaded metadata for the CURRENT item's audio ASSET tracks, in the
    /// order the asset presents them — the audio observation channel (see
    /// header). Empty for items without audio asset tracks (HLS), in which
    /// case the audio snapshot falls back to currentMediaSelection.
    private var audioTracks: [AudioTrackInfo] = []

    /// One audio asset track's identity, resolved once per item so the sync
    /// 5s tick never touches async/deprecated AVAssetTrack accessors.
    struct AudioTrackInfo {
        /// `CMPersistentTrackID` of the asset track.
        let trackID: Int
        /// Normalized usable language tag (nil for untagged/"und" tracks).
        let languageTag: String?
        /// `fingerprintInterest` characteristics (sorted raw values).
        let characteristics: [String]
        /// displayName of the CORRESPONDING audible-group option (only when
        /// the group's option count matches the audio track count).
        let displayName: String?
    }
    /// Selection state right after preferences were applied — the reference
    /// point for detecting user changes on later ticks. nil until the
    /// post-ready apply pass has run, so `captureChanges` can never diff
    /// against a pre-ready selection.
    private var baseline: Snapshot?
    /// The exact item the baseline (and groups) belong to. `captureChanges`
    /// refuses to diff any OTHER item — guards against a stale baseline being
    /// compared across an auto-advance if hook ordering ever regresses.
    private weak var baselineItem: AVPlayerItem?
    /// Preference scope of the current item (series or movie key).
    private var scope: String?
    /// Last "[TheaterPrefs] tick armed=…" heartbeat (rate-limited to ≥60s).
    private var lastTickLog = Date.distantPast
    /// In-flight post-ready apply pass for the current item; cancelled when a
    /// new item loads (auto-advance) so a slow stream can't apply stale state.
    private var applyTask: Task<Void, Never>?
    /// 1s selection/enablement observer for the current item (started after
    /// baselining): logs every state transition with a timestamp (device
    /// evidence at event granularity, not 10s-tick granularity), tightens
    /// capture latency to ~1s, and enforces the post-apply stomp guard.
    private var observeTask: Task<Void, Never>?
    /// While set (a few seconds after an apply that expressed an explicit
    /// audio pick), `captureChanges` is suppressed: the automatic criteria
    /// pass can still flip the applied track right after readiness, and
    /// capturing THAT flip would clobber the stored preference with the
    /// container default on every open. The observer re-asserts the applied
    /// option (at most twice) inside this window instead.
    private var captureGuardDeadline: Date?

    init(store: TheaterWatchStore? = nil) {
        self.store = store ?? TheaterWatchStore.shared
    }

    /// Audio characteristics worth persisting (keeps "English (AD)" distinct
    /// from plain "English").
    private static let audioInterest: [AVMediaCharacteristic] = [
        .describesVideoForAccessibility
    ]
    /// Legible characteristics worth persisting (keeps SDH distinct from
    /// plain subtitles).
    private static let legibleInterest: [AVMediaCharacteristic] = [
        .transcribesSpokenDialogForAccessibility,
        .describesMusicAndSoundForAccessibility
    ]

    // MARK: - Item-load hook

    /// Prepare the remembered playback settings for a freshly installed player
    /// item. Call right after the item is installed on the player and BEFORE
    /// `play()` — the synchronous part must run before the item can reach
    /// `.readyToPlay` (manual selection mode) and before playback starts
    /// (`defaultRate`). The explicit track apply + capture baseline happen in
    /// a spawned task once the item is actually ready.
    /// Call from the player model's teardown: stops the apply pass and the 1s
    /// observer. Without this the observer — which runs as long as the item
    /// stays current — retains the applier, player, and item long after the
    /// player UI closed (the player model only drops its own reference).
    func playerClosing() {
        applyTask?.cancel()
        observeTask?.cancel()
    }

    func itemLoaded(_ playerItem: AVPlayerItem, player: AVPlayer, scope: String) {
        applyTask?.cancel()
        observeTask?.cancel()
        self.scope = scope
        baseline = nil // no capture until the post-ready pass baselines
        baselineItem = nil
        audibleGroup = nil
        legibleGroup = nil
        audioTracks = []
        captureGuardDeadline = nil

        // AUTOMATIC selection mode (see header: manual mode bricks the
        // hardware transport bar's audio picker — picks land nowhere and the
        // menu snaps back to the container default). Explicit because a
        // shipped build set false and the player persists across items.
        player.appliesMediaSelectionCriteriaAutomatically = true

        let preferences = store.resolvedPlaybackPreferences(scope: scope)

        // Rate before play(): `play()` starts at `defaultRate`, so autoplay
        // comes up at the remembered speed with no audible shift.
        if let preferences {
            player.defaultRate = preferences.rate > 0 ? preferences.rate : 1.0
        }

        // Post-ready explicit apply + capture baseline.
        applyTask = Task { [weak self] in
            await self?.finishItemLoad(playerItem, player: player,
                                       scope: scope, preferences: preferences)
        }
    }

    /// Load the selection groups, wait for the item to leave `.unknown` (the
    /// asset's default selection settles as the item becomes ready — selecting
    /// or baselining before that mis-baselines on hardware, where streams take
    /// far longer to become ready than in the simulator), then apply the
    /// stored selection explicitly and baseline for capture.
    /// Last stage `finishItemLoad` reached for the CURRENT item — surfaced in
    /// test failures and the tick heartbeat so a stalled apply pass names the
    /// exact await it is stuck on.
    private(set) var applyStage = "not-started"

    private func finishItemLoad(_ playerItem: AVPlayerItem, player: AVPlayer,
                                scope: String,
                                preferences: TheaterPlaybackPreferences?) async {
        applyStage = "loading-audible"
        // A composition (detached mode) has no groups: use the original's.
        let audible: AVMediaSelectionGroup?
        if let detached {
            audible = detached.audible
        } else {
            audible = (try? await playerItem.asset.loadMediaSelectionGroup(for: .audible)) ?? nil
        }
        applyStage = "loading-legible"
        let legible: AVMediaSelectionGroup?
        if let detached {
            legible = detached.legible
        } else {
            legible = (try? await playerItem.asset.loadMediaSelectionGroup(for: .legible)) ?? nil
        }
        // Audio observation channel: resolve each audio ASSET track's identity
        // once (async loads) so the sync tick can read `playerItem.tracks`
        // enablement against this table. Empty for HLS (no audio asset tracks).
        applyStage = "loading-track-table"
        let trackTable = await Self.loadAudioTrackTable(for: playerItem.asset, audibleGroup: audible)

        // Wait (up to ~15s — hardware streams resolve slower than the sim)
        // for readiness; `.failed` also exits so we never spin on a dead item.
        applyStage = "waiting-ready"
        for _ in 0..<150 {
            if Task.isCancelled { return }
            if playerItem.status != .unknown { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // A newer item may have replaced this one while we waited.
        guard !Task.isCancelled, self.scope == scope,
              player.currentItem === playerItem else {
            applyStage = "aborted-superseded"
            return
        }
        applyStage = "readback"

        audibleGroup = audible
        legibleGroup = legible
        audioTracks = trackTable

        var summary = "audio=default subs=default"
        var expectedAudioIndex: Int?
        if let preferences {
            (summary, expectedAudioIndex) = apply(preferences, to: playerItem, player: player)
        }

        // Read BACK through the tracks channel before baselining: item-track
        // enablement follows a select() asynchronously, and the baseline MUST
        // be taken through the same channel the tick snapshots — baselining a
        // not-yet-flipped track state would fire a false capture (of our own
        // apply) on the first tick.
        var readback = "trk:-"
        if !trackTable.isEmpty {
            for _ in 0..<20 { // ~2s for the enablement to settle
                if Task.isCancelled { return }
                let enabled = enabledAudioTrackIndices(of: playerItem)
                // With an applied selection wait until THAT track is enabled
                // (the sim keeps ALL audio tracks enabled — membership, not
                // equality); otherwise wait for ANY enabled track so the
                // baseline is determinate.
                if let expected = expectedAudioIndex {
                    if enabled.contains(expected) { break }
                } else if !enabled.isEmpty {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard !Task.isCancelled, self.scope == scope,
                  player.currentItem === playerItem else { return }
            var enabled = enabledAudioTrackIndices(of: playerItem)
            if let expected = expectedAudioIndex, !enabled.isEmpty,
               !enabled.contains(expected) {
                // select() didn't move the engine (on Apple TV hardware the
                // selection API has proven inert for untagged tracks) —
                // ENFORCE by flipping track enablement directly. Enablement
                // is the decode switch, so this changes what's audible.
                setEnabledAudioTrack(expected, of: playerItem)
                enabled = enabledAudioTrackIndices(of: playerItem)
                readback = "enforced→"
            } else {
                readback = ""
            }
            readback += enabled.isEmpty
                ? "trk:none/\(trackTable.count)"
                : "trk:" + enabled.map { "#\($0 + 1)" }.joined(separator: "+")
                    + "/\(trackTable.count)"
            if let expected = expectedAudioIndex, !enabled.contains(expected) {
                // Order correspondence audio-tracks↔group-options broke (or
                // even the direct flip didn't land) — visible in every log.
                readback += "(expected#\(expected + 1))"
            }
        }

        applyStage = "baselined"
        baseline = snapshot(of: playerItem, player: player)
        baselineItem = playerItem
        // Stomp-guard window: only when the apply expressed an explicit audio
        // pick (there's something to defend, and a flip right after is the
        // automatic pass, not the user).
        captureGuardDeadline = expectedAudioIndex != nil
            ? Date().addingTimeInterval(Self.stompGuardSeconds) : nil
        print("[TheaterPrefs] apply scope=\(scope) \(summary) readback=\(readback) "
              + "rate=\(player.defaultRate) status=\(Self.statusLabel(playerItem.status)) "
              + "groups=a:\(audible?.options.count ?? 0)/l:\(legible?.options.count ?? 0)")

        observeTask = Task { [weak self] in
            await self?.observeSelection(playerItem, player: player,
                                         expectedAudioIndex: expectedAudioIndex)
        }
    }

    /// Post-apply flips of the applied audio track within this window are
    /// treated as automatic-pass stomps (re-asserted), not user picks.
    private static let stompGuardSeconds: TimeInterval = 8

    /// 1s observer for the CURRENT item (see `observeTask`). Logs
    /// "[TheaterPrefs] change …" on every selection/enablement transition,
    /// re-asserts a stomped applied audio pick inside the guard window (at
    /// most twice), and calls `captureChanges` so user picks persist within
    /// ~1s instead of waiting for the 5s player tick.
    private func observeSelection(_ playerItem: AVPlayerItem, player: AVPlayer,
                                  expectedAudioIndex: Int?) async {
        let started = Date()
        var lastLabel = selectionDebugLabel(of: playerItem, player: player)
        var reasserts = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, player.currentItem === playerItem,
                  baselineItem === playerItem else { return }
            let label = selectionDebugLabel(of: playerItem, player: player)
            if label != lastLabel {
                print(String(format: "[TheaterPrefs] change t+%.0fs ", Date().timeIntervalSince(started))
                      + "\(lastLabel) -> \(label)")
                lastLabel = label
            }
            // Guard window: defend the applied pick against the automatic
            // criteria pass, then hand over to normal capture.
            if let deadline = captureGuardDeadline {
                if Date() >= deadline {
                    captureGuardDeadline = nil
                    // The guard may have deferred a real user pick — refresh
                    // the baseline? NO: baseline still describes the applied
                    // state, so the next captureChanges call records any
                    // in-window user pick normally.
                } else if let expected = expectedAudioIndex, !audioTracks.isEmpty {
                    let enabled = enabledAudioTrackIndices(of: playerItem)
                    if !enabled.isEmpty, !enabled.contains(expected), reasserts < 2,
                       let group = audibleGroup, expected < group.options.count {
                        reasserts += 1
                        select(group.options[expected], in: group, on: playerItem)
                        print("[TheaterPrefs] re-assert audio=#\(expected + 1) "
                              + "(automatic pass stomped the applied pick, attempt \(reasserts))")
                    }
                    continue // no capture inside the guard window
                }
            }
            captureChanges(player: player)
        }
    }

    // MARK: - Selection access (ordinary or detached)

    /// The option selected in `group` for `playerItem`. Detached: the app's
    /// subtitle pick, or the audio option whose track is enabled.
    private func selectedOption(in group: AVMediaSelectionGroup,
                                of playerItem: AVPlayerItem) -> AVMediaSelectionOption? {
        if let detached {
            if group === detached.legible { return detached.subtitle }
            if group === detached.audible, group.options.count == audioTracks.count,
               let index = enabledAudioTrackIndex(of: playerItem) {
                return group.options[index]
            }
            return nil
        }
        return playerItem.currentMediaSelection.selectedMediaOption(in: group)
    }

    /// Select `option` in `group`. Detached: subtitles go to the app's
    /// renderer, audio by enabling the corresponding track.
    private func select(_ option: AVMediaSelectionOption?, in group: AVMediaSelectionGroup,
                        on playerItem: AVPlayerItem) {
        if let detached {
            if group === detached.legible {
                detached.selectSubtitle(option)
            } else if group === detached.audible, let option,
                      group.options.count == audioTracks.count,
                      let index = group.options.firstIndex(of: option) {
                setEnabledAudioTrack(index, of: playerItem)
            }
            return
        }
        playerItem.select(option, in: group)
    }

    // MARK: - In-app audio picker (the tvOS system menu is broken)

    /// One entry of the in-app audio-track menu.
    struct AudioMenuOption {
        let index: Int
        let title: String
        let isCurrent: Bool
    }

    /// Menu entries for the CURRENT item's audio tracks, or [] when the item
    /// has fewer than two known audio tracks (nothing to pick). Current-ness
    /// reads the tracks channel (what's audibly decoding) — the selection API
    /// is untrustworthy on Apple TV hardware. Device evidence for the menu's
    /// existence: the system transport picker's choice of an UNTAGGED track
    /// never reaches the player item AT ALL on real tvOS (no
    /// currentMediaSelection change, no enablement flip, menu checkmark snaps
    /// back) in BOTH selection-criteria modes — so the app provides its own.
    func audioMenuOptions() -> [AudioMenuOption] {
        guard audioTracks.count >= 2, let playerItem = baselineItem else { return [] }
        let enabled = enabledAudioTrackIndices(of: playerItem)
        return audioTracks.enumerated().map { index, info in
            let language = info.languageTag.flatMap {
                Locale.current.localizedString(forIdentifier: $0)
            }
            let named = info.displayName.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            let title = named ?? language ?? "Audio \(index + 1)"
            return AudioMenuOption(index: index,
                                   title: title,
                                   isCurrent: enabled.first == index)
        }
    }

    /// A pick from the in-app audio menu: select through the group (keeps
    /// currentMediaSelection coherent where that API works), ENFORCE via
    /// direct track enablement (the decode switch — works everywhere), then
    /// capture immediately so the preference persists even if the player is
    /// closed a second later.
    func userPickAudio(index: Int, player: AVPlayer) {
        guard let playerItem = player.currentItem, playerItem === baselineItem,
              index < audioTracks.count else { return }
        if let group = audibleGroup, index < group.options.count {
            select(group.options[index], in: group, on: playerItem)
        }
        setEnabledAudioTrack(index, of: playerItem)
        // A deliberate user pick supersedes the post-apply stomp guard.
        captureGuardDeadline = nil
        print("[TheaterPrefs] user-pick audio=#\(index + 1) "
              + "readback=trk:" + enabledAudioTrackIndices(of: playerItem)
                  .map { "#\($0 + 1)" }.joined(separator: "+")
              + "/\(audioTracks.count)")
        captureChanges(player: player)
    }

    /// One entry of the in-app subtitle menu. `index == nil` is "Off".
    struct LegibleMenuOption {
        let index: Int?
        let title: String
        let isCurrent: Bool
    }

    /// Menu entries for the CURRENT item's subtitle options (+ leading
    /// "Off"), or [] when the item has no legible group. The selection
    /// channel works for legible on hardware, so current-ness reads it.
    func legibleMenuOptions(player: AVPlayer) -> [LegibleMenuOption] {
        guard let group = legibleGroup, let playerItem = baselineItem,
              player.currentItem === playerItem else { return [] }
        let selected = selectedOption(in: group, of: playerItem)
        let effectiveOff = selected == nil
            || selected?.hasMediaCharacteristic(.containsOnlyForcedSubtitles) == true
        var out = [LegibleMenuOption(index: nil, title: "Off", isCurrent: effectiveOff)]
        for (index, option) in group.options.enumerated()
        where !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
            out.append(LegibleMenuOption(index: index,
                                         title: option.displayName,
                                         isCurrent: selected == option))
        }
        return out
    }

    /// A pick from the in-app subtitle menu (nil = Off). Legible selection
    /// works through the standard API on hardware; capture immediately.
    func userPickLegible(index: Int?, player: AVPlayer) {
        guard let playerItem = player.currentItem, playerItem === baselineItem,
              let group = legibleGroup else { return }
        if let index, index < group.options.count {
            select(group.options[index], in: group, on: playerItem)
        } else {
            select(nil, in: group, on: playerItem)
        }
        captureGuardDeadline = nil
        print("[TheaterPrefs] user-pick subs=\(index.map { "#\($0 + 1)" } ?? "off")")
        captureChanges(player: player)
    }

    /// A pick from the in-app speed menu: `defaultRate` is the persisted
    /// signal (what capture diffs); the live rate follows when playing.
    func userPickRate(_ rate: Float, player: AVPlayer) {
        guard rate > 0 else { return }
        player.defaultRate = rate
        if player.timeControlStatus != .paused { player.rate = rate }
        captureGuardDeadline = nil
        print("[TheaterPrefs] user-pick rate=\(rate)")
        captureChanges(player: player)
    }

    /// Flip `isEnabled` so exactly the given audio track (index within
    /// `audioTracks`) decodes. Direct enablement is the only pick mechanism
    /// proven to work for untagged tracks on Apple TV hardware.
    private func setEnabledAudioTrack(_ index: Int, of playerItem: AVPlayerItem) {
        guard index < audioTracks.count else { return }
        let targetID = audioTracks[index].trackID
        let audioIDs = Set(audioTracks.map(\.trackID))
        for itemTrack in playerItem.tracks {
            guard let assetTrack = itemTrack.assetTrack,
                  audioIDs.contains(Int(assetTrack.trackID)) else { continue }
            itemTrack.isEnabled = Int(assetTrack.trackID) == targetID
        }
    }

    /// Resolve the asset's audio tracks (asset order) into the sync-readable
    /// identity table for the tracks channel. Language prefers the
    /// CORRESPONDING group option's tag (keeps stored keys identical to what
    /// the legacy selection channel persisted), falling back to the asset
    /// track's own tag; characteristics likewise. The group option only
    /// corresponds when the option count equals the audio track count.
    private static func loadAudioTrackTable(
        for asset: AVAsset, audibleGroup: AVMediaSelectionGroup?) async -> [AudioTrackInfo] {
        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        guard !tracks.isEmpty else { return [] }
        let corresponding = (audibleGroup?.options.count == tracks.count) ? audibleGroup : nil
        var table: [AudioTrackInfo] = []
        for (index, track) in tracks.enumerated() {
            let option = corresponding?.options[index]
            var tag: String?
            if let option { tag = Self.languageTag(of: option) }
            if tag == nil {
                let (extended, code) = (try? await track.load(.extendedLanguageTag, .languageCode))
                    ?? (nil, nil)
                tag = Self.usableTrackLanguageTag(extended: extended, code: code)
            }
            let characteristics: [String]
            if let option {
                characteristics = Self.characteristics(of: option, interest: Self.fingerprintInterest)
            } else {
                let trackCharacteristics = Set((try? await track.load(.mediaCharacteristics)) ?? [])
                characteristics = Self.fingerprintInterest
                    .filter(trackCharacteristics.contains).map(\.rawValue).sorted()
            }
            table.append(AudioTrackInfo(
                trackID: Int(track.trackID),
                languageTag: tag,
                characteristics: characteristics,
                displayName: option?.displayName))
        }
        return table
    }

    /// Normalized usable language tag from asset-track metadata, or nil for
    /// untagged tracks. `languageCode` is ISO 639-2 ("eng"); map it to the
    /// alpha-2 form so it matches the BCP-47-ish tags the store keeps.
    static func usableTrackLanguageTag(extended: String?, code: String?) -> String? {
        if let extended {
            let normalized = normalizedTag(extended)
            if !normalized.isEmpty, baseLanguage(of: normalized) != "und" { return normalized }
        }
        if let code {
            let normalized = normalizedTag(code)
            guard !normalized.isEmpty, normalized != "und" else { return nil }
            if normalized.count == 3,
               let alpha2 = Locale.LanguageCode(normalized).identifier(.alpha2) {
                return alpha2.lowercased()
            }
            return normalized
        }
        return nil
    }

    /// SYNC tracks-channel read: indices (within `audioTracks`, ascending) of
    /// ALL currently ENABLED audio tracks of the item. Hardware keeps exactly
    /// one enabled (the audible one); the simulator has been observed keeping
    /// every audio track enabled — the heartbeat logs the full set so a
    /// device pull can tell the two worlds apart.
    private func enabledAudioTrackIndices(of playerItem: AVPlayerItem) -> [Int] {
        guard !audioTracks.isEmpty else { return [] }
        var indices: [Int] = []
        for itemTrack in playerItem.tracks {
            guard itemTrack.isEnabled, let assetTrack = itemTrack.assetTrack else { continue }
            let id = Int(assetTrack.trackID)
            if let index = audioTracks.firstIndex(where: { $0.trackID == id }) {
                indices.append(index)
            }
        }
        return indices.sorted()
    }

    /// The FIRST enabled audio track's index — what the audio snapshot's
    /// tracks channel observes. nil when none is enabled / none of the
    /// enabled tracks resolve to a known audio asset track.
    private func enabledAudioTrackIndex(of playerItem: AVPlayerItem) -> Int? {
        enabledAudioTrackIndices(of: playerItem).first
    }

    // MARK: - Periodic capture hook

    /// Detect user selection/rate changes since the baseline and persist them.
    /// Cheap (reads `currentMediaSelection` + `defaultRate` against cached
    /// groups) — call from the existing ~5s progress tick and on teardown.
    /// No-ops until the post-ready apply pass has baselined the current item.
    func captureChanges(player: AVPlayer) {
        logTickState(player: player)
        // Stomp-guard window (see `captureGuardDeadline`): every caller —
        // the 5s player tick, teardown, and the 1s observer — must sit it
        // out, or a post-ready automatic-pass flip gets recorded as a user
        // preference.
        if let deadline = captureGuardDeadline {
            guard Date() >= deadline else { return }
            captureGuardDeadline = nil
        }
        guard let playerItem = player.currentItem, let baseline, let scope,
              playerItem === baselineItem else { return }
        let current = snapshot(of: playerItem, player: player)
        guard current != baseline else { return }
        if let updated = Self.updatedPreferences(
            stored: store.resolvedPlaybackPreferences(scope: scope),
            baseline: baseline, current: current) {
            store.recordPlaybackPreferences(updated, scope: scope)
            print("[TheaterPrefs] capture scope=\(scope) "
                  + "audio=\(Self.captureLabel(language: updated.audioLanguage, fingerprint: updated.audioFingerprint)) "
                  + "subs=\(updated.legibleOff ? "off" : Self.captureLabel(language: updated.legibleLanguage, fingerprint: updated.legibleFingerprint)) "
                  + "rate=\(updated.rate)")
            self.baseline = current
        } else {
            // A diff was SEEN but not encodable into preferences. Do NOT
            // advance the baseline — advancing here swallowed a real device
            // pick permanently (16:39:50 user-pick with no capture line, and
            // every later tick compared against the already-advanced
            // baseline). Keep the old baseline so the next tick retries, and
            // log the two snapshots so the log names the exact unencodable
            // field. Rate-limited by only logging when the miss CHANGES.
            if current != lastCaptureMiss {
                lastCaptureMiss = current
                print("[TheaterPrefs] capture-miss scope=\(scope) "
                      + "baseline={\(Self.snapshotDebug(baseline))} "
                      + "current={\(Self.snapshotDebug(current))}")
            }
        }
    }

    /// Last snapshot that produced a capture-miss log (dedupes the 5s tick).
    private var lastCaptureMiss: Snapshot?

    /// Terse field-by-field snapshot dump for capture-miss forensics.
    static func snapshotDebug(_ snap: Snapshot) -> String {
        func choice(_ c: AudioChoice?) -> String {
            guard let c else { return "nil" }
            if let lang = c.language { return "lang:\(lang)+\(c.characteristics.joined(separator: ","))" }
            if let fp = c.fingerprint { return "fp:#\(fp.groupOptionIndex + 1)/\(fp.groupOptionCount)id\(fp.trackID.map(String.init) ?? "-")" }
            return "empty"
        }
        return "sel=\(choice(snap.audioSelection)) trk=\(choice(snap.audioTrack)) "
            + "subs=\(snap.legibleOff ? "off" : (snap.legibleLanguage ?? snap.legibleFingerprint.map { "fp#\($0.groupOptionIndex + 1)" } ?? "?"))"
            + "+\(snap.legibleCharacteristics.joined(separator: ",")) rate=\(snap.rate)"
    }

    /// True once the post-ready apply pass has baselined the current item —
    /// i.e. capture is armed. Exposed for tests (and the tick heartbeat).
    var hasBaseline: Bool { baseline != nil }

    /// Rate-limited (≥60s apart) capture-tick heartbeat:
    ///   [TheaterPrefs] tick armed=yes|no(reason) …
    /// Diagnostic insurance: if capture is ever dead again, the next device
    /// log pull says WHY — baseline-missing (apply pass never completed),
    /// item-mismatch (baseline belongs to another item), groups-empty (no
    /// selection groups loaded), or no-current-item. If a log with playback
    /// shows NO tick line at all, `captureChanges` isn't wired into the
    /// player model's periodic observer (not-wired).
    private func logTickState(player: AVPlayer) {
        let now = Date()
        // DIAGNOSTIC: 10s cadence while chasing the on-device untagged-track
        // capture failure — the 60s limit suppressed every post-baseline
        // heartbeat during short test sessions, hiding the exact state at
        // the moment the user picks a track. Restore to 60 once resolved.
        guard now.timeIntervalSince(lastTickLog) >= 10 else { return }
        lastTickLog = now
        let playerItem = player.currentItem
        let state: String
        if playerItem == nil {
            state = "no(no-current-item)"
        } else if baseline == nil || scope == nil {
            state = "no(baseline-missing)"
        } else if playerItem !== baselineItem {
            state = "no(item-mismatch)"
        } else if audibleGroup == nil, legibleGroup == nil {
            state = "no(groups-empty)"
        } else {
            state = "yes"
        }
        var summary = ""
        if let playerItem {
            summary = " now=" + selectionDebugLabel(of: playerItem, player: player)
        }
        print("[TheaterPrefs] tick armed=\(state) scope=\(scope ?? "-")\(summary)")
    }

    /// Terse live-selection description for the tick heartbeat. Audio logs
    /// BOTH observation channels — `sel:` is currentMediaSelection (empty on
    /// Apple TV hardware even while a user pick is audibly playing) and
    /// `trk:#i/n` is the enabled-track set from `playerItem.tracks` ("#1+2/2"
    /// = several enabled, "-" = channel absent). On hardware the trk index
    /// must MOVE when the user picks, even while sel: stays blank — that
    /// movement is what capture diffs. A selected option that can neither be
    /// language-tagged nor fingerprinted shows as "sel-unresolved" — the
    /// previously invisible capture dead-end.
    private func selectionDebugLabel(of playerItem: AVPlayerItem, player: AVPlayer) -> String {
        var audioSel = ""
        if let group = audibleGroup, let option = selectedOption(in: group, of: playerItem) {
            audioSel = Self.languageTag(of: option)
                ?? Self.fingerprint(of: option, in: group).map { "#\($0.groupOptionIndex + 1)" }
                ?? "sel-unresolved"
        }
        let audioTrk: String
        if audioTracks.isEmpty {
            audioTrk = "-"
        } else {
            let enabled = enabledAudioTrackIndices(of: playerItem)
            audioTrk = enabled.isEmpty
                ? "none/\(audioTracks.count)"
                : enabled.map { "#\($0 + 1)" }.joined(separator: "+") + "/\(audioTracks.count)"
        }
        var subs = "off"
        if let group = legibleGroup, let option = selectedOption(in: group, of: playerItem),
           !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
            subs = Self.languageTag(of: option)
                ?? Self.fingerprint(of: option, in: group).map { "#\($0.groupOptionIndex + 1)" }
                ?? "sel-unresolved"
        }
        return "audio=sel:\(audioSel) trk:\(audioTrk) subs=\(subs) rate=\(player.defaultRate) "
            + "groups=a:\(audibleGroup?.options.count ?? 0)/l:\(legibleGroup?.options.count ?? 0)"
    }

    // MARK: - Applying (post-ready explicit selection)

    /// Explicitly select the stored tracks on the (now ready) item. Returns a
    /// terse audio/subs summary for the one-per-item apply log line, plus the
    /// audio-track index (tracks-channel order) the applied audio selection
    /// is EXPECTED to enable — the caller reads that back through
    /// `playerItem.tracks` before baselining. nil when no audio was applied.
    private func apply(_ preferences: TheaterPlaybackPreferences,
                       to playerItem: AVPlayerItem, player: AVPlayer) -> (String, Int?) {
        let selection = playerItem.currentMediaSelection
        var audioSummary = "audio=default"
        var legibleSummary = "subs=default"
        var expectedAudioIndex: Int?

        // Audio: only when the user made an explicit choice AND this item has
        // a matching track. No match ⇒ asset default plays; the stored
        // preference stays (per-field capture never records the fallback).
        if let group = audibleGroup {
            if let language = preferences.audioLanguage {
                if let option = Self.bestOption(in: group, language: language,
                                                characteristics: preferences.audioCharacteristics,
                                                interest: Self.audioInterest) {
                    if selectedOption(in: group, of: playerItem) != option {
                        select(option, in: group, on: playerItem)
                    }
                    audioSummary = "audio=\(language)(matched)"
                    expectedAudioIndex = group.options.firstIndex(of: option)
                } else {
                    audioSummary = "audio=\(language)(no-match)"
                }
            } else if let fingerprint = preferences.audioFingerprint {
                let (fragment, index) = applyAudioFingerprint(
                    fingerprint, in: group, on: playerItem, selection: selection)
                audioSummary = "audio=" + fragment
                expectedAudioIndex = index
            }
        }

        // Subtitles: explicit OFF deselects (forced-only tracks are left
        // alone — they're the container's "must show" subs, not a user
        // choice); an explicit language selects the best match; "never
        // chose" leaves the system default untouched.
        if let group = legibleGroup {
            if preferences.legibleOff {
                if let selected = selectedOption(in: group, of: playerItem),
                   !selected.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
                    select(nil, in: group, on: playerItem)
                }
                legibleSummary = "subs=off"
            } else if let language = preferences.legibleLanguage {
                if let option = Self.bestOption(in: group, language: language,
                                                characteristics: preferences.legibleCharacteristics,
                                                interest: Self.legibleInterest) {
                    if selectedOption(in: group, of: playerItem) != option {
                        select(option, in: group, on: playerItem)
                    }
                    legibleSummary = "subs=\(language)(matched)"
                } else {
                    legibleSummary = "subs=\(language)(no-match)"
                }
            } else if let fingerprint = preferences.legibleFingerprint {
                legibleSummary = "subs=" + applyFingerprint(
                    fingerprint, in: group, on: playerItem, selection: selection)
            }
        }

        // Rate: `defaultRate` is what `play()` uses (already set in the sync
        // phase); nudge `rate` too if we're already playing at another speed.
        let rate = preferences.rate > 0 ? preferences.rate : 1.0
        player.defaultRate = rate
        if player.rate > 0, abs(player.rate - rate) > 0.001 {
            player.rate = rate
        }

        return ("\(audioSummary) \(legibleSummary)", expectedAudioIndex)
    }

    // MARK: - Fingerprints (untagged tracks)

    /// Audio-fingerprint apply: trackID first — the fingerprint's stored
    /// `trackID` resolved against THIS item's audio track table is the
    /// strongest key (order-independent, exact for the same file) — then the
    /// legacy index+shape match. Selection still goes through the audible
    /// group's `select(option,in:)` (programmatic selects land; the tracks
    /// channel is only how we OBSERVE), mapping table index → group option by
    /// position, guarded by matching counts. Returns the log fragment and the
    /// expected enabled-track index for the post-apply readback.
    private func applyAudioFingerprint(_ fingerprint: TheaterTrackFingerprint,
                                       in group: AVMediaSelectionGroup,
                                       on playerItem: AVPlayerItem,
                                       selection: AVMediaSelection) -> (String, Int?) {
        if let storedID = fingerprint.trackID,
           group.options.count == audioTracks.count,
           let index = audioTracks.firstIndex(where: { $0.trackID == storedID }) {
            let option = group.options[index]
            if selectedOption(in: group, of: playerItem) != option {
                select(option, in: group, on: playerItem)
            }
            return ("#\(index + 1)/\(audioTracks.count)(trackid-matched)", index)
        }
        let fragment = applyFingerprint(fingerprint, in: group,
                                        on: playerItem, selection: selection)
        // Expected enabled-track index for the readback: where the resolved
        // option actually sits in the group (displayName refinement may have
        // moved it off the stored index).
        let resolved = Self.fingerprintedOption(fingerprint, in: group)
            .flatMap { group.options.firstIndex(of: $0) }
        return (fragment, resolved)
    }

    /// Re-select a remembered UNTAGGED option by its fingerprint. Returns the
    /// log fragment for the apply summary — "#2/2(fingerprint-matched)" or
    /// "#2(no-match: group-shape-changed)" (1-based index, matching what the
    /// system menus number the tracks). No match ⇒ the asset default plays
    /// and the stored fingerprint is left untouched (per-field capture never
    /// records the fallback, so a one-off odd item can't clobber it).
    private func applyFingerprint(_ fingerprint: TheaterTrackFingerprint,
                                  in group: AVMediaSelectionGroup,
                                  on playerItem: AVPlayerItem,
                                  selection: AVMediaSelection) -> String {
        let label = "#\(fingerprint.groupOptionIndex + 1)"
        guard let option = Self.fingerprintedOption(fingerprint, in: group) else {
            let reason = group.options.count == fingerprint.groupOptionCount
                ? "display-name-changed" : "group-shape-changed"
            return "\(label)(no-match: \(reason))"
        }
        if selectedOption(in: group, of: playerItem) != option {
            select(option, in: group, on: playerItem)
        }
        return "\(label)/\(fingerprint.groupOptionCount)(fingerprint-matched)"
    }

    /// The concrete option a fingerprint denotes in THIS item's selection
    /// group, or nil when the group shape differs from capture time. The
    /// option count must be identical (episodes of a series virtually always
    /// share track layout — anything else is a different-shaped asset we must
    /// not guess at). Within a same-shaped group the stored index wins,
    /// refined by displayName: if the option at the index was renamed, a
    /// UNIQUE same-named option elsewhere in the group wins instead.
    static func fingerprintedOption(_ fingerprint: TheaterTrackFingerprint,
                                    in group: AVMediaSelectionGroup) -> AVMediaSelectionOption? {
        guard group.options.count == fingerprint.groupOptionCount,
              group.options.indices.contains(fingerprint.groupOptionIndex) else { return nil }
        let atIndex = group.options[fingerprint.groupOptionIndex]
        guard let name = fingerprint.optionDisplayName, !name.isEmpty else { return atIndex }
        if atIndex.displayName == name { return atIndex }
        let sameName = group.options.filter { $0.displayName == name }
        return sameName.count == 1 ? sameName[0] : nil
    }

    /// Characteristics recorded into a fingerprint. `AVMediaSelectionOption`
    /// exposes no characteristics ARRAY — only `hasMediaCharacteristic` — so
    /// we probe the fixed set that meaningfully distinguishes sibling tracks.
    private static let fingerprintInterest: [AVMediaCharacteristic] = [
        .isMainProgramContent, .isAuxiliaryContent, .isOriginalContent,
        .describesVideoForAccessibility,
        .transcribesSpokenDialogForAccessibility,
        .describesMusicAndSoundForAccessibility,
        .containsOnlyForcedSubtitles
    ]

    /// Fingerprint of an option within its group — position + displayName +
    /// group shape. nil only if the option can't be located in the group
    /// (shouldn't happen for a selected option; the heartbeat's
    /// "sel-unresolved" makes it visible if it ever does).
    static func fingerprint(of option: AVMediaSelectionOption,
                            in group: AVMediaSelectionGroup) -> TheaterTrackFingerprint? {
        var located = group.options.firstIndex(of: option)
        if located == nil {
            // Equality insurance: an option instance surfaced by
            // `currentMediaSelection` isn't guaranteed to compare equal to
            // the asset-group instances on every platform/asset flavor —
            // fall back to a UNIQUE displayName match within the group.
            let sameName = group.options.indices.filter {
                group.options[$0].displayName == option.displayName
            }
            if sameName.count == 1 { located = sameName[0] }
        }
        guard let index = located else { return nil }
        return TheaterTrackFingerprint(
            groupOptionIndex: index,
            optionDisplayName: option.displayName,
            groupOptionCount: group.options.count,
            mediaCharacteristics: Self.characteristics(of: option, interest: Self.fingerprintInterest))
    }

    /// Log label for a stored track choice: the language tag, `#2 "Name"` for
    /// a fingerprint (1-based), or "default".
    static func captureLabel(language: String?,
                                     fingerprint: TheaterTrackFingerprint?) -> String {
        if let language { return language }
        if let fingerprint {
            var label = "#\(fingerprint.groupOptionIndex + 1)"
            if let name = fingerprint.optionDisplayName, !name.isEmpty {
                label += " \"\(name)\""
            }
            return label
        }
        return "default"
    }

    // MARK: - Snapshots

    /// One observed audio choice (from either channel). Tagged tracks carry a
    /// language; UNTAGGED tracks carry a fingerprint instead — either way a
    /// user switching tracks changes the value, so diffing sees it.
    struct AudioChoice: Equatable {
        var language: String?
        var characteristics: [String] = []
        var fingerprint: TheaterTrackFingerprint?
    }

    /// Point-in-time selection state used for change detection. Audio is
    /// observed through BOTH channels (see header): capture fires when either
    /// side moved, tracks channel preferred when both did.
    struct Snapshot: Equatable {
        /// SELECTION channel: the audible group's selected option via
        /// `currentMediaSelection` — nil when no option is selected (or the
        /// item has no audible group). Dead on Apple TV hardware for
        /// user picks; alive in the sim and for programmatic selects.
        var audioSelection: AudioChoice?
        /// TRACKS channel: the first ENABLED audio track of
        /// `playerItem.tracks` — nil when INDETERMINATE (no audio asset
        /// tracks — HLS — or no enabled track resolved yet). An
        /// indeterminate side is excluded from the capture diff.
        var audioTrack: AudioChoice?
        /// True when no (non-forced) legible option is selected.
        var legibleOff = true
        var legibleLanguage: String?
        var legibleCharacteristics: [String] = []
        /// Fingerprint of the selected legible option when it's UNTAGGED.
        var legibleFingerprint: TheaterTrackFingerprint?
        var rate: Float = 1.0
    }

    /// True when exactly ONE of the item's audio tracks carries this base
    /// language — i.e. the language alone identifies the track.
    private static func isUnambiguous(_ tag: String, in tracks: [AudioTrackInfo]) -> Bool {
        let base = baseLanguage(of: tag)
        return tracks.filter { $0.languageTag.map { baseLanguage(of: $0) } == base }.count == 1
    }

    private func snapshot(of playerItem: AVPlayerItem, player: AVPlayer) -> Snapshot {
        var snap = Snapshot()
        // AUDIO, selection channel.
        if let group = audibleGroup, let option = selectedOption(in: group, of: playerItem) {
            var choice = AudioChoice()
            if let tag = Self.languageTag(of: option) {
                choice.language = tag
                choice.characteristics = Self.characteristics(of: option, interest: Self.audioInterest)
            } else {
                var fingerprint = Self.fingerprint(of: option, in: group)
                // Enrich with the corresponding asset track's stable id when
                // the group's options correspond 1:1 to the audio tracks.
                if let index = fingerprint?.groupOptionIndex,
                   audioTracks.count == group.options.count,
                   audioTracks.indices.contains(index) {
                    fingerprint?.trackID = audioTracks[index].trackID
                }
                choice.fingerprint = fingerprint
            }
            snap.audioSelection = choice
        }
        // AUDIO, tracks channel (nil = indeterminate, excluded from diffs).
        if !audioTracks.isEmpty, let index = enabledAudioTrackIndex(of: playerItem) {
            let info = audioTracks[index]
            var choice = AudioChoice()
            // Language identifies the track ONLY when it's unambiguous. A
            // stereo/5.1 pair both tagged "en" (renders as bare numbers in
            // the tvOS menu) produced IDENTICAL language-only choices for
            // different physical tracks — the user's #2→#1 pick diffed as
            // "no change" and was never captured, and a stored language
            // could never re-select the right one anyway. Ambiguous (or
            // untagged) tracks are identified by positional fingerprint.
            if let tag = info.languageTag, Self.isUnambiguous(tag, in: audioTracks) {
                choice.language = tag
                choice.characteristics = Self.audioInterest.map(\.rawValue)
                    .filter(info.characteristics.contains).sorted()
            } else {
                choice.fingerprint = TheaterTrackFingerprint(
                    groupOptionIndex: index,
                    optionDisplayName: info.displayName,
                    groupOptionCount: audioTracks.count,
                    mediaCharacteristics: info.characteristics,
                    trackID: info.trackID)
            }
            snap.audioTrack = choice
        }
        if let group = legibleGroup, let option = selectedOption(in: group, of: playerItem),
           !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
            snap.legibleOff = false
            if let tag = Self.languageTag(of: option) {
                snap.legibleLanguage = tag
                snap.legibleCharacteristics = Self.characteristics(of: option, interest: Self.legibleInterest)
            } else {
                snap.legibleFingerprint = Self.fingerprint(of: option, in: group)
            }
        }
        snap.rate = player.defaultRate > 0 ? player.defaultRate : 1.0
        return snap
    }

    /// Merge only the fields the user actually CHANGED (differ from the
    /// post-apply baseline) into the stored record. Unchanged fields keep
    /// their stored values, so a fallback audio track or a default-off
    /// subtitle state never clobbers a real preference when the user tweaks
    /// something else. Returns nil when nothing persistable changed.
    static func updatedPreferences(stored: TheaterPlaybackPreferences?,
                                   baseline: Snapshot, current: Snapshot) -> TheaterPlaybackPreferences? {
        var preferences = stored ?? TheaterPlaybackPreferences()
        var changed = false

        // Audio: each channel diffs against ITS OWN baseline (a channel that
        // is dead on this platform simply never moves). Tracks channel only
        // diffs when determinate on BOTH sides; it wins when both moved.
        let trackChanged = baseline.audioTrack != nil && current.audioTrack != nil
            && current.audioTrack != baseline.audioTrack
        let selectionChanged = current.audioSelection != baseline.audioSelection
        if let choice = trackChanged ? current.audioTrack
            : (selectionChanged ? current.audioSelection : nil) {
            if let language = choice.language {
                // Tagged choice — language is the stronger, cross-asset key;
                // it supersedes any previously stored fingerprint.
                preferences.audioLanguage = language
                preferences.audioCharacteristics = choice.characteristics
                preferences.audioFingerprint = nil
                changed = true
            } else if let fingerprint = choice.fingerprint {
                // Untagged choice — persist the fingerprint so the SAME
                // positional track is re-selected on later items.
                preferences.audioLanguage = nil
                preferences.audioCharacteristics = []
                preferences.audioFingerprint = fingerprint
                changed = true
            }
        }

        if current.legibleOff != baseline.legibleOff
            || current.legibleLanguage != baseline.legibleLanguage
            || current.legibleCharacteristics != baseline.legibleCharacteristics
            || current.legibleFingerprint != baseline.legibleFingerprint {
            if current.legibleOff {
                preferences.legibleOff = true
                preferences.legibleLanguage = nil
                preferences.legibleCharacteristics = []
                preferences.legibleFingerprint = nil
                changed = true
            } else if let language = current.legibleLanguage {
                preferences.legibleOff = false
                preferences.legibleLanguage = language
                preferences.legibleCharacteristics = current.legibleCharacteristics
                preferences.legibleFingerprint = nil
                changed = true
            } else if let fingerprint = current.legibleFingerprint {
                preferences.legibleOff = false
                preferences.legibleLanguage = nil
                preferences.legibleCharacteristics = []
                preferences.legibleFingerprint = fingerprint
                changed = true
            }
        }

        if current.rate > 0, abs(current.rate - baseline.rate) > 0.001 {
            preferences.rate = current.rate
            changed = true
        }

        return changed ? preferences : nil
    }

    // MARK: - Option matching

    /// Best option for a stored language + characteristics: exact language-tag
    /// match first, then base-language prefix ("en" ↔ "en-US"); within the
    /// language pool, prefer the option whose accessibility characteristics
    /// (AD / SDH) equal the stored ones. Forced-only tracks never match.
    /// nil ⇒ this item doesn't carry the language — caller leaves the default.
    static func bestOption(in group: AVMediaSelectionGroup, language: String,
                           characteristics: [String],
                           interest: [AVMediaCharacteristic]) -> AVMediaSelectionOption? {
        let wanted = normalizedTag(language)
        let wantedBase = baseLanguage(of: wanted)
        let candidates = group.options.filter {
            !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
        }

        let exact = candidates.filter { Self.languageTag(of: $0) == wanted }
        let pool: [AVMediaSelectionOption]
        if exact.isEmpty {
            pool = candidates.filter { option in
                guard let tag = Self.languageTag(of: option) else { return false }
                return baseLanguage(of: tag) == wantedBase
            }
        } else {
            pool = exact
        }
        guard !pool.isEmpty else { return nil }

        let wantedCharacteristics = Set(characteristics)
        if let match = pool.first(where: {
            Set(Self.characteristics(of: $0, interest: interest)) == wantedCharacteristics
        }) {
            return match
        }
        return pool.first
    }

    /// Normalized (lowercased, "-"-separated) language tag of an option, or
    /// nil for UNTAGGED tracks — no tag at all, or the ISO "undetermined"
    /// placeholder ("und") muxers stamp on unlabelled streams. Untagged
    /// tracks are handled by fingerprint, never by language.
    private static func languageTag(of option: AVMediaSelectionOption) -> String? {
        guard let tag = option.extendedLanguageTag ?? option.locale?.identifier else { return nil }
        let normalized = normalizedTag(tag)
        guard !normalized.isEmpty, baseLanguage(of: normalized) != "und" else { return nil }
        return normalized
    }

    private static func normalizedTag(_ tag: String) -> String {
        tag.lowercased().replacingOccurrences(of: "_", with: "-")
    }

    private static func baseLanguage(of tag: String) -> String {
        tag.split(separator: "-").first.map(String.init) ?? tag
    }

    /// The subset of `interest` characteristics an option carries, as sorted
    /// raw values (stable for persistence + comparison).
    private static func characteristics(of option: AVMediaSelectionOption,
                                        interest: [AVMediaCharacteristic]) -> [String] {
        interest.filter { option.hasMediaCharacteristic($0) }.map(\.rawValue).sorted()
    }

    private static func statusLabel(_ status: AVPlayerItem.Status) -> String {
        switch status {
        case .readyToPlay: return "ready"
        case .failed: return "failed"
        default: return "unknown"
        }
    }
}


/// The player plays a composition holding only an item's video and audio,
/// so it never reads the subtitle track (a subtitle track stored far from
/// the video in the file makes the player re-read and shrink its buffer to
/// a few seconds), and the app draws the subtitles. A composition has no
/// selection groups, so the original asset's groups live here, and the
/// subtitle pick with them.
@MainActor
final class TheaterDetachedSelection {
    let audible: AVMediaSelectionGroup?
    let legible: AVMediaSelectionGroup?
    private(set) var subtitle: AVMediaSelectionOption?
    /// Called after every subtitle pick.
    var onSubtitleChange: (() -> Void)?

    init(audible: AVMediaSelectionGroup?, legible: AVMediaSelectionGroup?,
         subtitle: AVMediaSelectionOption? = nil) {
        self.audible = audible
        self.legible = legible
        self.subtitle = subtitle
    }

    func selectSubtitle(_ option: AVMediaSelectionOption?) {
        guard option != subtitle else { return }
        subtitle = option
        onSubtitleChange?()
    }
}
