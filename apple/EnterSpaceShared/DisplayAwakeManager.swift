//
//  DisplayAwakeManager.swift
//  Enter Space
//
//  Manages display awake state:
//  - While scheduled syncs are running: device stays awake indefinitely
//  - With "Keep Display Awake" setting: 1-hour maximum per app session
//

import Foundation
import Combine

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

class DisplayAwakeManager: ObservableObject {
    static let shared = DisplayAwakeManager()

    private var timer: Timer?
    private var sessionStartTime: Date?
    private let maxAwakeDuration: TimeInterval = 3600 // 1 hour

    #if os(macOS)
    /// The power assertion currently held, and what it was taken for.
    ///
    /// `beginActivity` hands back a token that MUST be given to `endActivity`;
    /// dropping it leaks the assertion for the life of the process, which on
    /// this class would mean a Mac that never idle-sleeps again. Only ever
    /// touched on the main queue, the same way the iOS idle timer is.
    private var activityToken: NSObjectProtocol?
    private var activityIsForSync = false
    #endif

    private var cancellables = Set<AnyCancellable>()

    /// Whether a sync is currently in progress - takes precedence over other settings
    @Published private(set) var syncInProgress: Bool = false

    private init() {
        setupNotificationObservers()
        observeSyncManager()
    }

    private func setupNotificationObservers() {
        #if os(iOS)
        // Observe when app becomes active
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.handleAppBecameActive()
            }
            .store(in: &cancellables)

