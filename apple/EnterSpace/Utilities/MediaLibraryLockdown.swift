//
//  MediaLibraryLockdown.swift
//  EnterSpace
//
//  Photos, Theater and Music each combine several storage locations, with
//  indexes, thumbnails and queues of their own. While any storage a library
//  includes is locked, the whole library is: nothing in it has to be told apart.
//

#if !os(tvOS)
import SwiftUI

enum MediaLibraryKind: Sendable, CaseIterable {
    case photos, theater, music

    var roamingDomain: MediaSourceRoaming.Domain {
        switch self {
        case .photos: return .photos
        case .theater: return .theater
        case .music: return .music
        }
    }
}

@MainActor
enum MediaLibraryLockdown {
    /// The storage the Theater or Music library is made of. Both keep the list
    /// where it is readable without opening the library. A list that arrived
    /// from another device and is about to be adopted counts too.
    static func savedRemotes(_ kind: MediaLibraryKind) -> [String] {
        let local: [String]
        switch kind {
        case .theater: local = TheaterLibrary.shared.sources.map(\.remote)
        case .music: local = MusicLibrary.shared.sources.map(\.remote)
        case .photos: local = PhotosLibraryCoordinator.shared.sources.map(\.remote)
        }
        return local + (MediaSourceRoaming.pendingAdoption(kind.roamingDomain)?.sources.map(\.remote) ?? [])
    }

    /// Like `savedRemotes`, reading the Photos list from its index first. Nil
    /// when it cannot be read.
    static func remotes(_ kind: MediaLibraryKind) async -> [String]? {
        if kind == .photos {
            guard let linked = await PhotosLibraryCoordinator.shared.linkedRemotes() else { return nil }
            return linked + savedRemotes(kind)
        }
        return savedRemotes(kind)
    }

    /// Whether the Theater or Music library is locked right now, for places
    /// that cannot wait: CarPlay lists and playback.
    static func isLocked(_ kind: MediaLibraryKind,
                         controller: RemoteLockdownController? = nil) -> Bool {
        let controller = controller ?? .shared
        guard controller.hasLockdownRemotes else { return false }
        return savedRemotes(kind).contains { controller.isLocked($0) }
    }

    /// Stop what is playing or listed from a library that is now locked.
    static func enforce() {
        if isLocked(.music), MusicPlayer.shared.isActive {
            MusicPlayer.shared.stop()
        }
        #if os(iOS)
        if isLocked(.theater) {
            CarPlayTheaterPlayer.shared.stopIfPlaying()
        }
        #endif
    }
}

/// A library's screen, or the unlock screen while any of its storage is locked.
/// The library is not built while locked, so nothing in it lists or loads.
struct MediaLibraryLockdownGate<Content: View>: View {
    let kind: MediaLibraryKind
    var onClose: (() -> Void)?
    @ViewBuilder let content: () -> Content

    @ObservedObject private var controller = RemoteLockdownController.shared
    @Environment(\.dismiss) private var dismiss
    private enum Contents {
        case unchecked
        case known([String])
        case unreadable
    }
    @State private var contents = Contents.unchecked

    var body: some View {
        let _ = controller.revision
        Group {
            if !controller.hasLockdownRemotes {
                content()
            } else {
                switch contents {
                case .unchecked:
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .known(let remotes):
                    let locked = remotes.filter { controller.isLocked($0) }
                    if locked.isEmpty {
                        content()
                    } else {
                        lockScreen { await controller.unlock(allOf: locked) }
                    }
                case .unreadable:
                    if controller.anyLocked {
                        lockScreen { await controller.unlockAll() }
                    } else {
                        content()
                    }
                }
            }
        }
        .task(id: controller.revision) {
            guard controller.hasLockdownRemotes else { return }
            if let remotes = await MediaLibraryLockdown.remotes(kind) {
                contents = .known(Array(Set(remotes)).sorted())
            } else {
                contents = .unreadable
            }
        }
    }

    private func lockScreen(unlock: @escaping () async -> Bool) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("This library includes locked storage")
                .font(.headline)
                .multilineTextAlignment(.center)
            Button("Unlock") {
                Task { _ = await unlock() }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("lockdown-library-unlock")
            if let message = controller.failureMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            #if os(iOS)
            Button("Close") { onClose?() ?? dismiss() }
            #else
            if let onClose {
                Button("Close", action: onClose)
            }
            #endif
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
