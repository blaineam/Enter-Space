//
//  ESAppGroup.swift
//  EnterSpaceShared
//
//  ONE definition of the App Group identifier for the app and its shared code.
//
//  Why this exists
//  ---------------
//  The App Group container is where `rclone.conf`, its `.gen` sidecar, the
//  bookmark store, the media index and every other cross-process artifact
//  live. It is therefore also the single most effective *isolation boundary*
//  available: a build signed for a different group physically cannot read or
//  rewrite the production config, because `containerURL(forSecurityApplication
//  GroupIdentifier:)` returns nil for a group the entitlement does not grant.
//
//  `ES_FSKIT_TEST` builds an intentionally throwaway variant of Enter Space
//  used to exercise the FSKit filesystem module end-to-end (see docs/FSKIT.md
//  §5). That variant carries its own bundle identifier, its own display name
//  and — critically — its own App Group, so a debug build can be launched and
//  a real volume mounted without any possibility of touching the user's real
//  remotes. The flag is set only by `Scripts/build-fskit-test-variant.sh`;
//  no shipping configuration defines it.
//
//  Target coverage: this file lives in `EnterSpaceShared/`, which is a
//  synchronized folder of the `EnterSpace` and `EnterSpaceTV` targets, and is
//  added by membership exception to `EnterSpaceFiles` and `EnterSpaceFilesUI` —
//  so the File Provider code uses `ESAppGroup.id` too. (It used to hard-code the
//  production group, which made the test variant's File Provider reach for the
//  PRODUCTION container: never write the literal there again.) Targets without
//  this file (EnterSpaceFSKit, EnterSpaceWidgets, EnterSpaceWatch*) each gate
//  their own literal the same way; grep for `ES_FSKIT_TEST` to find them. Do not add a
//  second definition of this symbol to `EnterSpaceWidgetsShared/` or
//  `WatchSyncKit/` — those folders are ALSO members of the `EnterSpace`
//  target and would collide with this one.
//

import Foundation

public enum ESAppGroup {
    /// The App Group container identifier this build is entitled to.
    ///
    /// Must stay in lockstep with the `com.apple.security.application-groups`
    /// array of every entitlements file used by the corresponding build.
    // nonisolated: pure constant, callable from actors/background work under
    // SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor builds (tvOS).
    #if ES_FSKIT_TEST
    nonisolated public static let id = "group.com.blainemiller.ReSpace.fskittest"
    #else
    nonisolated public static let id = "group.com.blainemiller.ReSpace"
    #endif

    /// True when this is the disposable FSKit test variant. Used to disable
    /// launch-time behaviour that writes to remote storage — see
    /// `ESTestGuards` call sites.
    #if ES_FSKIT_TEST
    public static let isFSKitTestVariant = true
    #else
    public static let isFSKitTestVariant = false
    #endif
}

/// How the main app publishes the live `vfsbridge` address to the FSKit module.
///
/// The module cannot read `UserDefaults(suiteName:)` — cfprefsd rejects an App
/// Group suite inside an FSKit module extension ("Using kCFPreferencesAnyUser
/// with a container is only allowed for System Containers"). Reading a plain
/// file out of the App Group container does work, so the address is written
/// there as well. `EnterSpaceFSKit/BridgeClient.swift` must use the same name.
///
/// The bridge serves nothing to a connection that cannot prove it holds the
/// running bridge's secret, so the secret is published beside the address. The
/// App Group container is what keeps it from other processes: it goes nowhere
/// else, `UserDefaults` and logs included.
public enum BridgeAddrPublication {
    public static let fileName = "fskit-bridge-addr"
    public static let keyFileName = "fskit-bridge-key"

    nonisolated public struct MissingSecret: LocalizedError {
        public var errorDescription: String? { "the bridge has no secret to publish" }
    }

    /// Publish the running bridge into `directory`. The secret is written
    /// first, so an address the module can read already has its secret.
    nonisolated public static func publish(address: String, secret: String, in directory: URL) throws {
        guard !secret.isEmpty else { throw MissingSecret() }
        let keyURL = directory.appendingPathComponent(keyFileName)
        try secret.write(to: keyURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        try address.write(to: directory.appendingPathComponent(fileName), atomically: true, encoding: .utf8)
    }

    /// Remove both files, the address first.
    nonisolated public static func remove(from directory: URL) {
        for name in [fileName, keyFileName] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
