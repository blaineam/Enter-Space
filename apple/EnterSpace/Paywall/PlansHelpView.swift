//
//  PlansHelpView.swift
//  Enter Space
//
//  Help › Plans & Refunds: what is free, when a plan charges, how to cancel, and
//  how to ask Apple for the money back.
//

import SwiftUI
import StoreKit

struct PlansHelpView: View {
    static let subscriptionsURL = URL(string: "https://apps.apple.com/account/subscriptions")!
    /// Apple's own page. Only Apple can refund an App Store purchase.
    static let refundURL = URL(string: "https://reportaproblem.apple.com")!

    @Environment(\.openURL) private var openURL
    #if os(iOS)
    @State private var managing = false
    @State private var refunding = false
    @State private var purchase: StoreKit.Transaction.ID?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HelpSection(title: "What stays free", items: [
                "One location of your choice, for as long as you like. You can change which one once a day.",
                "Your files stay where they are. When a plan ends, nothing is deleted.",
            ])
            HelpSection(title: "Free trial", items: [
                "The yearly plan starts with a free trial for new subscribers. The plans screen shows the day of the first charge and the price before you start.",
                "Enter Space reminds you two days before the charge if notifications are on.",
                "Cancel at least a day before the trial ends and you pay nothing.",
            ])
            Button { manage() } label: { Label("Cancel or Change a Plan", systemImage: "calendar.badge.minus") }
                .accessibilityIdentifier("PlansHelpManage")
            HelpSection(title: "Refunds", items: [
                "Apple handles every App Store payment, so only Apple can refund one. Choose the purchase, say why, and Apple answers by email.",
            ])
            Button { refund() } label: { Label("Ask Apple for a Refund", systemImage: "arrow.uturn.backward.circle") }
                .accessibilityIdentifier("PlansHelpRefund")
        }
        #if os(iOS)
        .manageSubscriptionsSheet(isPresented: $managing)
        .onChange(of: managing) { _, open in
            if !open { Task { await TrialReminder.shared.refresh() } }
        }
        .refundRequestSheet(for: purchase ?? 0, isPresented: $refunding)
        #endif
    }

    private func manage() {
        #if os(iOS)
        managing = true
        #else
        openURL(Self.subscriptionsURL)
        #endif
    }

    private func refund() {
        #if os(iOS)
        Task {
            // The newest purchase on this Apple Account gets Apple's own sheet; with none, Apple's page.
            var newest: StoreKit.Transaction?
            for await result in StoreKit.Transaction.all {
                guard case .verified(let transaction) = result, transaction.revocationDate == nil else { continue }
                if transaction.purchaseDate > newest?.purchaseDate ?? .distantPast { newest = transaction }
            }
            if let newest {
                purchase = newest.id
                refunding = true
            } else {
                openURL(Self.refundURL)
            }
        }
        #else
        openURL(Self.refundURL)
        #endif
    }
}
