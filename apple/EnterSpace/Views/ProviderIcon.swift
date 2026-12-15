//
//  ProviderIcon.swift
//  Enter Space
//
//  Created by Claude on 1/20/26.
//

import SwiftUI

struct ProviderIcon: View {
    let providerType: String
    var size: CGFloat = 20
    var isEnabled: Bool = true  // Whether this remote is enabled in file provider
    var useOriginalColors: Bool = false  // Force original icon colors (for showcase)

    private var tintColor: Color {
        if useOriginalColors {
            return .clear  // Won't be used
        }
        return isEnabled ? .accentColor : .gray
    }

    var body: some View {
        if Provider.hasBrandedIcon(for: providerType) {
            // Use branded asset — pre-scale to exact pixel size so macOS
            // Picker/Menu contexts render it correctly (AppKit ignores
            // SwiftUI .frame() on resizable images in popup menus).
            #if os(macOS)
            if let nsImage = NSImage(named: Provider.iconAsset(for: providerType)) {
                let scaled: NSImage = {
                    let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
                        // ASPECT-FIT, not fill. `draw(in:)` stretches the source
                        // to whatever rect it is handed, so a non-square asset
                        // came out distorted in the square box below.
                        Self.drawAspectFit(nsImage, in: rect)
                        return true
                    }
                    if !useOriginalColors {
                        img.isTemplate = true
                    }
                    return img
                }()
                if useOriginalColors {
                    Image(nsImage: scaled)
                } else {
                    Image(nsImage: scaled)
                        .foregroundColor(tintColor)
                }
            }
            #else
            if useOriginalColors {
                Image(Provider.iconAsset(for: providerType))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                Image(Provider.iconAsset(for: providerType))
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .foregroundColor(tintColor)
            }
            #endif
        } else {
            #if os(macOS)
            // SAME REASON AS THE BRANDED PATH ABOVE, and it was missing here.
            //
            // AppKit ignores SwiftUI `.frame()` on a resizable image inside a
            // Picker/Menu, so `.resizable().frame(width:height:)` on an SF
            // Symbol is not a size — it is a suggestion the popup discards. A
            // provider with no branded asset (WebDAV has no imageset) fell
            // through to here, and in the serve editor's Remote picker its
            // symbol rendered wide and stretched next to the remote's name.
            // Pre-rendering to an exact square, the way branded icons already
            // were, is what actually constrains it.
            if let symbol = NSImage(systemSymbolName: Provider.fallbackIcon(for: providerType),
                                    accessibilityDescription: nil) {
                // Built in a closure, not statement-by-statement: `isTemplate`
                // is an assignment, and a ViewBuilder tries to read a bare
                // statement as a view ("type '()' cannot conform to 'View'").
                let scaled: NSImage = {
                    let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
                        Self.drawAspectFit(symbol, in: rect)
                        return true
                    }
                    img.isTemplate = true
                    return img
                }()
                Image(nsImage: scaled)
                    .foregroundColor(tintColor)
            }
            #else
            Image(systemName: Provider.fallbackIcon(for: providerType))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .foregroundColor(tintColor)
            #endif
        }
    }

    #if os(macOS)
    /// Draw `image` centred inside `rect` at its own aspect ratio.
    ///
    /// `NSImage.draw(in:)` scales to FILL the destination, so handing it a
    /// square rect silently distorts anything that is not square.
    private static func drawAspectFit(_ image: NSImage, in rect: NSRect) {
        let s = image.size
        guard s.width > 0, s.height > 0 else {
            image.draw(in: rect)
            return
        }
        let scale = min(rect.width / s.width, rect.height / s.height)
        let w = s.width * scale, h = s.height * scale
        image.draw(in: NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h))
    }
    #endif
}
