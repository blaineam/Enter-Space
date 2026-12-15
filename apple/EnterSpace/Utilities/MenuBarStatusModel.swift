//
//  MenuBarStatusModel.swift
//  EnterSpace
//
//  Optional menu-bar status indicators. Every one is OFF by default and is
//  switched on in Settings → System → Menu Bar Icon:
//
//    • banners      — a dot when the Home tab has backup-health banners waiting
//    • failed syncs — a warning mark when a sync's most recent run failed
//    • paused       — a pause mark when no sync is enabled (Pause All, or the
//                     data-usage cap holding automatic runs)
//    • speed        — live ↑/↓ transfer rate while a sync is running
//    • 24h totals   — human-readable ↑/↓ bytes moved while syncs ran, last 24h
//
//  Traffic is read from the network interface counters, not from per-sync
//  rclone stats, because those are the only source that separates upload from
//  download. It is sampled only while a sync is running, so the figures are
//  "what Enter Space's syncs moved", not everything this Mac did.
//

#if os(macOS)
import AppKit
import Combine
import SwiftUI

enum MenuBarIndicatorKey {
    static let banners = "menuBarShowBanners"
    static let failedSyncs = "menuBarShowFailedSyncs"
    static let paused = "menuBarShowPaused"
    static let speed = "menuBarShowSpeed"
    static let totals24h = "menuBarShowTotals24h"
    /// Files still waiting to upload from the volume: a spinning glyph, speed and what is
    /// left, and a warning mark when one keeps failing. On unless switched off.
    static let uploads = "menuBarShowUploads"
    static let trafficBuckets = "menuBarTrafficBuckets24h"
}

@MainActor
final class MenuBarStatusModel: ObservableObject {
    static let shared = MenuBarStatusModel()

    @Published private(set) var bannerCount = 0
    @Published private(set) var failedCount = 0
    @Published private(set) var isPaused = false
    @Published private(set) var downBytesPerSec: Double = 0
    @Published private(set) var upBytesPerSec: Double = 0
    @Published private(set) var down24h: Int64 = 0
    @Published private(set) var up24h: Int64 = 0
    @Published private(set) var uploadPhase: UploadQueuePhase = .idle
    @Published private(set) var uploadFiles = 0
    @Published private(set) var uploadBytes: Int64 = 0
    @Published private(set) var uploadBytesPerSec: Double = 0
    private var uploadObservation: AnyCancellable?

    private let defaults = UserDefaults.appGroup
    private var timer: Timer?
    private var lastSample: InterfaceBytes?
    private var lastSampleTime: Date?
    private var tick = 0
    /// hour-start epoch → [bytesIn, bytesOut]
    private var buckets: [Double: [Int64]] = [:]
    private weak var rcloneManager: RcloneManager?

    private init() {
        if let raw = defaults.dictionary(forKey: MenuBarIndicatorKey.trafficBuckets) as? [String: [Int64]] {
            for (k, v) in raw where v.count == 2 {
                if let hour = Double(k) { buckets[hour] = v }
            }
        }
        pruneBuckets()
        publishTotals()
    }

    func start(rcloneManager: RcloneManager) {
        self.rcloneManager = rcloneManager
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        recomputeStates()
        observeUploads()
    }

    /// Follow the volume's upload queue. The monitor polls the bridge; this only mirrors
    /// the parts the menu bar draws.
    private func observeUploads() {
        guard uploadObservation == nil else { return }
        let monitor = UploadQueueMonitor.shared
        monitor.start()
        uploadObservation = monitor.$status
            .combineLatest(monitor.$bytesPerSecond)
            .receive(on: RunLoop.main)
            .sink { [weak self] status, bytesPerSecond in
                guard let self else { return }
                uploadPhase = UploadQueueRules.phase(of: status)
                uploadFiles = status.queuedFiles
                uploadBytes = status.queuedBytes
                uploadBytesPerSec = bytesPerSecond
            }
    }