        // Observe when app will resign active (going to background)
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.handleAppResigningActive()
            }
            .store(in: &cancellables)
        #elseif os(macOS)
        // Observe when app becomes active
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.handleAppBecameActive()
            }
            .store(in: &cancellables)

        // Observe when app will resign active
        NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.handleAppResigningActive()
            }
            .store(in: &cancellables)
        #endif
    }

    private func observeSyncManager() {
        // Observe changes to active executions
        // `[self]` is explicit so the weak capture in the sink below reads as a
        // deliberate difference rather than an accident — the sink is stored in
        // `cancellables`, which self owns, so it MUST stay weak.
        Task { @MainActor [self] in
            // Initial check
            updateSyncInProgressState()

            // Use NotificationCenter to observe changes since we can't directly observe @Published from another actor
            NotificationCenter.default.publisher(for: .syncExecutionStateChanged)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.updateSyncInProgressState()
                }
                .store(in: &cancellables)
        }
    }

    @MainActor
    private func updateSyncInProgressState() {
        let wasInProgress = syncInProgress
        syncInProgress = !ScheduledSyncManager.shared.activeExecutions.isEmpty

        if wasInProgress != syncInProgress {
            print("📱 Sync in progress changed: \(syncInProgress)")
            updateAwakeStateInternal()
        }
    }

    private func handleAppBecameActive() {
        updateAwakeStateInternal()
    }

    private func handleAppResigningActive() {
        // When app backgrounds, stop preventing sleep unless sync is running
        // Note: On iOS, syncs can continue in background with background task
        if !syncInProgress {
            stopPreventingSleep()
        }
    }

    /// Internal method to update awake state based on all factors
    private func updateAwakeStateInternal() {
        // Priority 1: Sync in progress - always keep awake (no timeout)
        if syncInProgress {
            startPreventingSleep(indefinitely: true)
            return
        }

        // Priority 2: User setting enabled - keep awake with 1-hour timeout
        if SharedData.keepDisplayAwake {
            #if os(iOS)
            if UIApplication.shared.applicationState == .active {
                startPreventingSleep(indefinitely: false)
            }
            #elseif os(macOS)
            if NSApplication.shared.isActive {
                startPreventingSleep(indefinitely: false)
            }
            #endif
            return
        }

        // No reason to stay awake
        stopPreventingSleep()
    }

    private func startPreventingSleep(indefinitely: Bool) {
        #if os(iOS)
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        #elseif os(macOS)
        // `indefinitely` is this class's way of saying "a sync is running" —
        // see updateAwakeStateInternal, where it is the only caller that
        // passes true.
        beginPowerAssertion(forSync: indefinitely)
        #endif

        if indefinitely {
            timer?.invalidate()
            timer = nil
            sessionStartTime = nil
            // Deliberately not "keeping display awake": on macOS this defers
            // SYSTEM sleep and lets the screen go dark, which is the right
            // trade for a background backup. The 🔌 line below says which.
            print("📱 Staying awake indefinitely (sync in progress)")
        } else {
            sessionStartTime = Date()
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: maxAwakeDuration, repeats: false) { [weak self] _ in
                self?.allowSleepAfterTimeout()
            }
            print("📱 Keeping display awake for up to 1 hour")
        }
    }

    private func stopPreventingSleep() {
        #if os(iOS)
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        #elseif os(macOS)
        endPowerAssertion()
        #endif

        timer?.invalidate()
        timer = nil
        sessionStartTime = nil
        print("📱 Allowing device to sleep")
    }

    #if os(macOS)

    // MARK: - macOS power assertions
    //
    // This class logged "Keeping display awake indefinitely (sync in
    // progress)" on macOS while taking NO assertion of any kind:
    // `startPreventingSleep` was `#if os(iOS)` with no macOS branch, and there
    // was no IOPMAssertionCreate, beginActivity or caffeinate anywhere in the
    // app. The Mac idle-slept straight through backups, and the log said
    // otherwise.
    //
    // What this does NOT do, deliberately: prevent a clamshell close, the
    // Sleep menu item, or a low-battery sleep. None of those are ours to
    // veto — a user who shuts the lid means it. This defers IDLE sleep only.
    // A run cut short anyway is reported honestly by SystemSleepMonitor
    // rather than as a failed backup.

    /// Take the assertion appropriate to WHY we are staying awake.
    ///
    /// The two reasons want different things, which is why this is not one
    /// flag:
    ///
    ///   * A sync needs the MACHINE awake so the transfer finishes. It has no
    ///     business lighting the screen — that is battery spent on nobody
    ///     looking. `.userInitiated` is `.idleSystemSleepDisabled` plus the
    ///     two termination guards, so the app also is not summarily killed
    ///     part-way through a backup.
    ///   * "Keep Display Awake" is the user asking for the SCREEN, which is
    ///     exactly `.idleDisplaySleepDisabled`.
    ///
    /// Idempotent: re-asserting the same reason keeps the existing token
    /// rather than stacking a second assertion. Switching reason swaps it.
    private func beginPowerAssertion(forSync: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.activityToken != nil, self.activityIsForSync == forSync { return }
            if let existing = self.activityToken {
                ProcessInfo.processInfo.endActivity(existing)
                self.activityToken = nil
            }
            let options: ProcessInfo.ActivityOptions = forSync
                ? [.userInitiated]
                : [.idleDisplaySleepDisabled]
            let reason = forSync ? "Backup in progress" : "Keep Display Awake"
            self.activityToken = ProcessInfo.processInfo.beginActivity(
                options: options, reason: reason)
            self.activityIsForSync = forSync
            print("🔌 Power assertion held: \(reason) — \(forSync ? "system sleep deferred (display may sleep)" : "display sleep deferred")")
        }
    }

    /// Give the token back. Safe to call when nothing is held.
    private func endPowerAssertion() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let token = self.activityToken else { return }
            ProcessInfo.processInfo.endActivity(token)
            self.activityToken = nil
            print("🔌 Power assertion released — idle sleep allowed again")
        }
    }

    #endif

    private func allowSleepAfterTimeout() {
        guard !syncInProgress else {
            print("📱 1-hour timeout reached but sync still running - staying awake")
            return
        }

        #if os(iOS)
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        #elseif os(macOS)
        endPowerAssertion()
        #endif

        timer = nil
        print("📱 Display awake timeout reached (1 hour). Sleep now allowed.")
    }

    /// Call this when the user toggle changes
    func updateAwakeState() {
        updateAwakeStateInternal()
    }

    /// Called by ScheduledSyncManager when sync state changes
    func notifySyncStateChanged() {
        Task { @MainActor in
            updateSyncInProgressState()
        }
    }

    deinit {
        timer?.invalidate()
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #elseif os(macOS)
        // Hand the token back rather than leaking the assertion. A singleton
        // normally outlives the process, but a leaked assertion is a Mac that
        // will not idle-sleep, so it is not a thing to be casual about.
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        #endif
    }
}

// MARK: - Notification for sync state changes

extension Notification.Name {
    static let syncExecutionStateChanged = Notification.Name("syncExecutionStateChanged")
}
