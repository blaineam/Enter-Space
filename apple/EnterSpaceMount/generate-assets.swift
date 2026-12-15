#!/usr/bin/env swift
//
// generate-assets.swift
// Generates the EnterSpaceMount app icon (.icns) and DMG background image.
//
// Usage:
//   swift generate-assets.swift <source-icon-png> <output-dir>
//
// Outputs:
//   <output-dir>/AppIcon.icns          — app icon with "MOUNT" badge
//   <output-dir>/dmg-background.png    — styled DMG installer background (660×400)
//   <output-dir>/dmg-background@2x.png — 2x retina variant (1320×800)
//

import AppKit
import CoreGraphics
import Foundation

// ---------------------------------------------------------------------------
// MARK: - Helpers
// ---------------------------------------------------------------------------

func loadImage(at path: String) -> NSImage {
    guard let img = NSImage(contentsOfFile: path) else {
        fputs("ERROR: Cannot load image at \(path)\n", stderr)
        exit(1)
    }
    return img
}

/// Draw into an NSImage of the given size.
func renderImage(size: NSSize, _ draw: (NSGraphicsContext) -> Void) -> NSImage {
    let img = NSImage(size: size)
    img.lockFocus()
    if let ctx = NSGraphicsContext.current {
        draw(ctx)
    }
    img.unlockFocus()
    return img
}

/// Render at an EXACT pixel size, defeating retina auto-scaling.
///
/// `NSImage.lockFocus()` on a retina display silently doubles every
/// drawing operation into a 2× backing store — fine for icons (which
/// Apple's `.icns` format carries scale metadata for), disastrous for
/// a DMG background. The JPEG that comes out of a 660×400 NSImage on
/// a retina Mac is 1320×800 PIXELS with no metadata declaring it as
/// @2x. Finder, having no `@2x` convention for JPEGs, treats the
/// 1320 px as 1320 PT and tries to fit a 1320 pt wide image into a
/// 660 pt window — the right half gets cropped and you see white
/// space where the missing image content should be.
///
/// Fix: render directly into an `NSBitmapImageRep` sized in pixels,
/// no NSImage auto-scaling in the loop. The resulting JPEG is
/// exactly 660×400 px and Finder displays it 1-for-1.
func renderImageExactPixels(size: NSSize, _ draw: (NSGraphicsContext) -> Void) -> NSImage {
    let w = Int(size.width)
    let h = Int(size.height)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: w, pixelsHigh: h,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    ) else {
        fputs("ERROR: Failed to create NSBitmapImageRep\n", stderr)
        exit(1)
    }
    rep.size = size  // declare point size = pixel size (1× backing)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    draw(ctx)
    let img = NSImage(size: size)
    img.addRepresentation(rep)
    return img
}

func pngData(from image: NSImage) -> Data {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        fputs("ERROR: Failed to create PNG data\n", stderr)
        exit(1)
    }
    return png
}

func jpegData(from image: NSImage, quality: Double = 0.6) -> Data {
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let jpeg = rep.representation(using: .jpeg,
                                        properties: [.compressionFactor: quality]) else {
        fputs("ERROR: Failed to create JPEG data\n", stderr)
        exit(1)
    }
    return jpeg
}

// ---------------------------------------------------------------------------
// MARK: - Icon Generation (source icon + "MOUNT" badge bottom-right)
// ---------------------------------------------------------------------------

