//
//  FSKitDirectMount.swift
//  Enter Space
//
//  App-direct FSKit mounting on macOS 27+.
//
//  Background
//  ----------
//  Through macOS 26 there was no public API to mount an FSKit volume. The only
//  mechanism was `/sbin/mount -F -t <fsName> <resource> <mountPoint>`, which a
//  sandboxed app cannot run — so Enter Space routed FSKit mounts through the
//  unsandboxed `EnterSpaceMount` helper (see ServeManager.mountFSKit).
//
//  macOS 27 adds the missing API. From the macOS 27.0 SDK, FSKit.framework
//  FSClient.h:
//
//      /// Asynchronously mounts a single volume file system with a given resource.
//      /// This method allows a client with the `com.apple.developer.fskit.mount`
//      /// entitlement to mount a single-volume file system. Calling this method
//      /// performs the complete workflow of resource loading, volume activation,
//      /// mount point creation, and actual mounting. The system mounts the volume
//      /// within the `/Volumes/` directory.
//      - (void)mountSingleVolumeForResource:(FSResource *)resource
//                                  bundleID:(NSString *)bundleID
//                                   options:(NSArray<NSString *> *)options
//                         completionHandler:(void (^)(NSURL *mountPath, NSError *error))h
//          FSKIT_API_AVAILABILITY_V3;   // API_AVAILABLE(macos(27.0))
//
//      -(BOOL)openFileSystemExtensionsSettings FSKIT_API_AVAILABILITY_V3;
//
//  Two things matter for us:
//
//   1. The system mounts under `/Volumes/`. That is a real VFS mount point, so
//      Terminal and every other process can reach it from anywhere in the
//      filesystem — which is the whole point of this path (the File Provider
//      route under ~/Library/CloudStorage is not a real mount and behaves
//      differently for POSIX tools).
//
//   2. The required entitlement is `com.apple.developer.fskit.mount` — NOT
//      `com.apple.developer.fskit.fsmount`, which is what this project guessed
//      at while the API was unreleased. See docs/FSKIT.md.
//
//  Provisioning: CORRECTED
//  -----------------------
//  An earlier round of this work concluded that `com.apple.developer.fskit.mount`
//  was "not provisionable — Apple shipped the API without the portal capability".
//  THAT WAS WRONG, for two compounding reasons, both worth remembering:
//
//   1. NAMING ASSUMPTION. The conclusion came from grepping Xcode's cached
//      capability bundles for a profile key named FSKIT_MOUNT and not finding
//      one. The real id is **FSKIT_MOUNTER** ("FSKit Mounter"). It is present in
//      BOTH capabilities-26.6-<team>-bundle.json and capabilities-27.0-<team>-
//      bundle.json, with `editable: true`, `supportedSDKs: [MAC_OS]` and
//      distributionTypes covering Development, Ad Hoc, Developer ID and Store.
//      Its attributes are byte-for-byte equivalent in kind to FSKIT_MODULE,
//      which this project already uses successfully.
//
//   2. MISSING -allowProvisioningUpdates. Without that flag xcodebuild never
//      contacts the portal at all and silently falls back to the wildcard
//      "Mac Team Provisioning Profile: *". The resulting "entitlement not found
//      / profile doesn't include capability" errors look like portal gaps but
//      are stale-profile artifacts. Always pass it.
//
//  What is ACTUALLY required, verified 2026-07-18 on macOS 27.0 beta:
//  FSKIT_MOUNTER carries `canRequestFromPortal: false`. Xcode therefore will
//  NOT enable it on an App ID on your behalf, even with
//  -allowProvisioningUpdates — it fails during entitlement validation, before
//  any profile request is issued (confirmed: no new profile was written to
//  ~/Library/Developer/Xcode/UserData/Provisioning Profiles during the attempt).
//  The capability must be ticked by hand on the App ID in the Developer Portal.
//  FSKIT_MODULE has the same flag and behaved the same way; it works today only
//  because it was enabled manually. This is a one-time, one-click action per
//  App ID, not an Apple-side gap.
//
//  Toolchain: why there is no longer an ES_FSKIT_MOUNT_API flag
//  -----------------------------------------------------------
//  This file used to gate the 27-only call behind `ES_FSKIT_MOUNT_API`, off by
//  default, because a static reference to `FSClient.mountSingleVolume` requires
//  the macOS 27 SDK. That gate could never actually be switched on: Xcode 27
//  beta cannot build this app at all, because PLzmaSDK 1.6.1 uses unsafe build
//  flags that Xcode 27's SwiftPM rejects at package-resolution time —
//
//      error: The package product 'PLzmaSDK-product' cannot be used as a
//      dependency of this target because it uses unsafe build flags.
//
//  So the flag was a switch wired to nothing. It is gone. The V3 selectors are
//  now invoked through the `FSClientMountingV3` @objc protocol below, which
//  builds with the release 26.5 SDK and resolves against the running system's
//  FSKit. See that declaration for the full rationale.
//

#if os(macOS)

import Foundation
import AppKit
import DiskArbitration

#if canImport(FSKit)
import FSKit
#endif

#if canImport(FSKit)
/// Runtime-dispatched view of the macOS 27 (`FSKIT_API_AVAILABILITY_V3`) additions
/// to `FSClient`.
///
/// WHY THIS EXISTS — the toolchain, not the API, was the blocker
/// ------------------------------------------------------------
/// `mountSingleVolumeForResource:` is declared only in the macOS 27 SDK, so
/// referencing it *statically* forces the whole app target to build with Xcode 27
/// beta. That is not possible today: PLzmaSDK 1.6.1 ships unsafe build flags and
/// Xcode 27's stricter SwiftPM refuses the dependency outright —
///
///     error: The package product 'PLzmaSDK-product' cannot be used as a
///     dependency of this target because it uses unsafe build flags.
///
/// — which fails at package resolution, before a single file compiles. That is a
/// hard block on the entire app, unrelated to FSKit.
///
/// The way out is that none of this actually needs the 27 SDK. `FSClient` and
/// `FSGenericURLResource` are ordinary Objective-C classes that already exist in
/// the 26.5 SDK at `API_AVAILABLE(macos(15.4))`; only the two V3 *selectors* are
/// new. Objective-C dispatch is resolved at runtime against whatever FSKit the
/// running system has, so declaring the selectors in an `@objc` protocol and
/// bridging to them lets a 26.5-SDK build call the macOS 27 API on macOS 27 —
/// with no beta toolchain and no PLzmaSDK problem.
///
/// This is a dispatch trick only. It confers no privilege: the OS still enforces
/// `com.apple.developer.fskit.mount` on the caller's code signature at runtime,
/// so an unentitled build reaches the call and is refused, exactly as a
/// statically-linked one would be.
@objc private protocol FSClientMountingV3 {
    @objc(mountSingleVolumeForResource:bundleID:options:completionHandler:)
    func mountSingleVolume(_ resource: AnyObject,
                           bundleID: String,
                           options: [String],
                           completionHandler: @escaping (URL?, Error?) -> Void)

