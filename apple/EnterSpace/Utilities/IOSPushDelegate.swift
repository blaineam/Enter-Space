//
//  IOSPushDelegate.swift
//  EnterSpace
//
//  Narrow UIApplicationDelegate. Exists for one reason: silent push
//  wake-up. SwiftUI's iOS app lifecycle doesn't expose
//  `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
//  through Scene-based APIs, so we have to install an actual
//  UIApplicationDelegate to receive the silent push that CloudKit
//  delivers when a TV writes a new TVUnlockRequest CKRecord.
//
//  On didFinishLaunchingWithOptions: register for remote notifications.
//  The device token itself is irrelevant to us — CloudKit handles APNs
//  routing under the hood when we save a CKQuerySubscription. We just
//  need to flip the bit that says "yes, this app is willing to receive
//  pushes" so iOS will actually deliver them.
//
//  On didReceiveRemoteNotification: forward to TVUnlockCloudKit, which
//  recognizes the CloudKit notification payload, posts a local
//  notification with Approve/Deny actions, and calls the completion
//  handler with .newData (so iOS will give us background time again
//  for the next push).
//

#if os(iOS)
import UIKit
import UserNotifications

final class IOSPushDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey : Any]? = nil
    ) -> Bool {
        // Required to receive any remote push at all — including the
        // silent ones CloudKit uses. Safe to call repeatedly; iOS
        // only triggers the user-facing permission dialog if the app
        // also requests UNUserNotificationCenter alert authorization
        // (which we do at app launch). Silent pushes don't need user
        // permission.
        application.registerForRemoteNotifications()
        return true
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        // Hand off to TVUnlockCloudKit. If the push wasn't ours
        // (different subscriptionID or not a CloudKit push at all),
        // it returns false and we complete with .noData.
        let handled = TVUnlockCloudKit.shared.handleRemoteNotification(userInfo: userInfo) { hadNewData in
            completionHandler(hadNewData ? .newData : .noData)
        }
        if !handled {
            completionHandler(.noData)
        }
    }

    // Optional but useful — log the APNs registration success / failure
    // for debugging. We don't actually send the token anywhere because
    // CloudKit subscriptions handle their own delivery, but seeing
    // these in the console confirms APNs entitlement + provisioning.
    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let tokenHex = deviceToken.map { String(format: "%02x", $0) }.joined()
        print("[IOSPushDelegate] APNs registered: \(tokenHex.prefix(16))…")
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("[IOSPushDelegate] APNs registration failed: \(error)")
    }
}
#endif
