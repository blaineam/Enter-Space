//
//  TrialEndingBanner.swift
//  Enter Space
//
//  One line above Storage for the last two days of a free trial.
//

import SwiftUI
import StoreKit

struct TrialEndingBanner: View {
    @ObservedObject private var reminder = TrialReminder.shared
    @AppStorage("TrialEndingBannerHiddenUntil") private var hiddenUntil: Double = 0
    @State private var managing = false
    @Environment(\.openURL) private var openURL

    private var shown: TrialReminder.Ending? {
        guard let ending = reminder.ending, ending.terms.showsBanner(renews: true, now: Date()),
              hiddenUntil < ending.terms.firstCharge.timeIntervalSince1970 else { return nil }
        return ending
    }

    var body: some View {
        // A VStack, not a Group: with nothing to show, a Group has no view for the modifiers to sit on.
        VStack(spacing: 0) {
            if let ending = shown {
                HStack(spacing: 10) {
                    Image(systemName: "bell.fill").foregroundStyle(.tint).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your free days end on \(TrialTerms.day(ending.terms.firstCharge))")
                            .font(.subheadline.weight(.semibold))
                        Text("Then \(ending.planName) costs \(ending.cost).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button("Manage") { manage() }
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("TrialEndingManage")
                    Button { hiddenUntil = ending.terms.firstCharge.timeIntervalSince1970 } label: {
                        Image(systemName: "xmark").font(.caption).foregroundStyle(.secondary)
                            .frame(minWidth: 32, minHeight: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                #if os(iOS)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                #endif
                .accessibilityIdentifier("TrialEndingBanner")
            }
        }
        #if os(iOS)
        .manageSubscriptionsSheet(isPresented: $managing)
        // A trial cancelled in the sheet loses its reminder at once; the app never left the front.
        .onChange(of: managing) { _, open in
            if !open { Task { await reminder.refresh() } }
        }
        #endif
    }

    private func manage() {
        #if os(iOS)
        managing = true
        #else
        openURL(PlansHelpView.subscriptionsURL)
        #endif
    }
}
