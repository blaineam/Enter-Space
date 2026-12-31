//
//  ContentView+Helpers.swift
//  EnterSpace
//
//  Helper functions extracted from ContentView for better organization
//

import SwiftUI
import WebKit
#if os(macOS)
import ServiceManagement
#endif

// MARK: - Web GUI & Credentials Helpers
extension ContentView {
    func updateWebCredentials(_ showAlert: Bool = false) {
        print("Updating web credentials")

        guard !webUsername.isEmpty && !webPassword.isEmpty else {
            if showAlert {
#if os(macOS)
                showCredentialsAlert(message: "Please enter both username and password")
#else
                credentialsMessage = "Please enter both username and password"
                showingCredentialsAlert = true
#endif
            }
            return
        }

        // The app signs in under its own name; an account of that name would
        // replace its password.
        if webUsername == defaultUser {
            let message = String(localized: "Choose a different username.")
#if os(macOS)
            if showAlert { showCredentialsAlert(message: message) }
#else
            if showAlert {
                credentialsMessage = message
                showingCredentialsAlert = true
            }
#endif
            return
        }

        // Save username and password to iCloud Keychain
        KeychainManager.shared.setString(webUsername, forKey: KeychainManager.webUsernameKey)
        KeychainManager.shared.setString(webPassword, forKey: KeychainManager.webPasswordKey)

        // Update htpasswd file with bcrypt hash using existing Htpasswd class
        Task {
            do {
                let htpasswdPath = Rclone.getInstance().htpasswdPath().path

                // While storage is locked the account is saved but not
                // switched on; the unlock policy adds it.
                if ESLockdown.anyLocked {
                    await MainActor.run {
                        let message = String(localized: "Saved. Web access is paused while any storage is locked.")
#if os(macOS)
                        if showAlert { showCredentialsAlert(message: message) }
#else
                        if showAlert {
                            credentialsMessage = message
                            showingCredentialsAlert = true
                        }
#endif
                    }
                    return
                }

                // Use the existing updateHtpasswdFile function which preserves existing entries
                try updateHtpasswdFile(webUsername, webPassword, htpasswdPath)

                await MainActor.run {
                    if showAlert {
                        let successMessage = """
                            Credentials updated successfully! The user '\(webUsername)' has been added to the htpasswd file. \
                            Note: Auto-login uses the default 'enter-space' user. Custom credentials can be used for manual login.
                            """
#if os(macOS)
                        showCredentialsAlert(message: successMessage)
#else
                        credentialsMessage = successMessage
                        showingCredentialsAlert = true
#endif
                    }
                }
            } catch {
                await MainActor.run {
                    if showAlert {
                        let errorMessage = String(localized: "Error updating credentials: \(error.localizedDescription)")
#if os(macOS)
                        showCredentialsAlert(message: errorMessage)
#else
                        credentialsMessage = errorMessage
                        showingCredentialsAlert = true
#endif
                    }
                }
            }
        }
    }

#if os(iOS)
    func clearWebViewCache() {
        // Clear all website data including cookies, cache, local storage, etc.
        let websiteDataTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        WKWebsiteDataStore.default().removeData(
            ofTypes: websiteDataTypes,
            modifiedSince: Date(timeIntervalSince1970: 0)
        ) {
            print("🧹 Cleared all WebView cache and website data")
        }
    }
#endif

    func openWebGUI() {
        // The web interface reaches every location at once.
        guard FreeAccess.require(.webInterface) else { return }
#if os(iOS)
        // Save current credentials to iCloud Keychain before opening web view
        if !webUsername.isEmpty && !webPassword.isEmpty {
            KeychainManager.shared.setString(webUsername, forKey: KeychainManager.webUsernameKey)
            KeychainManager.shared.setString(webPassword, forKey: KeychainManager.webPasswordKey)
        }

        shouldRestoreWebViewURL = false
        showingWebView = true
#elseif os(macOS)
        Task {
            let rcUrl = await Rclone.getInstance().getRcUrl()
            await MainActor.run {
                InAppBrowserWindowManager.shared.open(
                    url: rcUrl,
                    title: "Rclone Web Interface"
                )
            }
        }
#endif
    }

#if os(macOS)
    func grantHomeFolderAccess() {
        // Create URL for home folder
        let homeURL = FileManager.default.homeDirectoryForCurrentUser

        // Request access using NSOpenPanel
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = homeURL
        panel.message = "Grant Enter Space access to your home folder to avoid permission issues"
        panel.prompt = "Grant Access"

        panel.begin { response in
            if response == .OK, let url = panel.url {
                // Create and store bookmark
                do {
                    let bookmarkData = try url.bookmarkData(
                        options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )

                    UserDefaults.appGroup.set(bookmarkData, forKey: "HomeFolderBookmark")
                    self.bookmarkManager.hasHomeFolderAccess = true
                    print("✅ Home folder access granted")
                } catch {
                    print("❌ Error creating bookmark: \(error)")
                }
            }
        }
    }

    func setStartAtLogin(enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                print("✅ Successfully enabled start at login")
            } else {
                try SMAppService.mainApp.unregister()
                print("✅ Successfully disabled start at login")
            }
        } catch {
            print("❌ Failed to update start at login status: \(error)")
            // Reset toggle to actual state on error
            DispatchQueue.main.async {
                self.startAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
    }
#endif
}

// MARK: - Formatting Helpers
extension ContentView {
    func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    func formatDuration(_ seconds: TimeInterval) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }
}
