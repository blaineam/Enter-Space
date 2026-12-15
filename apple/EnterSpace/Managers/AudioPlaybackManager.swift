//
//  AudioPlaybackManager.swift
//  Enter Space
//
//  Lightweight manager for tracking media playback context for navigation purposes.
//  Actual playback is handled by MediaStream's MediaPlaybackService.
//

import Foundation
import Combine
import MediaStream

#if canImport(UIKit)
import UIKit
#endif

/// Singleton manager for tracking media playback context
/// Used to navigate back to the currently playing media when app returns to foreground
@MainActor
class AudioPlaybackManager: ObservableObject {
    static let shared = AudioPlaybackManager()

    // MARK: - Published Properties

    /// Context for the currently playing media (for navigation purposes)
    @Published private(set) var nowPlayingContext: MediaPlaybackContext?

    /// Flag indicating restoration is pending (set when returning from background with active media)
    @Published var pendingRestoration: Bool = false

    // MARK: - Private Properties

    private var cancellables = Set<AnyCancellable>()

    /// Tracks the last known playback position (updated periodically from MediaPlaybackService)
    private var lastKnownPlaybackPosition: TimeInterval = 0

    // MARK: - Initialization

    private init() {
        setupForegroundObserver()
        setupPlaybackPositionTracking()
    }

    // MARK: - Context Management

    /// Set the now playing context when media starts playing
    func setNowPlayingContext(
        remoteName: String?,
        remotePath: String?,
        localFileURL: URL?,
        fileName: String,
        mediaIndex: Int
    ) {
        // Capture current playback position from MediaPlaybackService
        let currentPosition = MediaPlaybackService.shared.currentTime
        nowPlayingContext = MediaPlaybackContext(
            remoteName: remoteName,
            remotePath: remotePath,
            localFileURL: localFileURL,
            fileName: fileName,
            mediaIndex: mediaIndex,
            playbackPosition: currentPosition
        )
        print("🎵 [AudioPlaybackManager] Set context: \(fileName) at index \(mediaIndex), position: \(currentPosition)")
    }

    /// Clear the now playing context when media stops
    func clearNowPlayingContext() {
        nowPlayingContext = nil
        lastKnownPlaybackPosition = 0
        print("🎵 [AudioPlaybackManager] Cleared context")
    }

    // MARK: - Playback Position Tracking

    /// Setup observer to track playback position from MediaPlaybackService
    private func setupPlaybackPositionTracking() {
        // Observe MediaPlaybackService.currentTime to keep position updated
        MediaPlaybackService.shared.$currentTime
            .sink { [weak self] newTime in
                guard let self = self else { return }
                // Only update if we have an active context and the time is valid
                if self.nowPlayingContext != nil && newTime > 0 {
                    self.lastKnownPlaybackPosition = newTime
                }
            }
            .store(in: &cancellables)
    }

    /// Update the playback position in the current context
    /// Called periodically or before entering background to capture latest position
    func updatePlaybackPosition() {
        guard var context = nowPlayingContext else { return }
        let currentPosition = MediaPlaybackService.shared.currentTime
        if currentPosition > 0 {
            context = MediaPlaybackContext(
                remoteName: context.remoteName,
                remotePath: context.remotePath,
                localFileURL: context.localFileURL,
                fileName: context.fileName,
                mediaIndex: context.mediaIndex,
                playbackPosition: currentPosition
            )
            nowPlayingContext = context
            print("🎵 [AudioPlaybackManager] Updated position to \(currentPosition)")
        }
    }

    // MARK: - App Lifecycle Observers

    private func setupForegroundObserver() {
        #if os(iOS)
        // Capture position when entering background
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.handleEnterBackground()
                }
            }
            .store(in: &cancellables)

        // Restore when entering foreground
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.handleEnterForeground()
                }
            }
            .store(in: &cancellables)
        #endif
    }

    private func handleEnterBackground() {
        // Capture the latest playback position before going to background
        // This ensures we have an accurate position for restoration
        updatePlaybackPosition()
        print("🎵 [AudioPlaybackManager] Captured position before background: \(lastKnownPlaybackPosition)")
    }

    private func handleEnterForeground() {
        // Post notification that app is entering foreground with active media
        // Views can observe this to restore the media player if needed
        if var context = nowPlayingContext {
            // Update playback position before restoration
            // Use the last known position or get current from service
            let position = lastKnownPlaybackPosition > 0 ? lastKnownPlaybackPosition : MediaPlaybackService.shared.currentTime
            context = MediaPlaybackContext(
                remoteName: context.remoteName,
                remotePath: context.remotePath,
                localFileURL: context.localFileURL,
                fileName: context.fileName,
                mediaIndex: context.mediaIndex,
                playbackPosition: position
            )
            nowPlayingContext = context

            print("🎵 [AudioPlaybackManager] Entering foreground with active context:")
            print("🎵 [AudioPlaybackManager]   fileName: \(context.fileName)")
            print("🎵 [AudioPlaybackManager]   remoteName: \(context.remoteName ?? "nil")")
            print("🎵 [AudioPlaybackManager]   remotePath: \(context.remotePath ?? "nil")")
            print("🎵 [AudioPlaybackManager]   mediaIndex: \(context.mediaIndex)")
            print("🎵 [AudioPlaybackManager]   playbackPosition: \(context.playbackPosition)")

            // Set pending restoration flag - views will check this when they're ready
            pendingRestoration = true
            print("🎵 [AudioPlaybackManager] Set pendingRestoration = true")

            // Also post notification as backup (for views that are already ready)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let context = self?.nowPlayingContext else {
                    print("🎵 [AudioPlaybackManager] Context was cleared before posting notification")
                    return
                }
                print("🎵 [AudioPlaybackManager] Posting shouldRestoreMediaPlayer notification with position: \(context.playbackPosition)")
                NotificationCenter.default.post(
                    name: .shouldRestoreMediaPlayer,
                    object: nil,
                    userInfo: ["context": context]
                )
            }
        } else {
            print("🎵 [AudioPlaybackManager] Entering foreground with NO context")
        }
    }

    /// Mark restoration as completed
    func markRestorationComplete() {
        pendingRestoration = false
        print("🎵 [AudioPlaybackManager] Restoration complete, cleared pendingRestoration flag")
    }
}

/// Context for the currently playing media
struct MediaPlaybackContext: Equatable {
    let remoteName: String?
    let remotePath: String?
    let localFileURL: URL?
    let fileName: String
    let mediaIndex: Int
    let playbackPosition: TimeInterval

    var isRemote: Bool { remoteName != nil }

    init(
        remoteName: String?,
        remotePath: String?,
        localFileURL: URL?,
        fileName: String,
        mediaIndex: Int,
        playbackPosition: TimeInterval = 0
    ) {
        self.remoteName = remoteName
        self.remotePath = remotePath
        self.localFileURL = localFileURL
        self.fileName = fileName
        self.mediaIndex = mediaIndex
        self.playbackPosition = playbackPosition
    }
}

// MARK: - Notifications

extension Notification.Name {
    /// Posted when app enters foreground with active media playback
    /// Views should observe this to restore the media player if it was dismissed
    static let shouldRestoreMediaPlayer = Notification.Name("shouldRestoreMediaPlayer")
}
