//
//  PhotoSlideshowWidget.swift
//  EnterSpaceWidgets
//
//  Widget 1 — rotates through favorite / recent photos, one per timeline
//  entry (~every 20 min). Tap deep-links into the photo's folder in the app.
//  Sizes: systemSmall / systemMedium / systemLarge.
//
//  The provider reads the app-written WidgetPhotoSnapshot and loads the
//  pre-rendered thumbnail JPEGs from the App-Group thumbnail directory (the
//  originals are encrypted and far too heavy to decode in-widget).
//

import WidgetKit
import SwiftUI

// MARK: - Entry

struct PhotoEntry: TimelineEntry {
    let date: Date
    let item: WidgetPhotoItem?
    let image: Image?
    let total: Int
    let index: Int
    let seed: UInt64
}

// MARK: - Provider

struct PhotoProvider: TimelineProvider {

    func placeholder(in context: Context) -> PhotoEntry {
        PhotoEntry(date: Date(), item: nil, image: nil, total: 0, index: 0, seed: 1)
    }

    func getSnapshot(in context: Context, completion: @escaping (PhotoEntry) -> Void) {
        let snap = WidgetSharing.read(WidgetPhotoSnapshot.self, from: .photo) ?? .empty
        let first = snap.items.first
        completion(PhotoEntry(date: Date(), item: first,
                              image: first.flatMap(loadImage),
                              total: snap.items.count, index: 0, seed: 1))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PhotoEntry>) -> Void) {
        let snap = WidgetSharing.read(WidgetPhotoSnapshot.self, from: .photo) ?? .empty
        let items = snap.items
        let now = Date()
        let step: TimeInterval = 20 * 60   // a new photo every 20 minutes

        guard !items.isEmpty else {
            let entry = PhotoEntry(date: now, item: nil, image: nil,
                                   total: 0, index: 0, seed: 1)
            // Retry in ~30 min in case the app fills the snapshot.
            completion(Timeline(entries: [entry], policy: .after(now.addingTimeInterval(1800))))
            return
        }

        // Build up to 12 entries cycling through the photos, varying the star
        // seed each frame so the backdrop shifts subtly between refreshes.
        let count = min(12, max(items.count, 6))
        var entries: [PhotoEntry] = []
        for i in 0..<count {
            let idx = i % items.count
            let item = items[idx]
            let date = now.addingTimeInterval(Double(i) * step)
            entries.append(PhotoEntry(
                date: date, item: item, image: loadImage(item),
                total: items.count, index: idx, seed: UInt64(idx + 1) &* 2654435761))
        }
        let reload = now.addingTimeInterval(Double(count) * step)
        completion(Timeline(entries: entries, policy: .after(reload)))
    }

    private func loadImage(_ item: WidgetPhotoItem) -> Image? {
        guard let dir = WidgetSharing.photoThumbsDirectory() else { return nil }
        return PlatformImage.image(contentsOf: dir.appendingPathComponent(item.thumbFile))
    }
}

// MARK: - View

struct PhotoWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: PhotoEntry

    var body: some View {
        content
            .widgetURL(entry.item?.deepLink.flatMap(URL.init(string:)))
    }

    @ViewBuilder
    private var content: some View {
        if let image = entry.image {
            // The photo IS the content, aspect-filled edge-to-edge as the
            // widget's container background; the star field shows through any
            // letterboxing. The caption floats on top.
            Color.clear
                .overlay(alignment: .bottomLeading) {
                    if family != .systemSmall, let name = entry.item?.name {
                        caption(name)
                    }
                }
                .containerBackground(for: .widget) {
                    ZStack {
                        WidgetStarField(seed: entry.seed, starCount: 60)
                        image
                            .resizable()
                            .scaledToFill()
                    }
                    .ignoresSafeArea()
                }
        } else {
            // Empty / no-data state — branded placeholder over the starfield.
            VStack(spacing: 6) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.85))
                Text("No favorite photos yet")
                    .font(.caption2.weight(.medium))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 8)
                Text("Star photos in Enter Space")
                    .font(.system(size: 9))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .starFieldContainerBackground(seed: entry.seed, starCount: 80)
        }
    }

    private func caption(_ name: String) -> some View {
        Text(name)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(8)
    }
}

// MARK: - Widget

struct PhotoSlideshowWidget: Widget {
    let kind = "EnterSpacePhotoSlideshow"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: PhotoProvider()) { entry in
            PhotoWidgetView(entry: entry)
        }
        .configurationDisplayName("Photo Slideshow")
        .description("Rotates through your favorite photos in Enter Space.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

#if DEBUG
#Preview("Photo · Medium", as: .systemMedium) {
    PhotoSlideshowWidget()
} timeline: {
    PhotoEntry(date: .now, item: nil, image: nil, total: 0, index: 0, seed: 3)
}
#endif
