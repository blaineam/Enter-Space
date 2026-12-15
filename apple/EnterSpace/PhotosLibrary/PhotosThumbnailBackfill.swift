//
//  PhotosThumbnailBackfill.swift
//  Enter Space
//
//  Proactive background thumbnail generation for the Photos Library:
//  pre-generates (and seals into the shared encrypted RemoteThumbnailMirror)
//  a thumbnail for every indexed item the user hasn't scrolled to yet, so
//  the whole timeline is instant when they do — and so the published
//  `.enterspace/` thumb set can catch up for peer devices / Apple TV.
//
//  Design notes:
//   * The encrypted mirror IS the checkpoint: mirror hit = done. That makes
//     every pass incremental and resumable across launches for free — no
//     separate progress store.
//   * Enumeration is newest-first (`MediaIndexStore.allItems`), so the
//     months the user actually browses win.
//   * Generation reuses the EXACT pipeline the grid uses
//     (`RemoteThumbnailLoader` ranged embedded decode → JPEG 0.8 → seal),
//     factored into `PhotosThumbnailPipeline` below so grid / publish /
//     backfill share one implementation.
//   * ~4 concurrent, `.utility` QoS; per-launch negative cache so a >25 MB
//     file with no embedded thumbnail isn't retried forever.
//   * Lifecycle: singleton owned by the APP process, kicked by
//     `PhotosLibraryCoordinator` (on load + after each scan) — it keeps
//     running after the Photos window closes, pauses while a scan is
//     saturating the store/network, and cancels on app termination.
//   * Cost gating: master toggle (default ON); on iOS additionally requires
//     external power (or the explicit "also on battery" opt-in) and never
//     runs in Low Power Mode. tvOS never runs this (file not in the TV
//     target; Caches are purgeable there and the TV pulls peer thumbs).
//   * Publish synergy: after the first ~500 freshly sealed thumbs and again
//     at pass end it nudges a full `.enterspace/` publish so the uploaded
//     thumb set catches up — the publish path reads mirror-sealed JPEGs
//     directly and uploads whatever the remote listing says is missing.
//

#if !os(tvOS)

import Foundation
import SwiftUI
import Combine
import CryptoKit
import os.log
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Preferences

/// Simple standard-defaults switches (app-local behavior; nothing roams).
enum PhotosThumbnailBackfillPrefs {
    static let enabledKey = "photosThumbnailBackfillEnabled"
    static let onBatteryKey = "photosThumbnailBackfillOnBattery"