func generateIcon(source: NSImage, size: CGFloat) -> NSImage {
    return renderImage(size: NSSize(width: size, height: size)) { _ in
        // Draw the source icon
        source.draw(in: NSRect(x: 0, y: 0, width: size, height: size),
                    from: .zero, operation: .sourceOver, fraction: 1.0)

        // Badge dimensions
        let badgeHeight = size * 0.22
        let badgeWidth  = size * 0.52
        let badgeX      = size - badgeWidth - size * 0.04
        let badgeY      = size * 0.04
        let cornerRadius = badgeHeight * 0.35

        let badgeRect = NSRect(x: badgeX, y: badgeY, width: badgeWidth, height: badgeHeight)
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: cornerRadius, yRadius: cornerRadius)

        // Badge background — dark blue matching Enter Space brand
        // Gradient: #1a3abf → #3767FF
        let gradient = NSGradient(
            starting: NSColor(red: 0.10, green: 0.23, blue: 0.75, alpha: 1.0),
            ending:   NSColor(red: 0.216, green: 0.404, blue: 1.0, alpha: 1.0)
        )
        gradient?.draw(in: badgePath, angle: 90)

        // Subtle border
        NSColor(white: 1.0, alpha: 0.3).setStroke()
        badgePath.lineWidth = size * 0.005
        badgePath.stroke()

        // "MOUNT" text
        let fontSize = badgeHeight * 0.52
        let font = NSFont.systemFont(ofSize: fontSize, weight: .heavy)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraphStyle,
            .kern: fontSize * 0.08
        ]
        let text = "MOUNT"
        let textSize = text.size(withAttributes: attrs)
        let textRect = NSRect(
            x: badgeX + (badgeWidth - textSize.width) / 2,
            y: badgeY + (badgeHeight - textSize.height) / 2,
            width: textSize.width,
            height: textSize.height
        )
        text.draw(in: textRect, withAttributes: attrs)
    }
}

func createIconset(source: NSImage, outputDir: String) -> String {
    let iconsetPath = "\(outputDir)/AppIcon.iconset"
    try! FileManager.default.createDirectory(atPath: iconsetPath,
                                              withIntermediateDirectories: true)

    // macOS iconset sizes: 16, 32, 128, 256, 512 (each at 1x and 2x)
    let sizes: [(String, CGFloat)] = [
        ("icon_16x16.png",      16),
        ("icon_16x16@2x.png",   32),
        ("icon_32x32.png",      32),
        ("icon_32x32@2x.png",   64),
        ("icon_128x128.png",    128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png",    256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png",    512),
        ("icon_512x512@2x.png", 1024),
    ]

    for (name, size) in sizes {
        let icon = generateIcon(source: source, size: size)
        let data = pngData(from: icon)
        let path = "\(iconsetPath)/\(name)"
        try! data.write(to: URL(fileURLWithPath: path))
    }

    // Convert iconset to icns
    let icnsPath = "\(outputDir)/AppIcon.icns"
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    proc.arguments = ["-c", "icns", iconsetPath, "-o", icnsPath]
    try! proc.run()
    proc.waitUntilExit()

    if proc.terminationStatus != 0 {
        fputs("ERROR: iconutil failed\n", stderr)
        exit(1)
    }

    // Cleanup iconset directory
    try? FileManager.default.removeItem(atPath: iconsetPath)

    return icnsPath
}

// ---------------------------------------------------------------------------
// MARK: - Enter Space Logo (vector, from SVG symbol)
// ---------------------------------------------------------------------------

