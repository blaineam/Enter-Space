//
//  TVTheaterPoster.swift
//  EnterSpaceTV
//
//  tvOS async poster / backdrop image loader for the Theater UI. Pulls TMDB
//  artwork through the SAME encrypted `ArtworkCache` (+ `TMDBTransport`) the
//  iOS/macOS Theater UI uses via `TheaterLibrary.shared`, so nothing is
//  re-downloaded across platforms — the app-group cache is shared. Decodes
//  the platform-neutral `Data` the cache returns into a `UIImage` for tvOS.
//
//  The macOS/iOS `TheaterArtworkView` is AppKit/UIKit-flavoured and stays
//  excluded from tvOS; this is the thin tvOS equivalent.
//

import SwiftUI

/// Async poster/backdrop image for a TMDB image path. Loads through the shared
/// `ArtworkCache`, shows a placeholder while loading / on miss.
struct TVTheaterPoster: View {
    /// TMDB relative image path (e.g. "/abc.jpg"). nil renders the placeholder.
    let path: String?
    /// Which TMDB size tier to fetch.
    var size: TMDBClient.ImageSize = .w342
    /// Aspect ratio of the frame — 2:3 for posters, 16:9 for episode stills.
    /// nil ⇒ BACKDROP MODE: the view adopts whatever frame the parent
    /// proposes, scales the art to FILL it, and clips hard to that frame with
    /// no corner rounding — full-bleed headers apply their own fade/clip.
    /// (The fixed-aspect fit mode made detail backdrops narrower than their
    /// full-width gradient overlays, leaving hard art edges mid-screen.)
    var aspectRatio: CGFloat? = 2.0 / 3.0
    /// Placeholder glyph when no artwork is available.
    var placeholderSystemImage: String = "film"
    /// Entry-aware no-TMDB fallback: when `path` is nil (or its load fails)
    /// and this is set, the view falls back to a cached/generated frame
    /// grab of the entry's own video, then to a monogram placeholder —
    /// so a keyless library still renders real poster cards. TMDB art
    /// always wins when `path` is present.
    var fallbackEntry: TheaterEntry? = nil

    @State private var image: UIImage?
    @State private var loadFailed = false

    var body: some View {
        Group {
            if let aspectRatio {
                layers
                    .aspectRatio(aspectRatio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                layers
                    .clipped()
            }
        }
        .task(id: loadKey) { await load() }
    }

    /// Reload when either the TMDB path OR the fallback entry changes (a
    /// nil path is shared by every unresolved entry, so it can't key alone).
    private var loadKey: String {
        (path ?? "") + "\u{1F}" + (fallbackEntry?.id ?? "")
    }

    private var layers: some View {
        ZStack {
            if let image {
                Rectangle()
                    .fill(Color.secondary.opacity(0.18))
                    .overlay {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.18))
                    .overlay {
                        if !loadFailed && (path != nil || fallbackEntry != nil) {
                            ProgressView()
                        } else if loadFailed, let entry = fallbackEntry {
                            // No TMDB art and no grabbable frame — monogram
                            // beats a gray film glyph.
                            TheaterMonogramView(title: entry.title)
                        } else {
                            Image(systemName: placeholderSystemImage)
                                .font(.system(size: 44))
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
    }

    private func load() async {
        image = nil
        loadFailed = false
        // Screenshot automation: PD demo posters from the host media dir.
        if EnterSpaceScreenshotMode.isActive {
            if let path, path.hasPrefix("demo:"),
               let demo = EnterSpaceScreenshotMode.demoPosterImage(forDemoPath: path) {
                image = demo
            } else {
                loadFailed = true
            }
            return
        }
        let library = TheaterLibrary.shared
        if let path, !path.isEmpty {
            if let data = try? await library.artworkCache.fetch(
                path: path, size: size, transport: library.transport),
               let decoded = UIImage(data: data) {
                image = decoded
                return
            }
        }
        // TMDB art unavailable (no path — unresolved entry — or the fetch
        // failed) — frame-grab fallback for the entry's own video.
        if let entry = fallbackEntry,
           let data = await TheaterFrameGrab.posterData(for: entry,
                                                        cache: library.artworkCache),
           let decoded = UIImage(data: data) {
            image = decoded
            return
        }
        // Scrolled away mid-grab: not a failure, the next appearance retries.
        if Task.isCancelled { return }
        loadFailed = true
    }
}
