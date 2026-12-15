//
//  EnterSpaceWatchComplication.swift
//  EnterSpaceWatchComplication
//
//  WidgetKit watch complication (Phase 3) that flips through the images of
//  a synced folder on the watch face. The watch app distils the chosen
//  folder into a tiny App-Group snapshot (poster thumbnails only); this
//  extension reads it and renders one image per timeline frame, advancing
//  on a fixed cadence built by the PURE WatchComplicationTimeline.
//
//  Supported families: accessoryCircular + accessoryRectangular (the
//  graphic faces that can show an image) and accessoryInline (a text
//  fallback — the folder name + position, since inline can't show art).
//

import WidgetKit
import SwiftUI

// MARK: - Timeline entry

struct ImageFlipEntry: TimelineEntry {
    let date: Date
    let folderTitle: String
    /// Decoded poster for this frame, nil when the folder has no images.
    let image: UIImage?
    /// Stable id of the photo shown this frame — used to deep-link the tap into
    /// the watch app's player at exactly this photo. nil when there's no image.
    let imageID: String?
    let position: Int      // 1-based index within the folder (for inline)
    let total: Int
}

/// Deep-link URL the watch app opens when the complication is tapped — routes
/// to the tapped photo in the player. Built with URLComponents so the id is
/// percent-encoded. Kept here next to the entry so the writer (this URL) and
/// the reader (WatchDeepLink in the app) can't drift on scheme/host/param.
func complicationPhotoURL(id: String) -> URL? {
    var c = URLComponents()
    c.scheme = "respace"
    c.host = "photo"
    c.queryItems = [URLQueryItem(name: "id", value: id)]
    return c.url
}

// MARK: - Provider

struct ImageFlipProvider: TimelineProvider {

    func placeholder(in context: Context) -> ImageFlipEntry {
        ImageFlipEntry(date: Date(), folderTitle: "Photos", image: nil, imageID: nil, position: 0, total: 0)
    }

    /// Each family has its own hard image-size cap, so pick the poster sized for
    /// it (falling back to the circular base `poster` if a variant is absent):
    /// corner → ~78px, rectangular → ~400px, circular/inline → ~118px.
    private func imageData(_ image: WatchComplicationImage, family: WidgetFamily) -> Data {
        switch family {
        case .accessoryRectangular: return image.posterLarge ?? image.poster
        case .accessoryCorner:      return image.posterCorner ?? image.poster
        default:                    return image.poster
        }
    }

    func getSnapshot(in context: Context, completion: @escaping (ImageFlipEntry) -> Void) {
        let source = loadSource()
        let first = source?.images.first
        completion(ImageFlipEntry(
            date: Date(),
            folderTitle: source?.folderTitle ?? "Enter Space",
            image: first.flatMap { UIImage(data: imageData($0, family: context.family)) },
            imageID: first?.id,
            position: first == nil ? 0 : 1,
            total: source?.images.count ?? 0))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ImageFlipEntry>) -> Void) {
        let source = loadSource()
        let images = source?.images ?? []
        let title = source?.folderTitle ?? "Enter Space"

        let startIndex = nextStartIndex(imageCount: images.count)
        let frames = WatchComplicationTimeline.frames(
            imageIDs: images.map(\.id),
            start: Date(),
            startIndex: startIndex)

        let entries: [ImageFlipEntry] = frames.map { frame in
            let idx = frame.imageIndex.flatMap { images.indices.contains($0) ? $0 : nil }
            let img: UIImage? = idx.flatMap { UIImage(data: imageData(images[$0], family: context.family)) }
            let pos = (frame.imageIndex ?? -1) + 1
            return ImageFlipEntry(
                date: frame.date,
                folderTitle: title,
                image: img,
                imageID: idx.map { images[$0].id },
                position: pos,
                total: images.count)
        }

        persistStartIndex(WatchComplicationTimeline.resumeIndex(
            imageCount: images.count,
            framesPerTimeline: frames.count,
            previousStartIndex: startIndex))

        let reload = WatchComplicationTimeline.reloadDate(afterLastFrame: frames)
        completion(Timeline(entries: entries, policy: .after(reload)))
    }

    // MARK: App-group I/O

    private func loadSource() -> WatchComplicationSource? {
        guard let url = WatchComplicationSharing.sourceURL(),
              let data = try? Data(contentsOf: url) else { return nil }
        return WatchComplicationSharing.decode(data)
    }

    private static let startIndexKey = "watch-complication-start-index"

    private func nextStartIndex(imageCount: Int) -> Int {
        guard imageCount > 0 else { return 0 }
        let suite = UserDefaults(suiteName: WatchComplicationSharing.appGroupID) ?? .standard
        let raw = suite.integer(forKey: Self.startIndexKey)
        return ((raw % imageCount) + imageCount) % imageCount
    }

    private func persistStartIndex(_ idx: Int) {
        let suite = UserDefaults(suiteName: WatchComplicationSharing.appGroupID) ?? .standard
        suite.set(idx, forKey: Self.startIndexKey)
    }
}

