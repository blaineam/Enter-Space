//
//  PaywallRules.swift
//  Enter Space
//
//  What the plans screen sells, what is already the person's and which plan it
//  opens on, as pure decisions so they can be unit tested.
//

import Foundation
import MillerSuite

/// What the person already has.
nonisolated struct PaywallOwnership: Equatable, Sendable {
    /// Bought the app before it had plans.
    var grandfathered = false
    /// The Enter Space purchase in force, if any.
    var activeProductID: String?
    /// Unlocked by a Suite or Ultimate plan.
    var suiteMember = false
    /// That plan, once it has been read.
    var suitePlan: EnterSpaceSuitePlan?
    /// A monthly or yearly Enter Space plan is running, also beside Lifetime.
    var subscriptionRunning = false
    /// Whether the bundle plan has been looked for. Until then no bundle is on sale.
    var planRead = false

    /// Something renews until the person cancels it.
    var hasRunningSubscription: Bool {
        subscriptionRunning || suitePlan.map { !$0.isLifetime } == true
            || activeProductID == SubscriptionProduct.monthly.rawValue
            || activeProductID == SubscriptionProduct.yearly.rawValue
    }

    /// All of Enter Space is already unlocked for good or by a bundle.
    var hasAllOfEnterSpace: Bool {
        grandfathered || suiteMember || activeProductID == SubscriptionProduct.lifetime.rawValue
            || suitePlan.map { $0.tier.covers(.utility) } == true
    }

    /// Whether Enter Space's own product is not to be sold to them.
    func ownsOwnProduct(_ id: String) -> Bool {
        hasAllOfEnterSpace || activeProductID == id
    }

    /// Whether a bundle's product is not to be sold to them. A subscriber can still buy Ultimate once for good.
    func ownsBundleProduct(_ id: String, tier: SuiteTier?) -> Bool {
        guard let tier else { return false }
        guard let suitePlan else {
            // A member whose plan is not read yet: sell no bundle they might have.
            return suiteMember
        }
        switch suitePlan.tier {
        case .ultimate:
            return suitePlan.isLifetime || SuiteProductID.parse(id)?.isLifetime != true
        case .suite:
            return tier == .suite
        case .playerWon:
            return tier == .playerWon
        }
    }
}

nonisolated enum PaywallRules {

    /// The names must match the package's, which is how its screen knows a lifetime plan.
    static func name(of product: SubscriptionProduct) -> String {
        switch product {
        case .monthly: return String(localized: "Monthly")
        case .yearly: return String(localized: "Yearly")
        case .lifetime: return String(localized: "Lifetime")
        }
    }

    /// Enter Space's own product on the screen; nil for one it does not know.
    /// `trialDays` is the trial this person can still get; only the yearly plan has one.
    static func offer(id: String, displayPrice: String, price: Decimal, trialDays: Int?,
                      ownership: PaywallOwnership) -> SuiteShowcaseOffer? {
        guard let product = SubscriptionProduct(rawValue: id) else { return nil }
        let term: SuiteShowcaseOffer.Term
        switch product {
        case .monthly: term = .monthly(trialDays: nil)
        case .yearly: term = .yearly(trialDays: trialDays)
        case .lifetime: term = .once
        }
        return warning(SuiteShowcaseOffer(id: id, name: name(of: product), displayPrice: displayPrice, price: price,
                                          term: term, owned: ownership.ownsOwnProduct(id)),
                       ownership: ownership)
    }

    /// The bundle plans to show: none until it is known which one the person has.
    static func bundles(_ offers: [SuiteShowcaseOffer], ownership: PaywallOwnership) -> [SuiteShowcaseOffer] {
        ownership.planRead ? offers.map { warning($0, ownership: ownership) } : []
    }

    /// A one-time purchase does not end a running subscription, so say that beside its button.
    private static func warning(_ offer: SuiteShowcaseOffer, ownership: PaywallOwnership) -> SuiteShowcaseOffer {
        guard offer.term == .once, ownership.hasRunningSubscription else { return offer }
        var offer = offer
        offer.terms = String(localized: "One payment. A subscription you already have keeps renewing until you cancel it in your Apple Account settings.")
        return offer
    }

    /// What the person has now; nil on the free plan.
    static func planLine(grandfathered: Bool, suiteMember: Bool, activeProductID: String?) -> String? {
        if suiteMember { return String(localized: "Included with Miller Suite") }
        if grandfathered { return String(localized: "Included free — thank you for being an early supporter") }
        guard let product = activeProductID.flatMap(SubscriptionProduct.init(rawValue:)) else { return nil }
        if product == .lifetime { return String(localized: "Lifetime Access") }
        return String(localized: "Your plan: \(name(of: product))")
    }

    /// The plan the screen opens on. Any Enter Space plan unlocks every paid
    /// feature, so whichever one was tapped leads to the yearly plan, or to
    /// Lifetime for someone already paying yearly. `suite` opens the bundles.
    static func focus(suite: Bool, activeProductID: String?) -> String {
        if suite {
            return SuiteProductID(bundleID: EnterSpaceSuiteConfig.bundleID, tier: .suite, period: .yearly).string
        }
        return (activeProductID == SubscriptionProduct.yearly.rawValue
                ? SubscriptionProduct.lifetime : SubscriptionProduct.yearly).rawValue
    }
}
