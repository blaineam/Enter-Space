//
//  WatchSyncStatusText.swift
//  WatchSyncKit
//
//  PURE plain-language mapping for the WCSession sync state (PRIORITY 5).
//  The everyday watch UI must NOT show raw WCSession jargon ("activated,
//  reachable, 2 pending, 3 received"); that technical detail belongs in the
//  gesture-activated diagnostic only. This maps the raw inputs to a short
//  human phrase ("Synced", "Sending to Watch…", "Waiting for Watch") so the
//  UI and the unit tests share one source of truth.
//

import Foundation

public enum WatchSyncStatusText {

    /// The everyday plain-language status, or nil when there is nothing
    /// worth telling the user (steady state with no transfers in flight ⇒
    /// the line can be hidden entirely).
    ///
    /// - Parameters:
    ///   - supported:  WCSession.isSupported()
    ///   - activated:  activationState == .activated
    ///   - reachable:  session.isReachable (phone app in foreground)
    ///   - pending:    outstandingFileTransfers.count
    ///   - received:   files received this session
    public static func friendly(
        supported: Bool,
        activated: Bool,
        reachable: Bool,
        pending: Int,
        received: Int
    ) -> String? {
        guard supported else { return nil }
        // PRIORITY (886): the steady "Synced" line was noise — the user wants
        // the banner to say NOTHING when there's nothing happening, and a
        // human phrase ONLY while a sync is actively in flight. So we surface a
        // status ONLY for the two genuinely-in-progress states (connecting, or
        // files actively transferring) and return nil for every settled state
        // ("Synced", idle, waiting-with-nothing — the empty-state banner on the
        // Home screen covers the no-media case).
        if !activated { return "Connecting…" }
        if pending > 0 {
            return pending == 1 ? "Sending to Watch…" : "Sending \(pending) to Watch…"
        }
        return nil
    }
}
