//
//  WatchHiddenGate.swift
//  WatchSyncKit
//
//  PURE, testable gating for hidden-remote-sourced media on the watch.
//  The watch UI excludes `hidden == true` entries by default and only
//  surfaces them after a correct passcode reveals them for the foreground
//  session. This file centralizes the three decisions so the UI and the
//  unit tests share one source of truth (PRIORITY 2):
//
//    1. visibleEntries(_:revealed:) — which manifest entries the UI may show.
//    2. hasHiddenEntries(_:)        — is there anything to reveal at all.
//    3. RevealState                 — a small value modelling the
//       reveal/lock transitions (reveal after a correct passcode, lock to
//       re-conceal on demand, conceal on background / relaunch).
//
//  Nothing here performs I/O or touches the Keychain; the passcode hash is
//  verified elsewhere (WatchHiddenPasscodeHash). This stays a pure value
//  layer so it is exhaustively unit-tested off-device.
//

import Foundation

public enum WatchHiddenGate {

    /// Manifest entries the UI may show. When `revealed` is false (the default
    /// session state), entries flagged `hidden` are excluded. A correct custom
    /// passcode flips `revealed` true for the foreground session only.
    public static func visibleEntries(
        _ entries: [WatchManifestEntry], revealed: Bool
    ) -> [WatchManifestEntry] {
        revealed ? entries : entries.filter { !$0.hidden }
    }

    /// True when the entries carry at least one hidden item — gates the reveal
    /// affordance so the passcode pad only matters when there is actually
    /// something hidden to reveal.
    public static func hasHiddenEntries(_ entries: [WatchManifestEntry]) -> Bool {
        entries.contains { $0.hidden }
    }

    // MARK: - Affordance visibility (PRIORITY 3)

    /// Whether the Privacy / passcode-management menu should be visible.
    /// Shown ONLY when (a) NO passcode is configured yet (so the user can set
    /// one) OR (b) hidden content is currently unlocked. A locked, already-
    /// configured watch shows NO passcode UI at all.
    public static func showPrivacyMenu(passcodeConfigured: Bool, revealed: Bool) -> Bool {
        !passcodeConfigured || revealed
    }

    /// Whether a top-level "Reveal Hidden Items" unlock affordance should be
    /// offered: there IS hidden content, a passcode is set, and we're locked.
    /// (When no passcode is set, the Privacy menu handles "set one first".)
    public static func showUnlockAffordance(
        hasHidden: Bool, passcodeConfigured: Bool, revealed: Bool
    ) -> Bool {
        hasHidden && passcodeConfigured && !revealed
    }
}

/// PURE favorites logic (Group E). The watch can favorite INDIVIDUAL items
/// locally; the effective favorite state is the phone-tagged manifest flag OR a
/// watch-local favorite. Kept pure so the merge + toggle are unit-testable off
/// the watchOS @MainActor store.
public enum WatchFavorites {

    /// Effective favorite: phone-tagged manifest favorite OR a watch-local one.
    public static func isFavorite(
        entry: WatchManifestEntry, watchFavoriteIDs: Set<String>
    ) -> Bool {
        entry.isFavorite || watchFavoriteIDs.contains(entry.id)
    }

    /// Toggle the WATCH-LOCAL favorite set for `id`, returning the new set.
    public static func toggled(_ ids: Set<String>, id: String) -> Set<String> {
        var next = ids
        if next.contains(id) { next.remove(id) } else { next.insert(id) }
        return next
    }

    /// Filter `entries` to the effective favorites (phone OR watch-local).
    public static func filter(
        _ entries: [WatchManifestEntry], watchFavoriteIDs: Set<String>
    ) -> [WatchManifestEntry] {
        entries.filter { isFavorite(entry: $0, watchFavoriteIDs: watchFavoriteIDs) }
    }
}

/// Session-only reveal state for hidden media. Models the transitions as a
/// pure value so reveal → lock → conceal can be exhaustively tested without
/// the watchOS runtime. The watch's `WatchHiddenReveal` wraps this.
public struct WatchRevealState: Equatable {

    /// True only while the current foreground session is revealed.
    public private(set) var isRevealed: Bool

    public init(isRevealed: Bool = false) {
        self.isRevealed = isRevealed
    }

    /// A correct passcode reveals hidden items for the session.
    public mutating func reveal() { isRevealed = true }

    /// Explicit user LOCK — re-conceal on demand while still in the
    /// foreground (PRIORITY 2: the Lock control), in addition to the
    /// automatic conceal on background / relaunch.
    public mutating func lock() { isRevealed = false }

    /// Re-hide when the app leaves the foreground / relaunches. Identical
    /// effect to `lock()`; named separately so call sites read clearly.
    public mutating func conceal() { isRevealed = false }
}
