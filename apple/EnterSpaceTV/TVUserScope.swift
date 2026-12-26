//
//  TVUserScope.swift
//  EnterSpaceTV
//
//  The tvOS app runs as the CURRENT Apple TV user (entitlement
//  `com.apple.developer.user-management` = `runs-as-current-user`), so
//  UserDefaults, Keychain and iCloud follow whoever is selected on the TV.
//  Apple does not document whether the app's Caches (where the rclone.conf
//  copies and the libraries live) are also per user. If they were shared, the
//  config reconcile — which unions same-generation sources — could adopt user
//  A's remotes into user B's iCloud.
//
//  `TVUserManager.currentUserIdentifier` can't tell users apart (deprecated
//  in tvOS 16, get-current-user unsupported), so identity is a random token
//  kept in `UserDefaults.standard`, which IS per user. The same token is
//  stamped next to the working copy. At launch the two must match or the
//  on-disk working state is wiped and re-stamped, along with the server's
//  rclone.conf and every folder holding the user's content. The config is
//  always rebuildable from that user's own KVS + Keychain, and the libraries
//  from the remotes; recent watch records stay in that user's defaults and
//  iCloud. The certificate and the logs are not user-specific and stay.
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
        let dir = RcloneWorkingConfig.directoryURL
        let stampURL = dir?.appendingPathComponent(stampName)
        let stamp = stampURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        let decision = decide(stamp: stamp, userToken: defaults.string(forKey: tokenKey))
        if decision == .wipeAndStamp {
            // No stamp says nothing about another user: it is also the first
            // launch after an update that moved the working copy. The music
            // index holds play counts that may exist nowhere else, so only a
            // stamp that names someone else removes it.
            wipe(dir, keepingMusicIndex: stamp == nil)
            let token = UUID().uuidString
            defaults.set(token, forKey: tokenKey)
            var persisted = false
            if let stampURL {
                try? token.write(to: stampURL, atomically: true, encoding: .utf8)
                persisted = (try? String(contentsOf: stampURL, encoding: .utf8)) == token
            }
            if !persisted {
                tvEvidenceLog("[TVUserScope] stamp not persisted workingFolder=\(dir == nil ? 0 : 1) "
                    + "tokenKept=\(defaults.string(forKey: tokenKey) == token ? 1 : 0)")
            }
        }
        return decision
    }

    /// Everything outside the working-copy folder that holds one user's
    /// content. All of it sits in the app's own Caches, and Apple does not say
    /// that is per user.
    static var otherUserCopies: [URL] {
        #if DEBUG
        // A test that moved the working copy only touches what it also moved.
        if RcloneWorkingConfig.testDirectory != nil {
            return [Rclone.testConfigPath, TheaterBlobStore.testDirectory].compactMap { $0 }
        }
        #endif
        return [TVStorage.cachesDirectory.appendingPathComponent("rclone.conf"),
                TheaterBlobStore.rootURL]
            + TVStorage.Folder.allCases.filter(\.holdsUserContent).map(TVStorage.url)
    }

    private static func wipe(_ dir: URL?, keepingMusicIndex: Bool) {
        let fm = FileManager.default
        let kept = keepingMusicIndex ? TVStorage.url(.musicIndex) : nil
        for url in otherUserCopies where url != kept { try? fm.removeItem(at: url) }
        // Contents only, and never of Caches itself: the logs live there.
        if let dir, dir.standardizedFileURL.path != TVStorage.cachesDirectory.standardizedFileURL.path {
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
        // Legacy group-root copy: read-only on real hardware, so this is
        // best-effort (simulator / older installs only).
        for url in [RcloneWorkingConfig.legacyRootConfURL, RcloneWorkingConfig.legacyRootGenURL] {
            if let url { try? fm.removeItem(at: url) }
        }
    }
}
