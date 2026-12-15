//
//  CarPlayStreamingAccess.swift
//  Enter Space
//
//  Streamed (not downloaded) titles come from the app's local rclone server,
//  and its password lives in the keychain, which iOS refuses to read while the
//  iPhone is locked — the normal state in a car. This is an opt-in, time-boxed
//  "streaming window": while it is open the secrets the app already loaded stay
//  in the running app's MEMORY (nothing new is written to disk), so streaming
//  keeps working with the phone locked. The window opens whenever Enter Space
//  is used on the unlocked phone (or CarPlay connects while it is unlocked),
//  lasts the time the user chose, and the media server refuses streamed
//  titles the moment it closes.
//

#if os(iOS)
import Combine
import Foundation
import os
import UIKit

@MainActor
final class CarPlayStreamingAccess: ObservableObject {
    static let shared = CarPlayStreamingAccess()

    enum WindowLength: Int, CaseIterable, Identifiable {
        case oneHour = 1, fourHours = 4, twelveHours = 12, twentyFourHours = 24
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .oneHour: return String(localized: "1 hour", comment: "CarPlay streaming window length")
            case .fourHours: return String(localized: "4 hours", comment: "CarPlay streaming window length")
            case .twelveHours: return String(localized: "12 hours", comment: "CarPlay streaming window length")
            case .twentyFourHours: return String(localized: "24 hours", comment: "CarPlay streaming window length")
            }
        }
    }

    private static let enabledKey = "carplay.streamingAccess.enabled"
    private static let lengthKey = "carplay.streamingAccess.windowHours"
    private static let untilKey = "carplay.streamingAccess.openUntil"

    /// Thread-safe mirror of "is the window open", read from the media server's
    /// network queues without hopping to the main actor.
    nonisolated private static let windowLock = OSAllocatedUnfairLock<Date?>(initialState: nil)

    nonisolated static var isWindowOpen: Bool {
        windowLock.withLock { ($0 ?? .distantPast) > Date() }
    }

    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            if isEnabled { openWindowIfUnlocked() } else { closeWindow() }
        }
    }

    @Published var windowLength: WindowLength {
        didSet {
            UserDefaults.standard.set(windowLength.rawValue, forKey: Self.lengthKey)
            if isEnabled { openWindowIfUnlocked() }
        }
    }

    /// When the current window closes, nil when closed.
    @Published private(set) var openUntil: Date?

    private init() {
        let defaults = UserDefaults.standard
        isEnabled = defaults.bool(forKey: Self.enabledKey)
        windowLength = WindowLength(rawValue: defaults.integer(forKey: Self.lengthKey)) ?? .fourHours
        // A window never survives a relaunch: secrets live in memory only.
        defaults.removeObject(forKey: Self.untilKey)
    }

    var isUnlocked: Bool { UIApplication.shared.isProtectedDataAvailable }

    /// Open (or extend) the window. Only possible while the phone is unlocked,
    /// because that is the only time the secrets can be read.
    @discardableResult
    func openWindowIfUnlocked() -> Bool {
        guard isEnabled, isUnlocked else { return false }
        // Load the secrets into the app's in-memory caches while the keychain
        // will answer; they keep serving after the phone locks.
        let rclone = Rclone.getInstance()
        _ = rclone.sharedPassword
        _ = RcloneConfPasswordManager.password
        let until = Date().addingTimeInterval(TimeInterval(windowLength.rawValue) * 3600)
        openUntil = until
        Self.windowLock.withLock { $0 = until }
        Task { _ = await rclone.ensureServerRunning() }
        CarPlayTheaterPlayer.note("streaming window open until \(until)")
        scheduleClose(at: until)
        return true
    }

    func closeWindow() {
        openUntil = nil
        Self.windowLock.withLock { $0 = nil }
        closeTask?.cancel()
        // Streamed playback in flight stops with the window.
        CarPlayTheaterPlayer.shared.stopStreamedPlaybackIfAny()
    }

    private var closeTask: Task<Void, Never>?

    private func scheduleClose(at date: Date) {
        closeTask?.cancel()
        closeTask = Task { [weak self] in
            let delay = max(0, date.timeIntervalSinceNow)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.closeWindow()
        }
    }
}
#endif
