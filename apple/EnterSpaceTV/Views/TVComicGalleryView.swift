//
//  TVComicGalleryView.swift
//  EnterSpaceTV
//
//  Loading shell for comic-archive viewing on tvOS. Owns the
//  download → encrypted-extract → cleanup pipeline for a single
//  archive, then hands the resulting per-page `EncryptedComicPageMediaItem`s
//  off to `TVMediaGalleryView` (the regular slideshow viewer) so comics
//  share the full media-slideshow UI — same overlay, same Up-tap
//  controls, same play/pause/loop/shuffle/interval, same cross-dissolve
//  transitions. There is intentionally no custom comic-only pager here
//  anymore; the only thing this view does is host the loading HUD and
//  hold session cleanup state across the gallery's lifetime.
//
//  Pipeline:
//    1. Shows a download progress HUD (CBZGalleryOpener streams bytes
//       and our KVO observer advances the bar).
//    2. Flips to an indeterminate "Extracting pages" HUD while
//       per-page encryption finishes.
//    3. Builds `EncryptedComicPageMediaItem` instances from the
//       ComicSessionRegistry, then presents `TVMediaGalleryView` with
//       the prebuilt-items initializer.
//    4. On disappear: deletes the encrypted-page folder and drops the
//       session key from memory.
//

import SwiftUI
import CryptoKit
import MediaStream

/// Drives the `fullScreenCover(item:)` presentation. Identifiable so
/// SwiftUI rebuilds the view on each open (rather than caching state
/// from a prior comic).
struct TVComicTarget: Identifiable {
    let id = UUID()
    let remote: String
    let file: RemoteFile
    let decodeBase64Names: Bool
}

struct TVComicGalleryView: View {
    let target: TVComicTarget

    @Environment(\.dismiss) private var dismiss

    // Pipeline state
    @State private var pages: [EncryptedComicPageMediaItem] = []
    @State private var initialPage: Int = 0
    @State private var loadingPhase: LoadingPhase = .downloading(progress: 0)
    @State private var errorMessage: String? = nil
    @State private var cleanupPath: String? = nil
    @State private var sessionID: UUID? = nil
    @State private var downloadProgress = Progress(totalUnitCount: 100)
    @State private var downloadProgressObservation: NSKeyValueObservation? = nil

    private enum LoadingPhase {
        case downloading(progress: Double)
        case extracting
        case ready
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch loadingPhase {
            case .downloading(let progress):
                loadingHUD(stage: "Downloading", progress: progress)
            case .extracting:
                loadingHUD(stage: "Extracting pages", progress: nil)
            case .ready:
                // The full media slideshow UI — same view that handles
                // remote files. Comic pages are just `any MediaItem`
                // instances from its perspective.
                TVMediaGalleryView(
                    items: pages.map { $0 as any MediaItem },
                    sessionTitle: target.decodeBase64Names ? target.file.decodedDisplayName : target.file.name,
                    remoteForStorage: target.remote,
                    initialIndexResolver: { initialPage },
                    onIndexChange: { newIndex in
                        // iCloud KVS bookmark — keyed against the source
                        // archive path (NOT the per-session temp folder)
                        // so the bookmark survives session teardown and
                        // syncs cross-device.
                        PlaybackPositionStore.saveComicPage(
                            remote: target.remote,
                            path: target.file.path,
                            page: newIndex
                        )
                    }
                )
            }

            if let errorMessage {
                errorPanel(errorMessage)
            }
        }
        .task {
            await loadComic()
        }
        .onDisappear {
            downloadProgressObservation?.invalidate()
            downloadProgressObservation = nil
            // Wipe extracted page folder + drop session key from memory.
            if let cleanupPath {
                let url = URL(fileURLWithPath: cleanupPath)
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            if let sessionID {
                ComicSessionRegistry.shared.unregister(sessionID)
            }
        }
    }

    // MARK: - Loading HUD

    @ViewBuilder
    private func loadingHUD(stage: String, progress: Double?) -> some View {
        VStack(spacing: 24) {
            Image(systemName: "book.pages")
                .font(.system(size: 72, weight: .light))
                .foregroundColor(.white.opacity(0.75))
            Text(stage)
                .font(.title2)
                .foregroundColor(.white)
            Text(target.decodeBase64Names ? target.file.decodedDisplayName : target.file.name)
                .font(.headline)
                .foregroundColor(.white.opacity(0.7))
                .lineLimit(1)
                .truncationMode(.middle)
            if let progress {
                ProgressView(value: max(0, min(progress, 1)))
                    .progressViewStyle(.linear)
                    .tint(.white)
                    .frame(width: 600)
                Text("\(Int(progress * 100))%")
                    .font(.body.monospacedDigit())
                    .foregroundColor(.white.opacity(0.7))
            } else {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
            }
        }
        .padding(48)
    }

    // MARK: - Error

    @ViewBuilder
    private func errorPanel(_ message: String) -> some View {
        VStack(spacing: 24) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 64))
                .foregroundColor(.orange)
            Text("Could not open comic")
                .font(.title2.weight(.semibold))
                .foregroundColor(.white)
            Text(message)
                .font(.body)
                .foregroundColor(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 800)
            Button("Close") { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(.white.opacity(0.2))
                .padding(.top, 12)
        }
        .padding(48)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    // MARK: - Loading pipeline

    private func loadComic() async {
        downloadProgressObservation = downloadProgress.observe(\.fractionCompleted, options: [.new]) { dp, _ in
            let fraction = dp.fractionCompleted
            Task { @MainActor in
                if case .downloading = loadingPhase {
                    loadingPhase = .downloading(progress: fraction)
                }
            }
        }

        do {
            let comic = try await CBZGalleryOpener.openRemote(
                remote: target.remote,
                file: target.file,
                decodeBase64Names: target.decodeBase64Names,
                progress: downloadProgress
            )

            await MainActor.run {
                loadingPhase = .extracting
            }

            guard let registry = ComicSessionRegistry.shared.session(for: comic.sessionID) else {
                throw NSError(domain: "TVComicGalleryView", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "Comic session was not registered"])
            }

            let items = registry.pages.map { p in
                EncryptedComicPageMediaItem(encryptedURL: p.encryptedURL,
                                            filename: p.displayFilename,
                                            sessionKey: registry.key)
            }

            // Resume from saved bookmark unless the bookmark is at the
            // last page (re-open starts the comic from the beginning).
            var startIndex = 0
            if let saved = PlaybackPositionStore.loadComicPage(remote: comic.sourceRemote, path: comic.sourcePath) {
                let lastIndex = max(0, items.count - 1)
                if saved >= 0 && saved < items.count && saved != lastIndex {
                    startIndex = saved
                }
            }

            await MainActor.run {
                pages = items
                initialPage = startIndex
                cleanupPath = comic.cleanupPath
                sessionID = comic.sessionID
                loadingPhase = .ready
            }
        } catch {
            await MainActor.run {
                errorMessage = error.localizedDescription
            }
        }
    }
}
