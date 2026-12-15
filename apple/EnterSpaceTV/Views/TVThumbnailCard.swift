//
//  TVThumbnailCard.swift
//  EnterSpaceTV
//
//  Reusable focusable card for the tvOS UI.
//  When a thumbnail is present, the card height adapts to the image's natural
//  aspect ratio so cover art and posters render without blank space.
//

import SwiftUI
import MediaStream

struct TVThumbnailCard: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String = "folder"
    var tint: Color = .accentColor
    /// Provider type for branded icon — when set, overrides systemImage
    var providerType: String? = nil
    /// Optional thumbnail image — when set, overrides systemImage/providerType
    var thumbnailImage: UIImage? = nil
    /// Filename for VR projection auto-detection (SBS/TB thumbnail cropping)
    var vrDetectFilename: String? = nil

    @Environment(\.isFocused) private var isFocused

    /// Card width — consistent across all uses so grid columns align.
    private let cardWidth: CGFloat = 300

    private var detectedProjection: VRProjection? {
        guard let name = vrDetectFilename else { return nil }
        return VRFilenameDetector.detect(filename: name)
    }

    /// The effective aspect ratio of the thumbnail after VR cropping.
    private var imageAspectRatio: CGFloat? {
        guard let image = thumbnailImage else { return nil }
        let w = image.size.width
        let h = image.size.height
        guard w > 0, h > 0 else { return nil }

        if detectedProjection?.isSBS == true {
            return (w / 2) / h
        } else if detectedProjection?.isTB == true {
            return w / (h / 2)
        }
        return w / h
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Image area — height adapts to thumbnail aspect ratio
            ZStack(alignment: .topLeading) {
                if let thumbnail = thumbnailImage {
                    if detectedProjection?.isSBS == true {
                        // SBS: show left half only
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: cardWidth * 2)
                            .frame(width: cardWidth, alignment: .leading)
                            .clipped()
                            .aspectRatio(imageAspectRatio ?? (16.0 / 9.0), contentMode: .fit)
                    } else if detectedProjection?.isTB == true {
                        // TB: show top half only
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(height: cardWidth * 2)
                            .frame(height: cardWidth, alignment: .top)
                            .clipped()
                            .aspectRatio(imageAspectRatio ?? (16.0 / 9.0), contentMode: .fit)
                    } else {
                        // Fill edge-to-edge — height adapts to the image's natural aspect ratio
                        Image(uiImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .aspectRatio(imageAspectRatio ?? (16.0 / 9.0), contentMode: .fit)
                    }

                    // VR badge
                    if let vrProj = detectedProjection {
                        Text(vrProj.displayName)
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.blue.opacity(0.8)))
                            .padding(8)
                    }
                } else if let providerType = providerType {
                    // Provider icon placeholder — fixed 16:9
                    RoundedRectangle(cornerRadius: 16)
                        .fill(tint.opacity(0.15))
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            // Stable identity keyed on the provider type so the
                            // context-menu preview's repeated re-renders reuse the
                            // SAME icon view instead of tearing it down and
                            // recreating it each pass (which made the preview
                            // flicker while the icon reloaded).
                            TVProviderIconView(providerType: providerType, size: 44)
                                .id(providerType)
                        }
                } else {
                    // System image placeholder — fixed 16:9
                    RoundedRectangle(cornerRadius: 16)
                        .fill(tint.opacity(0.15))
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            Image(systemName: systemImage)
                                .font(.system(size: 40))
                                .foregroundStyle(tint)
                        }
                }
            }
            .frame(width: cardWidth)
            .clipShape(RoundedRectangle(cornerRadius: 16))

            // Text with horizontal padding so it doesn't clip against rounded corners
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout)
                    .fontWeight(.medium)
                    .lineLimit(isFocused ? 3 : 2)

                if let subtitle = subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(width: cardWidth - 16, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}
