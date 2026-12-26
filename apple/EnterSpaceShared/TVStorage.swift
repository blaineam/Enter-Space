//
//  TVStorage.swift
//  EnterSpaceShared
//
//  Where the Apple TV app keeps files. On real hardware the app cannot create
//  folders anywhere in the App Group container (Library/Caches included; the
//  simulator is permissive, which hid this), so every writable tvOS path is
//  inside the app's OWN cachesDirectory. The system may purge it.
//

#if os(tvOS)
import Foundation

nonisolated enum TVStorage {

    /// The folders the app keeps under its own Caches. Never cachesDirectory
    /// itself: the logs and the server's rclone.conf sit there.
    nonisolated enum Folder: String, CaseIterable, Sendable {
        /// The rclone.conf working copy, its sidecars and the user-scope stamp.
        case workingCopy = "rclone-working"
        /// The loopback server's certificate. Not tied to an Apple TV user.
        case certificates = "Certificates"
        case artwork = "TheaterArtwork"
        case tmdbResponses = "TheaterTMDBCache"
        case theaterThumbs = "TheaterRemoteThumbs"
        case musicThumbs = "MusicRemoteThumbs"
        case photoThumbs = "MediaIndexRemoteThumbs"
        case mirrorListings = "MediaMirrors"
        case photoIndex = "MediaIndex"
        case musicIndex = "MusicIndex"
        case configHistory = "rclone-config-history"
        case uploadLedger = "UploadLedger"

        /// Holds one Apple TV user's content, so `TVUserScope` removes it for
        /// another. The working copy is emptied separately.
        var holdsUserContent: Bool {
            self != .certificates && self != .workingCopy
        }
    }

    static var cachesDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    /// The folder's location. Not created here.
    static func url(_ folder: Folder) -> URL {
        cachesDirectory.appendingPathComponent(folder.rawValue, isDirectory: true)
    }

    /// True when `directory` can be created and a file written into it.
    static func isWritable(_ directory: URL) -> Bool {
        let probe = directory.appendingPathComponent(".write-probe-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data([0]).write(to: probe)
            try FileManager.default.removeItem(at: probe)
            return true
        } catch {
            return false
        }
    }
}
#endif
