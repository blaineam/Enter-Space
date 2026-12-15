//
//  WatchScreenshotDemo.swift
//  EnterSpaceWatch
//
//  Gated App Store screenshot scenes. Launching the watch app with
//    -ESScreenshotScene <library|folder|photo|storage>
//  installs a deterministic, PII-free demo library (generated gradient
//  photos + fictional file names, fed through the REAL pipeline:
//  ESWMED01-encrypted blobs, sealed manifest, decrypt-on-display) and
//  routes straight to the requested scene. The user's CloudKit data is
//  never read — the sync coordinator's refresh is skipped entirely.
//
//  Production behavior is untouched: without the launch argument every
//  property here is nil/false and none of this code runs.
//

import Foundation
import SwiftUI
import CryptoKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@MainActor
enum WatchScreenshotDemo {

    /// The requested scene, or nil outside screenshot runs.
    static let scene: String? = UserDefaults.standard.string(forKey: "ESScreenshotScene")

    static var isActive: Bool { scene != nil }

    /// Screenshot-only: keep the player transport pinned up. The capture waits
    /// ~9s per scene, well past the player's 5s idle auto-hide, so without this
    /// the `videoplayer` shot would be a bare frame with no controls.
    static var pinsPlayerControls: Bool { scene == "videoplayer" }

    /// Fixed demo key — screenshots only; never used for user data.
    /// Exposed so WatchSyncCoordinator.currentKey() can serve it during
    /// screenshot runs (the simulator keychain rejects unsigned-app
    /// imports, and the demo must never depend on the real keychain).
    static let demoKey = SymmetricKey(data: Data((0..<32).map { UInt8($0 &* 7 &+ 13) }))

    private(set) static var photoFolderEntries: [WatchManifestEntry] = []
    private(set) static var firstPhotoEntry: WatchManifestEntry?
    /// All items under the structured demo synced root ("Trips").
    private(set) static var structuredRootEntries: [WatchManifestEntry] = []

