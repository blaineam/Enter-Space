//
//  AriCodeSessionHandoff.swift
//  EnterSpace
//
//  "Open in Ari Code Session": hands a folder to Ari, which starts a new Code
//  Session with that folder as its workspace (`ari://code-session?folder=…`,
//  Ari 7.1.5+). Ari reads the folder itself, so what crosses is a path on
//  this Mac, not file contents:
//
//    • a local folder (the app's Files browser) is passed as is;
//    • a folder on a remote is passed as its path on the Enter Space volume
//      (`/Volumes/Enter Space/<remote as shown>/<path>`), which exists only
//      while the FSKit volume is mounted and the remote is on it — otherwise
//      the menu item explains what is needed instead of sending a path Ari
//      would refuse.
//
//  The menu item shows only when an app claims the `ari` scheme. Pure where
//  it can be (URL building, volume path, availability on a given mount
//  state) so EnterSpaceTests pins it without Ari or a mount.
//

import Foundation
#if canImport(AppKit)
import AppKit
#endif

nonisolated enum AriCodeSessionHandoff {
    /// The scheme Ari registers; the availability check asks the system for a
    /// handler of it rather than for a bundle id, so a renamed or direct
    /// distribution build of Ari counts too.
    static let scheme = "ari"

    /// Where a remote folder lives on this Mac, or why it does not.
    enum Location: Equatable {
        /// Ari can open this path right now.
        case path(String)
        /// The FSKit volume is not mounted, so no remote folder has a path.
        case volumeNotMounted
        /// The volume is mounted but this remote is not surfaced on it.
        case remoteNotOnVolume(String)
    }

    /// The URL that opens `folderPath` as a new Code Session in Ari.
    ///
    /// The folder travels as a percent-encoded `file://` URL inside the query
    /// item, which round-trips spaces, `&`, `#` and non-ASCII names that a
    /// bare path in a query string would not.
    static func url(forFolderAt folderPath: String) -> URL? {
        let fileURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        var components = URLComponents()
        components.scheme = scheme
        components.host = "code-session"
        components.queryItems = [URLQueryItem(name: "folder", value: fileURL.absoluteString)]
        return components.url
    }

    /// The path of a remote folder on the Enter Space volume.
    ///
    /// - Parameters:
    ///   - remote: the internal rclone remote name (what the file browser holds).
    ///   - remotePath: the folder's path within the remote, with or without a
    ///     leading slash; empty or "/" is the remote's root.
    ///   - mountPath: `FSKitMountManager.shared.mountPath`, nil when unmounted.
    ///   - mountedRemotes: the internal names of the remotes on the volume; the
    ///     folder name each one is shown under comes from the same table the
    ///     module uses (`RemoteDisplayNames.mapping`).
    static func volumeLocation(remote: String,
                               remotePath: String,
                               mountPath: String?,
                               mountedRemotes: [String]) -> Location {
        guard let mountPath, !mountPath.isEmpty else { return .volumeNotMounted }
        guard mountedRemotes.contains(remote) else {
            return .remoteNotOnVolume(RemoteDisplayNames.stripDevicePrefix(remote))
        }
        let shown = RemoteDisplayNames.mapping(for: mountedRemotes).displayName(for: remote)
        var path = (mountPath as NSString).appendingPathComponent(shown)
        let trimmed = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !trimmed.isEmpty {
            path = (path as NSString).appendingPathComponent(trimmed)
        }
        return .path(path)
    }

    /// What to tell the user when a remote folder has no path to hand over.
    static func explanation(for location: Location) -> String? {
        switch location {
        case .path:
            return nil
        case .volumeNotMounted:
            return String(localized: "Ari opens folders through the Enter Space volume. Turn on the Finder volume for this remote (Finder Integration → FSKit) and try again once it is mounted.")
        case .remoteNotOnVolume(let name):
            return String(localized: "“\(name)” is not on the Enter Space volume. Switch its Finder Integration to FSKit so Ari can reach its folders.")
        }
    }

    #if os(macOS)
    /// True when some app handles `ari://`. Cheap enough to call from a
    /// context menu body: Launch Services answers from its registration table.
    @MainActor
    static var isAriInstalled: Bool {
        guard let probe = URL(string: "\(scheme)://code-session") else { return false }
        return NSWorkspace.shared.urlForApplication(toOpen: probe) != nil
    }

    /// Hands `folderPath` to Ari. Returns false when nothing could take the URL.
    @MainActor
    @discardableResult
    static func open(folderAt folderPath: String) -> Bool {
        guard let url = url(forFolderAt: folderPath) else { return false }
        return NSWorkspace.shared.open(url)
    }
    #endif
}