/// Draws the Enter Space logo (black hole with crescents and two stars) using CoreGraphics.
/// Path data extracted from EnterSpaceSideBarSymbol.svg (Ultralight-S variant).
/// SVG origin: center ≈ (265, 111), bounding box ≈ 66×70.
func drawEnterSpaceLogo(in cg: CGContext, center: CGPoint, size: CGFloat,
                        color: CGColor, gradientEnd: CGColor? = nil) {
    let svgCX: CGFloat = 265.0
    let svgCY: CGFloat = 111.0
    let svgSpan: CGFloat = 70.0
    let s = size / svgSpan

    cg.saveGState()
    cg.translateBy(x: center.x, y: center.y)
    cg.scaleBy(x: s, y: -s)  // flip y (SVG y-down → CG y-up)
    cg.translateBy(x: -svgCX, y: -svgCY)

    let path = CGMutablePath()

    // --- Main circle (planet / black hole) ---
    path.move(to: CGPoint(x: 265.017, y: 86.845))
    path.addCurve(to: CGPoint(x: 288.901, y: 110.729),
                  control1: CGPoint(x: 278.199, y: 86.845), control2: CGPoint(x: 288.901, y: 97.547))
    path.addCurve(to: CGPoint(x: 265.017, y: 134.614),
                  control1: CGPoint(x: 288.901, y: 123.911), control2: CGPoint(x: 278.199, y: 134.614))
    path.addCurve(to: CGPoint(x: 241.133, y: 110.729),
                  control1: CGPoint(x: 251.835, y: 134.614), control2: CGPoint(x: 241.133, y: 123.911))
    path.addCurve(to: CGPoint(x: 265.017, y: 86.845),
                  control1: CGPoint(x: 241.133, y: 97.547), control2: CGPoint(x: 251.835, y: 86.845))
    path.closeSubpath()

    // --- Bottom-right crescent ---
    path.move(to: CGPoint(x: 283.562, y: 133.053))
    path.addCurve(to: CGPoint(x: 292.086, y: 134.268),
                  control1: CGPoint(x: 286.267, y: 133.844), control2: CGPoint(x: 289.127, y: 134.268))
    path.addCurve(to: CGPoint(x: 297.747, y: 133.74),
                  control1: CGPoint(x: 294.02, y: 134.268), control2: CGPoint(x: 295.913, y: 134.087))
    path.addCurve(to: CGPoint(x: 276.976, y: 141.968),
                  control1: CGPoint(x: 292.316, y: 138.841), control2: CGPoint(x: 285.008, y: 141.968))
    path.addCurve(to: CGPoint(x: 265.551, y: 139.74),
                  control1: CGPoint(x: 272.936, y: 141.968), control2: CGPoint(x: 269.078, y: 141.177))
    path.addCurve(to: CGPoint(x: 283.562, y: 133.053),
                  control1: CGPoint(x: 272.396, y: 139.634), control2: CGPoint(x: 278.666, y: 137.139))
    path.closeSubpath()

    // --- Top-left crescent ---
    path.move(to: CGPoint(x: 246.456, y: 88.874))
    path.addCurve(to: CGPoint(x: 237.915, y: 87.654),
                  control1: CGPoint(x: 243.746, y: 88.08), control2: CGPoint(x: 240.88, y: 87.654))
    path.addCurve(to: CGPoint(x: 232.253, y: 88.182),
                  control1: CGPoint(x: 235.98, y: 87.654), control2: CGPoint(x: 234.088, y: 87.835))
    path.addCurve(to: CGPoint(x: 253.024, y: 79.954),
                  control1: CGPoint(x: 237.685, y: 83.08), control2: CGPoint(x: 244.992, y: 79.954))
    path.addCurve(to: CGPoint(x: 264.133, y: 82.055),
                  control1: CGPoint(x: 256.944, y: 79.954), control2: CGPoint(x: 260.692, y: 80.699))
    path.addCurve(to: CGPoint(x: 246.456, y: 88.874),
                  control1: CGPoint(x: 257.406, y: 82.275), control2: CGPoint(x: 251.257, y: 84.804))
    path.closeSubpath()

    // --- Top-right star ---
    path.move(to: CGPoint(x: 282.71, y: 76.645))
    path.addCurve(to: CGPoint(x: 283.712, y: 76),
                  control1: CGPoint(x: 282.889, y: 76.252), control2: CGPoint(x: 283.281, y: 76))
    path.addCurve(to: CGPoint(x: 284.715, y: 76.645),
                  control1: CGPoint(x: 284.144, y: 76), control2: CGPoint(x: 284.536, y: 76.252))
    path.addLine(to: CGPoint(x: 285.831, y: 79.101))
    path.addLine(to: CGPoint(x: 288.511, y: 79.403))
    path.addCurve(to: CGPoint(x: 289.435, y: 80.157),
                  control1: CGPoint(x: 288.94, y: 79.452), control2: CGPoint(x: 289.301, y: 79.747))
    path.addCurve(to: CGPoint(x: 289.13, y: 81.31),
                  control1: CGPoint(x: 289.568, y: 80.568), control2: CGPoint(x: 289.449, y: 81.019))
    path.addLine(to: CGPoint(x: 287.14, y: 83.13))
    path.addLine(to: CGPoint(x: 287.68, y: 85.773))
    path.addCurve(to: CGPoint(x: 287.249, y: 86.884),
                  control1: CGPoint(x: 287.767, y: 86.196), control2: CGPoint(x: 287.598, y: 86.63))
    path.addCurve(to: CGPoint(x: 286.059, y: 86.951),
                  control1: CGPoint(x: 286.9, y: 87.138), control2: CGPoint(x: 286.434, y: 87.164))
    path.addLine(to: CGPoint(x: 283.712, y: 85.621))
    path.addLine(to: CGPoint(x: 281.366, y: 86.951))
    path.addCurve(to: CGPoint(x: 280.176, y: 86.884),
                  control1: CGPoint(x: 280.991, y: 87.164), control2: CGPoint(x: 280.525, y: 87.138))
    path.addCurve(to: CGPoint(x: 279.745, y: 85.773),
                  control1: CGPoint(x: 279.827, y: 86.63), control2: CGPoint(x: 279.658, y: 86.196))
    path.addLine(to: CGPoint(x: 280.284, y: 83.13))
    path.addLine(to: CGPoint(x: 278.294, y: 81.31))
    path.addCurve(to: CGPoint(x: 277.99, y: 80.157),
                  control1: CGPoint(x: 277.976, y: 81.019), control2: CGPoint(x: 277.857, y: 80.568))
    path.addCurve(to: CGPoint(x: 278.914, y: 79.403),
                  control1: CGPoint(x: 278.124, y: 79.747), control2: CGPoint(x: 278.485, y: 79.452))
    path.addLine(to: CGPoint(x: 281.594, y: 79.101))
    path.addLine(to: CGPoint(x: 282.71, y: 76.645))
    path.closeSubpath()

    // --- Bottom-left star ---
    path.move(to: CGPoint(x: 247.322, y: 145.354))
    path.addCurve(to: CGPoint(x: 246.32, y: 146),
                  control1: CGPoint(x: 247.143, y: 145.747), control2: CGPoint(x: 246.751, y: 146))
    path.addCurve(to: CGPoint(x: 245.317, y: 145.354),
                  control1: CGPoint(x: 245.888, y: 146), control2: CGPoint(x: 245.496, y: 145.747))
    path.addLine(to: CGPoint(x: 244.201, y: 142.899))
    path.addLine(to: CGPoint(x: 241.521, y: 142.596))
    path.addCurve(to: CGPoint(x: 240.597, y: 141.842),
                  control1: CGPoint(x: 241.092, y: 142.548), control2: CGPoint(x: 240.731, y: 142.253))
    path.addCurve(to: CGPoint(x: 240.902, y: 140.69),
                  control1: CGPoint(x: 240.464, y: 141.432), control2: CGPoint(x: 240.583, y: 140.981))
    path.addLine(to: CGPoint(x: 242.892, y: 138.87))
    path.addLine(to: CGPoint(x: 242.352, y: 136.227))
    path.addCurve(to: CGPoint(x: 242.783, y: 135.116),
                  control1: CGPoint(x: 242.265, y: 135.804), control2: CGPoint(x: 242.434, y: 135.37))
    path.addCurve(to: CGPoint(x: 243.973, y: 135.049),
                  control1: CGPoint(x: 243.132, y: 134.862), control2: CGPoint(x: 243.598, y: 134.836))
    path.addLine(to: CGPoint(x: 246.32, y: 136.379))
    path.addLine(to: CGPoint(x: 248.666, y: 135.049))
    path.addCurve(to: CGPoint(x: 249.856, y: 135.116),
                  control1: CGPoint(x: 249.041, y: 134.836), control2: CGPoint(x: 249.507, y: 134.862))
    path.addCurve(to: CGPoint(x: 250.288, y: 136.227),
                  control1: CGPoint(x: 250.205, y: 135.37), control2: CGPoint(x: 250.374, y: 135.804))
    path.addLine(to: CGPoint(x: 249.747, y: 138.87))
    path.addLine(to: CGPoint(x: 251.738, y: 140.69))
    path.addCurve(to: CGPoint(x: 252.042, y: 141.842),
                  control1: CGPoint(x: 252.056, y: 140.981), control2: CGPoint(x: 252.175, y: 141.432))
    path.addCurve(to: CGPoint(x: 251.118, y: 142.596),
                  control1: CGPoint(x: 251.908, y: 142.253), control2: CGPoint(x: 251.547, y: 142.548))
    path.addLine(to: CGPoint(x: 248.438, y: 142.899))
    path.addLine(to: CGPoint(x: 247.322, y: 145.354))
    path.closeSubpath()

    // Fill with gradient if gradientEnd is provided, otherwise flat color
    if let gradientEnd = gradientEnd {
        cg.addPath(path)
        cg.clip()
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let gradient = CGGradient(colorsSpace: colorSpace,
                                      colors: [color, gradientEnd] as CFArray,
                                      locations: [0.0, 1.0]) {
            // Gradient from top to bottom (in SVG coords: y=76 to y=146)
            cg.drawLinearGradient(gradient,
                                  start: CGPoint(x: svgCX, y: 76),
                                  end: CGPoint(x: svgCX, y: 146),
                                  options: [])
        }
    } else {
        cg.setFillColor(color)
        cg.addPath(path)
        cg.fillPath()
    }
    cg.restoreGState()
}