    /// Build and install the demo library into `store`. Idempotent per
    /// launch; synchronous (a handful of tiny generated files).
    static func install(store: WatchLibraryStore) {
        guard isActive else { return }
        WatchMediaKeyStore.importKey(demoKey.withUnsafeBytes { Data($0) })

        // The `folder` (and legacy `grid`) scene must open the REAL folder
        // browser (WatchFolderView) in its GRID layout — i.e. WITH the folder
        // nav bar (back/title) + the top-right sort + layout toolbar controls.
        // WatchFolderView reads its initial layout from
        // `WatchBrowseLayout.current` (UserDefaults), so seed it to .grid here
        // before the view is constructed. Other scenes keep the default (.list).
        if scene == "folder" || scene == "grid" {
            WatchBrowseLayout.current = .grid
        }

        // Focused hidden-gating demo: a SHORT downloaded library (2 visible +
        // 2 hidden) so the Storage "Downloads" list is above the fold and the
        // reveal/lock difference is screenshot-obvious (PRIORITY 2).
        if scene == "hidden" || scene == "hiddenrevealed" {
            installHiddenDemo(store: store)
            return
        }

        var entries: [WatchManifestEntry] = []
        var recents: [String] = []

        // Vacation photos — the SAME bundled DemoMedia scenic JPGs the other
        // platforms use, encrypted + adopted through the real blob path so the
        // photo scene decrypts and displays exactly like production. Names match
        // the image content. Photos use demoNames[0...5]; videos use the +6
        // rotation so they never show the same image as a photo.
        let photoNames = [
            ("Morning Meadow.heic", true), ("Rainy Window.heic", false), ("Orbital Aurora.heic", false),
            ("Curved Span.heic", true), ("Sea Stack.heic", false), ("Wildflower Hill.heic", false)
        ]
        for (index, (name, favorite)) in photoNames.enumerated() {
            // Photo i shows demoNames[i + 1] (Morning Meadow … Wildflower Hill);
            // the filename matches the picture it decrypts to.
            let imageIndex = index + 1
            let path = "Photos/Vacation/\(name)"
            let id = WatchManifestEntry.itemID(remote: "Drive", path: path)
            var bytes: Int64 = 0
            if let plaintext = demoPhotoFile(imageIndex: imageIndex) {
                let cipher = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("demo-\(id).esw")
                try? WatchMediaCrypto.encryptFile(at: plaintext, to: cipher, key: demoKey)
                try? FileManager.default.removeItem(at: plaintext)
                bytes = (try? FileManager.default.attributesOfItem(atPath: cipher.path)[.size] as? Int64) ?? 0
                store.adoptBlob(id: id, from: cipher)
            }
            entries.append(WatchManifestEntry(
                id: id, remote: "Drive", path: path, name: name,
                folder: "Drive:Photos/Vacation", kind: .photo,
                version: "demo", encryptedBytes: bytes,
                originalBytes: bytes * 14, isFavorite: favorite,
                thumbnail: demoPoster(index: imageIndex)
            ))
            if index < 3 { recents.append(id) }
        }
        photoFolderEntries = entries
        firstPhotoEntry = entries.first

        // Road-trip music — small random blobs so Storage shows honest
        // on-disk sizes (never opened during capture).
        let songs: [(String, Int)] = [
            ("01 Liftoff.m4a", 2_842_113), ("02 Stargazer.m4a", 3_167_440),
            ("03 Orbital Sunrise.m4a", 2_611_902), ("04 Night Drive.m4a", 3_454_208)
        ]
        for (name, size) in songs {
            let path = "Music/Road Trip/\(name)"
            let id = WatchManifestEntry.itemID(remote: "Drive", path: path)
            let cipher = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("demo-\(id).esw")
            let noise = Data((0..<size).map { _ in UInt8.random(in: 0...255) })
            if let sealed = try? WatchMediaCrypto.encrypt(noise, key: demoKey) {
                try? sealed.write(to: cipher)
                store.adoptBlob(id: id, from: cipher)
            }
            entries.append(WatchManifestEntry(
                id: id, remote: "Drive", path: path, name: name,
                folder: "Drive:Music/Road Trip", kind: .audio,
                version: "demo",
                encryptedBytes: Int64(size), originalBytes: Int64(size) * 3,
                isFavorite: false
            ))
        }

        // A couple of videos left in the cloud (download-on-demand row).
        // Each carries a poster thumbnail (a DIFFERENT DemoMedia image than any
        // photo — demoNames[7] Desk Moment, demoNames[8] Wild Cat) so the
        // list shows the video poster + play badge as production does. The
        // filename matches the poster image content.
        // "Desk Moment" is DOWNLOADED: the bundled DemoMedia clip is encrypted
        // and adopted through the real blob path, so the `videoplayer` scene
        // decrypts and actually PLAYS frames instead of falling into the
        // "couldn't download / iCloud unavailable" state (the simulator has no
        // CloudKit). "Wild Cat" stays cloud-only so the list keeps showing a
        // genuine download-on-demand row.
        let videoSpec: [(String, Int64, Int, Bool)] = [
            ("Desk Moment.mov", Int64(48_211_004), 7, true),
            ("Wild Cat.mov", Int64(61_902_337), 8, false),
        ]
        for (name, size, imageIndex, downloaded) in videoSpec {
            let path = "Photos/Vacation/\(name)"
            let id = WatchManifestEntry.itemID(remote: "Drive", path: path)
            var bytes = size
            if downloaded, let plaintext = demoVideoFile() {
                let cipher = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("demo-\(id).esw")
                try? WatchMediaCrypto.encryptFile(at: plaintext, to: cipher, key: demoKey)
                try? FileManager.default.removeItem(at: plaintext)
                bytes = (try? FileManager.default.attributesOfItem(atPath: cipher.path)[.size] as? Int64) ?? size
                store.adoptBlob(id: id, from: cipher)
            }
            entries.append(WatchManifestEntry(
                id: id,
                remote: "Drive", path: path, name: name,
                folder: "Drive:Photos/Vacation", kind: .video,
                version: "demo", encryptedBytes: bytes, originalBytes: bytes * 4,
                isFavorite: false,
                thumbnail: demoPoster(index: imageIndex)
            ))
        }
        photoFolderEntries = entries.filter { $0.folder == "Drive:Photos/Vacation" }

        // STRUCTURED demo: a recursively-synced root ("Trips") set to PRESERVE
        // FOLDER STRUCTURE on the phone, so the watch shows a navigable folder
        // hierarchy. Each item carries its relativePath under the root + the
        // browseStructured flag exactly as the real pipeline stamps them.
        let structured: [(String, WatchMediaKind, Int)] = [
            ("Iceland/Glacier.mov", .video, 0),
            ("Iceland/Aurora.heic", .photo, 3),
            ("Iceland/Day 2/Geyser.heic", .photo, 5),
            ("Iceland/Day 2/Waterfall.mov", .video, 1),
            ("Japan/Kyoto.heic", .photo, 2),
            ("Japan/Tokyo Night.heic", .photo, 4),
        ]
        for (idx, (rel, kind, poster)) in structured.enumerated() {
            let path = "Trips/\(rel)"
            let id = WatchManifestEntry.itemID(remote: "Drive", path: path)
            let size = Int64(3_000_000 + idx * 1_500_000)
            // Adopt a small encrypted blob so the items have honest storage.
            let cipher = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("demo-\(id).esw")
            if let sealed = try? WatchMediaCrypto.encrypt(
                Data((0..<Int(size)).map { _ in UInt8.random(in: 0...255) }), key: demoKey) {
                try? sealed.write(to: cipher)
                store.adoptBlob(id: id, from: cipher)
            }
            let parent = (path as NSString).deletingLastPathComponent
            entries.append(WatchManifestEntry(
                id: id, remote: "Drive", path: path,
                name: (rel as NSString).lastPathComponent,
                folder: "Drive:\(parent)", kind: kind,
                version: "demo", encryptedBytes: size, originalBytes: size * 4,
                isFavorite: idx == 1,
                thumbnail: demoPoster(index: poster),
                relativePath: rel,
                browseStructured: true))
        }
        structuredRootEntries = entries.filter { $0.browseStructured }

        // Publish through the real sealed-manifest path.
        let manifest = WatchManifest(rev: 12, entries: entries)
        if let json = try? WatchSyncJSON.encoder().encode(manifest),
           let sealed = try? WatchMediaCrypto.encrypt(json, key: demoKey) {
            store.updateManifest(ciphertext: sealed, key: demoKey)
        }
        for id in recents.reversed() { store.touch(id: id) }
        store.capBytes = 1_000_000_000
    }

