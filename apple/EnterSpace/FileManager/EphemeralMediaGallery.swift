//
//  EphemeralMediaGallery.swift
//  Enter Space
//
//  Public surface for opening the Media Gallery anywhere in the app as a
//  short-lived viewer. On macOS this opens a window; on iOS it presents a
//  full-screen sheet. State lives only with the presenter — nothing persists
//  beyond dismissal.
//

import Foundation
import SwiftUI
import MediaStream

// MARK: - Target Builders

enum EphemeralMediaGallery {
    /// Build a gallery target for a remote item. If the item is a folder, the
    /// gallery shows that folder. If it is a file, the gallery shows its parent
    /// folder and starts the slideshow on that file.
    static func target(forRemote remote: String,
                       file: RemoteFile,
                       remoteDisplayName: String? = nil,
                       sortOrderRaw: String? = nil,
                       sortAscending: Bool? = nil,
                       decodeBase64Names: Bool = false) -> MediaGalleryTarget {
        let displayRemote = remoteDisplayName ?? remote
        if file.isDir {
            // Folder → list everything under it
            var folderPath = file.path
            if folderPath.hasPrefix("/") { folderPath = String(folderPath.dropFirst()) }
            let title = "\(displayRemote): \(file.name.isEmpty ? "/" : file.name)"
            return MediaGalleryTarget.remote(
                name: remote,
                path: folderPath,
                title: title,
                initialFile: nil,
                sortOrderRaw: sortOrderRaw,
                sortAscending: sortAscending,
                decodeBase64Names: decodeBase64Names
            )
        } else {
            // File → list parent folder, start on this file
            let parent = (file.path as NSString).deletingLastPathComponent
            var folderPath = parent
            if folderPath.hasPrefix("/") { folderPath = String(folderPath.dropFirst()) }
            let title = "\(displayRemote): \(parent.isEmpty ? "/" : (parent as NSString).lastPathComponent)"
            return MediaGalleryTarget.remote(
                name: remote,
                path: folderPath,
                title: title,
                initialFile: file.name,
                sortOrderRaw: sortOrderRaw,
                sortAscending: sortAscending,
                decodeBase64Names: decodeBase64Names
            )
        }
    }

    /// Build a gallery target for a local URL (file or directory).
    static func target(forLocal url: URL, isDirectory: Bool) -> MediaGalleryTarget {
        if isDirectory {
            return MediaGalleryTarget.local(
                folderPath: url.path,
                title: url.lastPathComponent,
                initialFile: nil
            )
        } else {
            let folder = url.deletingLastPathComponent()
            return MediaGalleryTarget.local(
                folderPath: folder.path,
                title: folder.lastPathComponent,
                initialFile: url.lastPathComponent
            )
        }
    }
}

// MARK: - SwiftUI Presentation

extension View {
    /// Present an ephemeral Media Gallery for the given target. On macOS opens a
    /// new window; on iOS presents a full-screen sheet. The binding is reset to
    /// nil when the gallery dismisses so no state lingers.
    func ephemeralMediaGallerySheet(target: Binding<MediaGalleryTarget?>) -> some View {
        modifier(EphemeralMediaGalleryModifier(target: target))
    }
}

private struct EphemeralMediaGalleryModifier: ViewModifier {
    @Binding var target: MediaGalleryTarget?

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .onChange(of: target) { _, newValue in
                guard let newValue else { return }
                openWindow(id: "media-gallery-window", value: newValue)
                // Window is now self-owned; clear the binding so the same target
                // can be requested again later.
                target = nil
            }
        #else
        content
            .fullScreenCover(item: $target) { current in
                NavigationStack {
                    MediaGalleryWindowView(target: current, onDismiss: {
                        // Stop playback AFTER the dismiss animation
                        // settles. Calling pauseAllPlayers() inline
                        // during the SwiftUI fullScreenCover dismiss
                        // raced with the gallery's own AVPlayer
                        // teardown and crashed the app a moment after
                        // the cover slid down — the same player got
                        // touched twice from different actors. A
                        // single-runloop hop is enough for the cover
                        // to fully tear down its players first.
                        target = nil
                        DispatchQueue.main.async {
                            MediaPlaybackService.shared.pauseAllPlayers()
                        }
                    })
                }
                // Pause memory-heavy background syncing while the user is
                // viewing/playing media in this ephemeral gallery
                // (ActiveUseGate, ref-counted so nesting is safe).
                .onAppear { ActiveUseGate.shared.begin() }
                .onDisappear { ActiveUseGate.shared.end() }
            }
        #endif
    }
}
