//
//  BiometricAuth.swift
//  EnterSpaceShared
//
//  Created by Enter Space Assistant on 8/25/25.
//

#if os(iOS)
import Foundation
import LocalAuthentication

@MainActor
public class BiometricAuth: ObservableObject {
    public static let shared = BiometricAuth()
    
    @Published public var isUnlocked = true // Start unlocked, only lock when backgrounded
    @Published public var biometricType: LABiometryType = .none
    @Published public var isBiometricEnabled = false
    @Published public var hasPasscode = false
    
    private let context = LAContext()
    private let authReason = "Authenticate to access Enter Space"
    
    private init() {
        // Load settings first to ensure we start with correct state
        loadSettings()
        // Then check availability
        checkBiometricAvailability()
    }
    
    public func checkBiometricAvailability() {
        // Create a fresh context to check availability
        let freshContext = LAContext()
        var error: NSError?
        
        // Check for biometrics first
        if freshContext.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            biometricType = freshContext.biometryType
        } else {
            biometricType = .none
        }
        
        // Check if device has passcode
        hasPasscode = freshContext.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }
    
    public var biometricTypeString: String {
        switch biometricType {
        case .faceID:
            return "Face ID"
        case .touchID:
            return "Touch ID"
        case .opticID:
            return "Optic ID"
        default:
            return hasPasscode ? "Passcode" : "None"
        }
    }
    
    public var isAvailable: Bool {
        return biometricType != .none || hasPasscode
    }
    
    #if DEBUG
    /// UI-test stub: the automatic attempt on appear "fails" (as if the user
    /// cancelled the system sheet), so the lock screen is observable; the
    /// explicit Unlock tap then succeeds. Never touches LocalAuthentication.
    private var uiTestAuthAttempts = 0
    #endif

    public func authenticate() async -> Bool {
        #if DEBUG
        if ESUITestMode.isActive {
            uiTestAuthAttempts += 1
            if uiTestAuthAttempts == 1 { return false }
            isUnlocked = true
            return true
        }
        #endif
        guard isAvailable else {
            print("Biometric authentication not available")
            return false
        }
        
        do {
            // Create a new context for each authentication attempt
            let authContext = LAContext()
            authContext.localizedFallbackTitle = "Use Passcode"
            
            // Try biometrics first if available, otherwise fall back to passcode
            let _: LAPolicy = biometricType != .none ? 
                .deviceOwnerAuthenticationWithBiometrics : 
                .deviceOwnerAuthentication
            
            // For biometrics, we'll catch the error and fall back to passcode
            var success = false
            
            if biometricType != .none {
                // Try biometrics first
                do {
                    success = try await authContext.evaluatePolicy(
                        .deviceOwnerAuthenticationWithBiometrics,
                        localizedReason: authReason
                    )
                } catch let biometricError as NSError {
                    // If biometric fails (user cancellation, lockout, etc), try passcode
                    if biometricError.code == LAError.userFallback.rawValue || 
                       biometricError.code == LAError.biometryNotAvailable.rawValue ||
                       biometricError.code == LAError.biometryLockout.rawValue {
                        // Fall back to passcode
                        let passcodeContext = LAContext()
                        success = try await passcodeContext.evaluatePolicy(
                            .deviceOwnerAuthentication,
                            localizedReason: authReason
                        )
                    } else {
                        throw biometricError
                    }
                }
            } else {
                // No biometrics, use passcode directly
                success = try await authContext.evaluatePolicy(
                    .deviceOwnerAuthentication,
                    localizedReason: authReason
                )
            }
            
            if success {
                isUnlocked = true
            }
            
            return success
        } catch {
            print("Authentication failed: \(error.localizedDescription)")
            return false
        }
    }
    
    public func setBiometricEnabled(_ enabled: Bool) {
        isBiometricEnabled = enabled
        UserDefaults.appGroup.set(enabled, forKey: "BiometricAuthEnabled")
        
        if !enabled {
            isUnlocked = true // If disabled, consider app unlocked
        }
    }
    
    public func lockApp() {
        isUnlocked = false
    }
    
    public func unlockApp() {
        isUnlocked = true
    }
    
    private func loadSettings() {
        isBiometricEnabled = UserDefaults.appGroup.bool(forKey: "BiometricAuthEnabled")
        
        // Always start unlocked - only lock when app goes to background
        isUnlocked = true
        if ESUITestMode.biometricEnabled {
            isBiometricEnabled = true
        }
    }
    
    public var shouldRequireAuth: Bool {
        return isBiometricEnabled && isAvailable && !isUnlocked
    }
}
#endif