    /// Focused PII-free library for the hidden-gating scenes: 2 visible + 2
    /// hidden photos, all downloaded, so the Storage "Downloads" list shows the
    /// reveal/lock difference above the fold.
    private static func installHiddenDemo(store: WatchLibraryStore) {
        var entries: [WatchManifestEntry] = []
        let spec: [(String, String, String, Bool, Int)] = [
            ("Drive", "Photos/Sunset Ridge.heic", "Drive:Photos", false, 0),
            ("Drive", "Photos/Coastline.heic",    "Drive:Photos", false, 5),
            ("Vault", "Private/Hidden Cove.heic",  "Vault:Private", true, 2),
            ("Vault", "Private/Hidden Dunes.heic", "Vault:Private", true, 3),
        ]
        for (idx, (remote, rel, folder, hidden, poster)) in spec.enumerated() {
            let path = rel
            let id = WatchManifestEntry.itemID(remote: remote, path: path)
            let size = Int64(2_400_000 + idx * 700_000)
            let cipher = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("demo-\(id).esw")
            if let sealed = try? WatchMediaCrypto.encrypt(
                Data((0..<Int(size)).map { _ in UInt8.random(in: 0...255) }), key: demoKey) {
                try? sealed.write(to: cipher)
                store.adoptBlob(id: id, from: cipher)
            }
            entries.append(WatchManifestEntry(
                id: id, remote: remote, path: path,
                name: (rel as NSString).lastPathComponent,
                folder: folder, kind: .photo, version: "demo",
                encryptedBytes: size, originalBytes: size * 4,
                isFavorite: false, hidden: hidden,
                thumbnail: demoPoster(index: poster)))
        }
        photoFolderEntries = entries
        firstPhotoEntry = entries.first
        let manifest = WatchManifest(rev: 3, entries: entries)
        if let json = try? WatchSyncJSON.encoder().encode(manifest),
           let sealed = try? WatchMediaCrypto.encrypt(json, key: demoKey) {
            store.updateManifest(ciphertext: sealed, key: demoKey)
        }
        store.capBytes = 1_000_000_000
    }

    // MARK: Demo media (bundled DemoMedia/ scenic JPGs — same as the other
    //       platforms, so the watch reads as the same library. PII-free.)

    /// The 12 bundled DemoMedia base names (same order as the shared dataset).
    private static let demoNames = ["01-lone-tree", "02-morning-meadow", "03-rainy-window",
        "04-orbital-aurora", "05-curved-span", "06-sea-stack", "07-wildflower-hill",
        "08-desk-moment", "09-wild-cat", "10-quiet-bench", "11-desk-setup", "12-sea-view"]

    /// Resolve a bundled DemoMedia JPG by image index → its raw bytes + CGImage.
    private static func loadDemoImage(index: Int) -> (data: Data, image: CGImage)? {
        let name = demoNames[index % demoNames.count]
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg", subdirectory: "DemoMedia")
                ?? Bundle.main.url(forResource: name, withExtension: "jpg"),
              let data = try? Data(contentsOf: url),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        return (data, image)
    }

