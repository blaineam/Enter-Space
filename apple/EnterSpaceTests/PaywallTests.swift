//
//  PaywallTests.swift
//  EnterSpaceTests
//
//  What the plans screen sells, what it marks as already owned and which plan it opens on.
//

import MillerSuite
import StoreKit
import XCTest
@testable import EnterSpace

final class PaywallTests: XCTestCase {

    private let monthly = SubscriptionProduct.monthly.rawValue
    private let yearly = SubscriptionProduct.yearly.rawValue
    private let lifetime = SubscriptionProduct.lifetime.rawValue

    private func bundleID(_ tier: SuiteTier, _ period: SuitePeriod) -> String {
        SuiteProductID(bundleID: EnterSpaceSuiteConfig.bundleID, tier: tier, period: period).string
    }

    private func owned(_ ownership: PaywallOwnership) -> Set<String> {
        Set([monthly, yearly, lifetime].filter(ownership.ownsOwnProduct))
    }

    private func ownedBundles(_ ownership: PaywallOwnership) -> Set<String> {
        let all: [(SuiteTier, SuitePeriod)] = [(.suite, .monthly), (.suite, .yearly), (.ultimate, .monthly),
                                              (.ultimate, .yearly), (.ultimate, .lifetime)]
        return Set(all.filter { ownership.ownsBundleProduct(bundleID($0.0, $0.1), tier: $0.0) }
            .map { "\($0.0.rawValue).\($0.1.rawValue)" })
    }

    func testSomeoneWithoutAPlanOwnsNothing() {
        XCTAssertEqual(owned(PaywallOwnership()), [])
        XCTAssertEqual(ownedBundles(PaywallOwnership()), [])
    }

    func testASubscriberOwnsOnlyTheirPlan() {
        XCTAssertEqual(owned(PaywallOwnership(activeProductID: monthly)), [monthly])
        XCTAssertEqual(owned(PaywallOwnership(activeProductID: yearly)), [yearly])
    }

    func testLifetimeAndEarlyBuyersAreSoldNothingOfEnterSpace() {
        let all: Set<String> = [monthly, yearly, lifetime]
        XCTAssertEqual(owned(PaywallOwnership(activeProductID: lifetime)), all)
        XCTAssertEqual(owned(PaywallOwnership(grandfathered: true)), all)
        // The bundles cover other apps too, so they stay for sale.
        XCTAssertEqual(ownedBundles(PaywallOwnership(grandfathered: true)), [])
    }

    func testASuiteHolderCanStillMoveUpToUltimate() {
        let ownership = PaywallOwnership(suiteMember: true,
                                         suitePlan: EnterSpaceSuitePlan(tier: .suite, isLifetime: false))
        XCTAssertEqual(owned(ownership), [monthly, yearly, lifetime])
        XCTAssertEqual(ownedBundles(ownership), ["suite.monthly", "suite.yearly"])
    }

    func testAnUltimateHolderIsSoldOnlyTheOneTimePlanAndNotAfterIt() {
        var ownership = PaywallOwnership(activeProductID: yearly,
                                         suitePlan: EnterSpaceSuitePlan(tier: .ultimate, isLifetime: false))
        XCTAssertEqual(owned(ownership), [monthly, yearly, lifetime])
        XCTAssertEqual(ownedBundles(ownership),
                       ["suite.monthly", "suite.yearly", "ultimate.monthly", "ultimate.yearly"])
        ownership.suitePlan?.isLifetime = true
        XCTAssertEqual(ownedBundles(ownership).count, 5)
    }

    func testAGamesPlanDoesNotCoverEnterSpace() {
        let ownership = PaywallOwnership(suitePlan: EnterSpaceSuitePlan(tier: .playerWon, isLifetime: false))
        XCTAssertEqual(owned(ownership), [])
        XCTAssertEqual(ownedBundles(ownership), [])
    }

    func testAMemberWhosePlanIsNotReadYetIsSoldNoBundle() {
        let ownership = PaywallOwnership(suiteMember: true)
        XCTAssertEqual(owned(ownership).count, 3)
        XCTAssertEqual(ownedBundles(ownership).count, 5)
    }

    // MARK: - Offers and focus

    private func offers(_ ownership: PaywallOwnership) -> [SuiteShowcaseOffer] {
        [monthly, yearly, lifetime].compactMap {
            PaywallRules.offer(id: $0, displayPrice: "x", price: 1, trialDays: 7, ownership: ownership)
        }
    }

    func testEveryProductOnSaleIsOfferedAndOnlyYearlyPromisesATrial() {
        let offers = offers(PaywallOwnership())
        XCTAssertEqual(offers.map(\.id), SubscriptionProduct.allCases.map(\.rawValue))
        XCTAssertEqual(offers.map(\.term), [.monthly(trialDays: nil), .yearly(trialDays: 7), .once])
        XCTAssertTrue(offers.allSatisfy { !$0.owned && $0.bundle == nil })
        XCTAssertNil(PaywallRules.offer(id: "com.other.thing", displayPrice: "x", price: 1, trialDays: nil,
                                        ownership: PaywallOwnership()))
    }

