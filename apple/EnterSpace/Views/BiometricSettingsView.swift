//
//  BiometricSettingsView.swift
//  EnterSpace
//
//  Created by Enter Space Assistant on 8/25/25.
//

#if os(iOS)
import SwiftUI
import LocalAuthentication

struct BiometricSettingsView: View {
    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var localToggleState = false
    @State private var isAvailable = false
    @State private var biometricTypeString = "Authentication"
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isAvailable {
                Toggle(isOn: $localToggleState) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("App Lock")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        Text("Require \(biometricTypeString) to unlock")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .onChange(of: localToggleState) { oldValue, newValue in
                    Task {
                        await handleBiometricToggle(newValue)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Biometric Authentication Unavailable")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundColor(.secondary)
                    Text("Set up Face ID, Touch ID, or device passcode in Settings")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .onAppear {
            // Set local state without triggering any auth checks
            localToggleState = UserDefaults.appGroup.bool(forKey: "BiometricAuthEnabled")
            // Check availability without accessing the singleton
            checkBiometricAvailability()
        }
        .alert("Authentication Required", isPresented: $showingAlert) {
            Button("OK") { }
        } message: {
            Text(alertMessage)
        }
    }
    
    @State private var biometricType: LABiometryType = .none
    
    private var biometricIconName: String {
        switch biometricType {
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
    
    private func checkBiometricAvailability() {
        let context = LAContext()
        var error: NSError?
        
        // Check for biometrics first
        let canUseBiometrics = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        if canUseBiometrics {
            biometricType = context.biometryType
            isAvailable = true
            print("✅ Biometric available: \(context.biometryType.rawValue)")
        } else {
            // Check if we can at least use passcode
            let canUsePasscode = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
            if canUsePasscode {
                biometricType = .none
                isAvailable = true
                print("✅ Passcode available (no biometrics)")
            } else {
                isAvailable = false
                print("❌ No authentication available. Error: \(error?.localizedDescription ?? "unknown")")
            }
        }
        
        // Update the biometric type string
        switch biometricType {
        case .faceID:
            biometricTypeString = "Face ID"
        case .touchID:
            biometricTypeString = "Touch ID"
        case .opticID:
            biometricTypeString = "Optic ID"
        default:
            biometricTypeString = "Passcode"
        }
        
        print("📱 Final availability: \(isAvailable), type: \(biometricTypeString)")
    }
    
    @MainActor
    private func handleBiometricToggle(_ enabled: Bool) async {
        if enabled {
            // Authenticate before enabling
            let success = await BiometricAuth.shared.authenticate()
            if success {
                // Enable biometric authentication
                BiometricAuth.shared.setBiometricEnabled(true)
                alertMessage = String(localized: "Biometric authentication enabled. The app will now require \(biometricTypeString) when opened.")
                showingAlert = true
            } else {
                // Reset toggle if authentication failed
                localToggleState = false
                alertMessage = String(localized: "Authentication failed. Biometric unlock was not enabled.")
                showingAlert = true
            }
        } else {
            // Disable without authentication
            BiometricAuth.shared.setBiometricEnabled(false)
            alertMessage = String(localized: "Biometric authentication disabled.")
            showingAlert = true
        }
    }
}

#Preview {
    BiometricSettingsView()
        .padding()
}
#endif