// ---------------------------------------------------------------------------
// MARK: - DMG Background Generation
// ---------------------------------------------------------------------------

func generateDMGBackground(scale: CGFloat) -> NSImage {
    // Design region (what shows at the saved 660×400 window bounds) sits at
    // the TOP-LEFT of a 2x-larger canvas. Finder anchors the background image
    // at the window's top-left, so when the user's Finder opens the window
    // BIGGER than the saved bounds (tab bar enabled, inherited window size…)
    // the overflow shows more gradient instead of a white void.
    let designW: CGFloat = 660 * scale
    let designH: CGFloat = 400 * scale
    let w: CGFloat = designW * 2
    let h: CGFloat = designH * 2

    // Pixel-exact render — see renderImageExactPixels doc for why
    // the regular renderImage path silently doubles on retina and
    // breaks the DMG layout.
    return renderImageExactPixels(size: NSSize(width: w, height: h)) { ctx in
        let cg = ctx.cgContext
        // Bottom-left CG origin: the design band occupies y in [dyOff, h].
        let dyOff = h - designH

        // --- Background gradient (dark blue) ---
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let colors = [
            CGColor(red: 0.06, green: 0.09, blue: 0.22, alpha: 1.0),  // deep navy
            CGColor(red: 0.10, green: 0.18, blue: 0.42, alpha: 1.0),  // medium navy
            CGColor(red: 0.14, green: 0.25, blue: 0.55, alpha: 1.0),  // lighter blue
        ] as CFArray
        let locations: [CGFloat] = [0.0, 0.6, 1.0]
        if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: locations) {
            // Vertical gradient over the design band; it's x-uniform so the
            // extra canvas width is seamless automatically.
            cg.drawLinearGradient(gradient,
                                  start: CGPoint(x: 0, y: h),
                                  end: CGPoint(x: 0, y: dyOff),
                                  options: [])
            // Canvas below the design band continues the end color.
            cg.setFillColor(CGColor(red: 0.14, green: 0.25, blue: 0.55, alpha: 1.0))
            cg.fill(CGRect(x: 0, y: 0, width: w, height: dyOff))
        }

        // --- Subtle star dots (decorative) ---
        let starPositions: [(CGFloat, CGFloat, CGFloat)] = [
            (0.12, 0.85, 2.0), (0.25, 0.92, 1.5), (0.45, 0.88, 2.5),
            (0.65, 0.95, 1.8), (0.78, 0.82, 2.2), (0.88, 0.90, 1.6),
            (0.08, 0.70, 1.3), (0.35, 0.75, 1.8), (0.55, 0.78, 1.4),
            (0.72, 0.72, 2.0), (0.92, 0.75, 1.5), (0.18, 0.65, 1.0),
            (0.50, 0.68, 1.2), (0.82, 0.68, 1.7),
        ]
        for (sx, sy, radius) in starPositions {
            let r = radius * scale
            cg.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
            cg.fillEllipse(in: CGRect(x: sx * designW - r, y: dyOff + sy * designH - r,
                                       width: r * 2, height: r * 2))
        }

        // --- Enter Space logo (centered, top area with breathing room) ---
        let logoSize: CGFloat = 42 * scale
        let logoY = dyOff + designH * 0.92
        drawEnterSpaceLogo(in: cg,
                           center: CGPoint(x: designW / 2, y: logoY),
                           size: logoSize,
                           color: CGColor(red: 0.55, green: 0.55, blue: 0.60, alpha: 0.9),
                           gradientEnd: CGColor(red: 0.35, green: 0.35, blue: 0.40, alpha: 0.9))

        // --- Title text (spaced well below logo) ---
        let titleFontSize: CGFloat = 22 * scale
        let titleFont = NSFont.systemFont(ofSize: titleFontSize, weight: .semibold)
        let titleStyle = NSMutableParagraphStyle()
        titleStyle.alignment = .center
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: titleFont,
            .foregroundColor: NSColor(white: 1.0, alpha: 0.95),
            .paragraphStyle: titleStyle
        ]
        let title = "Enter Space Mount Helper"
        let titleRect = NSRect(x: 0, y: dyOff + designH * 0.72, width: designW, height: titleFontSize * 1.5)
        title.draw(in: titleRect, withAttributes: titleAttrs)

        // --- Subtitle ---
        let subFontSize: CGFloat = 13 * scale
        let subFont = NSFont.systemFont(ofSize: subFontSize, weight: .regular)
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: subFont,
            .foregroundColor: NSColor(white: 1.0, alpha: 0.55),
            .paragraphStyle: titleStyle
        ]
        let subtitle = "Drag to Applications to install"
        let subRect = NSRect(x: 0, y: dyOff + designH * 0.65, width: designW, height: subFontSize * 1.5)
        subtitle.draw(in: subRect, withAttributes: subAttrs)

        // --- Arrow (center, where the Finder icons will sit) ---
        let arrowY = dyOff + designH * 0.42
        let arrowStartX = designW * 0.38
        let arrowEndX = designW * 0.62

        cg.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.4))
        cg.setLineWidth(2.5 * scale)
        cg.setLineCap(.round)

        // Arrow shaft
        cg.move(to: CGPoint(x: arrowStartX, y: arrowY))
        cg.addLine(to: CGPoint(x: arrowEndX, y: arrowY))
        cg.strokePath()

        // Arrowhead
        let headSize: CGFloat = 10 * scale
        cg.move(to: CGPoint(x: arrowEndX - headSize, y: arrowY + headSize))
        cg.addLine(to: CGPoint(x: arrowEndX, y: arrowY))
        cg.addLine(to: CGPoint(x: arrowEndX - headSize, y: arrowY - headSize))
        cg.strokePath()
    }
}

// ---------------------------------------------------------------------------
// MARK: - Main
// ---------------------------------------------------------------------------

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: swift generate-assets.swift <source-icon.png> <output-dir>\n", stderr)
    exit(1)
}

let sourcePath = CommandLine.arguments[1]
let outputDir  = CommandLine.arguments[2]

try! FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

let sourceIcon = loadImage(at: sourcePath)

// Generate .icns
let icnsPath = createIconset(source: sourceIcon, outputDir: outputDir)
fputs("Created: \(icnsPath)\n", stderr)

// Generate DMG background (JPEG for small file size — gradient compresses well)
let bg = generateDMGBackground(scale: 1.0)

let bgPath = "\(outputDir)/dmg-background.jpg"
let bgData = jpegData(from: bg, quality: 0.5)
try! bgData.write(to: URL(fileURLWithPath: bgPath))

fputs("Created: \(bgPath) (\(bgData.count / 1024)KB)\n", stderr)
fputs("Done.\n", stderr)
