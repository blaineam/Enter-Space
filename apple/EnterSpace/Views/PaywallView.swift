//
//  PaywallView.swift
//  Enter Space
//
//  The plans screen: the shared graphic paywall with Enter Space's pictures,
//  words and store. A dedicated window on macOS, a sheet on iPhone and iPad.
//

import SwiftUI
import MillerSuite

struct PaywallView: View {
    /// The Mac window that opens on the Miller Suite plans.
    static let suiteWindowID = "suite-plans-window"

    /// Opens on the Miller Suite plans instead of Enter Space's own.
    var showingSuite = false

    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @State private var store = EnterSpacePaywallStore()
    @State private var showingTerms = false

    var body: some View {
        VStack(spacing: 0) {
            SuiteShowcaseView(store: store,
                              content: .enterSpace(offers: store.offers, thanks: planLine),
                              style: .enterSpace,
                              focus: PaywallRules.focus(suite: showingSuite,
                                                        activeProductID: subscriptionManager.activeProductID))
            accountBar
        }
        .background(Color(red: 0.039, green: 0.063, blue: 0.188).ignoresSafeArea())
        .sheet(isPresented: $showingTerms) { TermsOfUseView() }
    }

    /// What the person has now. It also takes the place of the "free for everyone" line.
    private var planLine: String? {
        PaywallRules.planLine(grandfathered: subscriptionManager.status == .grandfathered,
                              suiteMember: subscriptionManager.isSuiteMember,
                              activeProductID: subscriptionManager.activeProductID)
    }

    /// The current plan, Enter Space's own supplementary terms, and where a subscription is managed.
    /// The link always shows: a bundle, or a plan left running beside Lifetime, is cancelled there too.
    private var accountBar: some View {
        VStack(spacing: 4) {
            if let planLine {
                Text(planLine).fontWeight(.semibold).foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("PaywallCurrentPlan")
            }
            HStack(spacing: 20) {
                Button("Enter Space Terms") { showingTerms = true }
                Link("Manage Subscription", destination: URL(string: "https://apps.apple.com/account/subscriptions")!)
            }
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.white.opacity(0.75))
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
    }
}
