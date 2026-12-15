//
//  PlatformImage.swift
//  EnterSpaceWidgets
//
//  Cross-platform (iOS + macOS) bridge from JPEG bytes / a file URL to a
//  SwiftUI Image, so the widget views are platform-agnostic.
//

import SwiftUI

#if canImport(UIKit)
import UIKit
typealias WPImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias WPImage = NSImage
#endif

enum PlatformImage {
    /// Decode JPEG/PNG bytes to a SwiftUI Image, or nil if undecodable.
    static func image(from data: Data) -> Image? {
        #if canImport(UIKit)
        guard let ui = UIImage(data: data) else { return nil }
        return Image(uiImage: ui)
        #elseif canImport(AppKit)
        guard let ns = NSImage(data: data) else { return nil }
        return Image(nsImage: ns)
        #else
        return nil
        #endif
    }

    /// Load an image file from disk (the App-Group thumbnail directory).
    static func image(contentsOf url: URL) -> Image? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return image(from: data)
    }
}
