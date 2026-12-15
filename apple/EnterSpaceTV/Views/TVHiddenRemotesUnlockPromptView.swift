//
//  TVHiddenRemotesUnlockPromptView.swift
//  EnterSpaceTV
//
//  Shown when the user tries to reveal hidden remotes on the TV without a
//  valid unlock token. Tells them to authenticate on iPhone or Mac and
//  polls iCloud KVS until the token arrives.
//

import SwiftUI

struct TVHiddenRemotesUnlockPromptView: View {
    /// Heading and explanation. The defaults are the hidden-remotes
    /// wording; a locked library passes its own.
    var title = "Unlock Hidden Remotes"
    var message = "Hidden remotes are locked on this Apple TV. To reveal them temporarily, open Enter Space on your iPhone or Mac and unlock this specific device."
    var onUnlocked: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pollTimer: Timer?
    @State private var status: String = "Waiting for authorization from your iPhone or Mac…"

    var body: some View {
        ZStack {
            RadialGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.12, green: 0.16, blue: 0.32),
                    Color(red: 0.04, green: 0.06, blue: 0.16)
                ]),
                center: .center,
                startRadius: 0,
                endRadius: 1000
            )
            .ignoresSafeArea()

            VStack(spacing: 32) {
                Image(systemName: "lock.iphone")
                    .font(.system(size: 96))
                    .foregroundStyle(.white)

                Text(verbatim: tvLocalized(title))
                    .font(.title)
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)

                VStack(spacing: 16) {
                    Text(verbatim: tvLocalized(message))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(maxWidth: 800)

                    Text("Settings → Advanced → Apple TV Hidden Remotes → select this TV → Unlock")
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.7))
                }

                ProgressView()
                    .tint(.white.opacity(0.7))

                Text(status)
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: 700)
                    .multilineTextAlignment(.center)

                HStack(spacing: 24) {
                    Button("Cancel") {
                        // Cancel clears the pending unlock request from
                        // both transports so the iPhone/Mac notification
                        // doesn't sit there waiting for action after
                        // the user walked away from the TV.
                        let id = DeviceIdentifier.shared.id
                        TVHiddenRemotesUnlock.clearUnlockRequest(deviceId: id)
                        TVUnlockCloudKit.shared.clearRequest(deviceId: id)
                        dismiss()
                    }
                    Button("Check Now") { checkNow() }
                }
                .padding(.top, 16)
            }
            .padding(64)
        }
        .onAppear {
            // Two-track unlock request publish:
            //
            //   1. KVS write — the foreground/backgrounded fast path.
            //      iPhone/Mac apps that are alive observe
            //      NSUbiquitousKeyValueStoreDidChangeExternallyNotification
            //      and post a local notification in a couple of
            //      seconds.
            //
            //   2. CloudKit CKRecord — the killed-app path. Apple's
            //      CloudKit servers deliver an APNs silent push to
            //      every subscribed device the moment the record
            //      lands, even if the receiving app was force-quit.
            //      iOS / macOS wakes the app in the background, the
            //      silent-push handler posts the same local
            //      notification.
            //
            // Both paths converge on the same UNNotification with the
            // same Approve / Deny actions, so the user experience is
            // identical regardless of which transport got there
            // first. Action handler de-dupes by deviceId so it
            // doesn't matter if both fire.
            let id = DeviceIdentifier.shared.id
            let name = DeviceIdentifier.shared.deviceName
            TVHiddenRemotesUnlock.requestUnlock(deviceId: id, claimedName: name)
            TVUnlockCloudKit.shared.publishRequest(
                deviceId: id,
                claimedName: name,
                expiresAt: Date().addingTimeInterval(TVHiddenRemotesUnlock.unlockRequestTTL)
            )
            startPolling()
        }
        .onDisappear { stopPolling() }
    }

    private func startPolling() {
        // KVS doesn't push updates instantly cross-device — poll every
        // few seconds with synchronize() so a freshly-written token from
        // iPhone/Mac is picked up promptly.
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            checkNow()
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func checkNow() {
        NSUbiquitousKeyValueStore.gatedDefault.synchronize()
        if TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id) {
            stopPolling()
            onUnlocked()
        } else {
            status = "Still waiting — make sure you've authenticated in Enter Space on iPhone or Mac. iCloud sync can take a few seconds."
        }
    }
}
