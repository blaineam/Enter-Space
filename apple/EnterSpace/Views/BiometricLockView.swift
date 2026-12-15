//
//  BiometricLockView.swift
//  EnterSpace
//
//  Created by Enter Space Assistant on 8/25/25.
//

#if os(iOS)
import SwiftUI
import LocalAuthentication

struct BiometricLockView: View {
    @StateObject private var biometricAuth = BiometricAuth.shared
    @State private var showingAuthPrompt = false
    @State private var authenticationError = ""
    @State private var hasAttemptedAuth = false

    var body: some View {
        ZStack {
            Color(UIColor.systemBackground)
                .ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                // Biometric icon
                Image(systemName: biometricIconName)
                    .font(.system(size: 64))
                    .foregroundColor(.accentColor)

                // Unlock button
                Button {
                    Task {
                        await authenticate()
                    }
                } label: {
                    Text("Unlock")
                        .font(.headline)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 12)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)

                // Error message (only shown when needed)
                if !authenticationError.isEmpty {
                    Text(authenticationError)
                        .font(.caption)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                Spacer()
            }
            .padding()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // Wait for app to be fully active before attempting authentication
            // This prevents "Authentication failed" on foreground re-entry
            guard !hasAttemptedAuth else { return }
            hasAttemptedAuth = true

            Task {
                // Small delay to ensure app is fully active and ready for biometric prompt
                try? await Task.sleep(nanoseconds: 200_000_000) // 0.2 seconds
                await authenticate()
            }
        }
        .onAppear {
            // Reset flag when view appears (e.g., fresh app launch)
            hasAttemptedAuth = false

            // Check if app is already active (fresh launch vs returning from background)
            if UIApplication.shared.applicationState == .active {
                hasAttemptedAuth = true
                Task {
                    // Small delay for fresh launch too
                    try? await Task.sleep(nanoseconds: 200_000_000) // 0.2 seconds
                    await authenticate()
                }
            }
            // If app is not active yet, didBecomeActiveNotification will handle authentication
        }
    }
    
    private var biometricIconName: String {
        switch biometricAuth.biometricType {
        case .faceID:
            return "faceid"
        case .touchID:
            return "touchid"
        case .opticID:
            return "opticid"
        default:
            return "lock.shield"
        }
    }
    
    private func authenticate() async {
        authenticationError = ""
        let success = await biometricAuth.authenticate()
        
        if !success {
            await MainActor.run {
                authenticationError = "Authentication failed. Please try again."
            }
        }
    }
}

#Preview {
    BiometricLockView()
}
#endif