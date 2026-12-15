//
//  TVPushDelegate.swift
//  EnterSpaceTV
//
//  Receives CloudKit silent pushes that signal "iPhone/Mac just
//  tapped Lock for this Apple TV" — the fast path that replaces
//  the slow iCloud KVS propagation as the primary lock signal.
//
//  Flow:
//
//    iPhone/Mac: TVHiddenRemotesUnlock.lock(deviceId:) →
//      TVUnlockCloudKit.publishLock(deviceId:) writes a TVUnlockLock
//      CKRecord matching this TV's deviceId
//
//    Apple infra: CloudKit subscription on the TV (installed at
//      startServicesIfSubscribed) routes the new record through APNs
//      as a silent push.
//
//    This delegate: didReceiveRemoteNotification fires on the
//      foreground tvOS app within a few seconds → forwards to
//      TVUnlockCloudKit.handleLockRemoteNotification → which posts
//      `.tvHiddenRemotesLocked`. HomeView + TVRemoteFilesView's
//      existing observers tear down state, dismiss the media
//      player, pop the nav stack to home.
//
//  tvOS doesn't run apps in the background like iOS does, so
//  there's no UIBackgroundModes "remote-notification" entry to add
//  — silent push delivery only happens while the app is foreground.
//  That's fine for our use case: the user has to be using the TV
//  to actually be watching hidden content that needs to be locked
//  away. Idle / sleeping TVs already had the unlock token expire
//  via the per-window timer.
//

import UIKit
import UserNotifications

final class TVPushDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey : Any]? = nil
    ) -> Bool {
        // Screenshot automation: push registration prompts for an Apple Account.
        if EnterSpaceScreenshotMode.isActive { return true }
        // Required so CloudKit silent pushes actually arrive. Same
        // pattern as iOS's IOSPushDelegate — the device token
        // itself doesn't matter to us, CloudKit handles all the
        // APNs routing under the hood when the subscription saves.
        application.registerForRemoteNotifications()
        return true
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let handled = TVUnlockCloudKit.shared.handleLockRemoteNotification(userInfo: userInfo)
        completionHandler(handled ? .newData : .noData)
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let tokenHex = deviceToken.map { String(format: "%02x", $0) }.joined()
        print("[TVPushDelegate] APNs registered: \(tokenHex.prefix(16))…")
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("[TVPushDelegate] APNs registration failed: \(error)")
    }
}
