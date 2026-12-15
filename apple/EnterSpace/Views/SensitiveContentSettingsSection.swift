//
//  SensitiveContentSettingsSection.swift
//  Enter Space
//
//  The "Sensitive Content" settings section (iOS + macOS), following the
//  SpotlightSettingsSection pattern. Shows the guard status when the
//  system Sensitive Content Warning is enabled, the Age Verification row
//  (visible until verified; iOS 26.2+ only), and — for verified 18+
//  users — the "Skip Sensitive Content Warnings" bypass toggle.
//
//  Policy lives in SensitiveMediaGuard (Ari precedent): verification
//  failures are never persisted and every failure mode gets actionable
//  copy, including the "age range not available" guidance.
//

import SwiftUI

struct SensitiveContentSettingsSectionContent: View {
    @ObservedObject private var center = SensitiveMediaGuard.shared
    @State private var showFeedbackAlert = false
    @State private var isRequestingVerification = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if center.isAnalysisAvailable {
                HStack {
                    Image(systemName: "eye.slash")
                        .foregroundColor(.purple)
                    Text("Sensitive images and videos are blurred in thumbnails, the media gallery, and previews until you choose to view them.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if center.isAdultVerified {
                    Toggle(isOn: Binding(
                        get: { center.isAdultBypassEnabled },
                        set: { center.setAdultBypassEnabled($0) }
                    )) {
                        HStack {
                            Image(systemName: "checkmark.shield")
                                .foregroundColor(.green)
                            Text("Skip Sensitive Content Warnings (18+)")
                        }
                    }
                    Text("Verified 18+. Media is shown without warnings while this is on.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else if center.canOfferVerification {
                    ageVerificationRow
                }
            } else {
                HStack {
                    Image(systemName: "eye.slash")
                        .foregroundColor(.gray)
                    Text("Turn on Sensitive Content Warning in Settings › Privacy & Security to blur sensitive media before it appears in thumbnails, the gallery, and previews.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// "Age Verification" row — visible until verified; never shown on
    /// platforms that can't run the Declared Age Range request (macOS).
    private var ageVerificationRow: some View {
        Button {
            guard !isRequestingVerification else { return }
            isRequestingVerification = true
            Task {
                await center.requestAdultVerification()
                isRequestingVerification = false
                showFeedbackAlert = center.verificationFeedbackMessage != nil
            }
        } label: {
            HStack {
                Image(systemName: "person.badge.shield.checkmark")
                    .foregroundColor(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Verify Age (18+)")
                        .foregroundColor(.accentColor)
                    Text("Verify you're 18+ to allow revealing or skipping sensitive-content warnings.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if isRequestingVerification {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isRequestingVerification)
        .alert("Age Verification", isPresented: $showFeedbackAlert) {
            Button("OK") { center.clearVerificationOutcome() }
        } message: {
            Text(center.verificationFeedbackMessage ?? "")
        }
    }
}