    /// Master switch — default ON everywhere.
    static var enabled: Bool {
        get {
            let defaults = UserDefaults.standard
            if defaults.object(forKey: enabledKey) == nil { return true }
            return defaults.bool(forKey: enabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// iOS only: also run on battery power (default OFF — external power
    /// required). Ignored on macOS, which always qualifies.
    static var allowOnBattery: Bool {
        get { UserDefaults.standard.bool(forKey: onBatteryKey) }
        set { UserDefaults.standard.set(newValue, forKey: onBatteryKey) }
    }
}

// MARK: - Shared generation pipeline (grid / publish / backfill)

/// The single thumbnail-generation seam over `RemoteThumbnailLoader`:
/// render at mirror quality, encode JPEG at the publish pipeline's 0.8,
/// seal into the shared encrypted mirror. The grid's data source, the
/// `.enterspace/` publish source, and the backfill all route through here
/// so the three can never drift apart.
enum PhotosThumbnailPipeline {

    /// Pixel side rendered into the shared mirror + published thumbs — a
    /// touch above the grid's request so cells stay crisp at 2x/3x.
    static let mirrorPointSize: CGFloat = 320

    /// JPEG bytes for a rendered thumbnail (quality matched to the
    /// `.enterspace/` publish pipeline's 0.8).
    nonisolated static func jpegData(_ image: _PlatformImage) -> Data? {
        #if canImport(UIKit)
        return image.jpegData(compressionQuality: 0.8)
        #elseif canImport(AppKit)
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
        #else
        return nil
        #endif
    }

    /// Render a mirror-quality thumbnail JPEG via the exact ranged-decode
    /// loader the grid uses. `fileSizeHint` caps the loader's full-file
    /// fallback so an oversized file with no embedded thumbnail fails cheap.
    nonisolated static func generateJPEG(
        remote: String, path: String, fileSizeHint: Int64? = nil
    ) async -> Data? {
        guard let image = await RemoteThumbnailLoader.thumbnail(
            remote: remote, path: path,
            pointSize: mirrorPointSize, fileSizeHint: fileSizeHint) else { return nil }
        return jpegData(image)
    }

    enum Outcome: Sendable {
        case alreadyMirrored
        case sealed
        case failed
    }

    /// One backfill unit of work: mirror hit = done (the grid or a pull may
    /// have raced us — fine); otherwise generate + seal.
    nonisolated static func generateAndSealIfMissing(
        id: String, remote: String, path: String, size: Int64,
        mirror: RemoteThumbnailMirror
    ) async -> Outcome {
        if await mirror.has(stableID: id) { return .alreadyMirrored }
        guard let jpeg = await generateJPEG(
            remote: remote, path: path, fileSizeHint: size) else { return .failed }
        await mirror.store(jpeg: jpeg, stableID: id)
        return .sealed
    }
}

// MARK: - Backfill orchestrator

/// App-lifetime singleton that sweeps the media index and pre-seals missing
/// thumbnails. See the file header for the full design.
@MainActor
final class PhotosThumbnailBackfill: ObservableObject {

    static let shared = PhotosThumbnailBackfill()

    // Progress — published at most ~1/s (plus the final value). The host
    // view reuses the scan pill for this when no scan is running.
    @Published private(set) var isActive = false
    @Published private(set) var completedCount = 0
    @Published private(set) var totalCount = 0

    /// The scan-pill line while a pass runs; nil when idle (silent when done).
    var progressText: String? {
        guard isActive, totalCount > 0 else { return nil }
        return "Preparing thumbnails — \(completedCount.formatted()) of \(totalCount.formatted())"
    }

    /// 0…1 for the pill's determinate bar; nil when there's nothing to show.
    var fraction: Double? {
        guard isActive, totalCount > 0 else { return nil }
        return min(max(Double(completedCount) / Double(totalCount), 0), 1)
    }

    private var runTask: Task<Void, Never>?
    /// True while a coordinator-driven scan runs — the pass parks instead of
    /// competing with the scan for the store actor + RC listener.
    private var scanActive = false
    /// A kick arrived while a pass was running — run one more pass at the
    /// end so items indexed mid-pass get picked up.
    private var rerunRequested = false
    /// Per-launch negative cache: ids whose generation failed (no embedded
    /// thumbnail + over the full-fetch cap, unreadable, etc.). Never retried
    /// this launch; a fresh launch retries naturally.
    private var failedIDs: Set<String> = []
    private var terminationObserver: AnyCancellable?
    private var lastProgressPublish = Date.distantPast
    /// Publishers created by the nudge path, retained so their debounced
    /// (4 s) publish tasks survive until they drain. Cleared per pass.
    private var retainedPublishers: [RemoteIndexCache] = []

    private static let pageSize = 1_000
    private static let maxConcurrent = 4
    /// Sealed-thumb threshold for the single early mid-pass publish nudge
    /// (the final nudge at pass end ships the rest).
    private static let publishNudgeStride = 500
    /// How long a parked pass sleeps between gate re-checks.
    private static let parkedRecheckNanos: UInt64 = 5_000_000_000

    private static let log = os.Logger(
        subsystem: "com.blaineam.enterspace", category: "PhotosThumbnailBackfill")

    private init() {
        #if canImport(UIKit)
        let terminationNote = UIApplication.willTerminateNotification
        #elseif canImport(AppKit)
        let terminationNote = NSApplication.willTerminateNotification
        #endif
        terminationObserver = NotificationCenter.default
            .publisher(for: terminationNote)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.cancel() }
        #if os(iOS)
        // Battery state reads return .unknown until monitoring is enabled.
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
    }

    // MARK: Control surface (coordinator-facing)

    /// Start a pass if none is running (no-op when the feature is off).
    /// Called after `load()` and after each scan completes; a kick during a
    /// live pass queues exactly one re-run so newly indexed items are swept.
    func kick(store: MediaIndexStore) {
        guard PhotosThumbnailBackfillPrefs.enabled else { return }
        if runTask != nil {
            rerunRequested = true
            return
        }
        runTask = Task(priority: .utility) { [weak self] in
            await self?.runLoop(store: store)
        }
    }

    /// The thumbnail mirror was wiped: forget this launch's negative cache so
    /// every item is retried, and make a running pass re-sweep.
    func resetAfterCacheClear() {
        failedIDs.removeAll()
        if runTask != nil { rerunRequested = true }
    }

    /// Scan lifecycle hook — a running pass parks while true.
    func setScanning(_ scanning: Bool) {
        scanActive = scanning
    }

    /// Cancel the current pass (app termination, or the toggle flipping off).
    /// Everything is resumable: the mirror checkpoint means the next kick
    /// picks up exactly where this one stopped.
    func cancel() {
        runTask?.cancel()
        runTask = nil
        isActive = false
    }

    // MARK: Pass driver

    private func runLoop(store: MediaIndexStore) async {
        defer {
            runTask = nil
            isActive = false
        }
        repeat {
            rerunRequested = false
            await runPass(store: store)
        } while rerunRequested && !Task.isCancelled && PhotosThumbnailBackfillPrefs.enabled
    }

    private func runPass(store: MediaIndexStore) async {
        await waitUntilRunnable()
        if Task.isCancelled { return }

        // Key resolution (device may be locked) — a nil key just ends the
        // pass; the next kick retries.
        guard let key = MediaIndexStore.remoteCacheKey() else { return }
        let mirror = RemoteThumbnailMirror(crypto: RemoteCacheCrypto(key: key))
        retainedPublishers.removeAll()

        // PHASE 1 — build the work list: page the whole index newest-first
        // and keep only items with no mirrored thumb (and no failure this
        // launch). No network here — just SQLite pages + file-exists probes.
        struct Stub: Sendable {
            let id: String
            let remote: String
            let path: String
            let size: Int64
        }
        var missing: [Stub] = []
        var offset = 0
        while !Task.isCancelled {
            guard let page = try? await store.allItems(offset: offset, limit: Self.pageSize),
                  !page.isEmpty else { break }
            offset += page.count
            for item in page where !failedIDs.contains(item.id) {
                if await mirror.has(stableID: item.id) { continue }
                missing.append(Stub(
                    id: item.id, remote: item.remote, path: item.path, size: item.size))
            }
            await waitUntilRunnable()
        }
        guard !missing.isEmpty, !Task.isCancelled else { return }
        Self.log.info("backfill pass: \(missing.count) of \(offset) items missing thumbnails")

        totalCount = missing.count
        completedCount = 0
        lastProgressPublish = Date()
        isActive = true

        // PHASE 2 — generate with a sliding window of `maxConcurrent`.
        // The loader's own 6-slot throttle bounds total RC pressure, so a
        // scrolling grid always finds slots.
        var completed = 0
        var sealedTotal = 0
        var didMidPassNudge = false
        await withTaskGroup(of: (id: String, outcome: PhotosThumbnailPipeline.Outcome).self) { group in
            var next = 0
            func enqueue() {
                guard next < missing.count else { return }
                let stub = missing[next]
                next += 1
                group.addTask(priority: .utility) {
                    let outcome = await PhotosThumbnailPipeline.generateAndSealIfMissing(
                        id: stub.id, remote: stub.remote, path: stub.path,
                        size: stub.size, mirror: mirror)
                    return (stub.id, outcome)
                }
            }
            for _ in 0..<Self.maxConcurrent { enqueue() }
            for await result in group {
                completed += 1
                switch result.outcome {
                case .failed:
                    failedIDs.insert(result.id)
                case .sealed:
                    sealedTotal += 1
                    // ONE early nudge per pass (a full publish is itself a
                    // long sequential upload sweep — stacking a fresh one
                    // every stride would double-upload; the final nudge
                    // below catches everything sealed after this).
                    if !didMidPassNudge && sealedTotal >= Self.publishNudgeStride {
                        didMidPassNudge = true
                        await nudgePublish(store: store, key: key, mirror: mirror)
                    }
                case .alreadyMirrored:
                    break
                }
                publishProgress(completed: completed)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                await waitUntilRunnable()
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                enqueue()
            }
        }

        completedCount = completed
        isActive = false
        Self.log.info("backfill pass finished: \(completed) processed, \(sealedTotal) sealed, \(self.failedIDs.count) negative-cached")

        // Publish synergy: one final full-publish nudge so the uploaded
        // `.enterspace/` thumb set catches up with everything just sealed.
        if sealedTotal > 0, !Task.isCancelled {
            await nudgePublish(store: store, key: key, mirror: mirror)
        }
    }

    // MARK: Gates

    /// Park while a scan runs, while the power policy forbids running, or
    /// (terminally) when the master toggle flipped off mid-pass.
    private func waitUntilRunnable() async {
        while !Task.isCancelled {
            guard PhotosThumbnailBackfillPrefs.enabled else {
                runTask?.cancel() // toggle off mid-pass — stop cleanly
                return
            }
            if !scanActive && powerAllowsRunning() { return }
            try? await Task.sleep(nanoseconds: Self.parkedRecheckNanos)
        }
    }

    /// macOS: always. iOS: external power (charging/full), unless the user
    /// opted into battery runs — and never in Low Power Mode.
    private func powerAllowsRunning() -> Bool {
        #if os(iOS)
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return false }
        if PhotosThumbnailBackfillPrefs.allowOnBattery { return true }
        switch UIDevice.current.batteryState {
        case .charging, .full:
            return true
        case .unknown:
            // Simulator / monitoring unavailable — don't silently kill the
            // feature where the state can't be read.
            return true
        case .unplugged:
            return false
        @unknown default:
            return false
        }
        #else
        return true
        #endif
    }

    // MARK: Progress + publish nudges

    /// Throttle @Published churn to ~1/s (the pill re-renders per update).
    private func publishProgress(completed: Int) {
        let now = Date()
        guard now.timeIntervalSince(lastProgressPublish) >= 1 || completed == totalCount else {
            return
        }
        lastProgressPublish = now
        completedCount = completed
    }

    /// Schedule a full `.enterspace/` publish for every linked source. Each
    /// nudge uses a FRESH `RemoteIndexCache` deliberately: the slice cache
    /// skips a full publish whose generation it already shipped, and the
    /// index generation doesn't change while we backfill — a fresh instance
    /// re-runs the (remote-listing-driven, mirror-first) thumb upload pass.
    /// Instances are retained until the next pass so their debounced publish
    /// tasks drain instead of dying with the scope.
    private func nudgePublish(store: MediaIndexStore, key: SymmetricKey, mirror: RemoteThumbnailMirror) async {
        guard RemoteIndexCachePreferences.globalEnabled else { return }
        guard let sources = try? await store.sources(), !sources.isEmpty else { return }
        let publisher = RemoteIndexCache(
            store: store,
            key: key,
            thumbnailSource: PhotosRemoteThumbnailSource(),
            mirror: mirror
        )
        retainedPublishers.append(publisher)
        if retainedPublishers.count > 8 {
            retainedPublishers.removeFirst(retainedPublishers.count - 8)
        }
        for source in sources {
            await publisher.schedulePublish(source: source)
        }
    }
}

#endif
