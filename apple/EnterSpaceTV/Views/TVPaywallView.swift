//
//  TVPaywallView.swift
//  EnterSpaceTV
//
//  Subscription paywall for Apple TV.
//  Adapted for tvOS focus-based navigation and large screen display.
//

import SwiftUI
import StoreKit

struct TVPaywallView: View {
    /// Set when the plans are shown over the free home: the way back.
    var onBack: (() -> Void)? = nil

    @StateObject private var subscriptionManager = SubscriptionManager.shared
    @State private var selectedProduct: Product?
    @State private var isPurchasing = false
    @State private var showError = false
    @State private var errorMessage = ""
    @State private var showingTerms = false

    private let features: [(icon: String, title: String)] = [
        ("cloud.fill", "90+ Cloud Providers"),
        ("play.rectangle.fill", "Media Gallery"),
        ("arrow.triangle.2.circlepath", "Scheduled Syncs"),
        ("applelogo", "All Apple Devices + Family Sharing"),
    ]

    var body: some View {
        ZStack {
            // Background
            RadialGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.216, green: 0.404, blue: 1.0),
                    Color(red: 0.08, green: 0.12, blue: 0.35)
                ]),
                center: .topLeading,
                startRadius: 0,
                endRadius: 1200
            )
            .ignoresSafeArea()

            HStack(spacing: 80) {
                // Left side: branding + features
                VStack(alignment: .leading, spacing: 30) {
                    HStack(spacing: 20) {
                        Image("SplashScreenLogo")
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 100, height: 100)
                            .clipShape(RoundedRectangle(cornerRadius: 22))

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Enter Space")
                                .font(.title)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)

                            if subscriptionManager.isSuiteMember {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.seal.fill")
                                    Text("Included with Miller Suite")
                                }
                                .font(.caption)
                                .foregroundStyle(.white)
                            } else if subscriptionManager.status == .grandfathered {
                                HStack(spacing: 6) {
                                    Image(systemName: "heart.fill")
                                    Text("Early Supporter — Lifetime Access")
                                }
                                .font(.caption)
                                .foregroundStyle(Color.purple)
                            } else if let activeID = subscriptionManager.activeProductID {
                                let planName = TVPaywallLogic.planName(activeProductID: activeID)
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.seal.fill")
                                    Text(planName)
                                }
                                .font(.caption)
                                .foregroundStyle(.green)
                            } else {
                                Text("Your files. Everywhere.")
                                    .font(.title3)
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 20) {
                        ForEach(features, id: \.title) { feature in
                            HStack(spacing: 16) {
                                Image(systemName: feature.icon)
                                    .font(.title3)
                                    .foregroundStyle(Color(red: 0.5, green: 0.7, blue: 1.0))
                                    .frame(width: 40)

                                Text(verbatim: tvLocalized(feature.title))
                                    .font(.title3)
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .padding(.top, 10)

                    SuiteSupportNote.text
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Right side: pricing
                VStack(spacing: 20) {
                    if let onBack {
                        Button("Back") { onBack() }
                    }

                    if !subscriptionManager.isSuiteMember {
                        Text("Choose Your Plan")
                            .font(.title2)
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                    }

                    if subscriptionManager.products.isEmpty {
                        ProgressView()
                            .tint(.white)
                        Text("Loading plans...")
                            .foregroundStyle(.white.opacity(0.5))
                    } else {
                        let isGrandfathered = subscriptionManager.status == .grandfathered
                        let hasLifetime = TVPaywallLogic.hasLifetime(
                            isGrandfathered: isGrandfathered,
                            activeProductID: subscriptionManager.activeProductID)

                        ForEach(subscriptionManager.products, id: \.id) { product in
                            // A Suite member already has everything: don't sell it twice.
                            if subscriptionManager.isSuiteMember
                                || TVPaywallLogic.isHidden(productID: product.id, hasLifetime: hasLifetime) {
                                EmptyView()
                            } else {
                                let isCurrentPlan = TVPaywallLogic.isCurrentPlan(
                                    productID: product.id, activeProductID: subscriptionManager.activeProductID)
                                let isGrandfatheredLifetime = TVPaywallLogic.isGrandfatheredLifetime(
                                    productID: product.id, isGrandfathered: isGrandfathered)

                                Button {
                                    if TVPaywallLogic.isSelectable(productID: product.id, activeProductID: subscriptionManager.activeProductID, isGrandfathered: isGrandfathered) {
                                        selectedProduct = product
                                        Task { await purchaseProduct(product) }
                                    }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(product.displayName)
                                                .font(.headline)

                                            HStack(spacing: 8) {
                                                switch TVPaywallLogic.badge(
                                                    productID: product.id,
                                                    activeProductID: subscriptionManager.activeProductID,
                                                    isGrandfathered: isGrandfathered) {
                                                case .currentPlan:
                                                    planBadge("Current Plan", fill: Color.green)
                                                case .earlySupporter:
                                                    planBadge("Early Supporter", fill: Color(red: 0.7, green: 0.3, blue: 0.9))
                                                case .bestValue:
                                                    planBadge("Best Value", fill: Color(red: 0.2, green: 0.6, blue: 1.0))
                                                case .none:
                                                    EmptyView()
                                                }

                                                switch TVPaywallLogic.detail(productID: product.id, isGrandfathered: isGrandfathered) {
                                                case .includedFree:
                                                    Text("Included free — thank you!")
                                                        .font(.caption)
                                                        .foregroundStyle(Color(red: 0.7, green: 0.3, blue: 0.9).opacity(0.8))
                                                case .freeTrial:
                                                    Text("7-day free trial")
                                                        .font(.caption)
                                                        .opacity(0.7)
                                                case .billedMonthly:
                                                    Text("Billed monthly")
                                                        .font(.caption)
                                                        .opacity(0.7)
                                                case .oneTimePurchase:
                                                    Text("One-time purchase")
                                                        .font(.caption)
                                                        .opacity(0.7)
                                                }
                                            }
                                        }

                                        Spacer(minLength: 10)

                                        if TVPaywallLogic.showsPrice(productID: product.id, isGrandfathered: isGrandfathered) {
                                            Text(product.displayPrice)
                                                .font(.title3)
                                                .fontWeight(.semibold)
                                                .fixedSize()
                                        }
                                    }
                                    .padding(20)
                                    .frame(maxWidth: .infinity)
                                }
                                .disabled(isCurrentPlan || isGrandfatheredLifetime)
                            }
                        }

                        Button("Restore Purchases") {
                            Task { await subscriptionManager.restorePurchases() }
                        }
                        .padding(.top, 10)

                        Button("Terms of Use") { showingTerms = true }

                        VStack(spacing: 6) {
                            Text("Payment charged to your Apple ID at confirmation.")
                            Text("Subscriptions auto-renew unless cancelled 24h before period end.")
                            Text("Privacy Policy: wemiller.com/privacy/#enterspace")
                            Text("Terms of Use: Apple's standard EULA and wemiller.com/terms/#enterspace")
                        }
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.3))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                    }
                }
                .frame(maxWidth: 600)
            }
            .padding(80)
        }
        .fullScreenCover(isPresented: $showingTerms) {
            TVLegalTextView(title: "Terms of Use", text: LegalText.terms())
        }
        .alert("Purchase Error", isPresented: $showError) {
            Button("OK") { }
        } message: {
            Text(errorMessage)
        }
    }

    private func planBadge(_ title: LocalizedStringKey, fill: Color) -> some View {
        Text(title)
            .font(.caption)
            .fontWeight(.bold)
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Capsule().fill(fill))
    }

    private func purchaseProduct(_ product: Product) async {
        isPurchasing = true
        defer { isPurchasing = false }

        do {
            try await subscriptionManager.purchase(product)
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }
}