    /// Write the real DemoMedia JPG bytes to a temp file so the photo scene
    /// encrypts + adopts the actual scenic image (not a gradient).
    private static func demoPhotoFile(imageIndex: Int) -> URL? {
        guard let (data, _) = loadDemoImage(index: imageIndex) else { return nil }
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("demo-photo-\(imageIndex).jpg")
        do { try data.write(to: url); return url } catch { return nil }
    }

    /// Copy the bundled DemoMedia clip out to a temp file so the video entry
    /// can be encrypted + adopted as a real blob (PII-free, 6s, silent).
    private static func demoVideoFile() -> URL? {
        guard let src = Bundle.main.url(
                forResource: "08-desk-moment-clip", withExtension: "mov", subdirectory: "DemoMedia")
                ?? Bundle.main.url(forResource: "08-desk-moment-clip", withExtension: "mov"),
              let data = try? Data(contentsOf: src)
        else { return nil }
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("demo-clip.mov")
        do { try data.write(to: url); return url } catch { return nil }
    }

    /// A small list-row thumbnail (JPEG bytes) downscaled from the real
    /// DemoMedia image so the row thumbnail and the opened photo are the
    /// SAME picture. PII-free.
    private static func demoPoster(index: Int) -> Data? {
        guard let (_, image) = loadDemoImage(index: index) else { return nil }
        let maxSide: CGFloat = 160
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = min(maxSide / max(w, 1), maxSide / max(h, 1), 1)
        let outW = max(Int(w * scale), 1), outH = max(Int(h * scale), 1)
        guard let ctx = CGContext(
            data: nil, width: outW, height: outH, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        guard let scaled = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }
}

/// Routes a screenshot launch straight to the requested scene.
struct WatchDemoSceneView: View {
    let scene: String

    var body: some View {
        switch scene {
        case "musicempty":
            // The Music menu before any song has been synced.
            WatchMusicView(entries: WatchScreenshotDemo.photoFolderEntries)
        case "folder":
            WatchFolderView(title: "Vacation", entries: WatchScreenshotDemo.photoFolderEntries)
        case "grid":
            WatchMediaGrid(title: "Vacation", entries: WatchScreenshotDemo.photoFolderEntries)
        case "structured":
            WatchStructuredFolderView(
                rootTitle: "Trips", prefix: "",
                entries: WatchScreenshotDemo.structuredRootEntries)
        case "videocards":
            // Large-video-card list: surface the demo videos first so the
            // poster-forward cards are above the fold for the screenshot.
            WatchFolderView(
                title: "Vacation",
                entries: WatchScreenshotDemo.photoFolderEntries.sorted {
                    ($0.kind == .video ? 0 : 1) < ($1.kind == .video ? 0 : 1)
                })
        case "photo":
            if WatchScreenshotDemo.firstPhotoEntry != nil {
                WatchMediaPlayerView(
                    entries: WatchScreenshotDemo.photoFolderEntries,
                    startIndex: 0,
                    title: "Vacation")
            } else {
                WatchRootView()
            }
        case "storage":
            WatchStorageView()
        case "hidden":
            // Hidden-gating verification: Storage screen with hidden items
            // CONCEALED by default — the lock toolbar control is visible, the
            // hidden "Private …" items are absent from Downloads.
            WatchStorageView()
        case "hiddenrevealed":
            // Same screen after a reveal — the hidden items now appear in
            // Downloads and the toolbar shows the unlocked (Lock) control.
            WatchStorageView()
                .onAppear { WatchHiddenReveal.shared.reveal() }
        case "passcode":
            // Screenshot-only: route straight to the SET-passcode pad so the
            // REWORKED full-screen, safe-area-respecting layout (title + dots,
            // the full 1-9/0 digit grid sized to the screen, and the prominent
            // SAVE button) is captured without hand-driving the watch nav.
            WatchPasscodePadView(mode: .set)
        case "videoplayer":
            // The video player: CUSTOM auto-hiding transport over a chrome-free
            // WKInterfaceInlineMovie surface — NO native Done/orange-trackbar/
            // giant-play-button (PRIORITY 1).
            WatchMediaPlayerView(
                entries: WatchScreenshotDemo.photoFolderEntries.sorted {
                    ($0.kind == .video ? 0 : 1) < ($1.kind == .video ? 0 : 1)
                },
                startIndex: 0,
                title: "Vacation")
        default:
            WatchRootView()
        }
    }
}
