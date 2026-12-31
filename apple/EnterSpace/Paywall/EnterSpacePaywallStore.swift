//
//  EnterSpacePaywallStore.swift
//  Enter Space
//
//  The plans screen's store. Buying, restoring and unlocking stay in
//  `SubscriptionManager` (Enter Space's own plans) and MillerSuite (bundles).
//

import Combine
import Foundation
import MillerSuite
import Observation
import StoreKit

/// What is already the person's, observable so the screen follows it.
@MainActor @Observable
final class PaywallOwnershipState {
    var value = PaywallOwnership()
}

@MainActor @Observable
final class EnterSpacePaywallStore: SuiteShowcaseStore {
    private var products: [Product] = []
    private var trialDays: Int?
    private var working = false
    private var ownMessage: String?
    private let state = PaywallOwnershipState()
    /// nil in screenshot and QA runs, which never touch the App Store's account.
    private let bundles: SuiteModelShowcaseStore?

    @ObservationIgnored private let manager = SubscriptionManager.shared
    @ObservationIgnored private var watching = Set<AnyCancellable>()

    init() {
        if SubscriptionManager.suppressStoreKitForQA {
            bundles = nil
        } else {
            let model = SuitePaywallModel(bundleID: EnterSpaceSuiteConfig.bundleID, family: .utility)
            model.onPurchased = { await SubscriptionManager.shared.updateSubscriptionStatus() }
            let state = state
            bundles = SuiteModelShowcaseStore(model: model, owns: { id, tier in
                state.value.ownsBundleProduct(id, tier: tier)
            })
        }
        manager.$products
            .sink { [weak self] in self?.products = $0 }
            .store(in: &watching)
        manager.$status
            .sink { [state] in state.value.grandfathered = $0 == .grandfathered }
            .store(in: &watching)
        manager.$activeProductID
            .sink { [state] in state.value.activeProductID = $0 }
            .store(in: &watching)
        manager.$isSuiteMember
            .sink { [state] in state.value.suiteMember = $0 }
            .store(in: &watching)
        manager.$subscriptionRunning
            .sink { [state] in state.value.subscriptionRunning = $0 }
            .store(in: &watching)
    }

    private var ownOffers: [SuiteShowcaseOffer] {
        products.compactMap {
            var offer = PaywallRules.offer(id: $0.id, displayPrice: $0.displayPrice, price: $0.price,
                                           trialDays: trialDays, ownership: state.value)
            // The Yearly tile names the day of the first charge instead of a number of free days.
            if case .yearly(let days?) = offer?.term { offer?.detail = PaywallTrial.tileLine(days: days) }
            return offer
        }
    }

    var offers: [SuiteShowcaseOffer] { ownOffers + PaywallRules.bundles(bundles?.offers ?? [], ownership: state.value) }
    var busy: Bool { working || bundles?.busy == true }

    var message: String? {
        if let ownMessage { return ownMessage }
        // "Not available" from the bundles is not worth showing while Enter Space has something to sell.
        if let bundles, !bundles.offers.isEmpty || ownOffers.isEmpty { return bundles.message }
        return nil
    }

    func load() async {
        if manager.products.isEmpty { await manager.loadProducts() }
        await loadTrial()
        async let shared: Void = loadBundles()
        await readSuitePlan()
        await shared
    }

    private func loadBundles() async { await bundles?.load() }

    private func readSuitePlan() async {
        state.value.suitePlan = await EnterSpaceSuite.shared.currentPlan()
        state.value.planRead = true
    }

    /// Promises the trial only to someone the App Store will still give it to.
    private func loadTrial() async {
        guard !SubscriptionManager.suppressStoreKitForQA,
              let subscription = manager.product(for: .yearly)?.subscription,
              let offer = subscription.introductoryOffer, offer.paymentMode == .freeTrial,
              await subscription.isEligibleForIntroOffer else {
            trialDays = nil
            return
        }
        trialDays = Self.days(offer.period.value, offer.period.unit)
    }

    nonisolated static func days(_ value: Int, _ unit: Product.SubscriptionPeriod.Unit) -> Int {
        switch unit {
        case .day: return value
        case .week: return value * 7
        case .month: return value * 30
        case .year: return value * 365
        @unknown default: return value
        }
    }

    func buy(_ id: String) async -> SuiteShowcaseOutcome {
        ownMessage = nil
        guard let product = products.first(where: { $0.id == id }) else {
            guard let bundles else { return .failed }
            let outcome = await bundles.buy(id)
            if outcome == .bought { await readSuitePlan() }
            return outcome
        }
        working = true
        defer { working = false }
        do {
            switch try await manager.purchase(product) {
            case .bought:
                return .bought
            case .pending:
                ownMessage = String(localized: "The purchase is waiting for approval.")
                return .pending
            case .cancelled:
                return .cancelled
            }
        } catch {
            ownMessage = error.localizedDescription
            return .failed
        }
    }

    func restore() async {
        working = true
        defer { working = false }
        ownMessage = nil
        await manager.restorePurchases()
        if let error = manager.purchaseError {
            ownMessage = NSLocalizedString(error, comment: "")
        } else {
            ownMessage = String(localized: "Purchases restored.")
        }
        await readSuitePlan()
        await loadTrial()
        await loadBundles()
    }
}
