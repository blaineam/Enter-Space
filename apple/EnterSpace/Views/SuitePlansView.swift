//
//  SuitePlansView.swift
//  Enter Space
//
//  The Settings rows that open the plans screen on the Miller Suite and
//  Ultimate plans. Shown once the App Store lists them.
//

import SwiftUI

#if os(iOS)
/// The Settings row on iPhone and iPad.
struct SuitePlansSettingsSection: View {
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    @State private var showingPlans = false

    var body: some View {
        if subscriptionManager.suitePlansAvailable {
            Section {
                Button {
                    showingPlans = true
                } label: {
                    HStack {
                        Image(systemName: "square.grid.2x2")
                            .foregroundColor(.accentColor)
                        Text("Miller Suite Plans")
                            .foregroundColor(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    }
                }
                .sheet(isPresented: $showingPlans) { PaywallView(showingSuite: true) }
            }
        }
    }
}
#endif

#if os(macOS)
/// The Settings row in the Mac menu bar window.
struct SuitePlansMenuRow: View {
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared
    let action: () -> Void

    var body: some View {
        if subscriptionManager.suitePlansAvailable {
            Button(action: action) {
                HStack {
                    Image(systemName: "square.grid.2x2")
                        .frame(width: 28)
                    Text("Miller Suite Plans")
                    Spacer()
                }
                .contentShape(Rectangle())
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            }
            .buttonStyle(.plain)

            Divider().padding(.leading, 44)
        }
    }
}
#endif
