//
//  WatchHiddenSettingsView.swift
//  EnterSpaceWatch
//
//  Settings section where the user SETS / CHANGES / REMOVES the custom 4–6
//  digit hidden-content passcode. The store keeps only a salted hash in the
//  watch Keychain (WatchHiddenPasscodeStore), never the code itself.
//
//  SECURITY (build 882):
//    • C2 — CHANGING or REMOVING the passcode REQUIRES entering the CURRENT
//      code first (the pad's `.change` / `.removeVerify` flows + the store's
//      verify-gated `changePasscode` / `removePasscode`).
//    • C3 — once a passcode is set, the change/remove controls are HIDDEN
//      until the session is UNLOCKED (hidden items revealed). Someone who
//      hasn't revealed can't see or alter the passcode settings; they only
//      see that protection is on and how to unlock.
//

import SwiftUI

struct WatchHiddenSettingsView: View {

    @EnvironmentObject private var reveal: WatchHiddenReveal

    @State private var isConfigured = WatchHiddenPasscodeStore.isConfigured()
    @State private var padMode: WatchPasscodePadView.Mode?
    /// The user must acknowledge the reveal TRICK before a passcode can be set —
    /// there is no unlock button, so they have to know how to get back in.
    @State private var acknowledgedTrick = false

    var body: some View {
        List {
            if !isConfigured {
                // No passcode yet — first-time SET, gated on acknowledging the
                // (deliberately hidden) reveal trick.
                Section {
                    Text("Hidden items have NO unlock button anywhere — that's what keeps them hidden. To reveal them later you tap the encrypted-media note at the BOTTOM of the Home screen FIVE times, at a steady pace. Remember this before you set a passcode.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Toggle("I'll remember the reveal trick", isOn: $acknowledgedTrick)
                        .font(.caption)
                        .accessibilityIdentifier("ack-reveal-trick")

                    Button {
                        padMode = .set
                    } label: {
                        Label("Set Passcode", systemImage: "lock.rotation")
                    }
                    .disabled(!acknowledgedTrick)
                    .accessibilityIdentifier("set-passcode-button")
                } header: {
                    Text("Hidden Content Passcode")
                } footer: {
                    Text("Sets a \(WatchHiddenPasscodeStore.minDigits)\u{2013}\(WatchHiddenPasscodeStore.maxDigits) digit passcode for hidden items on this watch.")
                }
            } else if reveal.isRevealed {
                // C3: passcode management is only shown once the session is
                // UNLOCKED. Changing or removing still requires the current
                // code (C2) inside the pad.
                Section {
                    Button {
                        padMode = .change
                    } label: {
                        Label("Change Passcode", systemImage: "lock.rotation")
                    }
                    .accessibilityIdentifier("change-passcode-button")

                    Button(role: .destructive) {
                        padMode = .removeVerify
                    } label: {
                        Label("Remove Passcode", systemImage: "lock.slash")
                    }
                    .accessibilityIdentifier("remove-passcode-button")
                } header: {
                    Text("Hidden Content Passcode")
                } footer: {
                    Text("Changing or removing the passcode requires entering the current one first.")
                }
            } else {
                // C3: locked — reveal protection details only, no management UI.
                Section {
                    Label("Passcode protection is on", systemImage: "lock.fill")
                        .accessibilityIdentifier("passcode-locked-note")
                } header: {
                    Text("Hidden Content Passcode")
                } footer: {
                    Text("Reveal hidden items first (five taps on the Home-screen note) to change or remove this passcode.")
                }
            }
        }
        .navigationTitle("Privacy")
        // 891: chrome-free overlay (no system close / top space) — see WatchRootView.
        .toolbar(padMode != nil ? .hidden : .automatic, for: .navigationBar)
        .overlay {
            if let mode = padMode {
                WatchPasscodePadView(
                    mode: mode,
                    onSuccess: {
                        isConfigured = WatchHiddenPasscodeStore.isConfigured()
                        if mode == .removeVerify { reveal.lock() }
                        padMode = nil
                    },
                    onClose: { padMode = nil })
                    .background(Color.black.ignoresSafeArea())
                    .transition(.opacity)
            }
        }
        .onAppear { isConfigured = WatchHiddenPasscodeStore.isConfigured() }
    }
}

// Lets `.sheet(item:)` present the pad keyed by its mode.
extension WatchPasscodePadView.Mode: Identifiable {
    public var id: Int {
        switch self {
        case .verify: return 0
        case .set: return 1
        case .change: return 2
        case .removeVerify: return 3
        }
    }
}
