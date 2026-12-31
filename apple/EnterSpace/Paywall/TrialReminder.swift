//
//  TrialReminder.swift
//  Enter Space
//
//  Tells people before a free trial turns into a paid plan: one notification two
//  days before the charge, and a line in the app from then on. Nothing leaves
//  the device; the dates and prices are the App Store's.
//

import Combine
import Foundation
import StoreKit
import UserNotifications
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

@MainActor
final class TrialReminder: ObservableObject {
    static let shared = TrialReminder()

    /// A trial that will turn into a charge.
    struct Ending: Equatable {
        /// `cost` is the price with its period, like "$1.23 a year".
        let productID: String, planName: String, cost: String
        let terms: TrialTerms
    }

    @Published private(set) var ending: Ending?

    static let becameActive: Notification.Name = {
        #if canImport(UIKit)
        UIApplication.didBecomeActiveNotification
        #else
        NSApplication.didBecomeActiveNotification
        #endif
    }()

    nonisolated static let requestPrefix = "enterspace.trial-ending."

    private var watching = Set<AnyCancellable>()

    private init() {}

    /// Follows the plan and every return to the app, wherever the person is in it, so a purchase made
    /// on any screen gets its reminder. Call once at launch.
    func start() {
        guard watching.isEmpty else { return }
        SubscriptionManager.shared.$status
            .sink { [weak self] _ in Task { await self?.refresh() } }
            .store(in: &watching)
        NotificationCenter.default.publisher(for: Self.becameActive)
            .sink { [weak self] _ in Task { @MainActor in await self?.refresh() } }
            .store(in: &watching)
    }

    /// Reads the trial again and matches the notification to it. Call when the plan changes and when the app opens,
    /// so a trial cancelled in the App Store loses its reminder.
    func refresh(now: Date = Date()) async {
        guard !SubscriptionManager.suppressStoreKitForQA else { return }
        let found = await Self.runningTrial()
        ending = found
        await Self.schedule(found, now: now)
    }

    private static func runningTrial() async -> Ending? {
        for await result in StoreKit.Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  let end = transaction.expirationDate,
                  transaction.offer?.type == .introductory, transaction.offer?.paymentMode == .freeTrial,
                  let status = await transaction.subscriptionStatus,
                  case .verified(let renewal) = status.renewalInfo, renewal.willAutoRenew else { continue }
            // Someone who switched plans during the trial pays for the one they switched to.
            let next = renewal.autoRenewPreference ?? transaction.productID
            guard let product = try? await Product.products(for: [next]).first else { continue }
            return Ending(productID: next, planName: product.displayName, cost: cost(of: product), terms: TrialTerms(firstCharge: end))
        }
        return nil
    }

    private static func cost(of product: Product) -> String {
        switch product.subscription?.subscriptionPeriod.unit {
        case .year?: String(localized: "\(product.displayPrice) a year", comment: "A price with its period.")
        case .month?: String(localized: "\(product.displayPrice) a month", comment: "A price with its period.")
        default: product.displayPrice
        }
    }

    private static func schedule(_ ending: Ending?, now: Date) async {
        let center = UNUserNotificationCenter.current()
        let old = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(requestPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: old)
        guard let ending, let date = ending.terms.pendingReminder(renews: true, now: now) else { return }
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let request = UNNotificationRequest(identifier: requestPrefix + ending.productID, content: content(for: ending),
                                            trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
        // The plans screen promised a reminder, so a trial asks for notifications if nothing has yet.
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
        // Without permission it isn't delivered; the line in the app still shows.
        try? await center.add(request)
    }

    /// Worded so it stays true for someone who cancelled in the App Store and hasn't opened the app since.
    static func content(for ending: Ending) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        let charge = TrialTerms.day(ending.terms.firstCharge), last = TrialTerms.dayAndTime(ending.terms.lastMomentToCancel)
        content.title = String(localized: "Your free days end on \(charge)", comment: "Notification title and in-app line. The value is a date.")
        content.body = String(localized: "If you keep \(ending.planName), it costs \(ending.cost) from then on. To pay nothing, cancel before \(last).",
                              comment: "Notification. Plan name, price with its period, date with time.")
        content.sound = .default
        return content
    }
}