    /// On unless the person switched it off.
    private var uploadsEnabled: Bool {
        defaults.object(forKey: MenuBarIndicatorKey.uploads) == nil || defaults.bool(forKey: MenuBarIndicatorKey.uploads)
    }

    /// True while files are uploading, so the glyph can turn.
    var isUploading: Bool { uploadsEnabled && uploadPhase == .uploading }

    private func enabled(_ key: String) -> Bool { defaults.bool(forKey: key) }

    private func onTick() {
        tick += 1
        if tick % 5 == 1 { recomputeStates() }
        sampleTraffic()
    }

    // MARK: - Banners / failures / paused

    private func recomputeStates() {
        let syncManager = ScheduledSyncManager.shared

        if enabled(MenuBarIndicatorKey.banners), let rclone = rcloneManager,
           syncManager.hasAttemptedInitialLoad, rclone.hasAttemptedRemotesLoad {
            let health = BackupHealth.compute(
                syncs: syncManager.scheduledSyncs,
                remotes: rclone.remotes,
                alerts: BackupWatchdog.shared.activeAlerts
            )
            bannerCount = health.visibleRecommendations.count
        } else if bannerCount != 0 {
            bannerCount = 0
        }

        if enabled(MenuBarIndicatorKey.failedSyncs) {
            failedCount = syncManager.scheduledSyncs.filter { $0.lastRunStatus == .failed }.count
        } else if failedCount != 0 {
            failedCount = 0
        }

        if enabled(MenuBarIndicatorKey.paused) {
            let syncs = syncManager.scheduledSyncs
            isPaused = syncManager.bandwidthCapPaused
                || (!syncs.isEmpty && !syncs.contains { $0.isEnabled })
        } else if isPaused {
            isPaused = false
        }
    }

    // MARK: - Traffic