    func testALockedFeatureOpensOnTheYearlyPlan() {
        XCTAssertEqual(PaywallRules.focus(suite: false, activeProductID: nil), yearly)
        XCTAssertEqual(PaywallRules.focus(suite: false, activeProductID: monthly), yearly)
        XCTAssertEqual(PaywallRules.focus(suite: false, activeProductID: yearly), lifetime)
        XCTAssertEqual(PaywallRules.focus(suite: true, activeProductID: nil), bundleID(.suite, .yearly))
    }

    @MainActor
    func testTheScreenSelectsTheFocusedPlanAndNeverAnOwnedOne() {
        let content = SuiteShowcaseContent.enterSpace()
        func selection(_ offers: [SuiteShowcaseOffer], focus: String) -> SuiteShowcaseSelection {
            var selection = SuiteShowcaseSelection()
            selection.settle(offers: offers, featured: content.featured,
                             preselected: content.preselected, focus: focus)
            return selection
        }
        let bundle = SuiteShowcaseOffer(id: bundleID(.suite, .yearly), name: "Yearly", displayPrice: "x",
                                        price: 1, term: .yearly(trialDays: nil), bundle: .suite)
        let free = offers(PaywallOwnership()) + [bundle]
        XCTAssertEqual(selection(free, focus: yearly).selected, yearly)
        XCTAssertNil(selection(free, focus: yearly).bundle)
        XCTAssertEqual(selection(free, focus: bundle.id).bundle, .suite)
        let subscriber = offers(PaywallOwnership(activeProductID: yearly))
        XCTAssertEqual(selection(subscriber, focus: lifetime).selected, lifetime)
        XCTAssertNil(selection(offers(PaywallOwnership(grandfathered: true)), focus: yearly).selected)
    }

    // MARK: - Which purchase counts

    func testLifetimeCountsWhicheverOrderStoreKitListsIt() {
        let now = Date()
        let subscription: (productID: String, expirationDate: Date?) = (yearly, now.addingTimeInterval(60))
        let once: (productID: String, expirationDate: Date?) = (lifetime, nil)
        for list in [[subscription, once], [once, subscription]] {
            let active = SubscriptionRules.activeEntitlement(list, now: now)
            XCTAssertEqual(active.productID, lifetime)
            XCTAssertTrue(active.subscriptionRunning)
        }
        let alone = SubscriptionRules.activeEntitlement([once, (monthly, now.addingTimeInterval(-60))], now: now)
        XCTAssertEqual(alone.productID, lifetime)
        XCTAssertFalse(alone.subscriptionRunning)
        XCTAssertNil(SubscriptionRules.activeEntitlement([], now: now).productID)
    }

    func testTheWidestBundlePlanIsTheOneThatCounts() {
        let suite = EnterSpaceSuitePlan(tier: .suite, isLifetime: false)
        let ultimate = EnterSpaceSuitePlan(tier: .ultimate, isLifetime: false)
        let forGood = EnterSpaceSuitePlan(tier: .ultimate, isLifetime: true)
        XCTAssertEqual(EnterSpaceSuiteRules.widest([ultimate, suite]), ultimate)
        XCTAssertEqual(EnterSpaceSuiteRules.widest([forGood, ultimate, suite]), forGood)
        XCTAssertNil(EnterSpaceSuiteRules.widest([]))
    }

    func testNoBundleIsOnSaleUntilThePlanIsRead() {
        let bundle = SuiteShowcaseOffer(id: bundleID(.suite, .yearly), name: "Yearly", displayPrice: "x",
                                        price: 1, term: .yearly(trialDays: nil), bundle: .suite)
        XCTAssertEqual(PaywallRules.bundles([bundle], ownership: PaywallOwnership()), [])
        XCTAssertEqual(PaywallRules.bundles([bundle], ownership: PaywallOwnership(planRead: true)), [bundle])
    }

    func testAOneTimePurchaseWarnsASubscriber() {
        func oneTime(_ ownership: PaywallOwnership) -> String? {
            offers(ownership).first { $0.term == .once }?.terms
        }
        XCTAssertNil(oneTime(PaywallOwnership()))
        XCTAssertNotNil(oneTime(PaywallOwnership(activeProductID: monthly)))
        XCTAssertNotNil(oneTime(PaywallOwnership(activeProductID: yearly)))
        XCTAssertTrue(offers(PaywallOwnership(activeProductID: yearly))
            .filter { $0.term != .once }.allSatisfy { $0.terms == nil })
    }

    func testThePlanScreenNamesWhatThePersonHas() {
        func line(_ id: String?) -> String? {
            PaywallRules.planLine(grandfathered: false, suiteMember: false, activeProductID: id)
        }
        XCTAssertNil(line(nil))
        XCTAssertNotNil(line(lifetime))
        XCTAssertNotEqual(line(monthly), line(yearly))
    }

    func testATrialButtonWithoutTheRenewalLineNamesThePrice() {
        let trial = SuiteShowcaseOffer(id: yearly, name: "Yearly", displayPrice: "PRICE",
                                       price: 1, term: .yearly(trialDays: 7))
        XCTAssertFalse(SuiteShowcaseCopy.button(trial).contains("PRICE"))
        XCTAssertTrue(SuiteShowcaseCopy.button(trial, withPrice: true).contains("PRICE"))
    }

    func testTrialLengthsAreCountedInDays() {
        XCTAssertEqual(EnterSpacePaywallStore.days(1, .week), 7)
        XCTAssertEqual(EnterSpacePaywallStore.days(3, .day), 3)
    }
}
