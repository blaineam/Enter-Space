//
//  SubscriptionGateView.swift
//  Enter Space
//
//  A wrapper view that waits for the plan before showing anything.
//  Shows a loading state while subscription status is being determined,
//  then the app content. Without a plan it shows the content too when
//  `freeUsesContent` is set (iPhone, iPad, Mac: the free plan, limited by
//  `FreeAccess`), or `paywall` otherwise (Apple TV's free home).
//  Calls onUnlocked once the content is up, and again when a plan starts.
//

import SwiftUI

struct SubscriptionGateView<Content: View, Paywall: View>: View {
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    let onUnlocked: (() -> Void)?
    let freeUsesContent: Bool
    let content: () -> Content
    let paywall: () -> Paywall

    init(onUnlocked: (() -> Void)? = nil,
         freeUsesContent: Bool = false,
         @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder paywall: @escaping () -> Paywall) {
        self.onUnlocked = onUnlocked
        self.freeUsesContent = freeUsesContent
        self.content = content
        self.paywall = paywall
    }

    var body: some View {
        let status = subscriptionManager.status
        if status == .loading {
            ZStack {
                Color.black.ignoresSafeArea()
                ProgressView()
                    .tint(.white)
            }
        } else if status.isUnlocked || freeUsesContent {
            // One branch for both, so buying a plan does not rebuild the app.
            content()
                .onAppear {
                    onUnlocked?()
                }
                .onChange(of: status) {
                    onUnlocked?()
                }
        } else {
            paywall()
        }
    }
}
