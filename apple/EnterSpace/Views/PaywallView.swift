//
//  PaywallView.swift
//  Enter Space
//
//  A stunning, space-themed subscription paywall that sells the value of Enter Space.
//  Uses the same star field animation from WelcomeView for visual consistency.
//  On macOS this is displayed as a dedicated window; on iOS it's fullscreen.
//

import SwiftUI
import StoreKit

// MARK: - Animated Glow Ring

struct GlowRingView: View {
    @State private var rotation: Double = 0

    var body: some View {
        Circle()
            .stroke(
                AngularGradient(
                    gradient: Gradient(colors: [
                        Color(red: 0.216, green: 0.404, blue: 1.0).opacity(0.8),
                        Color(red: 0.5, green: 0.3, blue: 1.0).opacity(0.6),
                        Color(red: 0.216, green: 0.404, blue: 1.0).opacity(0.0),
                        Color(red: 0.3, green: 0.6, blue: 1.0).opacity(0.4),
                        Color(red: 0.216, green: 0.404, blue: 1.0).opacity(0.8),
                    ]),
                    center: .center
                ),
                lineWidth: 3
            )
            .rotationEffect(.degrees(rotation))
            .onAppear {
                withAnimation(.linear(duration: 8).repeatForever(autoreverses: false)) {
                    rotation = 360
                }
            }
    }
}

// MARK: - Feature Showcase Card

struct FeatureShowcaseCard: View {
    let icon: String
    let title: String
    let description: String
    let accentColor: Color
    let delay: Double
    @State private var appeared = false

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(accentColor.opacity(0.15))
                    .frame(width: 44, height: 44)

                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(accentColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                    .font(.subheadline)
                    .fontWeight(.bold)
                    .foregroundStyle(.white)

                Text(verbatim: NSLocalizedString(description, tableName: "Localizable", bundle: .main, value: description, comment: ""))
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(2)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
                )
        )
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 20)
        .onAppear {
            withAnimation(.spring(response: 0.6, dampingFraction: 0.8).delay(delay)) {
                appeared = true
            }
        }
    }
}

// MARK: - Paywall View

struct PaywallView: View {
    @StateObject private var subscriptionManager = SubscriptionManager.shared
    @State private var selectedProduct: Product?
    @State private var isPurchasing = false
    @State private var showError = false
    @State private var errorMessage = ""
    @State private var headerAppeared = false
    @State private var showingTerms = false
    @State private var warpSpeed: CGFloat = 0

    /// Whether the user already has access and is viewing this to manage their subscription.
    private var isManageMode: Bool {
        subscriptionManager.status.isUnlocked
    }

    private let features: [(icon: String, title: String, description: String, color: Color)] = [
        ("cloud.fill", "90+ Cloud Providers",
         "Drive, OneDrive, Dropbox, S3, B2, MEGA, and many more",
         Color(red: 0.3, green: 0.6, blue: 1.0)),
        ("arrow.triangle.2.circlepath", "Scheduled Syncs",
         "Copy, sync, bisync, photo backups on a schedule",
         Color(red: 0.4, green: 0.8, blue: 0.5)),
        ("doc.on.doc.fill", "Doppel Duplicates",
         "Find exact or visually & audibly similar files",
         Color(red: 1.0, green: 0.5, blue: 0.7)),
        ("chart.pie.fill", "Space Inspector",
         "Find what's eating your space, then bulk delete it",
         Color(red: 0.6, green: 0.5, blue: 1.0)),
        ("chevron.left.forwardslash.chevron.right", "Code Editor + Git",
         "Multi-tab editor with full git workflow & SSH keys",
         Color(red: 0.4, green: 0.7, blue: 0.9)),
        ("play.rectangle.fill", "Media Gallery",
         "Stream video, music, photos with background playback",
         Color(red: 0.9, green: 0.4, blue: 0.5)),
        ("externaldrive.fill.badge.checkmark", "Files & Finder",
         "Mount cloud drives natively in Files / Finder",
         Color(red: 0.5, green: 0.7, blue: 1.0)),
        ("clock.arrow.circlepath", "Time Portal",
         "Version history & point-in-time recovery",
         Color(red: 1.0, green: 0.7, blue: 0.3)),
        ("applelogo", "All Your Apple Devices",
         "iPhone, iPad, Mac, Apple TV — Family Sharing too",
         Color(red: 0.4, green: 0.9, blue: 0.8)),
    ]

