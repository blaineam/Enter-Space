//
//  ESMountRoute.swift
//  EnterSpaceShared
//
//  The one table that says which process performs a Finder-visible mount.
//
//  Two kinds of volume exist on macOS, and they are mounted by different
//  mechanisms that are easy to conflate because they used to share a process:
//
//    • THE FSKIT VOLUME — `/Volumes/Enter Space`, backed by the EnterSpaceFSKit
//      module talking to the in-app vfsbridge. macOS 27 added
//      `FSClient.mountSingleVolume`, so a sandboxed app entitled with
//      `com.apple.developer.fskit.mount` mounts its own module directly. On
//      macOS 26 and earlier there is no such API and the only way to invoke a
//      module is `/sbin/mount -F`, which the sandbox forbids — hence the
//      unsandboxed EnterSpaceMount helper.
//
//    • A SERVE VOLUME — a running WebDAV/FTP serve mounted through NetFS, or an
//      NFS serve through `mount_nfs`. Neither is an FSKit module, so the 27 API
//      does not apply and never will; these need the helper on every macOS.
//
//  This file exists so that decision is made in exactly one place, with the OS
//  check as an INPUT rather than something each call site re-derives. The FSKit
//  volume must not touch the helper on macOS 27 at all — not as a fallback and
//  not as an unmount route — because the helper is an optional download that
//  most users do not have, and "app-direct failed, using helper" turned a
//  signing or consent problem into a silent non-mount for everyone without it.
//  Serve mounts are unaffected: the helper stays, optional, and is contacted
//  only when a serve asks to be mounted (`ServeManager.helperAvailable(for:)`).
//
//  Pinned by EnterSpaceTests/ESMountRouteTests.swift.
//

import Foundation

/// Which process performs a mount.
///
/// `nonisolated`: a pure table, read from the main actor and from
/// `nonisolated` ServeManager entry points alike (and the tvOS target builds
/// EnterSpaceShared under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`).
nonisolated public enum ESMountRoute: Equatable, Sendable {
    /// The app itself, through `FSClient.mountSingleVolume` (macOS 27+). No
    /// helper is contacted, launched or required.
    case appDirect
    /// The unsandboxed EnterSpaceMount helper app.
    case helper

    /// The volumes Enter Space can present.
    nonisolated public enum Volume: Equatable, Sendable {
        /// The aggregate FSKit volume served by the in-app vfsbridge.
        case fskit
        /// A Finder volume for a running serve.
        case serve(ServeType)
    }

    /// Whether the running system exposes the macOS 27 app-direct mount API.
    ///
    /// Availability, not entitlement: a build signed without
    /// `com.apple.developer.fskit.mount` still routes app-direct on 27 and
    /// reports the entitlement failure as the mount error, which is the honest
    /// outcome — see `FSKitDirectMount.mount`.
    public static var appDirectMountAvailable: Bool {
        #if os(macOS)
        if #available(macOS 27.0, *) { return true }
        return false
        #else
        return false
        #endif
    }

    /// The decision.
    ///
    /// - Parameters:
    ///   - volume: what is being mounted.
    ///   - appDirectMountAvailable: injected by tests; production callers take
    ///     the default, which is the live answer for this system.
    public static func route(for volume: Volume,
                             appDirectMountAvailable: Bool = Self.appDirectMountAvailable) -> ESMountRoute {
        switch volume {
        case .fskit:
            return appDirectMountAvailable ? .appDirect : .helper
        case .serve:
            // NetFS / mount_nfs, not an FSKit module: the 27 API does not
            // cover it, on any macOS.
            return .helper
        }
    }
}