    private func sampleTraffic() {
        let wantsSpeed = enabled(MenuBarIndicatorKey.speed)
        let wantsTotals = enabled(MenuBarIndicatorKey.totals24h)
        let running = !ScheduledSyncManager.shared.activeExecutions.isEmpty

        guard (wantsSpeed || wantsTotals), running else {
            lastSample = nil
            lastSampleTime = nil
            if downBytesPerSec != 0 || upBytesPerSec != 0 {
                downBytesPerSec = 0
                upBytesPerSec = 0
            }
            if tick % 15 == 0 { pruneBuckets(); publishTotals() }
            return
        }

        let now = Date()
        let snap = NetworkTrafficMonitor.shared.snapshot()
        defer { lastSample = snap; lastSampleTime = now }
        guard let prev = lastSample, let prevTime = lastSampleTime else { return }
        let dt = now.timeIntervalSince(prevTime)
        guard dt > 0.2 else { return }

        let delta = snap - prev
        let inRate = Double(delta.bytesIn) / dt
        let outRate = Double(delta.bytesOut) / dt
        // Light smoothing so the number is readable instead of flickering.
        downBytesPerSec = downBytesPerSec * 0.5 + inRate * 0.5
        upBytesPerSec = upBytesPerSec * 0.5 + outRate * 0.5

        if wantsTotals {
            let hour = (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600
            var b = buckets[hour] ?? [0, 0]
            b[0] += Int64(clamping: delta.bytesIn)
            b[1] += Int64(clamping: delta.bytesOut)
            buckets[hour] = b
            pruneBuckets()
            publishTotals()
            if tick % 15 == 0 { persistBuckets() }
        }
    }

    private func pruneBuckets() {
        let cutoff = Date().timeIntervalSince1970 - 25 * 3600
        buckets = buckets.filter { $0.key >= cutoff }
    }

    private func publishTotals() {
        let cutoff = Date().timeIntervalSince1970 - 24 * 3600
        // An hour bucket is counted when it ends inside the window.
        let live = buckets.filter { $0.key + 3600 > cutoff }
        down24h = live.values.reduce(0) { $0 + $1[0] }
        up24h = live.values.reduce(0) { $0 + $1[1] }
    }

    private func persistBuckets() {
        var raw: [String: [Int64]] = [:]
        for (k, v) in buckets { raw[String(Int(k))] = v }
        defaults.set(raw, forKey: MenuBarIndicatorKey.trafficBuckets)
    }

    // MARK: - Formatting

    /// Whole numbers and one letter: "327M", "13M", "950B". B K M G T P (decimal,
    /// like Finder). Rounds to the nearest integer and rolls over at 1000, so
    /// 999.6K reads "1M", never "1000K". The menu bar has no room for more.
    nonisolated static func compact(_ bytes: Double) -> String {
        let units = ["B", "K", "M", "G", "T", "P"]
        var value = max(0, bytes)
        var i = 0
        while value >= 1000, i < units.count - 1 { value /= 1000; i += 1 }
        var rounded = value.rounded()
        if rounded >= 1000, i < units.count - 1 { rounded = 1; i += 1 }
        return String(format: "%.0f", rounded) + units[i]
    }

    /// Speed carries a "/s": "13M/s".
    nonisolated static func rate(_ bytesPerSec: Double) -> String { compact(bytesPerSec) + "/s" }

    /// Transferred sizes do not: "327M".
    nonisolated static func size(_ bytes: Int64) -> String { compact(Double(bytes)) }

    /// Stacked text drawn beside the icon: one column per enabled readout, each
    /// two lines, upload on top of download. Speed first (only while something is
    /// moving), then the 24-hour totals.
    ///   ↑13M/s   ↑327M
    ///   ↓3M/s    ↓80M
    var statusColumns: [[String]] {
        var columns: [[String]] = []
        if enabled(MenuBarIndicatorKey.speed),
           upBytesPerSec >= 1024 || downBytesPerSec >= 1024 {
            columns.append(["↑\(Self.rate(upBytesPerSec))", "↓\(Self.rate(downBytesPerSec))"])
        }
        if enabled(MenuBarIndicatorKey.totals24h), up24h > 0 || down24h > 0 {
            columns.append(["↑\(Self.size(up24h))", "↓\(Self.size(down24h))"])
        }
        // What is still to upload: rate (or the file count until a rate is known) over what is left.
        if isUploading {
            let top = uploadBytesPerSec >= 1024 ? "↑\(Self.rate(uploadBytesPerSec))" : "↑\(uploadFiles)"
            columns.append([top, "\(Self.size(uploadBytes)) left"])
        }
        return columns
    }

    /// SF Symbols drawn beside the glyph, most urgent first.
    var badgeSymbols: [String] {
        var out: [String] = []
        if failedCount > 0 || (uploadsEnabled && uploadPhase == .failing) { out.append("exclamationmark.triangle.fill") }
        if bannerCount > 0 { out.append("circle.fill") }
        if isPaused { out.append("pause.fill") }
        return out
    }
}

/// Resolution-independent menu-bar glyph.
///
/// The old renderer rasterized the symbol through `lockFocus()`, which bakes a
/// bitmap at whatever backing scale the context happened to have, then rotated
/// that bitmap and let the menu bar scale it again. Each pass resamples, so the
/// spinner came out soft in a build whose asset/screen context differed from
/// the dev build. `NSImage(size:flipped:drawingHandler:)` re-runs the drawing
/// at the exact pixel density of wherever it lands, so every frame is drawn
/// from the vector symbol once, at native resolution.
enum MenuBarGlyph {
    static let height: CGFloat = 18

    struct Source {
        let image: NSImage
        /// Opaque area of the symbol, in the symbol's own point space.
        let crop: NSRect
    }

    static func source(named name: String) -> Source? {
        guard let img = NSImage(named: name) else { return nil }
        return Source(image: img, crop: opaqueBounds(of: img) ?? NSRect(origin: .zero, size: img.size))
    }

