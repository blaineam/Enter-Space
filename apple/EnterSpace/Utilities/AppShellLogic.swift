//
//  AppShellLogic.swift
//  EnterSpace
//
//  Pure string / path / set logic that used to live as private methods inside
//  ContentView and EnterSpaceApp. Extracted so the routing, formatting and
//  privacy rules can be pinned by unit tests instead of only by driving the
//  UI. The views forward to these; behaviour is unchanged.
//

import Foundation

/// Where a Backup Health banner button leads. The decision is platform-neutral;
/// ContentView performs it (a window on macOS, a sheet on iOS).
enum BackupHealthRoute: Equatable {
    case launchWizard
    case openScheduledSyncs
    case iCloudDriveTemplate
    case photosTemplate
    case homeBackupTemplate
    case encryptedRemoteSetup
    case upgradeHomeSafety([UUID])
    case iCloudAppDataAccess
    case addRemote
}

/// A File Provider context-menu action handed to the app as
/// `enterspace://<host>?path=remote:path`.
struct FPEActionRequest: Equatable {
    let host: String
    let remote: String
    let path: String
}

enum AppShellLogic {

    // MARK: - "remote:path" / "remote/path" splitting

    /// Split a File Provider action path into (remote, path). Accepts rclone's
    /// `remote:path` form first, then `remote/path`; a bare name is a remote
    /// with the root path. The returned path always starts with "/".
    static func parseRemotePath(_ fullPath: String) -> (remote: String, path: String) {
        if let colonIndex = fullPath.firstIndex(of: ":") {
            let remote = String(fullPath[..<colonIndex])
            let path = String(fullPath[fullPath.index(after: colonIndex)...])
            return (remote, path.hasPrefix("/") ? path : "/" + path)
        }

        let components = fullPath.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        if components.count >= 1 {
            let remote = String(components[0])
            let path = components.count > 1 ? "/" + String(components[1]) : "/"
            return (remote, path)
        }

        return (fullPath, "/")
    }

    // MARK: - File Provider URL -> (remote, path)

    private static let providerPatterns = [
        "com~blainemiller~ReSpace~ReSpaceFiles",
        "com.blainemiller.ReSpace.ReSpaceFiles",
        "File Provider Storage/Enter Space",
        "File Provider Storage/EnterSpace"
    ]

    /// Work out which remote and remote-relative path a file URL handed to the
    /// app refers to. URLs inside our File Provider container name the remote
    /// as the component after the provider identifier; anything else is matched
    /// against the configured remote names as `/<remote>/`. nil when the URL
    /// does not belong to Enter Space.
    static func parseProviderPath(_ path: String, knownRemotes: [String]) -> (remoteName: String, remotePath: String)? {
        func viaKnownRemotes() -> (remoteName: String, remotePath: String)? {
            for remoteName in knownRemotes {
                if let range = path.range(of: "/\(remoteName)/") {
                    return (remoteName, "/" + String(path[range.upperBound...]))
                }
            }
            return nil
        }

        guard providerPatterns.contains(where: { path.contains($0) }) else {
            return viaKnownRemotes()
        }

        let components = path.components(separatedBy: "/")
        for (index, component) in components.enumerated() {
            for pattern in providerPatterns {
                if component.contains(pattern.replacingOccurrences(of: "~", with: ".")) ||
                   component.contains(pattern) {
                    if index + 1 < components.count {
                        let remoteName = components[index + 1]
                        let pathComponents = components[(index + 2)...]
                        return (remoteName, "/" + pathComponents.joined(separator: "/"))
                    }
                }
            }
        }
        return viaKnownRemotes()
    }

    // MARK: - Formatting

    /// "1:05" / "1:02:03" for a playback position in seconds.
    static func formatPlaybackPosition(_ seconds: Double) -> String {
        let hrs = Int(seconds) / 3600
        let mins = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60
        if hrs > 0 {
            return "\(hrs):\(String(format: "%02d", mins)):\(String(format: "%02d", secs))"
        }
        return "\(mins):\(String(format: "%02d", secs))"
    }

