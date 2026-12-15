//
//  TVPaywallLogic.swift
//  EnterSpaceTV
//
//  Which plan rows the Apple TV paywall shows, and how each is labelled.
//  Separated from TVPaywallView because StoreKit `Product` values cannot be
//  built outside a StoreKit session, so the view's per-product branches are
//  only reachable through these pure decisions.
//

import Foundation

enum TVPaywallLogic {

    enum Badge: Equatable {
        case currentPlan
        case earlySupporter
        case bestValue
        case none
    }

    enum Detail: Equatable {
        case includedFree
        case freeTrial          // yearly only (owner rule 2026-12-13)
        case billedMonthly      // monthly: no trial
        case oneTimePurchase
    }

    /// Plan name shown under the app name for an active, non-grandfathered
    /// purchase. Unknown product ids read "Active".
    static func planName(activeProductID: String) -> String {
        if activeProductID == SubscriptionProduct.lifetime.rawValue { return "Lifetime Access" }
        if activeProductID == SubscriptionProduct.yearly.rawValue { return "Yearly Plan" }
        if activeProductID == SubscriptionProduct.monthly.rawValue { return "Monthly Plan" }
        return "Active"
    }

    /// Lifetime owners (bought or grandfathered) see only the lifetime row.
    static func hasLifetime(isGrandfathered: Bool, activeProductID: String?) -> Bool {
        isGrandfathered || activeProductID == SubscriptionProduct.lifetime.rawValue
    }

    static func isHidden(productID: String, hasLifetime: Bool) -> Bool {
        hasLifetime && productID != SubscriptionProduct.lifetime.rawValue
    }

    static func isCurrentPlan(productID: String, activeProductID: String?) -> Bool {
        activeProductID == productID
    }

    /// The grandfathered "lifetime" row is informational, never purchasable.
    static func isGrandfatheredLifetime(productID: String, isGrandfathered: Bool) -> Bool {
        isGrandfathered && productID == SubscriptionProduct.lifetime.rawValue
    }

    static func isSelectable(productID: String, activeProductID: String?, isGrandfathered: Bool) -> Bool {
        !isCurrentPlan(productID: productID, activeProductID: activeProductID)
            && !isGrandfatheredLifetime(productID: productID, isGrandfathered: isGrandfathered)
    }

    static func badge(productID: String, activeProductID: String?, isGrandfathered: Bool) -> Badge {
        if isCurrentPlan(productID: productID, activeProductID: activeProductID) { return .currentPlan }
        if isGrandfatheredLifetime(productID: productID, isGrandfathered: isGrandfathered) { return .earlySupporter }
        if productID == SubscriptionProduct.yearly.rawValue { return .bestValue }
        return .none
    }

    static func detail(productID: String, isGrandfathered: Bool) -> Detail {
        if isGrandfatheredLifetime(productID: productID, isGrandfathered: isGrandfathered) { return .includedFree }
        if productID == SubscriptionProduct.monthly.rawValue { return .billedMonthly }
        if productID != SubscriptionProduct.lifetime.rawValue { return .freeTrial }
        return .oneTimePurchase
    }

    /// Price is hidden on the grandfathered lifetime row ("Included free").
    static func showsPrice(productID: String, isGrandfathered: Bool) -> Bool {
        !isGrandfatheredLifetime(productID: productID, isGrandfathered: isGrandfathered)
    }
}