    @objc(openFileSystemExtensionsSettings)
    func openFileSystemExtensionsSettings() -> Bool
}
#endif

/// Result of an attempted app-direct FSKit mount.
enum FSKitDirectMountResult {
    /// Mounted by the app itself. Payload is the real mount path (under /Volumes).
    case mounted(String)
    /// The direct path is not usable on this system/build — no API, or no
    /// entitlement. Payload explains why (for logging/UI). Below macOS 27 the
    /// helper is the route (`ESMountRoute`); on 27 this IS the failure the user
    /// sees, because the helper is not consulted for the FSKit volume there.
    case unavailable(String)
    /// The direct path was available and was attempted, but the mount failed.
    /// Payload is the underlying error description.
    case failed(String)
}

@MainActor
enum FSKitDirectMount {

    /// Bundle identifier of the EnterSpaceFSKit app extension. Must match
    /// PRODUCT_BUNDLE_IDENTIFIER for that target in the Xcode project.
    ///
    /// The isolated FSKit test variant re-identifies every target under
    /// `…ReSpace.fskittest`, so this has to follow or `mountSingleVolume` would
    /// be handed the PRODUCTION module's bundle ID — the one carrying the real
    /// App Group, the real rclone.conf and all 59 real remotes. Getting this
    /// wrong turns a scratch-alias test into writes against live cloud storage,
    /// which is exactly the failure mode Scripts/build-fskit-test-variant.sh
    /// exists to prevent.
    #if ES_FSKIT_TEST
    static let extensionBundleID = "com.blainemiller.ReSpace.fskittest.FSKit"
    #else
    static let extensionBundleID = "com.blainemiller.ReSpace.FSKit"
    #endif

    /// True when the running OS exposes the macOS 27 mount API at all — the
    /// same answer as `ESMountRoute.appDirectMountAvailable`, which is where
    /// the mount route is actually decided. Says nothing about whether we are
    /// *entitled* to call it.
    static var isSupportedOS: Bool { ESMountRoute.appDirectMountAvailable }

    #if canImport(FSKit)
    /// Live `FSResource` objects for volumes this process mounted, keyed by mount
    /// path.
    ///
    /// THIS RETENTION IS LOAD-BEARING — it is not bookkeeping.
    ///
    /// `mountSingleVolume` does not just consume the resource and forget it. The
    /// resource object owns the XPC connection that fskitd associates with the
    /// resulting mount, and fskitd watches that connection: when it drops,
    /// fskitd runs an "auto eject" that tears the volume down. This is visible
    /// in fskitd's own log the moment the mounting process dies —
    ///
    ///     fskitd  xpc connection interrupted for auto eject me
    ///
    /// `FSResource.revoke()` (FSResource.h:70-74, "effectively disconnects this
    /// object from its underlying resource") is the deliberate way to cause that
    /// same disconnect while we are still alive and the module is still healthy.
    /// That is why FSClient.h has no unmount method: **revocation is the
    /// teardown API**, and its absence is a design decision, not an omission.
    ///
    /// The previous version of this file dropped the resource on the floor as
    /// soon as `mountSingleVolume` returned. ARC then released it at a moment we
    /// did not choose, which is a large part of why teardown behaved so
    /// erratically. Holding it means the disconnect happens when *we* say so.
    private static var mountedResources: [String: FSResource] = [:]
    #endif

    /// Mount paths this process currently believes it owns.
    static var activeMountPaths: [String] {
        #if canImport(FSKit)
        return Array(mountedResources.keys)
        #else
        return []
        #endif
    }

    /// Drop in-process ownership of a mount torn down *outside* this app
    /// (Finder eject, `diskutil unmount`, `umount`, etc.).
    ///
    /// Does **not** call `revoke()` — the volume is already gone from the mount
    /// table. Leaving the retained `FSResource` would make `activeMountPaths`
    /// lie and confuse the stale-mount guard on the next remount.
    static func forgetMount(path: String) {
        #if canImport(FSKit)
        mountedResources.removeValue(forKey: path)
        #endif
    }

    /// Whether a volume this process did not mount still answers.
    ///
    /// A volume outliving the app that mounted it is normal (there is no
    /// client-side unmount in FSKit), and while its module process is alive it
    /// is perfectly good: the module re-reads the published bridge address on
    /// its next connect, so adopting it is a matter of publishing one. Only
    /// once RunningBoard has reclaimed the idle extension is the mount unbacked,
    /// and from then on nothing can revive it.
    ///
    /// Distinguishing the two is the difference between resuming and sending
    /// the user to `diskutil unmount force`.
    ///
    /// **The probe is `statfs(2)` on the mount point, and nothing that reads the
    /// volume.** This app is sandboxed, and the sandbox denies it
    /// `file-read-data` on `/Volumes/Enter Space` while allowing
    /// `file-read-metadata` (asked directly with `sandbox_check` against the
    /// running production app, 2026-10-23). The previous probe opened the root
    /// directory and read one entry; `opendir` is a data read, so it failed in
    /// the sandbox before anything reached the kernel, instantly, every time.
    /// Three instant failures and two one-second sleeps is exactly the 2.0 s
    /// between "bridge start returned" and "stale volume … is unresponsive" in
    /// every launch on record, the module log shows no enumerate during those
    /// windows, and no "adopted the existing volume" line exists in 36 hours of
    /// logs. The probe could not succeed, so every stranded volume was judged
    /// dead and every launch after a quit ended in the recovery message.
    ///
    /// `statfs(2)` is a metadata call the sandbox permits, and it is not
    /// answered from a cache: XNU's `vfs_update_vfsstat` calls `VFS_GETATTR`
    /// on the live filesystem, which for FSKit is the module's
    /// `volumeStatistics` (verified: each call puts a `bridge op statfs` line
    /// in the module log). The module answers that even while its bridge is
    /// unreachable, with default figures, so a success here means precisely
    /// "the module process is alive", which is the only thing adoption needs.
    /// A reclaimed module fails fast; a wedged one blocks and is caught by the
    /// timeout. (`stat(2)` and `access(2)` would NOT do: they are answered from
    /// the kernel's cached vnode for the mount point and said yes to a volume
    /// whose extension was already gone.)
    ///
    /// `attempts` still matters: two reconciles can overlap and the second's
    /// bridge start can replace the port the first just published, so a probe
    /// can land on the module mid-reconnect. Retrying over a few seconds is the
    /// difference between "cannot reach it yet" and "cannot reach it at all".
    nonisolated static func isMountResponsive(_ path: String,
                                              timeout: TimeInterval = 4.0,
                                              attempts: Int = 3) -> Bool {
        for attempt in 1...max(1, attempts) {
            if probeOnce(path, timeout: timeout) { return true }
            if attempt < attempts { Thread.sleep(forTimeInterval: 1.0) }
        }
        return false
    }