    var body: some View {
        ZStack {
            // Deep space background
            Color(red: 0.03, green: 0.03, blue: 0.08)
                .ignoresSafeArea()

            // Animated star field
            StarFieldView(warpSpeed: $warpSpeed, starCount: 120)
                .ignoresSafeArea()
                .opacity(0.6)

            // Subtle radial glow behind content
            RadialGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.216, green: 0.404, blue: 1.0).opacity(0.12),
                    Color.clear
                ]),
                center: .top,
                startRadius: 50,
                endRadius: 500
            )
            .ignoresSafeArea()

            #if os(iOS)
            iOSLayout
            #else
            macOSLayout
            #endif
        }
        .alert("Purchase Error", isPresented: $showError) {
            Button("OK") { }
        } message: {
            Text(errorMessage)
        }
    }

    // MARK: - iOS Layout (full screen scroll)

    #if os(iOS)
    private var iOSLayout: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0) {
                heroSection
                    .padding(.bottom, 32)

                featuresGrid
                    .padding(.horizontal, 20)
                    .padding(.bottom, 32)

                pricingCards
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)

                purchaseButton
                    .padding(.horizontal, 20)
                    .padding(.bottom, 24)

                legalFooter
                    .padding(.bottom, 40)
            }
        }
    }
    #endif

    // MARK: - macOS Layout (window-optimized, side-by-side)

    #if os(macOS)
    private var macOSLayout: some View {
        HStack(spacing: 0) {
            // Left panel: branding + features
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    heroSection
                        .padding(.bottom, 28)

                    featuresGrid
                        .padding(.horizontal, 28)
                }
                .padding(.bottom, 40)
            }
            .frame(maxWidth: .infinity)

            // Divider
            Rectangle()
                .fill(Color.white.opacity(0.06))
                .frame(width: 1)

            // Right panel: pricing
            VStack(spacing: 0) {
                Spacer(minLength: 20)

                Text("Choose Your Plan")
                    .font(.title2)
                    .fontWeight(.bold)
                    .foregroundStyle(.white)
                    .padding(.bottom, 8)

                Text("Yearly includes a 7-day free trial")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.5))
                    .padding(.bottom, 24)

                pricingCards
                    .padding(.horizontal, 24)

                purchaseButton
                    .padding(.horizontal, 24)
                    .padding(.top, 16)

                Spacer(minLength: 20)

                legalFooter
                    .padding(.bottom, 20)
            }
            .frame(width: 360)
            .background(Color.white.opacity(0.03))
        }
    }
    #endif

    // MARK: - Hero Section

    private var heroSection: some View {
        VStack(spacing: 20) {
            Spacer().frame(height: 40)

            // App icon with animated glow ring
            ZStack {
                GlowRingView()
                    .frame(width: 110, height: 110)

                Image("Logo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 88, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .shadow(color: Color(red: 0.216, green: 0.404, blue: 1.0).opacity(0.5), radius: 20, y: 4)
            }
            .scaleEffect(headerAppeared ? 1.0 : 0.5)
            .opacity(headerAppeared ? 1.0 : 0.0)

            VStack(spacing: 8) {
                Text("Enter Space")
                    .font(.system(size: 34, weight: .bold, design: .default))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [.white, Color(red: 0.8, green: 0.85, blue: 1.0)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )

                if isManageMode {
                    currentPlanBadge
                } else {
                    Text("Your files. Everywhere.")
                        .font(.title3)
                        .fontWeight(.medium)
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .opacity(headerAppeared ? 1.0 : 0.0)
            .offset(y: headerAppeared ? 0 : 15)

            // Provider cloud icons orbiting
            HStack(spacing: 12) {
                ForEach(["dropbox", "drive", "onedrive", "s3", "mega", "pcloud", "box", "b2"], id: \.self) { provider in
                    ProviderIcon(providerType: provider, size: 22)
                        .opacity(0.7)
                }
            }
            .opacity(headerAppeared ? 1.0 : 0.0)
        }
        .onAppear {
            withAnimation(.spring(response: 0.8, dampingFraction: 0.7).delay(0.2)) {
                headerAppeared = true
            }
        }
    }

    // MARK: - Current Plan Badge

    private var currentPlanBadge: some View {
        Group {
            if subscriptionManager.status == .grandfathered {
                HStack(spacing: 6) {
                    Image(systemName: "heart.fill")
                        .font(.caption)
                    Text("Early Supporter — Lifetime Access")
                }
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color(red: 0.6, green: 0.4, blue: 1.0).opacity(0.3))
                        .overlay(Capsule().stroke(Color(red: 0.6, green: 0.4, blue: 1.0).opacity(0.6), lineWidth: 1))
                )
            } else if let activeID = subscriptionManager.activeProductID {
                let planName: String = {
                    if activeID == SubscriptionProduct.lifetime.rawValue { return "Lifetime Access" }
                    if activeID == SubscriptionProduct.yearly.rawValue { return "Yearly Plan" }
                    if activeID == SubscriptionProduct.monthly.rawValue { return "Monthly Plan" }
                    return "Active"
                }()
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption)
                    Text(planName)
                }
                .font(.subheadline)
                .fontWeight(.semibold)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    Capsule()
                        .fill(Color(red: 0.3, green: 0.7, blue: 0.4).opacity(0.3))
                        .overlay(Capsule().stroke(Color(red: 0.3, green: 0.7, blue: 0.4).opacity(0.6), lineWidth: 1))
                )
            }
        }
    }

    // MARK: - Features Grid

    private var featuresGrid: some View {
        VStack(spacing: 8) {
            ForEach(Array(features.enumerated()), id: \.element.title) { index, feature in
                FeatureShowcaseCard(
                    icon: feature.icon,
                    title: feature.title,
                    description: feature.description,
                    accentColor: feature.color,
                    delay: 0.4 + Double(index) * 0.08
                )
            }
        }
    }

    // MARK: - Pricing Cards

    private var pricingCards: some View {
        VStack(spacing: 10) {
            if subscriptionManager.products.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                    Text("Loading plans...")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.5))
                }
                .padding(.vertical, 30)
            } else {
                let isGrandfathered = subscriptionManager.status == .grandfathered
                let hasLifetime = isGrandfathered ||
                    subscriptionManager.activeProductID == SubscriptionProduct.lifetime.rawValue

                ForEach(subscriptionManager.products, id: \.id) { product in
                    // If user has lifetime/grandfathered access, hide subscription options
                    if hasLifetime && product.id != SubscriptionProduct.lifetime.rawValue {
                        EmptyView()
                    } else {
                        PricingTierButton(
                            product: product,
                            isSelected: selectedProduct?.id == product.id,
                            isPurchasing: isPurchasing,
                            isCurrentPlan: subscriptionManager.activeProductID == product.id,
                            isGrandfathered: isGrandfathered
                        ) {
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                selectedProduct = product
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            if selectedProduct == nil {
                selectedProduct = subscriptionManager.product(for: .yearly)
            }
        }
    }

    // MARK: - Purchase Button

    @ViewBuilder
    private var purchaseButton: some View {
        let hasLifetime = subscriptionManager.status == .grandfathered ||
            subscriptionManager.activeProductID == SubscriptionProduct.lifetime.rawValue

        if hasLifetime {
            // Lifetime/grandfathered users don't need a purchase button
            EmptyView()
        } else {
            Button {
                guard let product = selectedProduct else { return }
                Task { await purchaseProduct(product) }
            } label: {
                ZStack {
                    // Animated gradient background
                    RoundedRectangle(cornerRadius: 16)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.216, green: 0.404, blue: 1.0),
                                    Color(red: 0.4, green: 0.3, blue: 0.95),
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .shadow(color: Color(red: 0.216, green: 0.404, blue: 1.0).opacity(0.4), radius: 12, y: 4)

                    if isPurchasing {
                        ProgressView()
                            .tint(.white)
                    } else {
                        VStack(spacing: 2) {
                            Text(purchaseButtonTitle)
                                .font(.headline)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)

                            if let product = selectedProduct,
                               product.id != SubscriptionProduct.lifetime.rawValue {
                                Text("Cancel anytime")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 56)
            }
            .buttonStyle(.plain)
            .disabled(selectedProduct == nil || isPurchasing)
        }
    }

    // MARK: - Legal Footer

    private var legalFooter: some View {
        VStack(spacing: 10) {
            HStack(spacing: 20) {
                Button("Restore Purchases") {
                    Task { await subscriptionManager.restorePurchases() }
                }

                Button("Manage Subscription") {
                    openManageSubscription()
                }
            }
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.5))
            #if os(macOS)
            .buttonStyle(.plain)
            #endif

            VStack(spacing: 3) {
                Text("Payment charged to your Apple ID at confirmation.")
                Text("Subscriptions auto-renew unless cancelled 24h before period end.")
                HStack(spacing: 16) {
                    Link("Privacy Policy", destination: URL(string: "https://wemiller.com/privacy/#enterspace")!)
                    // Apple's standard EULA stays the App Store license; Enter Space's own Terms
                    // (EnterSpaceShared/Legal/EnterSpaceTerms.txt, also at wemiller.com/terms/#enterspace)
                    // are supplementary and open in the sheet below.
                    Link("Terms of Use (EULA)", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                    Button("Enter Space Terms") { showingTerms = true }
                        #if os(macOS)
                        .buttonStyle(.link)
                        #endif
                }
                .padding(.top, 2)
            }
            .font(.caption2)
            .foregroundStyle(.white.opacity(0.3))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
        }
        .sheet(isPresented: $showingTerms) { TermsOfUseView() }
    }

    private func openManageSubscription() {
        #if os(iOS)
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
            UIApplication.shared.open(url)
        }
        #elseif os(macOS)
        if let url = URL(string: "https://apps.apple.com/account/subscriptions") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }

    // MARK: - Helpers

    private var purchaseButtonTitle: String {
        guard let product = selectedProduct else { return "Select a Plan" }
        if product.id == SubscriptionProduct.lifetime.rawValue {
            return "Purchase Lifetime Access"
        }
        // Free trial on the yearly plan only (owner rule 2026-12-13); monthly has none.
        if product.id == SubscriptionProduct.yearly.rawValue {
            return String(localized: "Start 7-Day Free Trial")
        }
        return String(localized: "Subscribe")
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

// MARK: - Pricing Tier Button

struct PricingTierButton: View {
    let product: Product
    let isSelected: Bool
    let isPurchasing: Bool
    let isCurrentPlan: Bool
    let isGrandfathered: Bool
    let action: () -> Void

    private var isLifetime: Bool {
        product.id == SubscriptionProduct.lifetime.rawValue
    }

    private var isYearly: Bool {
        product.id == SubscriptionProduct.yearly.rawValue
    }

    private var badgeText: String? {
        // Badge keys are uppercase English catalog entries; resolve before
        // Text(String) so non-English locales get translated pills.
        let key: String?
        if isCurrentPlan { key = "CURRENT PLAN" }
        else if isGrandfathered && isLifetime { key = "EARLY SUPPORTER" }
        else if isYearly { key = "BEST VALUE" }
        else if isLifetime { key = "PAY ONCE" }
        else { key = nil }
        guard let key else { return nil }
        return NSLocalizedString(key, tableName: "Localizable", bundle: .main, value: key, comment: "")
    }

    private var badgeColor: Color {
        if isCurrentPlan { return Color(red: 0.3, green: 0.7, blue: 0.4) }
        if isGrandfathered && isLifetime { return Color(red: 0.6, green: 0.4, blue: 1.0) }
        if isLifetime { return Color(red: 0.6, green: 0.4, blue: 1.0) }
        return Color(red: 0.3, green: 0.6, blue: 1.0)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                // Selection indicator
                ZStack {
                    Circle()
                        .stroke(isSelected ? Color(red: 0.4, green: 0.6, blue: 1.0) : Color.white.opacity(0.2), lineWidth: 2)
                        .frame(width: 22, height: 22)

                    if isSelected {
                        Circle()
                            .fill(Color(red: 0.4, green: 0.6, blue: 1.0))
                            .frame(width: 12, height: 12)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(product.displayName)
                            .font(.headline)
                            .foregroundStyle(.white)

                        if let badge = badgeText {
                            Text(verbatim: badge)
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(badgeColor))
                        }
                    }

                    if isGrandfathered && isLifetime {
                        Text("Included free — thank you for being an early supporter")
                            .font(.caption)
                            .foregroundStyle(Color(red: 0.6, green: 0.4, blue: 1.0).opacity(0.8))
                    } else if product.id == SubscriptionProduct.monthly.rawValue {
                        Text("Billed \(product.displayPrice)\(periodLabel)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    } else if !isLifetime {
                        Text("7-day free trial, then \(product.displayPrice)\(periodLabel)")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    } else {
                        Text("One-time purchase, yours forever. No free trial.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }

                Spacer()

                if !(isGrandfathered && isLifetime) {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(product.displayPrice)
                            .font(.title3)
                            .fontWeight(.bold)
                            .foregroundStyle(.white)

                        if !isLifetime {
                            Text(periodLabel)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.4))
                        }
                    }
                }
            }
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(isSelected ? Color.white.opacity(0.1) : Color.white.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(
                                isCurrentPlan
                                ? Color(red: 0.3, green: 0.7, blue: 0.4).opacity(0.8)
                                : isSelected
                                    ? Color(red: 0.4, green: 0.6, blue: 1.0).opacity(0.8)
                                    : Color.white.opacity(0.08),
                                lineWidth: (isSelected || isCurrentPlan) ? 1.5 : 0.5
                            )
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(isPurchasing || isCurrentPlan || (isGrandfathered && isLifetime))
    }

    private var periodLabel: String {
        if product.id == SubscriptionProduct.monthly.rawValue { return "/month" }
        if product.id == SubscriptionProduct.yearly.rawValue { return "/year" }
        return ""
    }
}
