//
//  AppStoreRatingManager.swift
//  EnterSpace
//
//  A non-invasive, reusable app store rating manager that follows Apple's guidelines.
//  - Tracks usage locally (no external servers)
//  - Uses native StoreKit review prompt
//  - Cooldown between attempts (Apple may suppress; quota ~3/year)
//  - Resolves a valid window host on iOS and macOS (menu-bar / no keyWindow safe)
//  - Simple integration across all apps
//

import Foundation
import StoreKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

public extension Notification.Name {
    /// Posted by shared code (e.g. RcloneManager) after a clear user win.
    /// The main app observes this and calls `AppStoreRatingManager.recordSignificantAction()`.
    /// Extensions must not import/call the manager directly — it is not in all targets.
    static let enterSpaceSignificantWin = Notification.Name("EnterSpaceSignificantWin")
}

/// Manager for requesting app store ratings in a user-friendly, non-invasive way
public class AppStoreRatingManager {

    // MARK: - Singleton

    public static let shared = AppStoreRatingManager()

    // MARK: - Configuration

    /// Minimum number of app launches before considering showing rating prompt
    private let minimumLaunchCount = 10

    /// Minimum number of days since first launch before showing prompt
    private let minimumDaysSinceFirstLaunch = 7

    /// Minimum number of significant actions before prompting
    private let minimumSignificantActions = 3

    /// Minimum days between review *attempts*. Apple may suppress the sheet
    /// even when we call the API (quota ~3/year); a permanent one-shot before
    /// knowing the UI appeared was leaving engaged users never prompted again.
    private let minimumDaysBetweenAttempts = 120

    // MARK: - UserDefaults Keys

    private let firstLaunchDateKey = "AppStoreRating_FirstLaunchDate"
    private let launchCountKey = "AppStoreRating_LaunchCount"
    private let significantActionCountKey = "AppStoreRating_SignificantActionCount"
    private let hasRequestedReviewKey = "AppStoreRating_HasRequestedReview"
    private let lastReviewRequestDateKey = "AppStoreRating_LastReviewRequestDate"
    private let reviewAttemptCountKey = "AppStoreRating_ReviewAttemptCount"

    // MARK: - Initialization

    private init() {
        // Record first launch date if not already set
        if UserDefaults.standard.object(forKey: firstLaunchDateKey) == nil {
            UserDefaults.standard.set(Date(), forKey: firstLaunchDateKey)
        }
    }

    // MARK: - Public Methods

    /// Call this method when your app launches (once per cold launch)
    public func incrementLaunchCount() {
        let currentCount = UserDefaults.standard.integer(forKey: launchCountKey)
        UserDefaults.standard.set(currentCount + 1, forKey: launchCountKey)

        print("📊 AppStoreRating: Launch count: \(currentCount + 1)")
    }

    /// Call this method when the user completes a significant action
    /// (e.g., completes a sync, creates a remote, successfully transfers files)
    public func incrementSignificantActionCount() {
        let currentCount = UserDefaults.standard.integer(forKey: significantActionCountKey)
        UserDefaults.standard.set(currentCount + 1, forKey: significantActionCountKey)

        print("📊 AppStoreRating: Significant action count: \(currentCount + 1)")
    }

    /// Increment the significant-action counter and, if gates pass, request a review.
    /// Prefer this on success paths so call sites stay one line.
    public func recordSignificantAction() {
        // A unit-test host runs under the app's own identity, so its counters
        // and "already asked" stamps would land in the owner's real defaults
        // and could bring the real review prompt forward or suppress it.
        guard !Self.isRunningUnderXCTest else { return }
        incrementSignificantActionCount()
        requestReviewIfAppropriate()
    }

