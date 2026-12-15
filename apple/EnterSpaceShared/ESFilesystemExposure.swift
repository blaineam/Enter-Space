//
//  ESFilesystemExposure.swift
//  EnterSpaceShared
//
//  What happens when the user switches a remote ON in the storage list.
//
//  The provider icon is the master switch ("surface this remote as a
//  filesystem"); the Finder Integration mode picks WHERE (File Provider, FSKit
//  or both). Only the File Provider half has restrictions of its own: the
//  extension runs in a separate sandbox that cannot open the app's folder
//  bookmarks, so a remote that is — or wraps — a folder on this device can
//  never be served there, and a few provider types cannot be hosted in it at
//  all.
//
//  The switch used to apply those File Provider restrictions to EVERY mode.
//  A crypt over a local folder was refused with "Finder Not Available" even
//  on macOS 27, where the FSKit volume is served by the app's own in-process
//  rclone — which holds the bookmarks and reaches the folder fine. This table
//  is the one place that decides it, so the refusal applies only where it is
//  true. Pinned by EnterSpaceTests/ESFilesystemExposureTests.swift.
//

import Foundation

/// Why the File Provider extension cannot serve a remote.
nonisolated public enum FileProviderBlocker: Equatable, Sendable {
    /// The remote is, or wraps, a folder on this device (a Local Folder alias,
    /// a bare path, or a crypt over either).
    case localFolder
    /// A provider type the File Provider extension cannot host (e.g. Proton Drive).
    case unsupportedProvider
}

nonisolated public enum ESFilesystemExposure {

    /// The outcome of switching a remote on.
    public enum Decision: Equatable {
        /// Surface it, in this integration mode. When the mode differs from
        /// the remote's current one, the caller persists the new mode.
        case expose(mode: FilesystemIntegrationMode)
        /// It cannot surface anywhere on this system.
        case refuse(FileProviderBlocker)
    }

    /// Whether this system can mount the FSKit volume without the optional
    /// helper — the case in which a File-Provider-incompatible remote can be
    /// moved to FSKit automatically. Below macOS 27 the volume needs the
    /// helper, which most users do not have, so the user keeps choosing FSKit
    /// explicitly from the Finder Integration menu there.
    public static var fskitAvailable: Bool {
        ESMountRoute.appDirectMountAvailable
    }

    /// Decide what switching `remote` on should do.
    ///
    /// - Parameters:
    ///   - currentMode: the remote's integration mode right now.
    ///   - blocker: why the File Provider cannot serve it, or nil if it can.
    ///   - fskitAvailable: injected by tests; production takes the live answer.
    public static func decideEnable(currentMode: FilesystemIntegrationMode,
                                    blocker: FileProviderBlocker?,
                                    fskitAvailable: Bool = Self.fskitAvailable) -> Decision {
        guard let blocker else { return .expose(mode: currentMode) }
        // FSKit-only already: the File Provider restriction does not apply.
        guard currentMode.usesFileProvider else { return .expose(mode: currentMode) }
        // A local folder is reachable from the app's in-process VFS, so it
        // moves to the FSKit volume. Provider types the extension cannot host
        // are not known to work over the bridge either — keep refusing them.
        if blocker == .localFolder, fskitAvailable {
            return .expose(mode: .fskit)
        }
        return .refuse(blocker)
    }

    /// Whether the remote is currently surfaced anywhere — the provider icon's
    /// on/off state.
    ///
    /// `enabledRemotes` is File Provider membership only, so it cannot be the
    /// icon's state on its own: an FSKit-only remote is deliberately absent
    /// from it while mounted, and the icon used to show such a remote as OFF.
    public static func isSurfaced(mode: FilesystemIntegrationMode,
                                  exposed: Bool,
                                  inFileProviderList: Bool) -> Bool {
        if mode.usesFileProvider { return inFileProviderList }
        return mode.usesFSKit && exposed
    }

    /// The caption shown under a remote whose switch was refused. Names what
    /// actually failed instead of the old blanket "Finder Not Available".
    public static func refusalMessage(_ blocker: FileProviderBlocker) -> String {
        #if os(macOS)
        switch blocker {
        case .localFolder:
            return String(localized: "Local folders can't use File Provider — set Finder Integration to FSKit")
        case .unsupportedProvider:
            return String(localized: "This provider isn't supported in Finder")
        }
        #else
        switch blocker {
        case .localFolder:
            return String(localized: "Local folders can't appear in the Files app")
        case .unsupportedProvider:
            return String(localized: "This provider isn't supported in the Files app")
        }
        #endif
    }

    /// The caption shown when a local-folder remote was moved to FSKit.
    public static var movedToFSKitMessage: String {
        String(localized: "Local folder — mounting with FSKit instead of File Provider")
    }
}