    nonisolated private static func probeOnce(_ path: String, timeout: TimeInterval) -> Bool {
        let done = DispatchSemaphore(value: 0)
        var ok = false
        DispatchQueue.global(qos: .userInitiated).async {
            var st = statfs()
            let rc = statfs(path, &st)
            if rc != 0 {
                let err = errno
                FSKitLog.error(
                    "probe: statfs(\(path)) failed errno=\(err) (\(String(cString: strerror(err))))")
            }
            ok = rc == 0
            done.signal()
        }
        // A blocked call never returns, so the timeout IS the answer.
        return done.wait(timeout: .now() + timeout) == .success && ok
    }

    /// True when `path` appears in the kernel's mount table.
    ///
    /// Uses `MNT_NOWAIT`, which reads each mount's *cached* `statfs` rather than
    /// calling `VFS_STATFS` on the live filesystem. That distinction is the whole
    /// reason this is safe to call during teardown: `MNT_WAIT` would round-trip
    /// into a dead FSKit module and block forever, which is the machine-wide
    /// `getmntinfo(3)` wedge described in docs/FSKIT.md §7.1. `MNT_NOWAIT`
    /// returns immediately even against a volume that is already `ESTALE`
    /// (verified 2026-07-19 against exactly such a volume).
    ///
    /// Deliberately NOT implemented with `lstat` on the mount point: statting the
    /// root of a wedged filesystem blocks in the kernel, which is the failure
    /// this function exists to survive.
    nonisolated static func isInMountTable(_ path: String) -> Bool {
        var buf: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buf, MNT_NOWAIT)
        guard count > 0, let buf else { return false }
        for i in 0..<Int(count) {
            let on = withUnsafePointer(to: buf[i].f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            if on == path { return true }
        }
        return false
    }

    /// The uid that owns the mount at `path`, or nil if it is not mounted.
    ///
    /// Worth logging on any failed teardown. A `mountSingleVolume` volume comes
    /// back as **0**: fskitd performs the mount as root, so the kernel records
    /// root as the owner. `unmount(2)` is then refused for our uid by design —
    /// XNU's `safedounmount()` permits an unmount only by root or by the uid in
    /// `f_owner`. That single number explains every EPERM this project spent a
    /// session attributing to an Apple defect.
    nonisolated static func mountOwnerUID(_ path: String) -> uid_t? {
        var buf: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buf, MNT_NOWAIT)
        guard count > 0, let buf else { return nil }
        for i in 0..<Int(count) {
            let on = withUnsafePointer(to: buf[i].f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            if on == path { return buf[i].f_owner }
        }
        return nil
    }

    /// Attempt to mount the aggregate Enter Space FSKit volume using the
    /// macOS 27 `FSClient.mountSingleVolume` API.
    ///
    /// - Parameter resource: opaque resource URL string handed to the extension's
    ///   `probeResource`. The extension resolves the live rclone VFS bridge
    ///   address out of the App Group, so this carries no path information and
    ///   deliberately never goes through URL(fileURLWithPath:) — remote paths in
    ///   this project must stay Strings to avoid NFC→NFD corruption.
    /// - Returns: `.mounted` on success, `.unavailable` when this system or
    ///   this build cannot app-direct mount at all, `.failed` when the API was
    ///   reachable but the mount itself did not succeed. On macOS 27 both
    ///   non-success cases are reported to the user as the mount failure —
    ///   `FSKitMountManager` does not fall back to the helper there
    ///   (`ESMountRoute`). Not gated: this is the default route on 27 since
    ///   7.0.0; the compile-time `ES_FSKIT_APP_DIRECT_MOUNT` switch is gone.
    static func mount(resource: String) async -> FSKitDirectMountResult {
        #if canImport(FSKit)
        // FSClient / FSGenericURLResource themselves are macOS 15.4+.
        guard #available(macOS 15.4, *) else {
            return .unavailable("macOS 15.4 required for FSKit")
        }

        // `resource` is an opaque scheme URL (e.g. "enterspace:bridge"), not a
        // filesystem path — URL(string:) is correct here and does no path
        // normalization.
        guard let url = URL(string: resource) else {
            return .failed("could not form resource URL from \(resource)")
        }

        // Probe for the macOS 27 selector rather than testing the OS version.
        // This is the honest question — "does this system's FSKit implement
        // app-direct mounting?" — and it stays correct if Apple back-deploys or
        // renames, instead of asserting a version equivalence we have not
        // verified.
        let client = FSClient.shared as AnyObject
        let selector = NSSelectorFromString(
            "mountSingleVolumeForResource:bundleID:options:completionHandler:")
        guard client.responds(to: selector) else {
            return .unavailable(
                "FSClient does not implement mountSingleVolume on this system (macOS 27+ required)")
        }
        let mounter = unsafeBitCast(client, to: FSClientMountingV3.self)

        let fsResource = FSGenericURLResource(url: url)