    /// True inside an XCTest host process.
    static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
    }

    /// Request a review if conditions are met.
    /// Call this after a positive user experience (e.g., successful sync completion).
    public func requestReviewIfAppropriate() {
        guard shouldRequestReview() else {
            return
        }

        // Record the *attempt* only — Apple decides whether the sheet appears.
        // Do not permanently lock out the user after a suppressed attempt.
        UserDefaults.standard.set(true, forKey: hasRequestedReviewKey)
        UserDefaults.standard.set(Date(), forKey: lastReviewRequestDateKey)
        let attempts = UserDefaults.standard.integer(forKey: reviewAttemptCountKey)
        UserDefaults.standard.set(attempts + 1, forKey: reviewAttemptCountKey)

        presentReviewPrompt()
    }

    /// Reset all tracking (useful for testing)
    public func resetForTesting() {
        UserDefaults.standard.removeObject(forKey: firstLaunchDateKey)
        UserDefaults.standard.removeObject(forKey: launchCountKey)
        UserDefaults.standard.removeObject(forKey: significantActionCountKey)
        UserDefaults.standard.removeObject(forKey: hasRequestedReviewKey)
        UserDefaults.standard.removeObject(forKey: lastReviewRequestDateKey)
        UserDefaults.standard.removeObject(forKey: reviewAttemptCountKey)

        // Reset first launch date
        UserDefaults.standard.set(Date(), forKey: firstLaunchDateKey)

        print("🔄 AppStoreRating: Reset for testing")
    }

    // MARK: - Private Methods

    private func shouldRequestReview() -> Bool {
        // Cooldown between attempts (not a permanent one-shot). Existing users
        // who already have hasRequestedReview=true still re-enter after the
        // cooldown window if they keep doing significant work.
        if let lastRequest = UserDefaults.standard.object(forKey: lastReviewRequestDateKey) as? Date {
            let daysSinceLast = Calendar.current.dateComponents([.day], from: lastRequest, to: Date()).day ?? 0
            if daysSinceLast < minimumDaysBetweenAttempts {
                print("📊 AppStoreRating: Cooldown active (\(daysSinceLast)/\(minimumDaysBetweenAttempts) days since last attempt) - skipping")
                return false
            }
        } else if UserDefaults.standard.bool(forKey: hasRequestedReviewKey) {
            // Legacy installs: requested once with no date → treat as exhausted
            // until we have a last-request date. Seed one so cooldown can run.
            UserDefaults.standard.set(Date(), forKey: lastReviewRequestDateKey)
            print("📊 AppStoreRating: Legacy one-shot flag set without date - seeding cooldown")
            return false
        }

        // Check launch count
        let launchCount = UserDefaults.standard.integer(forKey: launchCountKey)
        guard launchCount >= minimumLaunchCount else {
            print("📊 AppStoreRating: Not enough launches (\(launchCount)/\(minimumLaunchCount))")
            return false
        }

        // Check days since first launch
        guard let firstLaunchDate = UserDefaults.standard.object(forKey: firstLaunchDateKey) as? Date else {
            print("📊 AppStoreRating: No first launch date found")
            return false
        }

        let daysSinceFirstLaunch = Calendar.current.dateComponents([.day], from: firstLaunchDate, to: Date()).day ?? 0
        guard daysSinceFirstLaunch >= minimumDaysSinceFirstLaunch else {
            print("📊 AppStoreRating: Not enough days since first launch (\(daysSinceFirstLaunch)/\(minimumDaysSinceFirstLaunch))")
            return false
        }

        // Check significant action count
        let actionCount = UserDefaults.standard.integer(forKey: significantActionCountKey)
        guard actionCount >= minimumSignificantActions else {
            print("📊 AppStoreRating: Not enough significant actions (\(actionCount)/\(minimumSignificantActions))")
            return false
        }

        print("✅ AppStoreRating: All conditions met - requesting review")
        return true
    }

    private func presentReviewPrompt() {
        // Deployment targets are modern (26.x). Use AppStore.requestReview only —
        // never SKStoreReviewController (deprecated; XCC treats as error on macOS).
        #if os(iOS) && !targetEnvironment(appExtension)
        Task { @MainActor in
            guard let windowScene = getWindowScene() else {
                print("⚠️ AppStoreRating: No foreground window scene — skipping prompt")
                return
            }
            AppStore.requestReview(in: windowScene)
            print("⭐️ AppStoreRating: Review requested (iOS AppStore API)")
        }
        #elseif os(macOS)
        Task { @MainActor in
            guard let viewController = getHostingViewController() else {
                print("⚠️ AppStoreRating: No hosting view controller — skipping prompt")
                return
            }
            AppStore.requestReview(in: viewController)
            print("⭐️ AppStoreRating: Review requested (macOS AppStore API)")
        }
        #endif
    }

    #if os(iOS) && !targetEnvironment(appExtension)
    private func getWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
    }
    #endif

    #if os(macOS)
    /// Prefer key window, then main, then any ordered visible window's content VC.
    /// Menu-bar-first launches often have no keyWindow — only relying on it
    /// meant the StoreKit sheet never appeared on Mac.
    private func getHostingViewController() -> NSViewController? {
        let app = NSApplication.shared
        if let vc = app.keyWindow?.contentViewController { return vc }
        if let vc = app.mainWindow?.contentViewController { return vc }
        for window in app.orderedWindows where window.isVisible {
            if let vc = window.contentViewController { return vc }
        }
        return nil
    }
    #endif
}