// MARK: - View

struct ImageFlipView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ImageFlipEntry

    var body: some View {
        content
            // Tapping the complication deep-links into the player at THIS photo.
            .widgetURL(entry.imageID.flatMap { complicationPhotoURL(id: $0) })
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryInline:
            // Inline can't render an image — it's a single line of text.
            if entry.total > 0 {
                Text("\(entry.folderTitle) \(entry.position)/\(entry.total)")
            } else {
                Text("Enter Space")
            }
        default:
            // Circular + rectangular (+ corner): the PHOTO is the CONTENT,
            // aspect-FILLED to cover the whole widget; WidgetKit masks it to the
            // family's shape (circle / rounded rect). It must be the content (not
            // just the containerBackground — a clear-content + image-background
            // rendered all black). A plain background sits behind for the
            // required container background; empty folders show the system gray.
            // Apple's documented full-bleed accessory pattern: a plain
            // resizable + scaledToFill image as the CONTENT (NO frame,
            // GeometryReader, or clipShape — each of those broke the small
            // families in earlier builds). WidgetKit fills + masks it to the
            // family's shape. containerBackground is required.
            imageContent
                .containerBackground(for: .widget) { Color.black }
        }
    }

    /// On a TINTED watch face (accented rendering mode), WidgetKit ignores a
    /// full-color image's colors and flat-fills it by alpha — an opaque photo
    /// becomes a solid blob of the face's tint. `.accentedDesaturated` instead
    /// has WidgetKit desaturate the photo to a luminance map and tint THAT, so
    /// the photo's detail survives while still taking the user's watch color.
    /// Full-color faces ignore the mode and show the photo in full color.
    @ViewBuilder
    private var imageContent: some View {
        if let image = entry.image {
            if #available(watchOS 11.0, *) {
                Image(uiImage: image)
                    .resizable()
                    .widgetAccentedRenderingMode(.accentedDesaturated)
                    .scaledToFill()
            } else {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }
        } else {
            AccessoryWidgetBackground()
        }
    }
}

// MARK: - Widget

struct EnterSpaceImageComplication: Widget {
    let kind = "EnterSpaceImageComplication"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ImageFlipProvider()) { entry in
            ImageFlipView(entry: entry)
        }
        .configurationDisplayName("Synced Photos")
        .description("Flips through images from a folder you sync to your watch.")
        // .accessoryCorner exists only on watchOS; the 27 SDK hard-errors it
        // out of the iOS compilation of this shared file.
        #if os(watchOS)
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryCorner, .accessoryInline])
        #else
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
        #endif
    }
}

@main
struct EnterSpaceWatchComplicationBundle: WidgetBundle {
    var body: some Widget {
        EnterSpaceImageComplication()
    }
}

// MARK: - Previews (prove the image renders per family, independent of any
// snapshot data — open this file in Xcode and check each family's canvas)

#if DEBUG
import UIKit

/// A synthetic "photo" (teal field with an orange disc) so the preview tests the
/// RENDER, not the data pipeline. If a family's canvas shows this, the view is
/// fine and any blankness on-device is a DATA issue; if a family's canvas is
/// blank, that family genuinely can't render a full-bleed image.
private func complicationPreviewImage() -> UIImage {
    // Must stay UNDER the smallest family cap — CORNER (~81.6pt; a
    // UIImage(data:) is scale-1, so px == pt). 300px and 110px both threw
    // ArchivingError: imageTooLarge → the preview canvas crashed. 78px
    // matches the on-device small poster and renders on all families.
    let n = 78
    let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(UIColor(red: 0.0, green: 0.6, blue: 0.7, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: n, height: n))
    ctx.setFillColor(UIColor(red: 1.0, green: 0.55, blue: 0.0, alpha: 1).cgColor)
    ctx.fillEllipse(in: CGRect(x: 16, y: 16, width: 46, height: 46))
    return UIImage(cgImage: ctx.makeImage()!)
}

private func previewEntry() -> ImageFlipEntry {
    ImageFlipEntry(date: .now, folderTitle: "Preview",
                   image: complicationPreviewImage(), imageID: "preview", position: 1, total: 1)
}

#Preview("Circular", as: .accessoryCircular) {
    EnterSpaceImageComplication()
} timeline: { previewEntry() }

#Preview("Rectangular", as: .accessoryRectangular) {
    EnterSpaceImageComplication()
} timeline: { previewEntry() }

// .accessoryCorner is watchOS-only, and the 27 SDK compiles #Preview bodies
// for every platform this file joins — gate it or the iOS build fails.
#if os(watchOS)
#Preview("Corner", as: .accessoryCorner) {
    EnterSpaceImageComplication()
} timeline: { previewEntry() }
#endif
#endif
