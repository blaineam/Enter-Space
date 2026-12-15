//
//  SubscriptionGateView.swift
//  Enter Space
//
//  A wrapper view that gates content behind an active subscription.
//  Shows a loading state while subscription status is being determined,
//  then either shows the app content or the paywall.
//  Calls onUnlocked when the subscription is verified, allowing the app
//  to defer all heavy service initialization until payment is confirmed.
//

import SwiftUI

struct SubscriptionGateView<Content: View, Paywall: View>: View {
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    let onUnlocked: (() -> Void)?
    let content: () -> Content
    let paywall: () -> Paywall

    init(onUnlocked: (() -> Void)? = nil,
         @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder paywall: @escaping () -> Paywall) {
        self.onUnlocked = onUnlocked
        self.content = content
        self.paywall = paywall
    }

    var body: some View {
        switch subscriptionManager.status {
        case .loading:
            ZStack {
                Color.black.ignoresSafeArea()
                ProgressView()
                    .tint(.white)
            }
        case .subscribed, .grandfathered:
            content()
                .onAppear {
                    onUnlocked?()
                }
        case .notSubscribed:
            paywall()
        }
    }
}
