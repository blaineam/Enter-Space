//
//  TheaterArtworkView.swift
//  Enter Space
//
//  Reusable TMDB-artwork views for the Theater UI. They load through the
//  encrypted `ArtworkCache` (fetch-through: cache hit → disk → CDN via the
//  shared TMDBTransport), decode to a CGImage off the main actor, and hand
//  SwiftUI a decorative `Image`. Used by shelf poster cards, the backdrop
//  hero, the detail header, and episode stills.
//
//  iOS/macOS only — excluded from the EnterSpaceTV target (membership
//  exception + the `#if !os(tvOS)` guard below).
//

#if !os(tvOS)

import SwiftUI
import ImageIO

/// Loads and displays one TMDB image path at a given size tier. Shows a
/// tasteful placeholder while loading / on miss.
struct TheaterArtworkView: View {
    let path: String?
    let size: TMDBClient.ImageSize
    var contentMode: ContentMode = .fill

    @EnvironmentObject private var library: TheaterLibrary
    @State private var image: CGImage?
    @State private var isLoading = false

    var body: some View {
        ZStack {
            if let image {
                if contentMode == .fill {
                    // Overlay pattern: `.resizable().aspectRatio(.fill)`
                    // REPORTS the inflated fill size (aspect × proposed
                    // height), and `.clipped()` clips pixels, not layout —
                    // a 16:9 backdrop at height 320 reported ~569pt wide and
                    // inflated the whole Theater scroll column past iPhone
                    // screen edges (content centered → clipped BOTH sides).
                    // Color.clear reports exactly the proposal; the image
                    // fills it as an overlay with no layout footprint.
                    Color.clear
                        .overlay(
                            Image(decorative: image, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                        )
                } else {
                    Image(decorative: image, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                }
            } else {
                placeholder
            }
        }
        .clipped()
        .task(id: path) { await load() }
    }

    private var placeholder: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if isLoading {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "film")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func load() async {
        // Screenshot automation: PD demo posters from the host media dir.
        if EnterSpaceScreenshotMode.isActive {
            if let path, path.hasPrefix("demo:"),
               let demo = EnterSpaceScreenshotMode.demoPosterImage(forDemoPath: path) {
                #if canImport(UIKit)
                image = demo.cgImage
                #elseif canImport(AppKit)
                image = demo.cgImage(forProposedRect: nil, context: nil, hints: nil)
                #endif
            }
            return
        }
        guard let path, !path.isEmpty else { image = nil; return }
        // Cache-first: cgImage(forPath:size:) reads the encrypted disk/memory
        // cache without touching the network.
        if let cached = await library.artworkCache.cgImage(forPath: path, size: size) {
            image = cached
            return
        }
        // Miss — fetch-through the CDN, then decode.
        isLoading = true
        defer { isLoading = false }
        _ = try? await library.artworkCache.fetch(path: path, size: size, transport: library.transport)
        image = await library.artworkCache.cgImage(forPath: path, size: size)
    }
}

// MARK: - Entry-aware artwork (no-TMDB fallback chain)

/// Artwork for a library entry with the full fallback chain:
/// TMDB art → cached/generated frame grab → monogram placeholder.
/// Unresolved entries (no key / TMDB unreachable) get a real visual; the
/// moment TMDB art lands on the entry, it wins automatically.
struct TheaterEntryArtworkView: View {
    let entry: TheaterEntry
    /// Prefer the backdrop path (hero / detail header); posters use the default.
    var preferBackdrop = false
    var size: TMDBClient.ImageSize = .w342

    @EnvironmentObject private var library: TheaterLibrary
    @State private var grab: CGImage?
    @State private var grabFailed = false

    private var tmdbPath: String? {
        preferBackdrop ? (entry.backdropPath ?? entry.posterPath) : entry.posterPath
    }

    var body: some View {
        Group {
            if let tmdbPath, !tmdbPath.isEmpty {
                TheaterArtworkView(path: tmdbPath, size: size)
            } else if let grab {
                // Same overlay pattern as TheaterArtworkView: fill without
                // reporting the inflated size (see comment there).
                Color.clear
                    .overlay(
                        Image(decorative: grab, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                    )
                    .clipped()
            } else {
                TheaterMonogramView(title: entry.title)
                    .task(id: entry.id) { await loadGrab() }
            }
        }
    }

    private func loadGrab() async {
        guard !grabFailed else { return }
        guard let data = await TheaterFrameGrab.posterData(for: entry,
                                                           cache: library.artworkCache),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            grabFailed = true
            return
        }
        grab = image
    }
}

// MARK: - Poster card

/// A shelf poster: 2:3 artwork with the title/year beneath. Hover/focus
/// affordance on macOS + tvOS.
struct TheaterPosterCard: View {
    let entry: TheaterEntry
    var width: CGFloat = 132
    /// Called on macOS when the pointer enters/leaves — drives the dynamic hero.
    var onHoverChange: ((Bool) -> Void)? = nil

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TheaterEntryArtworkView(entry: entry, size: .w342)
                .frame(width: width, height: width * 3 / 2)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(isHovered ? 0.35 : 0.2),
                        radius: isHovered ? 12 : 6, y: isHovered ? 6 : 3)
                .scaleEffect(isHovered ? 1.04 : 1.0)
                .animation(.easeOut(duration: 0.15), value: isHovered)

            Text(entry.title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .frame(width: width, alignment: .leading)
            if let year = entry.year {
                Text(String(year))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: width, alignment: .leading)
            }
        }
        #if os(macOS)
        .onHover { hovering in
            isHovered = hovering
            onHoverChange?(hovering)
        }
        #endif
    }
}


// MARK: - Downloads shelf card

/// The Downloaded shelf's card: the same poster as everywhere else, with a
/// progress bar and a state line underneath while there is unfinished work,
/// and a long-press (right-click on macOS) menu that governs it — pause or
/// stop, resume or retry, cancel, remove.
///
/// The card keeps its poster shape whether the item is downloading or
/// finished, so a title does not change size under the user as it completes.
struct TheaterDownloadShelfCard: View {
    @ObservedObject var manager: OfflineDownloadManager
    let entry: TheaterEntry
    var width: CGFloat = 132

    var body: some View {
        let summary = TheaterOfflineMedia.summary(for: entry)
        VStack(alignment: .leading, spacing: 6) {
            TheaterEntryArtworkView(entry: entry, size: .w342)
                .frame(width: width, height: width * 3 / 2)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
                )
                .overlay(alignment: .topTrailing) {
                    if summary.isPending {
                        Image(systemName: OfflineDownloadCopy.stateBadge(summary).1)
                            .font(.caption)
                            .padding(5)
                            .background(.thinMaterial, in: Circle())
                            .padding(6)
                    }
                }
                .shadow(color: .black.opacity(0.2), radius: 6, y: 3)

            Text(entry.title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .frame(width: width, alignment: .leading)

            if summary.isPending {
                OfflineDownloadProgress(summary: summary, width: width)
            } else {
                Text("Downloaded")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: width, alignment: .leading)
            }
        }
        .contextMenu {
            OfflineDownloadMenuItems(
                manager: manager,
                ids: summary.ids,
                isStored: summary.storedCount > 0,
                onDownload: { TheaterOfflineMedia.download(entry: entry) },
                onRemove: { TheaterOfflineMedia.removeDownload(entry: entry) })
        }
    }
}

#endif