    private static func opaqueBounds(of src: NSImage) -> NSRect? {
        let aspect = src.size.height > 0 ? src.size.width / src.size.height : 1
        let pxH = 192
        let pxW = max(1, Int((CGFloat(pxH) * aspect).rounded()))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: pxW, height: pxH)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        src.draw(in: NSRect(x: 0, y: 0, width: pxW, height: pxH),
                 from: .zero, operation: .copy, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()

        var minX = pxW, minY = pxH, maxX = -1, maxY = -1
        for y in 0..<pxH {
            for x in 0..<pxW {
                if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.02 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let sw = src.size.width, sh = src.size.height
        return NSRect(
            x: CGFloat(minX) / CGFloat(pxW) * sw,
            y: CGFloat(pxH - 1 - maxY) / CGFloat(pxH) * sh,
            width: CGFloat(maxX - minX + 1) / CGFloat(pxW) * sw,
            height: CGFloat(maxY - minY + 1) / CGFloat(pxH) * sh
        )
    }

    static let textFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)

    /// One frame: the glyph (rotated `degrees` about its centre), any badges, and
    /// stacked text columns (each column's lines drawn top to bottom).
    static func image(_ source: Source, degrees: CGFloat, badges: [String], columns: [[String]] = []) -> NSImage {
        let h = height
        let badgeSide = h * 0.62
        let gap: CGFloat = 2
        let attrs: [NSAttributedString.Key: Any] = [.font: textFont, .foregroundColor: NSColor.black]
        let columnWidths = columns.map { lines in
            ceil(lines.map { ($0 as NSString).size(withAttributes: attrs).width }.max() ?? 0)
        }
        let columnGap: CGFloat = 5
        let textWidth = columnWidths.reduce(0, +) + CGFloat(columnWidths.count) * columnGap
        let width = ceil(h + CGFloat(badges.count) * (badgeSide + gap) + textWidth) + (columns.isEmpty ? 0 : 1)
        let img = NSImage(size: NSSize(width: width, height: h), flipped: false) { _ in
            let pad = h * 0.08
            let box = h - pad * 2
            let scale = box / max(source.crop.width, source.crop.height)
            let w = source.crop.width * scale, hh = source.crop.height * scale
            let dest = NSRect(x: pad + (box - w) / 2, y: pad + (box - hh) / 2, width: w, height: hh)

            NSGraphicsContext.saveGraphicsState()
            if degrees != 0 {
                let t = NSAffineTransform()
                t.translateX(by: h / 2, yBy: h / 2)
                t.rotate(byDegrees: degrees)
                t.translateX(by: -h / 2, yBy: -h / 2)
                t.concat()
            }
            source.image.draw(in: dest, from: source.crop, operation: .sourceOver, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()

            var x = h + gap
            for name in badges {
                let cfg = NSImage.SymbolConfiguration(pointSize: badgeSide, weight: .bold)
                if let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                    .withSymbolConfiguration(cfg) {
                    let aspect = sym.size.height > 0 ? sym.size.width / sym.size.height : 1
                    let bh = name == "circle.fill" ? badgeSide * 0.6 : badgeSide
                    let bw = bh * aspect
                    let r = NSRect(x: x + (badgeSide - bw) / 2, y: (h - bh) / 2, width: bw, height: bh)
                    // Template images ignore colour; draw in black and let the menu bar tint it.
                    NSColor.black.setFill()
                    sym.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1.0)
                }
                x += badgeSide + gap
            }

            // Stacked text: line 1 in the upper half, line 2 in the lower half.
            let lineBottoms: [CGFloat] = [h * 0.52, h * 0.04]
            for (c, lines) in columns.enumerated() {
                x += columnGap
                for (row, line) in lines.prefix(2).enumerated() {
                    (line as NSString).draw(at: NSPoint(x: x, y: lineBottoms[row]), withAttributes: attrs)
                }
                x += columnWidths[c]
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}
#endif