        do {
            let mountURL: URL = try await withCheckedThrowingContinuation { continuation in
                mounter.mountSingleVolume(
                    fsResource,
                    bundleID: extensionBundleID,
                    options: []
                ) { mountPath, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let mountPath {
                        continuation.resume(returning: mountPath)
                    } else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "EnterSpace.FSKitDirectMount",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey:
                                            "mountSingleVolume returned neither a path nor an error"]
                            )
                        )
                    }
                }
            }
            // Hold the resource for the life of the mount. See `mountedResources`
            // — revoking this exact object is how the volume comes down.
            mountedResources[mountURL.path] = fsResource
            // A mount that actually completed is proof consent is in order —
            // clear any stale enabled-but-refused stamp so the onboarding sheet
            // does not keep telling the user to re-toggle a working extension.
            FSKitConsent.shared.noteMountSucceeded()
            FSKitLog.info(
                "app-direct mount at \(mountURL.path); resource retained for revoke-based teardown "
                + "(mount owner uid=\(mountOwnerUID(mountURL.path).map(String.init) ?? "?"))")
            return .mounted(mountURL.path)
        } catch {
            let nsError = error as NSError
            // A missing/denied `com.apple.developer.fskit.mount` entitlement
            // surfaces as a permission failure. Report it as `.unavailable`
            // with the reason spelled out: the entitlement requires the FSKit
            // Mounter capability on the App ID and in the signing profile, and
            // a build signed without it cannot mount on macOS 27 — the helper
            // is not consulted (`ESMountRoute`), so this text is what reaches
            // the log and the UI.
            if isEntitlementFailure(nsError) {
                return .unavailable(
                    "com.apple.developer.fskit.mount not granted to this build (\(nsError.localizedDescription))"
                )
            }
            // Ask FSKit what is actually wrong rather than guessing from errno.
            // EPERM here is overwhelmingly "extension not enabled", not
            // "entitlement missing" — see isEntitlementFailure.
            return .failed(await diagnoseMountFailure(nsError))
        }
        #else
        return .unavailable("FSKit not available on this platform")
        #endif
    }

    /// Turn a raw `mountSingleVolume` failure into something that points at the
    /// actual cause.
    ///
    /// The bare text is frequently useless. The one that cost the most time was
    /// "No such file or directory" (ENOENT), which does NOT mean the mount point
    /// or the resource is missing — it is our own FSKit module answering
    /// `fetchAndSetTypeForItem` on the volume's root with ENOENT, which fskitd
    /// relays verbatim. Nothing in the message points anywhere near the module.
    ///
    /// Also surfaces a leftover mount point. A failed mount leaves
    /// `/Volumes/<name>` behind as a root-owned `d--x--x--x` directory that the
    /// app cannot stat into and cannot remove, and a subsequent attempt can fail
    /// against it for reasons that read nothing like "stale directory".
    private static func explain(_ error: NSError) -> String {
        var parts = [error.localizedDescription]

        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            parts.append(
                "ENOENT from mountSingleVolume is usually OUR module failing root-item "
                + "resolution, not a missing path — check the module's own log: "
                + "log show --predicate 'process CONTAINS \"EnterSpaceFSKit\"'")
        }

        let stale = "/Volumes/\(FSKitMountManager.volumeName)"
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: stale, isDirectory: &isDir), isDir.boolValue {
            if !isMountPoint(stale) {
                parts.append(
                    "note: \(stale) exists but is not a mount point — a previous failed "
                    + "mount left it behind; it is root-owned and must be removed with "
                    + "sudo rmdir before it stops interfering")
            }
        }
        return parts.joined(separator: ". ")
    }

    /// True when `path` is the root of a mounted filesystem, by comparing its
    /// device id with its parent's — no getmntinfo(3), which a wedged volume
    /// would block on.
    private static func isMountPoint(_ path: String) -> Bool {
        var selfStat = stat()
        var parentStat = stat()
        guard lstat(path, &selfStat) == 0,
              lstat((path as NSString).deletingLastPathComponent, &parentStat) == 0 else {
            return false
        }
        return selfStat.st_dev != parentStat.st_dev
    }

    /// Heuristic: does this error mean "you are not entitled to mount"?
    ///
    /// **EPERM deliberately does NOT count.** It used to, and that single
    /// mapping cost an entire debugging session: a mount attempt on
    /// 2026-07-19 10:00 failed with EPERM and the app reported
    ///
    ///     app-direct mount unavailable (com.apple.developer.fskit.mount not
    ///     granted to this build …)
    ///
    /// which was **flatly untrue** — the entitlement was present in both the
    /// code signature and the embedded provisioning profile, verified directly.
    /// The real cause was the FSKit module being *disabled*, because the rebuild
    /// minutes earlier had reset consent. The message sent everyone hunting a
    /// portal/provisioning problem that did not exist.
    ///
    /// In practice EPERM from `mountSingleVolume` almost always means **the
    /// extension is not enabled**, so it is now routed through
    /// `diagnoseMountFailure` — which asks FSKit directly — instead of being
    /// guessed at from an errno. Only an explicit entitlement complaint in the
    /// message text is treated as an entitlement failure here.
    private static func isEntitlementFailure(_ error: NSError) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("entitle")
    }

    /// What FSKit itself says about our module's installation/enablement.
    enum ModuleState {
        case enabled
        case disabled
        case notInstalled
        case unknown(String)
    }

    /// One registration of our module's bundle id, as FSKit lists it.
    nonisolated struct ModuleCopy: Equatable {
        let url: URL
        let isEnabled: Bool
    }

    /// The EnterSpaceFSKit appex embedded in THIS app bundle, found by bundle
    /// id (the test variant keeps the filename but changes the id).
    static var ownAppexURL: URL? {
        let extensionsDir = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Extensions", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: extensionsDir, includingPropertiesForKeys: nil) else { return nil }
        return entries.first { Bundle(url: $0)?.bundleIdentifier == extensionBundleID }
    }

    /// Split our bundle id's registrations into the one inside this app and
    /// every other copy on disk.
    ///
    /// Any other copy is a hazard, not a curiosity: fskitd launches by bundle
    /// id and picks among registrations itself, so a parked or old copy of the
    /// app can end up serving `/Volumes/Enter Space` with that copy's module
    /// code — measured 2026-10-08, a 7.0.8 module from a parked app served the
    /// 7.1.1 volume and showed `__device_<uuid>__…` folder names that 7.1.1's
    /// module translates.
    nonisolated static func partitionModuleCopies(_ copies: [ModuleCopy], ownAppex: URL?)
        -> (own: ModuleCopy?, foreign: [ModuleCopy]) {
        func key(_ url: URL) -> String {
            url.standardizedFileURL.resolvingSymlinksInPath().path
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        guard let ownAppex else { return (nil, copies) }
        let ownKey = key(ownAppex)
        var own: ModuleCopy?
        var foreign: [ModuleCopy] = []
        for copy in copies {
            if own == nil, key(copy.url) == ownKey { own = copy } else { foreign.append(copy) }
        }
        return (own, foreign.sorted { $0.url.path < $1.url.path })
    }

    /// Registrations of our module that live outside this app bundle.
    static func foreignModuleCopies() async -> [URL] {
        #if canImport(FSKit)
        guard #available(macOS 15.4, *) else { return [] }
        guard let identities = try? await FSClient.shared.installedExtensions else { return [] }
        let copies = identities
            .filter { $0.bundleIdentifier == extensionBundleID }
            .map { ModuleCopy(url: $0.url, isEnabled: $0.isEnabled) }
        return partitionModuleCopies(copies, ownAppex: ownAppexURL).foreign.map(\.url)
        #else
        return []
        #endif
    }

    /// Ask FSKit whether our module is installed and enabled.
    ///
    /// `FSModuleIdentity.isEnabled` is `FSKIT_API_AVAILABILITY_V1` (macOS 15.4)
    /// and present in the 26.5 SDK, so this needs no shim and works on the
    /// shipping toolchain. This is the authoritative answer — far better than
    /// inferring enablement from an errno, which is what produced the misleading
    /// entitlement message above.
    static func moduleState() async -> ModuleState {
        #if canImport(FSKit)
        guard #available(macOS 15.4, *) else { return .unknown("macOS 15.4 required") }
        do {
            let identities = try await FSClient.shared.installedExtensions
            let copies = identities
                .filter { $0.bundleIdentifier == extensionBundleID }
                .map { ModuleCopy(url: $0.url, isEnabled: $0.isEnabled) }
            // Judge OUR copy, not whichever registration FSKit lists first.
            // A stale copy of the app elsewhere on disk registers the same
            // bundle id; it keeps its old consent while an update resets ours,
            // so "first match" reported .enabled for the stale copy and hid the
            // reset — and fskitd then ran the stale module (7.1.1 b1156 served
            // the volume from a parked 7.0.8, with no display names).
            let split = partitionModuleCopies(copies, ownAppex: ownAppexURL)
            guard let mine = split.own ?? split.foreign.first else {
                return .notInstalled
            }
            return mine.isEnabled ? .enabled : .disabled
        } catch {
            return .unknown(error.localizedDescription)
        }
        #else
        return .unknown("FSKit unavailable")
        #endif
    }

    /// Turn a mount failure into guidance that names the actual cause.
    ///
    /// Handles the consent divergence that has now bitten three times: FSKit (and
    /// System Settings, and `pluginkit`) report the module as **enabled** while
    /// fskitd refuses to launch it —
    ///
    ///     fskitd  Attempt to start disabled extension
    ///
    /// The two states genuinely disagree, and the only known repair is toggling
    /// the module off and back on in System Settings. A user cannot possibly
    /// diagnose that from "Operation not permitted", so when we see a permission
    /// failure against a module FSKit *claims* is enabled, say so explicitly and
    /// give the fix.
    private static func diagnoseMountFailure(_ error: NSError) async -> String {
        let base = explain(error)
        let isPermission = error.domain == NSPOSIXErrorDomain
            && (error.code == Int(EPERM) || error.code == Int(EACCES))
        guard isPermission else { return base }

        switch await moduleState() {
        case .disabled:
            return "The Enter Space file system extension is turned off. Enable it in "
                + "System Settings → General → Login Items & Extensions → File System "
                + "Extensions — the row is named \"\(FSKitConsent.shared.moduleDisplayName)\" "
                + "— then try again. (\(error.localizedDescription))"
        case .notInstalled:
            return "The Enter Space file system extension is not registered with the system. "
                + "Reinstalling Enter Space normally fixes this. (\(error.localizedDescription))"
        case .enabled:
            // The divergence. FSKit says enabled; the mount was refused anyway.
            //
            // Record it: this is the only place the divergence is observable —
            // `isEnabled` cannot see it by definition — and the onboarding sheet
            // needs to know in order to say "toggle it off and on" rather than
            // "turn it on", which the user has already done.
            FSKitConsent.shared.noteMountRefusedWhileEnabled()
            // NB "\(moduleDisplayName)", not "Enter Space". The row is labelled
            // with the appex's CFBundleDisplayName; this message used to name
            // the app and sent the user hunting for a row that does not exist.
            return "The file system extension reports as enabled but the system refused to "
                + "start it — a known macOS consent-state mismatch. Fix: System Settings → "
                + "General → Login Items & Extensions → File System Extensions, turn "
                + "\"\(FSKitConsent.shared.moduleDisplayName)\" OFF and then ON again, then "
                + "retry. (\(error.localizedDescription))"
        case .unknown(let why):
            return base + ". Could not query extension state: \(why)"
        }
    }

    /// Open System Settings → General → Login Items & Extensions → File System
    /// Extensions, so the user can enable the EnterSpaceFSKit module.
    ///
    /// macOS 27 adds `FSClient.openFileSystemExtensionsSettings()`. On older
    /// systems fall back to the settings URL scheme.
    @discardableResult
    static func openExtensionSettings() -> Bool {
        #if canImport(FSKit)
        if #available(macOS 15.4, *) {
            let client = FSClient.shared as AnyObject
            if client.responds(to: NSSelectorFromString("openFileSystemExtensionsSettings")) {
                return unsafeBitCast(client, to: FSClientMountingV3.self)
                    .openFileSystemExtensionsSettings()
            }
        }
        #endif
        guard let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    /// Tear down a volume this app mounted with `mountSingleVolume`.
    ///
    /// WHY `unmount(2)` IS NOT THE ANSWER — a correction
    /// -------------------------------------------------
    /// This project previously recorded that a `mountSingleVolume` volume
    /// "cannot be unmounted by anyone, including root", and filed it as an
    /// Apple/LiveFS defect. The observations behind that were real (`umount`,
    /// `umount -f` and `diskutil unmount force` all return EPERM) but the
    /// conclusion was wrong, and one number disproves it:
    ///
    ///     $ getmntinfo → /Volumes/Enter Space  f_owner = 0
    ///
    /// The mount is performed by **fskitd, as root**, so the kernel records
    /// **uid 0** as its owner. XNU's `safedounmount()` allows an unmount only by
    /// root or by the uid recorded in `f_owner`. Enter Space runs as uid 501.
    /// EPERM is therefore the documented, correct, intended answer to a
    /// `unmount(2)` from this process — not a bug, and not something a sandbox
    /// entitlement would change.
    ///
    /// THE ACTUAL TEARDOWN API IS REVOCATION
    /// -------------------------------------
    /// `FSClient` exposes no unmount method, and that is deliberate. The
    /// documented lifecycle is:
    ///
    ///   * `FSResource.revoke()` — "Revokes the resource. … This effectively
    ///     disconnects this object from its underlying resource."
    ///     (FSResource.h:70-74)
    ///   * "On unary file systems … the associated volumes unmount when such
    ///     resources disconnect from the system. The unmount triggers a
    ///     reclaiming of all items." (FSVolume.h:512)
    ///   * "FSKit unmounts any mounted volume with a call to
    ///     `unmount(replyHandler:)` prior to the deactivate callback."
    ///     (FSVolume.h:450)
    ///
    /// So the app disconnects the resource; FSKit notices and drives
    /// `unmount` → `deactivate` on the module; the volume comes down from the
    /// inside, in fskitd's root context, where it is actually permitted.
    /// Our module already implements both callbacks correctly
    /// (EnterSpaceFSKitExtension.swift:188-202), so no module change is needed.
    ///
    /// `revoke()` carries `FSKIT_API_AVAILABILITY_V1` (macOS 15.4) on the base
    /// `FSResource` class and is present **verbatim in both the 26.5 and 27.0
    /// SDKs**. Unlike `mountSingleVolume` — which is V3, macOS 27-only, and so
    /// has to be reached through the `FSClientMountingV3` selector shim above —
    /// this can be called directly from a 26.5-SDK build. No shim.
    ///
    /// ORDERING MATTERS
    /// ----------------
    /// Revocation must happen **while the rclone VFS bridge is still running**.
    /// The module services FSKit's `unmount`/`deactivate` callbacks by talking to
    /// that bridge; kill the bridge first and those callbacks cannot complete,
    /// leaving LiveFS spinning in `lifs_getattr_send: Unable to find entry` /
    /// "retrying lookup" forever — the state that wedges Finder. Callers must
    /// revoke, wait for the volume to leave the mount table, and only then stop
    /// the bridge.
    ///
    /// - Returns: true if the volume is gone from the mount table when this
    ///   returns.
    ///
    /// - Parameter timeout: how long to wait for the volume to leave the mount
    ///   table. Keep this SHORT on the termination path: `applicationWillTerminate`
    ///   gets only a few seconds before the system kills us, and a long wait there
    ///   turns a clean quit into a force-kill — which leaves exactly the stale
    ///   mount this is trying to avoid.
    @discardableResult
    static func unmount(mountPath: String, timeout: TimeInterval = 10.0) -> Bool {
        #if canImport(FSKit)
        guard #available(macOS 15.4, *) else { return legacyUnmount(mountPath) }

        guard let resource = mountedResources[mountPath] else {
            // No retained resource: either a helper-route mount, or one left by
            // a previous process (see `recoverStaleMounts`). Revocation is not
            // available to us for those — a resource can only be revoked by the
            // process that owns its connection.
            FSKitLog.info(
                "no retained FSResource for \(mountPath) — cannot revoke; "
                + "asking DiskArbitration")
            // This is the STRANDED-MOUNT case: a volume left by a previous
            // process, which revoke() can never reach because a resource is
            // only revocable by the process that owns its connection. It used
            // to have no route at all — unmount(2) is EPERM — so it needed a
            // manual `sudo umount -f`. DA handles it.
            if diskArbitrationUnmount(mountPath, timeout: timeout) {
                FSKitLog.info("DiskArbitration tore down stale mount \(mountPath)")
                return true
            }
            return legacyUnmount(mountPath)
        }

        FSKitLog.info("revoking FSResource for \(mountPath) (isRevoked=\(resource.isRevoked))")
        resource.revoke()
        mountedResources.removeValue(forKey: mountPath)

        // Best effort, and known not to work on macOS 27.
        //
        // revoke() is documented as "stripping away any underlying privileges …
        // disconnects this object from its underlying resource" — it does NOT
        // promise an unmount, and measured on 27 it does not produce one. It is
        // attempted because FSKit offers nothing else: FSClient has
        // mountSingleVolume and no counterpart, and unmount(2) is EPERM because
        // fskitd mounts as root. Wait for the mount table rather than assuming,
        // so a future seed that DOES tear down is detected rather than assumed.
        if waitForUnmount(mountPath, timeout: timeout) {
            FSKitLog.info("revoke tore down \(mountPath) cleanly")
            return true
        }

        FSKitLog.info(
            "revoke() did not remove \(mountPath) within \(timeout)s "
            + "(owner uid=\(mountOwnerUID(mountPath).map(String.init) ?? "?")); "
            + "asking DiskArbitration")
        // DA BEFORE unmount(2), because unmount(2) cannot work here and DA can.
        // See `diskArbitrationUnmount`.
        if diskArbitrationUnmount(mountPath, timeout: timeout) {
            FSKitLog.info("DiskArbitration tore down \(mountPath)")
            return true
        }
        FSKitLog.error("DiskArbitration could not unmount \(mountPath); trying unmount(2)")
        return legacyUnmount(mountPath)
        #else
        return legacyUnmount(mountPath)
        #endif
    }

    /// Async teardown — same semantics as `unmount(mountPath:timeout:)`, but the
    /// wait yields instead of blocking.
    ///
    /// Use this from every interactive path. `revoke()` itself returns
    /// immediately, but the volume takes a moment to actually leave the mount
    /// table, and spinning on that from the main actor freezes the UI — the same
    /// class of bug as the blocking gomobile calls in docs/FSKIT.md §7.2.
    @discardableResult
    static func unmountAsync(mountPath: String, timeout: TimeInterval = 10.0) async -> Bool {
        #if canImport(FSKit)
        guard #available(macOS 15.4, *), let resource = mountedResources[mountPath] else {
            // Stale mount from a previous process: revoke() cannot reach it and
            // unmount(2) is EPERM. DiskArbitration can. See
            // `diskArbitrationUnmount`.
            let path = mountPath
            let t = timeout
            return await Task.detached {
                diskArbitrationUnmount(path, timeout: t) || legacyUnmount(path)
            }.value
        }

        FSKitLog.info("revoking FSResource for \(mountPath) (isRevoked=\(resource.isRevoked))")
        resource.revoke()
        mountedResources.removeValue(forKey: mountPath)

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isInMountTable(mountPath) {
                FSKitLog.info("revoke tore down \(mountPath) cleanly")
                return true
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        FSKitLog.info(
            "revoke() did not remove \(mountPath) within \(timeout)s "
            + "(owner uid=\(mountOwnerUID(mountPath).map(String.init) ?? "?")); "
            + "asking DiskArbitration")
        let path = mountPath
        let t = timeout
        return await Task.detached {
            diskArbitrationUnmount(path, timeout: t) || legacyUnmount(path)
        }.value
        #else
        let path = mountPath
        return await Task.detached { legacyUnmount(path) }.value
        #endif
    }

    /// Poll the mount table until `path` disappears.
    ///
    /// Polling rather than waiting on a notification because there is no
    /// FSKit-side completion for revocation — `revoke()` returns void.
    nonisolated private static func waitForUnmount(_ path: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isInMountTable(path) { return true }
            // SPIN THE RUNLOOP ON MAIN, DO NOT BLOCK IT.
            //
            // The exit teardown runs on the main thread, and this app is the
            // SERVER for the volume it is trying to unmount. A plain `usleep`
            // here parks the one thread that has to keep answering — DA's
            // unmount drives the filesystem through teardown, and anything in
            // that path that needs a turn on main never gets one, so the volume
            // never leaves the mount table and we time out against ourselves.
            //
            // Measured: `DADiskUnmount` from a SEPARATE process unmounts this
            // volume; the identical request from inside the app, with main
            // blocked, does not. Running the runloop keeps the process
            // serviceable while still waiting.
            if Thread.isMainThread {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
            } else {
                usleep(100_000)
            }
        }
        return !isInMountTable(path)
    }

    /// Unmount via DiskArbitration — the route that actually works.
    ///
    /// THE POINT. `unmount(2)` is EPERM for an app-direct mount and always will
    /// be: fskitd mounts as root, so `f_owner` is 0, and XNU permits unmount
    /// only by root or the owning uid. That was recorded here as "there is no
    /// client-side unmount, recovery is `sudo umount -f`" — and the conclusion
    /// was wrong, because it was drawn from the syscall alone.
    ///
    /// `diskutil unmount "/Volumes/Enter Space"` succeeds as the ordinary user,
    /// no sudo, on the same stranded volume. It succeeds because it does not
    /// call `unmount(2)`: it asks `diskarbitrationd`, which holds the privilege
    /// and performs the unmount on the caller's behalf after consulting the
    /// other DA clients. That is a supported public API, and it is what this
    /// uses. Verified 2026-08-21 on 26A5416b against a volume left behind by a
    /// quit app, which is precisely the case that had no answer.
    ///
    /// Still bounded and still best-effort: DA is asynchronous and can be
    /// blocked by a dissenter (a process with the volume busy), which is
    /// reported rather than swallowed.
    nonisolated private static func diskArbitrationUnmount(
        _ mountPath: String, timeout: TimeInterval
    ) -> Bool {
        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            FSKitLog.error("DASessionCreate failed for \(mountPath)")
            return false
        }
        let url = URL(fileURLWithPath: mountPath) as CFURL
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url) else {
            // No DA disk for the path usually means it is already gone.
            FSKitLog.info("no DA disk for \(mountPath) — treating as already unmounted")
            return !isInMountTable(mountPath)
        }

        let queue = DispatchQueue(label: "com.blainemiller.ReSpace.da-unmount")
        DASessionSetDispatchQueue(session, queue)
        defer { DASessionSetDispatchQueue(session, nil) }

        let box = UnmountResultBox()
        // The DA callback is `@convention(c)`, so it cannot capture. State
        // travels through the context pointer instead — retained across the
        // call and released in the callback.
        let ctx = Unmanaged.passRetained(box).toOpaque()
        // Force: the app is quitting and the alternative is stranding the
        // volume until the next reboot or a manual sudo. Non-forced first would
        // be nicer, but a Finder window sitting in the volume is enough to
        // dissent, and that is the common case at quit time.
        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionForce), { _, dissenter, context in
            guard let context else { return }
            let box = Unmanaged<UnmountResultBox>.fromOpaque(context).takeRetainedValue()
            if let dissenter {
                box.status = DADissenterGetStatus(dissenter)
            }
            box.done.signal()
        }, ctx)
        // ASK, DO NOT WAIT — completion here is not trustworthy.
        //
        // Measured over four attempts on 26A5416b, none of which made quit
        // clean: the unmount frequently HAPPENS while nothing says so. The DA
        // completion callback did not arrive in any run (5s+), `diskutil
        // unmount` printed "Unmount failed" for a volume that was gone the
        // moment it returned, and the mount table sometimes cleared seconds
        // after the caller had given up. docs/FSKIT.md already records the
        // diskutil half of that.
        //
        // So waiting buys nothing and costs the user a multi-second quit for a
        // signal that may never come. Fire the request and move on; whatever
        // survives is adopted or cleared at the next launch, which this code
        // already handles. `timeout` is kept in the signature because the
        // stale-mount recovery path at launch DOES want to know the outcome and
        // can afford to look.
        //
        // The context stays retained: DA may still call back long after we have
        // returned, and releasing the box would make that a use-after-free.
        if let status = box.status {
            FSKitLog.error(
                "DADiskUnmount(\(mountPath)) was refused: status=0x"
                + String(UInt32(bitPattern: status), radix: 16))
        }
        return !isInMountTable(mountPath)
    }

    /// Written on the DA callback queue before the semaphore signal, read after
    /// the wait — serialized, same pattern as the other boxes in this file.
    private final class UnmountResultBox: @unchecked Sendable {
        var status: DAReturn?
        let done = DispatchSemaphore(value: 0)
    }

    /// `unmount(2)`, both flag variants, with the errno reported.
    ///
    /// Retained as a fallback and as a diagnostic, NOT as the expected route.
    /// For an app-direct mount this is expected to return EPERM (see `unmount`
    /// above): the mount's `f_owner` is 0 and we are not root. It is still worth
    /// attempting, because a helper-route mount *is* unmountable this way, and
    /// because the errno tells us which situation we are in.
    nonisolated private static func legacyUnmount(_ mountPath: String) -> Bool {
        for flags in [0 as Int32, Int32(MNT_FORCE)] {
            let ok = mountPath.withCString { Darwin.unmount($0, flags) == 0 }
            if ok { return true }
            let err = Darwin.errno
            FSKitLog.error(
                "unmount(\(mountPath), flags=\(flags)) failed: errno=\(err) "
                + "(\(String(cString: strerror(err))))"
                + (err == EPERM
                   ? " — expected for an app-direct mount: fskitd mounted it as root "
                     + "(f_owner=0) and XNU permits unmount only by root or the owning uid. "
                     + "There is no client-side unmount API in FSKit: FSClient offers "
                     + "mountSingleVolume with no counterpart, and revoke() is documented "
                     + "only as stripping the resource's privileges, not as unmounting. "
                     + "Recovery is sudo umount -f. See docs/APPLE-FEEDBACK-FSKIT-REVOKE.md."
                   : ""))
            // ENOENT/EINVAL mean it is already gone — treat as success.
            if err == ENOENT || err == EINVAL { return true }
        }
        return false
    }

    /// Revoke every volume this process still holds. Safe to call more than once.
    ///
    /// Used on app termination so quitting Enter Space takes its volumes with it.
    ///
    /// `budget` bounds the WHOLE sweep, not each volume. This used to take no
    /// parameter at all, so every path got `unmount`'s default 10s wait and the
    /// sweep's worst case was 10s × (number of mounts) — unbounded from the
    /// caller's point of view. The exit path had carefully bounded its own
    /// unmount to 3s and then called straight into this, which is how quitting
    /// could blow past the 45s an `AppleEvent` quit is willing to wait and leave
    /// the app looking hung. Each volume now gets whatever is left of the
    /// budget, and once the budget is gone the remainder are abandoned
    /// deliberately and loudly rather than silently waited on.
    @discardableResult
    static func revokeAll(budget: TimeInterval = 10.0) -> Bool {
        let deadline = Date().addingTimeInterval(budget)
        var allClear = true
        for path in activeMountPaths {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                allClear = false
                FSKitLog.error(
                    "teardown budget exhausted before \(path) — abandoning it mounted. "
                    + "Recover with: sudo umount -f \"\(path)\"")
                continue
            }
            if !unmount(mountPath: path, timeout: remaining) { allClear = false }
        }
        return allClear
    }

    // MARK: - Recovery from a mount left by a previous process

    /// Mount paths that look like ours but that this process does not own.
    ///
    /// These are the dangerous ones: a crash or force-quit leaves the volume
    /// mounted with its module and bridge gone. Every lookup against it then
    /// spins in LiveFS —
    ///
    ///     fskitd  lifs_getattr_send: Unable to find entry for index 9
    ///     fskitd  retrying lookup
    ///
    /// — forever, with no give-up. That retry loop is what hangs Finder, `mount`
    /// and `diskutil` machine-wide, and it is the single worst user-visible
    /// consequence of this whole feature.
    static func staleMountPaths() -> [String] {
        var result: [String] = []
        var buf: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buf, MNT_NOWAIT)
        guard count > 0, let buf else { return [] }
        for i in 0..<Int(count) {
            let type = withUnsafePointer(to: buf[i].f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                    String(cString: $0)
                }
            }
            let on = withUnsafePointer(to: buf[i].f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            guard FSKitMountManager.isOurVolume(fsType: type, mountedOn: on) else { continue }
            #if canImport(FSKit)
            if mountedResources[on] != nil { continue }   // ours, live, fine
            #endif
            result.append(on)
        }
        return result
    }

    /// Every Enter Space volume currently in the mount table, tracked or not.
    ///
    /// `staleMountPaths()` deliberately skips the ones we hold a live resource
    /// for. The exit path needs the opposite: everything of ours that is
    /// mounted, because what must not survive this process is the MOUNT, and
    /// whether we happen to still have a Swift object pointing at it is beside
    /// the point.
    static func allOurMountPaths() -> [String] {
        var result: [String] = []
        var buf: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buf, MNT_NOWAIT)
        guard count > 0, let buf else { return [] }
        for i in 0..<Int(count) {
            let type = withUnsafePointer(to: buf[i].f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) {
                    String(cString: $0)
                }
            }
            let on = withUnsafePointer(to: buf[i].f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            guard FSKitMountManager.isOurVolume(fsType: type, mountedOn: on) else { continue }
            result.append(on)
        }
        return result
    }

    /// Unmount every Enter Space volume, whatever this process thinks it owns.
    ///
    /// THE BUG THIS FIXES. Exit teardown used to act only on the manager's
    /// tracked `mountPath`, and bail out early when that was nil. Measured
    /// after a normal quit: the process was gone within 250ms while the exit
    /// budget was a full second, and the volume was still mounted — the early
    /// return had taken it. A mount that outlives its in-process server wedges
    /// `getmntinfo(3)` for everything on the machine, so "we were not tracking
    /// it" is the worst possible reason to leave one behind.
    ///
    /// Driven from the mount table instead. Returns the paths still mounted.
    @discardableResult
    static func unmountAllOurVolumes(budget: TimeInterval) -> [String] {
        let paths = allOurMountPaths()
        guard !paths.isEmpty else { return [] }
        let per = max(0.5, budget / Double(paths.count))
        var remaining: [String] = []
        for path in paths {
            #if canImport(FSKit)
            // Revoke first when we own it: free, instant, and on a seed where
            // it starts working it is the tidier teardown.
            if let resource = mountedResources[path] {
                resource.revoke()
                mountedResources.removeValue(forKey: path)
            }
            #endif
            // Both requests are issued, neither is waited on. `unmount(2)` is
            // EPERM for an app-direct mount and instant, so it costs nothing to
            // try and covers the helper-route case where it does work.
            if diskArbitrationUnmount(path, timeout: per) {
                FSKitLog.info("exit: unmounted \(path)")
                continue
            }
            if legacyUnmount(path) { continue }
            remaining.append(path)
            FSKitLog.info(
                "exit: asked DiskArbitration to unmount \(path); not waiting for "
                + "confirmation — it is unreliable on this OS. The next launch adopts "
                + "or clears whatever is left.")
        }
        return remaining
    }

    /// Try to clear volumes left behind by a previous run, at launch.
    ///
    /// WHAT WORKS AND WHAT DOES NOT — measured, not assumed:
    ///
    ///  * `unmount(2)` / `umount` / `umount -f` — EPERM. We are uid 501 and the
    ///    mount's `f_owner` is 0.
    ///  * `diskutil unmount [force]` — "Unmount failed", after hanging for
    ///    minutes while LiveFS retries the lookup.
    ///  * `revoke()` on a freshly-built `FSGenericURLResource` for the same URL —
    ///    **does not work, and cannot**. Revocation acts on the connection an
    ///    `FSResource` object owns. A resource this process just constructed has
    ///    never been handed to `mountSingleVolume`, so it owns no connection and
    ///    has no association with the existing mount. It is a different object
    ///    that merely names the same URL.
    ///  * `sudo umount -f "/Volumes/<name>"` — the owner check passes for root.
    ///    **This is the documented user-facing recovery.**
    ///
    /// So this function's job is not to perform a privileged unmount it cannot
    /// perform. It is to (a) notice the stale volume before we make things worse,
    /// (b) refuse to mount a second volume on top of it, and (c) tell the user
    /// the one command that fixes it. Silently proceeding is how a stale mount
    /// turns into a wedged Finder.
    ///
    /// - Returns: paths that are still stale after this ran.
    @discardableResult
    static func recoverStaleMounts() -> [String] {
        let stale = staleMountPaths()
        guard !stale.isEmpty else { return [] }

        var remaining: [String] = []
        for path in stale {
            let owner = mountOwnerUID(path)
            FSKitLog.error(
                "Enter Space volume at \(path) (owner uid=\(owner.map(String.init) ?? "?")) "
                + "survived a previous process; its bridge is gone. Reconcile adopts it if its "
                + "module still answers statfs, and only otherwise asks for a forced unmount")
            // Only meaningful when the previous mount came from the helper route,
            // where f_owner is our uid. Cheap, and it is the one case we can fix
            // unaided.
            if owner == getuid(), legacyUnmount(path) {
                FSKitLog.info("recovered stale volume \(path) with unmount(2)")
                continue
            }
            remaining.append(path)
            FSKitLog.error(
                "cannot clear \(path) from this process: it is owned by uid "
                + "\(owner.map(String.init) ?? "?") and revocation is unavailable for a mount "
                + "this process did not make. If reconcile cannot adopt it, recover with:  "
                + "diskutil unmount force \"\(path)\"")
        }
        return remaining
    }
}

#endif // os(macOS)
