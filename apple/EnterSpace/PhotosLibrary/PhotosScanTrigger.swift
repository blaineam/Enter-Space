//
//  PhotosScanTrigger.swift
//  Enter Space
//
//  Keeps the photo index current WITHOUT the Photos window.
//
//  This is a menu-bar app: a library that only updates while you're looking at
//  it isn't automatic. The coordinator is app-lifetime
//  (`PhotosLibraryCoordinator.shared`), so this drives it from app events —
//  launch, a scheduled sync writing files, and app activation — at background
//  priority, leaving the heavy foreground work for when a window is actually up
//  (see `windowDidOpen`).
//
//  Deliberately thin: it decides WHEN, never HOW. All the scan policy
//  (cooldowns, per-source staleness, failure backoff) lives in the coordinator
//  so a windowless scan and a window-open scan can't drift apart.
//

import Combine
import Foundation

@MainActor
final class PhotosScanTrigger {
    static let shared = PhotosScanTrigger()

    private var syncObserver: AnyCancellable?
    private var started = false

    private init() {}

    /// Idempotent — safe to call from app startup more than once.
    func start() {
        guard !started else { return }
        started = true

        syncObserver = NotificationCenter.default
            .publisher(for: .scheduledSyncDidWriteFiles)
            // Syncs land in bursts; one pass per burst, not one per sync.
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { note in
                guard let path = note.userInfo?["path"] as? String else { return }
                let remote = note.userInfo?["remote"] as? String
                // Record the hint FIRST, so a scan that can't run right now
                // (or gets interrupted) is still picked up at next open.
                PhotosPendingScan.record(remote: remote, path: path)
                Task(priority: .utility) {
                    await PhotosLibraryCoordinator.shared.autoScanIfNeeded()
                }
            }

        // A test host sees the user's App Group and must not scan their libraries.
        if ICloudKVSGate.isXCTestProcess { return }

        // Launch pass. Low priority and deferred: app startup already has
        // plenty to do, and an index that's a few seconds stale is fine.
        Task(priority: .background) {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await PhotosLibraryCoordinator.shared.autoScanIfNeeded()
            // Thumbnails too — the backfill is app-lifetime and power-gated,
            // but it used to need the Photos window to open once before
            // anything kicked it.
            await PhotosLibraryCoordinator.shared.startBackgroundThumbnails()
            // Theater's library object is app-lifetime too; its cooldown scan
            // was just never called from anywhere but the view.
            TheaterLibrary.shared.autoScanIfNeeded()
        }
    }
}
