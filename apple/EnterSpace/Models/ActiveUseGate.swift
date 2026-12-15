//
//  ActiveUseGate.swift
//  Enter Space
//
//  Pauses the app's memory-HEAVY background passes while the user is
//  actively using a foreground media surface — playing a photo/video/audio
//  item in the in-app gallery, or browsing in the in-app web browser. Those
//  surfaces decode/render large media of their own; running the offline
//  mirror sync (rclone, ~1.5 GB), the watch transcode/encrypt pass, or the
//  Spotlight content-extraction crawl AT THE SAME TIME stacks their
//  footprints and risks the per-process jetsam limit (the same OOM class
//  BackgroundWorkGate / BackgroundMemory guard against).
//
//  This is a SOFTER, foreground-driven companion to BackgroundWorkGate: it
//  doesn't serialize the heavy passes against each other, it just keeps them
//  from STARTING (or, for a freshly-scheduled pass, defers it) while the user
//  is looking at media. When the user dismisses the surface and the gate goes
//  inactive, the deferred work is re-triggered — nothing is blocked forever.
//
//  Usage from a foreground surface (ref-counted, so nesting is safe):
//      .onAppear  { ActiveUseGate.shared.begin() }
//      .onDisappear { ActiveUseGate.shared.end() }
//

import Foundation
import Combine

extension Notification.Name {
    /// Posted (on the main thread) whenever ActiveUseGate.isActive changes.
    /// Heavy passes that can't easily observe the @MainActor @Published value
    /// (e.g. the NSObject Spotlight manager) listen for this to resume deferred
    /// work when the gate goes inactive.
    static let esActiveUseChanged = Notification.Name("EnterSpaceActiveUseChanged")
}

/// Foreground-activity ref count. `isActive` is true whenever at least one
/// media/browser surface has called `begin()` without a matching `end()`.
/// MainActor-isolated: the only callers are SwiftUI lifecycle hooks (main)
/// and the heavy managers, which are themselves @MainActor.
@MainActor
final class ActiveUseGate: ObservableObject {
    static let shared = ActiveUseGate()

    /// True while the user is actively using a foreground media/browser
    /// surface. Heavy background passes check this and skip/defer.
    @Published private(set) var isActive: Bool = false

    /// Ref count of outstanding `begin()` calls. Ref-counted (not a bool) so
    /// overlapping surfaces — e.g. a gallery opened over the browser, or two
    /// quick onAppear/onDisappear transitions — don't prematurely clear the
    /// gate while another surface is still up.
    private var count = 0

    /// Thread-safe mirror of `isActive` so NON-MainActor heavy passes (the
    /// Spotlight crawl, which runs on a utility Task) can read the gate without
    /// hopping to the main actor. Kept in lockstep with `isActive`.
    nonisolated private static let snapshotLock = NSLock()
    nonisolated(unsafe) private static var _activeSnapshot = false

    /// Non-isolated snapshot of `isActive`, safe to read from any thread/actor.
    nonisolated static var isActiveSnapshot: Bool {
        snapshotLock.lock(); defer { snapshotLock.unlock() }
        return _activeSnapshot
    }

    private init() {}

    private func setActive(_ active: Bool) {
        isActive = active
        Self.snapshotLock.lock()
        Self._activeSnapshot = active
        Self.snapshotLock.unlock()
        NotificationCenter.default.post(name: .esActiveUseChanged, object: nil)
    }

    /// One foreground media/browser surface became active.
    func begin() {
        count += 1
        if count == 1 { setActive(true) }
    }

    /// A foreground surface went away. Clears the gate (and resumes deferred
    /// work via the `isActive` flip observers) when the last one closes.
    func end() {
        guard count > 0 else { return }
        count -= 1
        if count == 0 { setActive(false) }
    }
}
