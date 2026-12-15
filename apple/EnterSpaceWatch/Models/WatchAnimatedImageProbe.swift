//
//  WatchAnimatedImageProbe.swift
//  EnterSpaceWatch
//
//  watchOS-side ImageIO probe: reads a decrypted display temp file and
//  reports whether it is an ANIMATED image (GIF / APNG / animated HEIC /
//  WebP) and, if so, the length of ONE full loop (the sum of its frame
//  durations). The pure whole-loop cover math lives in
//  WatchSyncKit/WatchPlaybackLogic.swift (WatchAnimatedImage); this file
//  only supplies the loop length it needs, mirroring the phone's
//  AnimatedImageHelper frame-duration reading.
//

import Foundation
import ImageIO
import UIKit

enum WatchAnimatedImageProbe {

    /// One decoded frame and the delay (seconds) it should be shown.
    struct Frame {
        let image: UIImage
        let delay: TimeInterval
    }

    /// Decode every frame of an animated image with its per-frame delay,
    /// for the watchOS frame-cycling player (watchOS has no UIImageView /
    /// animated UIImage rendering). Returns [] for single-frame / undecodable.
    static func frames(of url: URL) -> [Frame] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [] }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return [] }
        var out: [Frame] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            guard let cg = CGImageSourceCreateImageAtIndex(source, i, nil) else { continue }
            out.append(Frame(image: UIImage(cgImage: cg), delay: max(0.02, frameDelay(of: source, at: i))))
        }
        return out
    }

    /// One full animation loop in seconds (sum of per-frame delays), or
    /// nil when the file is not an animated image (single frame / not
    /// decodable). A missing / zero per-frame delay falls back to 0.1s,
    /// the same default the phone uses.
    static func loopDuration(of url: URL) -> TimeInterval? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }

        var total: TimeInterval = 0
        for i in 0..<count {
            total += frameDelay(of: source, at: i)
        }
        return total > 0 ? total : nil
    }

    /// True when the file decodes to more than one frame.
    static func isAnimated(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    private static func frameDelay(of source: CGImageSource, at index: Int) -> TimeInterval {
        let fallback: TimeInterval = 0.1
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else {
            return fallback
        }

        if let gif = props[kCGImagePropertyGIFDictionary as String] as? [String: Any] {
            if let d = gif[kCGImagePropertyGIFUnclampedDelayTime as String] as? TimeInterval, d > 0 { return d }
            if let d = gif[kCGImagePropertyGIFDelayTime as String] as? TimeInterval, d > 0 { return d }
        } else if let png = props[kCGImagePropertyPNGDictionary as String] as? [String: Any] {
            if let d = png[kCGImagePropertyAPNGDelayTime as String] as? TimeInterval, d > 0 { return d }
        } else if let webp = props[kCGImagePropertyWebPDictionary as String] as? [String: Any] {
            if let d = webp[kCGImagePropertyWebPUnclampedDelayTime as String] as? TimeInterval, d > 0 { return d }
            if let d = webp[kCGImagePropertyWebPDelayTime as String] as? TimeInterval, d > 0 { return d }
        } else if let heics = props["{HEICS}"] as? [String: Any],
                  let d = heics["DelayTime"] as? TimeInterval, d > 0 {
            return d
        }
        return fallback
    }
}