    /// "2h 5m" / "5m 7s" / "7s" for an elapsed duration.
    static func formatDuration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60

        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else if minutes > 0 {
            return "\(minutes)m \(secs)s"
        } else {
            return "\(secs)s"
        }
    }

    // MARK: - Media classification

    private static let mediaExtensions: Set<String> = [
        // Images
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "heic", "heif", "raw", "svg",
        // Videos
        "mp4", "mov", "avi", "mkv", "wmv", "flv", "webm", "m4v", "3gp", "mpeg", "mpg",
        // Audio
        "mp3", "wav", "aac", "flac", "m4a", "ogg", "wma", "aiff", "alac"
    ]

    /// Whether a file name is an image, video or audio file (by extension).
    static func isMediaFile(_ fileName: String) -> Bool {
        mediaExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    // MARK: - Hidden remotes on Home

    /// Hidden-remote check for Home surfaces that also matches across
    /// per-device alias prefixes (`__device_<uuid>__`): recently-played and
    /// favorites sync through iCloud, so an entry recorded on ANOTHER device
    /// carries that device's prefix and an exact-name match let hidden storage
    /// leak onto Home.
    static func homeHides(_ remoteName: String, in hidden: Set<String>) -> Bool {
        if hidden.contains(remoteName) { return true }
        let stripped = DeviceIdentifier.stripAnyDevicePrefix(from: remoteName)
        return hidden.contains { DeviceIdentifier.stripAnyDevicePrefix(from: $0) == stripped }
    }

    // MARK: - Backup Health banner routing

    /// Route a Backup Health recommendation's call-to-action. Conditions where
    /// a backup the user already set up is not happening (never ran, stopped,
    /// failing, blocked by the delete guard, transferring nothing, failed
    /// restore test) share the generic route - open the sync and look at its
    /// last run - until each grows a dedicated repair flow.
    static func backupHealthRoute(for recommendation: BackupHealthRecommendation) -> BackupHealthRoute {
        switch recommendation {
        case .noBackupAtAll:
            return .launchWizard
        case .noVersionHistory, .staleOrFailingSyncs,
             .backupNeverRan, .backupStoppedRunning, .backupRepeatedlyFailing,
             .backupBlockedBySafetyGuard, .backupTransferringNothing,
             .restoreTestFailed:
            return .openScheduledSyncs
        case .iCloudDriveNotCovered:
            return .iCloudDriveTemplate
        case .photosLibraryNotCovered:
            return .photosTemplate
        case .homeFolderNotCovered:
            return .homeBackupTemplate
        case .destinationNotEncrypted:
            return .encryptedRemoteSetup
        case .upgradeHomeBackupSafety(let ids):
            return .upgradeHomeSafety(ids)
        case .iCloudAppDataNeedsAccess:
            return .iCloudAppDataAccess
        case .noOffsiteCopy:
            return .addRemote
        }
    }

    // MARK: - File Provider action URLs

    /// The notification each File Provider action host is delivered as. Hosts
    /// not in the table are not FPE actions.
    static func fpeActionNotification(forHost host: String) -> Notification.Name? {
        switch host {
        case "code-editor": return .openCodeEditorFromFPE
        case "media-gallery": return .openMediaGalleryFromFPE
        case "public-link": return .openPublicLinkFromFPE
        case "request-files": return .openRequestFilesFromFPE
        case "timeportal": return .openTimePortalFromFPE
        default: return nil
        }
    }

    /// Split `enterspace://<host>?path=remote:path` into host, remote and a
    /// "/"-rooted path. nil without a host or a `path` query item.
    static func fpeActionRequest(from url: URL) -> FPEActionRequest? {
        guard let host = url.host,
              let pathParam = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "path" })?.value else { return nil }
        let (remote, path) = parseRemotePath(pathParam)
        return FPEActionRequest(host: host, remote: remote, path: path)
    }
}
