//
//  EnterSpaceServicesProvider.swift
//  EnterSpace
//
//  macOS Services provider — backs the three "Open in Enter Space …" entries
//  declared under NSServices in the main app's Info.plist. The user reaches
//  these by right-clicking a file or folder in Finder → Services. The Services
//  layer hands us file URLs on the pasteboard; we forward them to the
//  ShareEntryDispatcher.
//

#if os(macOS)

import AppKit
import Foundation
import os

private let svcLogger = os.Logger(
    subsystem: "com.blainemiller.ReSpace",
    category: "ServicesProvider"
)

@MainActor
final class EnterSpaceServicesProvider: NSObject {

    /// Strong-held singleton so AppKit can hold the provider as a weak
    /// reference. Installed exactly once by `install()`.
    static let shared = EnterSpaceServicesProvider()

    private static var didInstall = false

    /// Wire the provider into NSApp. Idempotent.
    static func install() {
        guard !didInstall else { return }
        didInstall = true
        NSApp.servicesProvider = shared
        // Tell macOS to re-scan our Info.plist NSServices array now rather
        // than waiting for `pbs` to pick it up on next login.
        NSUpdateDynamicServices()
        svcLogger.info("Installed Services provider")
    }

    // MARK: - Service Handlers
    //
    // Each handler signature must be: `(NSPasteboard, NSString, AutoreleasingUnsafeMutablePointer<NSString?>) -> Void`
    // and the selector is referenced from Info.plist via `NSMessage`.
    // Returning by setting `error.pointee` is reserved for hard failures —
    // routine "no files selected" simply logs and returns silently so the
    // user doesn't get a sheet.

    @objc func openInCodeEditor(_ pboard: NSPasteboard,
                                userData: NSString,
                                error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = readFileURLs(from: pboard)
        guard !urls.isEmpty else {
            svcLogger.error("openInCodeEditor: no file URLs on pasteboard")
            return
        }
        for url in urls {
            ShareEntryDispatcher.openInCodeEditor(localURL: url)
        }
    }

    @objc func openInMediaGallery(_ pboard: NSPasteboard,
                                  userData: NSString,
                                  error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = readFileURLs(from: pboard)
        guard let url = urls.first else {
            svcLogger.error("openInMediaGallery: no file URLs on pasteboard")
            return
        }
        // Pick the right kind based on whether it's a directory.
        if isDirectory(url) {
            ShareEntryDispatcher.openMediaGalleryFolder(localURL: url)
        } else {
            ShareEntryDispatcher.openInMediaGallery(localURL: url)
        }
    }

    @objc func addFolderBookmark(_ pboard: NSPasteboard,
                                 userData: NSString,
                                 error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = readFileURLs(from: pboard)
        for url in urls where isDirectory(url) {
            _ = ShareEntryDispatcher.addFolderBookmark(localURL: url)
        }
    }

    // MARK: - Pasteboard Helpers

    /// Reads file URLs off the Services pasteboard. We accept both modern
    /// `NSURL` reads and the legacy `NSFilenamesPboardType` fallback.
    private func readFileURLs(from pboard: NSPasteboard) -> [URL] {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            return urls.filter { $0.isFileURL }
        }
        if let names = pboard.propertyList(forType: .init("NSFilenamesPboardType")) as? [String] {
            return names.map { URL(fileURLWithPath: $0) }
        }
        return []
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return exists && isDir.boolValue
    }

    // MARK: - Finder "Open With" entry

    /// Routes a file:// URL coming from Finder's "Open With → Enter Space" or
    /// `open -a` into the right surface. Folders register as bookmarks so the
    /// user can browse them; image / video / audio files open in the Media
    /// Gallery; everything else opens in the Code Editor.
    func openFromFinder(url: URL) {
        guard url.isFileURL else {
            svcLogger.error("openFromFinder: non-file URL: \(LogRedaction.name(url.absoluteString), privacy: .public)")
            return
        }
        if isDirectory(url) {
            // For folders we both register a bookmark (so the folder lives in
            // the sidebar for next time) AND open it in the Media Gallery so
            // the user immediately sees their media. The gallery is the most
            // useful surface for a folder of mixed-media content; adding a
            // bookmark in parallel is a one-shot side effect.
            _ = ShareEntryDispatcher.addFolderBookmark(localURL: url)
            ShareEntryDispatcher.openMediaGalleryFolder(localURL: url)
            return
        }
        let ext = url.pathExtension.lowercased()
        let mediaExts: Set<String> = [
            "jpg", "jpeg", "png", "gif", "heic", "heif", "tiff", "tif",
            "bmp", "webp", "svg", "raw",
            "mp4", "mov", "m4v", "avi", "mkv", "webm", "mpg", "mpeg", "3gp",
            "mp3", "m4a", "aac", "wav", "aiff", "flac", "ogg", "opus"
        ]
        if mediaExts.contains(ext) {
            ShareEntryDispatcher.openInMediaGallery(localURL: url)
        } else {
            ShareEntryDispatcher.openInCodeEditor(localURL: url)
        }
    }
}

#endif
