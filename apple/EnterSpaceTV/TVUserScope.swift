//
//  TVUserScope.swift
//  EnterSpaceTV
//
//  The tvOS app runs as the CURRENT Apple TV user (entitlement
//  `com.apple.developer.user-management` = `runs-as-current-user`), so
//  UserDefaults, Keychain and iCloud follow whoever is selected on the TV.
//  Apple does not document whether the App Group container (where the
//  plaintext rclone.conf working copy lives) is also per user. If it were
//  shared, the config reconcile — which unions same-generation sources —
//  could adopt user A's remotes into user B's iCloud.
//
//  `TVUserManager.currentUserIdentifier` can't tell users apart (deprecated
//  in tvOS 16, get-current-user unsupported), so identity is a random token
//  kept in `UserDefaults.standard`, which IS per user. The same token is
//  stamped next to the on-disk config. At launch the two must match or the
//  on-disk working state is wiped and re-stamped. The working copy is always
//  rebuildable from that user's own KVS + Keychain, so the wipe loses nothing.
//

import Foundation

nonisolated enum TVUserScope {

    /// What to do with on-disk working state at launch.
    enum Decision: Equatable, Sendable {
        case keep
        /// Wipe, then stamp a fresh token for the current user.
        case wipeAndStamp
    }

    /// Pure decision: keep only when the on-disk stamp equals this user's
    /// own token. A missing token or stamp (first launch of this build,
    /// purged Caches, or a different user) means the owner is unknowable,
    /// so rebuild from iCloud.
    static func decide(stamp: String?, userToken: String?) -> Decision {
        guard let stamp, let userToken, stamp == userToken else { return .wipeAndStamp }
        return .keep
    }

    private static let stampName = ".tv-user-scope"
    private static let tokenKey = "TVUserScopeToken"

    /// Call once, at launch, before anything touches the rclone config.
    @discardableResult
    static func enforceAtLaunch(defaults: UserDefaults = .standard) -> Decision {
        guard let dir = RcloneWorkingConfig.directoryURL else { return .keep }
        let stampURL = dir.appendingPathComponent(stampName)
        let stamp = try? String(contentsOf: stampURL, encoding: .utf8)
        let decision = decide(stamp: stamp, userToken: defaults.string(forKey: tokenKey))
        if decision == .wipeAndStamp {
            wipe(dir)
            let token = UUID().uuidString
            defaults.set(token, forKey: tokenKey)
            try? token.write(to: stampURL, atomically: true, encoding: .utf8)
        }
        return decision
    }

    private static func wipe(_ dir: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
        // Legacy group-root copy: read-only on real hardware, so this is
        // best-effort (simulator / older installs only).
        for url in [RcloneWorkingConfig.legacyRootConfURL, RcloneWorkingConfig.legacyRootGenURL] {
            if let url { try? fm.removeItem(at: url) }
        }
    }
}
