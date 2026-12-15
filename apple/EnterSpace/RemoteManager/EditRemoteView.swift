//
//  EditRemoteView.swift
//  Enter Space
//
//  Created by Claude on 1/15/26.
//

import SwiftUI
import AuthenticationServices
import Rclone

/// Target for opening Edit Remote window on macOS
struct EditRemoteTarget: Hashable, Codable {
    let remoteName: String
    let remoteType: String
}

struct EditRemoteView: View {
    let remoteName: String
    let remoteType: String
    /// Opens the Advanced section too (it starts collapsed), so a hosted test
    /// can render every option row without tapping.
    var expandAllSections = false
    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    @State private var params: [String: Any] = [:]
    @State private var originalParams: [String: String] = [:]
    /// Tracks which password fields had values when loaded (shown as placeholder)
    @State private var passwordFieldsWithValues: Set<String> = []
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var alertTitle = "Error"
    @State private var showingReauthButton = false
    /// Client-certificate (mTLS) selection; written to the config after the regular update.
    @State private var clientCertChoice: ClientCertificateChoice = .none

    // Post-auth re-auth flow (OneDrive, Google Drive, Zoho, Jottacloud, etc.)
    @State private var showingOneDriveSelector = false
    @State private var showingPostAuthConfig = false
    @State private var activePostAuthFlow: PostAuthConfigFlow? = nil
    @State private var authSession: ASWebAuthenticationSession? = nil
    @State private var oauthCompletedSuccessfully = false
    @State private var showingOAuthWebView = false
    @State private var oauthWebViewURL: URL? = nil
    private let authCoordinator = AuthSessionCoordinator()

    /// Providers known to use SSO (Okta, SAML, etc.) that break ASWebAuthenticationSession
    private static let ssoProneProviders: Set<String> = ["box"]

    private var provider: Provider? {
        // Use the unfiltered list so existing rclone.conf entries for
        // edit-only providers (iCloud Drive, iCloud Photos, Proton Drive,
        // etc.) still render their schema — they're hidden from "Add"
        // but supported in "Edit".
        rcloneManager.allProviders.first { $0.name == remoteType }
    }

    private var allOptions: [ProviderOptions] {
        provider?.options ?? []
    }

    /// Check if this provider type requires OAuth authentication
    private var requiresOAuth: Bool {
        EditRemoteLogic.requiresOAuth(remoteType)
    }

    /// Check if this is a OneDrive remote (needs drive selector after re-auth)
    private var isOneDrive: Bool {
        remoteType.lowercased() == "onedrive"
    }

    /// Check if this provider has post-auth config steps
    private var hasPostAuthFlow: Bool {
        PostAuthFlowRegistry.needsPostAuthConfig(remoteType)
    }

    private var uniqueOptions: [ProviderOptions] {
        EditRemoteLogic.uniqueOptions(allOptions)
    }

    private var optionsBySection: [SectionType: [ProviderOptions]] {
        EditRemoteLogic.sections(for: uniqueOptions, forcedRequired: forcedRequiredOptionNames)
    }

    /// Google Drive/Photos must be configured with the user's own OAuth
    /// credentials (see RemoteOptionsView.googleRequiresOwnCredentials).
    private var isGoogleCredentialProvider: Bool {
        RemoteOptionsView.googleRequiresOwnCredentials(remoteType)
    }

    private var forcedRequiredOptionNames: Set<String> {
        isGoogleCredentialProvider ? RemoteOptionsView.googleCredentialFields : []
    }

    /// True when this Google remote still rides on shared/default credentials
    /// or hasn't completed the fresh OAuth grant under its own yet.
    private var isMissingGoogleCredentials: Bool {
        guard isGoogleCredentialProvider else { return false }
        return EditRemoteLogic.isMissingGoogleCredentials(
            originalParams: originalParams,
            reauthPending: SharedData.googleReauthPendingRemotes().contains(remoteName))
    }

    /// A completed OAuth round-trip finishes the Google migration — clear the
    /// pending flag so the storage-row warning stops showing for this remote.
    private func markReauthCompleted() {
        guard isGoogleCredentialProvider else { return }
        SharedData.setGoogleReauthPending(remoteName, false)
        SharedData.refreshGoogleCredentialAudit()
    }

    enum SectionType: Int, CaseIterable, Identifiable {
        case required, optional, advanced

        var id: Int { rawValue }

        var title: String? {
            switch self {
            case .required: return "Required"
            case .optional: return "Optional"
            case .advanced: return "Advanced"
            }
        }
    }

    struct ExpandableSection: Identifiable {
        let id = UUID()
        var sectionType: SectionType
        var isExpanded: Bool
    }

    @State private var sections: [ExpandableSection] = [
        ExpandableSection(sectionType: .required, isExpanded: true),
        ExpandableSection(sectionType: .optional, isExpanded: true),
        ExpandableSection(sectionType: .advanced, isExpanded: false)
    ]

    var body: some View {
        // The form shows the remote's credentials.
        RemoteLockdownGate(remote: remoteName) {
            unlockedBody
        }
    }

    private var unlockedBody: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: 20) {
                        ProgressView()
                            .scaleEffect(1.5)
                        Text("Loading configuration...")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            // Remote info header
                            VStack(alignment: .leading, spacing: 4) {
                                Text(DeviceIdentifier.displayName(for: remoteName))
                                    .font(.title2)
                                    .bold()
                                Text("Type: \(remoteType)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.bottom)

                            // Google credential migration notice for remotes
                            // still riding on shared/default OAuth credentials.
                            if isMissingGoogleCredentials {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundColor(.orange)
                                        Text("Action Needed: Your Own Google API Credentials")
                                            .font(.headline)
                                    }
                                    Text("Due to a decision by Google, access to \(Provider.displayName(for: remoteType)) will require supplying your own API credentials. Enter a Client ID and Client Secret below and tap Save — your browser will open to re-authenticate with the new credentials, completing the migration.")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Link("How to create your own client ID and secret", destination: RemoteOptionsView.googleClientIDGuideURL)
                                        .font(.caption)
                                }
                                .padding()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.orange.opacity(0.12))
                                .cornerRadius(10)
                                .padding(.bottom, 4)
                            }

                            // Re-authentication section for OAuth providers
                            if requiresOAuth {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("Authentication")
                                            .font(.title)
                                        Spacer()
                                    }

                                    Text("If you're experiencing authentication issues, you can re-authenticate with the provider.")
                                        .font(.caption)
                                        .foregroundColor(.secondary)

                                    Button {
                                        reauthenticate()
                                    } label: {
                                        HStack {
                                            Image(systemName: "arrow.triangle.2.circlepath")
                                            Text("Re-authenticate")
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                Divider()
                            }

                            ForEach($sections) { $section in
                                if let options = optionsBySection[section.sectionType], !options.isEmpty {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack {
                                            Text(section.sectionType.title ?? "").font(.title)
                                            Spacer()
                                            Button(action: {
                                                withAnimation {
                                                    section.isExpanded.toggle()
                                                }
                                            }) {
                                                Image(systemName: section.isExpanded ? "chevron.down" : "chevron.right")
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                                    .frame(width: ButtonStyleConstants.circleButtonSize, height: ButtonStyleConstants.circleButtonSize)
                                                    .contentShape(Circle())
                                            }
                                            .buttonStyle(.plain)
                                            .glassEffect(.regular, in: .circle)
                                        }

                                        if section.isExpanded {
                                            ForEach(options, id: \.name) { option in
                                                VStack(alignment: .leading, spacing: 4) {
                                                    if option.type == "bool" {
                                                        BoolOptionView(option: option, params: $params)
                                                    } else {
                                                        StringOptionView(option: option, params: $params, remoteName: remoteName, passwordFieldsWithValues: passwordFieldsWithValues)
                                                    }

                                                    // Show help text for Filen api_key field
                                                    if isFilen && option.name == "api_key" {
                                                        VStack(alignment: .leading, spacing: 2) {
                                                            Text("Get this using the Filen CLI export-api-key command")
                                                                .font(.caption)
                                                                .foregroundColor(.secondary)
                                                            Link("Download Filen CLI", destination: URL(string: "https://github.com/FilenCloudDienste/filen-cli")!)
                                                                .font(.caption)
                                                        }
                                                        .padding(.leading, 4)
                                                    }

                                                    // Google requires the user's own OAuth credentials
                                                    if isGoogleCredentialProvider && option.name == "client_id" {
                                                        RemoteOptionsView.googleCredentialHelp()
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    Divider()
                                }
                            }

                            if ClientCertificateLogic.supports(remoteType: remoteType) {
                                ClientCertificateSection(remoteType: remoteType, choice: $clientCertChoice)
                                Divider()
                            }
                        }
                        .padding()
                    }
                }
            }
            .navigationTitle("Edit Remote")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Button("Save") {
                            saveChanges()
                        }
                        .disabled(isLoading)
                    }
                }
            }
            .alert(alertTitle, isPresented: $showingAlert) {
                Button("OK") {
                    if alertTitle == "Success" {
                        dismiss()
                    }
                }
            } message: {
                Text(alertMessage)
            }
            .sheet(isPresented: $showingOneDriveSelector) {
                OneDriveDriveSelectorView(
                    remoteName: remoteName,
                    onComplete: {
                        showingOneDriveSelector = false
                        alertTitle = String(localized: "Success")
                        alertMessage = String(localized: "Successfully re-authenticated and configured OneDrive.")
                        showingAlert = true
                    },
                    onCancel: {
                        showingOneDriveSelector = false
                        // Still consider it a success since OAuth completed
                        alertTitle = String(localized: "Success")
                        alertMessage = String(localized: "Re-authentication completed.")
                        showingAlert = true
                    }
                )
                .environmentObject(rcloneManager)
            }
            #if os(iOS)
            .sheet(isPresented: $showingOAuthWebView) {
                if let url = oauthWebViewURL {
                    OAuthWebViewContainer(
                        url: url,
                        onComplete: {
                            print("🔐 WKWebView OAuth completed for SSO provider (edit)")
                            showingOAuthWebView = false
                            oauthCompletedSuccessfully = true
                        },
                        onCancel: {
                            print("🔐 WKWebView OAuth cancelled by user (edit)")
                            showingOAuthWebView = false
                            Rclone.getInstance().cancelPendingAuth()
                            Rclone.getInstance().stopAuthURLCapture()
                            isSaving = false
                            alertTitle = String(localized: "Cancelled")
                            alertMessage = String(localized: "Authentication was cancelled.")
                            showingAlert = true
                        }
                    )
                }
            }
            #endif
            .sheet(isPresented: $showingPostAuthConfig) {
                if let flow = activePostAuthFlow {
                    PostAuthConfigView(
                        remoteName: remoteName,
                        flow: flow,
                        onComplete: {
                            showingPostAuthConfig = false
                            alertTitle = String(localized: "Success")
                            alertMessage = String(localized: "Successfully re-authenticated and configured \(Provider.displayName(for: remoteType)).")
                            showingAlert = true
                        },
                        onCancel: {
                            showingPostAuthConfig = false
                            alertTitle = String(localized: "Success")
                            alertMessage = String(localized: "Re-authentication completed.")
                            showingAlert = true
                        }
                    )
                    .environmentObject(rcloneManager)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 600, minHeight: 400, idealHeight: 500, maxHeight: 600)
        #endif
        .task {
            await loadConfig()
            if expandAllSections {
                for index in sections.indices { sections[index].isExpanded = true }
            }
        }
    }

    private func loadConfig() async {
        // Load providers if not already loaded — Edit needs the unfiltered
        // `allProviders` list, populated by the same loadProviders() call.
        if rcloneManager.allProviders.isEmpty {
            rcloneManager.loadProviders()
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        do {
            let config = try await rcloneManager.getRemoteConfig(name: remoteName)
            let pwFields = passwordFieldNames
            let ownedCertKeys = Set(ClientCertificateApply.ownedKeys(remoteType: remoteType))
            await MainActor.run {
                originalParams = config
                clientCertChoice = ClientCertificateApply.initialChoice(remoteType: remoteType, config: config)
                // Convert to params dictionary for editing
                for (key, value) in config {
                    // Skip the 'type' key as it's not editable
                    if key != "type" && !ownedCertKeys.contains(key) {
                        if pwFields.contains(key) && !value.isEmpty {
                            // Password fields come back obscured from config/get.
                            // Store a sentinel so StringOptionView can distinguish
                            // "existing password" (keep unchanged) from "explicitly cleared".
                            passwordFieldsWithValues.insert(key)
                            params[key] = StringOptionView.passwordPlaceholder
                        } else {
                            params[key] = value
                        }
                    }
                }
                isLoading = false
            }
        } catch {
            await MainActor.run {
                alertTitle = String(localized: "Error")
                alertMessage = String(localized: "Failed to load configuration: \(error.localizedDescription)")
                showingAlert = true
                isLoading = false
            }
        }
    }

    /// Check if this is a Filen remote
    private var isFilen: Bool {
        remoteType.lowercased() == "filen"
    }

    /// Set of field names that are password/secret fields (from provider schema)
    private var passwordFieldNames: Set<String> {
        Set(allOptions.filter { $0.isPassword }.map { $0.name })
    }

    private func saveChanges() {
        // Google providers must carry the user's own OAuth credentials.
        if isGoogleCredentialProvider {
            if !EditRemoteLogic.googleCredentialsEntered(params) {
                alertTitle = String(localized: "Your Own Credentials Required")
                alertMessage = String(localized: "Due to a decision by Google, \(Provider.displayName(for: remoteType)) requires your own API credentials. Enter a Client ID and Client Secret (see the guide linked under the Client ID field), then re-authenticate.")
                showingAlert = true
                return
            }
        }

        isSaving = true
        oauthCompletedSuccessfully = false

        // Clear any previous auth state and start capturing in case OAuth is needed
        Rclone.getInstance().clearAuthState()
        Rclone.getInstance().startAuthURLCapture()

        let pwFields = passwordFieldNames
        let passwordSentinel = StringOptionView.passwordPlaceholder
        let plan = EditRemoteLogic.savePlan(
            params: params, originalParams: originalParams,
            passwordFields: pwFields, passwordFieldsWithValues: passwordFieldsWithValues,
            passwordSentinel: passwordSentinel)
        let updatedParams = plan.updated
        let keysToDelete = plan.deleteKeys

        // New Google credentials are only HALF the migration — a fresh token
        // must be minted under them, so a credentials change chains straight
        // into the browser re-auth after saving.
        let googleCredsChanged = isGoogleCredentialProvider
            && EditRemoteLogic.googleCredentialsChanged(params: params, originalParams: originalParams)

        // Track if config update completed
        var configUpdateCompleted = false
        let certChoice = clientCertChoice
        let certRemoteType = remoteType

        // Start config/update in background - it may trigger OAuth
        Task.detached { [rcloneManager, remoteName, isOneDrive] in
            do {
                let paramsToSave = updatedParams
                let deleteKeys = keysToDelete

                try await rcloneManager.updateRemoteConfig(name: remoteName, parameters: paramsToSave, nonInteractive: true)

                // Delete any keys the user cleared. Must happen after updateRemoteConfig so the
                // config/dump that follows the update doesn't restore the deleted keys.
                if !deleteKeys.isEmpty {
                    try await rcloneManager.deleteRemoteConfigKeys(name: remoteName, keys: deleteKeys)
                }
                try await ClientCertificateApply.apply(certChoice, remoteName: remoteName,
                                                       remoteType: certRemoteType, rcloneManager: rcloneManager)
                configUpdateCompleted = true
                print("💾 Config update completed successfully")

                await MainActor.run {
                    Rclone.getInstance().stopAuthURLCapture()

                    // Cancel auth session if one was started
                    self.authSession?.cancel()
                    self.authSession = nil

                    // For providers with post-auth config, show the config view after OAuth
                    if self.oauthCompletedSuccessfully && self.hasPostAuthFlow && !self.showingOneDriveSelector && !self.showingPostAuthConfig {
                        self.isSaving = false
                        if self.isOneDrive {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                self.showingOneDriveSelector = true
                            }
                        } else if let flow = PostAuthFlowRegistry.flow(for: self.remoteType) {
                            self.activePostAuthFlow = flow
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                self.showingPostAuthConfig = true
                            }
                        }
                    } else if googleCredsChanged {
                        // Saved new Google credentials — flag the migration
                        // as pending and chain into the browser re-auth so a
                        // fresh token is minted under them. The flag only
                        // clears when that OAuth round-trip completes.
                        SharedData.setGoogleReauthPending(self.remoteName, true)
                        self.isSaving = false
                        self.reauthenticate()
                    } else {
                        self.isSaving = false
                        self.alertTitle = String(localized: "Success")
                        self.alertMessage = String(localized: "Remote configuration updated successfully.")
                        self.showingAlert = true
                    }
                }
            } catch {
                print("💾 Config update error: \(error)")
                await MainActor.run {
                    // Cancel auth session on error
                    self.authSession?.cancel()
                    self.authSession = nil
                    Rclone.getInstance().stopAuthURLCapture()

                    // For OneDrive, if we've shown the selector, don't show error
                    if isOneDrive && self.showingOneDriveSelector {
                        return
                    }

                    self.isSaving = false
                    if !error.localizedDescription.contains("cancelled") {
                        self.alertTitle = String(localized: "Error")
                        self.alertMessage = String(localized: "Failed to save configuration: \(error.localizedDescription)")
                        self.showingAlert = true
                    }
                }
            }
        }

        #if os(iOS)
        // Poll for auth URL in case OAuth is triggered by the config update
        var pollCount = 0
        var authSessionStarted = false
        var lastAuthURL = ""

        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
            pollCount += 1

            // If config update completed without OAuth, stop polling
            if configUpdateCompleted {
                timer.invalidate()
                if self.authSession != nil {
                    self.oauthCompletedSuccessfully = true
                    self.authSession?.cancel()
                }
                return
            }

            let authURL = Rclone.getInstance().authState

            // If auth session is active and auth URL cleared, OAuth is complete
            if authSessionStarted && !lastAuthURL.isEmpty && authURL.isEmpty {
                print("💾 OAuth completed during save - auth URL cleared")
                timer.invalidate()
                self.oauthCompletedSuccessfully = true

                if self.isOneDrive && !self.showingOneDriveSelector {
                    self.isSaving = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.showingOneDriveSelector = true
                    }
                }

                self.authSession?.cancel()
                return
            }

            lastAuthURL = authURL

            // Start auth session if we have a URL (OAuth was triggered)
            if !authURL.isEmpty && self.authSession == nil && !authSessionStarted {
                guard let url = URL(string: authURL) else {
                    print("💾 Invalid auth URL: \(authURL)")
                    return
                }

                authSessionStarted = true

                // For SSO-prone providers, use WKWebView
                if Self.ssoProneProviders.contains(self.remoteType.lowercased()) {
                    print("💾 SSO-prone provider - using WKWebView for OAuth during save: \(url)")
                    self.oauthWebViewURL = url
                    self.showingOAuthWebView = true
                    return
                }

                print("💾 OAuth triggered during save, opening auth URL: \(url)")

                let session = ASWebAuthenticationSession(
                    url: url,
                    callbackURLScheme: nil
                ) { callbackURL, error in
                    let wasSuccessful = self.oauthCompletedSuccessfully
                    self.authSession = nil

                    if let error = error {
                        if wasSuccessful {
                            print("💾 Auth session closed after successful OAuth")
                            if self.isOneDrive && !self.showingOneDriveSelector {
                                DispatchQueue.main.async {
                                    self.isSaving = false
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                        self.showingOneDriveSelector = true
                                    }
                                }
                            }
                            return
                        }

                        if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                            print("💾 User cancelled OAuth during save")
                            Rclone.getInstance().cancelPendingAuth()
                            DispatchQueue.main.async {
                                self.isSaving = false
                                self.alertTitle = String(localized: "Cancelled")
                                self.alertMessage = String(localized: "Authentication was cancelled. Changes were not saved.")
                                self.showingAlert = true
                            }
                        } else {
                            print("💾 OAuth error during save: \(error.localizedDescription)")
                            DispatchQueue.main.async {
                                self.isSaving = false
                            }
                        }
                        return
                    }

                    print("💾 OAuth completed via callback URL during save")
                    if self.isOneDrive && !self.showingOneDriveSelector {
                        DispatchQueue.main.async {
                            self.isSaving = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                self.showingOneDriveSelector = true
                            }
                        }
                    }
                }

                session.presentationContextProvider = self.authCoordinator
                session.prefersEphemeralWebBrowserSession = false

                self.authSession = session
                session.start()
            }

            // Timeout after 60 seconds (longer for normal saves)
            if pollCount >= 300 {
                timer.invalidate()
                Rclone.getInstance().stopAuthURLCapture()
                // Don't show timeout if config update is still running - it may just be slow
                if !configUpdateCompleted && self.authSession == nil {
                    // No OAuth was triggered and still waiting - let it continue
                    return
                }
                if self.authSession != nil {
                    self.authSession?.cancel()
                    self.isSaving = false
                    self.alertTitle = String(localized: "Timeout")
                    self.alertMessage = String(localized: "Authentication timed out. Please try again.")
                    self.showingAlert = true
                }
            }
        }
        #else
        // macOS: Similar polling but using ASWebAuthenticationSession
        var pollCount = 0
        var authSessionStarted = false
        var lastAuthURL = ""

        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
            pollCount += 1

            if configUpdateCompleted {
                timer.invalidate()
                if self.authSession != nil {
                    self.oauthCompletedSuccessfully = true
                    self.authSession?.cancel()
                }
                return
            }

            let authURL = Rclone.getInstance().authState

            if authSessionStarted && !lastAuthURL.isEmpty && authURL.isEmpty {
                print("💾 macOS OAuth completed during save")
                timer.invalidate()
                self.oauthCompletedSuccessfully = true

                if self.isOneDrive && !self.showingOneDriveSelector {
                    self.isSaving = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.showingOneDriveSelector = true
                    }
                }

                self.authSession?.cancel()
                return
            }

            lastAuthURL = authURL

            if !authURL.isEmpty && self.authSession == nil && !authSessionStarted {
                guard let url = URL(string: authURL) else {
                    print("💾 Invalid auth URL: \(authURL)")
                    return
                }

                authSessionStarted = true

                // For SSO-prone providers, use WKWebView on macOS too
                if Self.ssoProneProviders.contains(self.remoteType.lowercased()) {
                    print("💾 macOS SSO-prone provider - using WKWebView for OAuth during save: \(url)")
                    self.oauthWebViewURL = url
                    self.showingOAuthWebView = true
                    return
                }

                print("💾 macOS OAuth triggered during save: \(url)")

                let session = ASWebAuthenticationSession(
                    url: url,
                    callbackURLScheme: nil
                ) { callbackURL, error in
                    let wasSuccessful = self.oauthCompletedSuccessfully
                    self.authSession = nil

                    if let error = error {
                        if wasSuccessful {
                            print("💾 macOS auth session closed after successful OAuth")
                            if self.isOneDrive && !self.showingOneDriveSelector {
                                DispatchQueue.main.async {
                                    self.isSaving = false
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                        self.showingOneDriveSelector = true
                                    }
                                }
                            }
                            return
                        }

                        if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                            print("💾 macOS user cancelled OAuth during save")
                            Rclone.getInstance().cancelPendingAuth()
                            DispatchQueue.main.async {
                                self.isSaving = false
                                self.alertTitle = String(localized: "Cancelled")
                                self.alertMessage = String(localized: "Authentication was cancelled. Changes were not saved.")
                                self.showingAlert = true
                            }
                        } else {
                            print("💾 macOS OAuth error during save: \(error.localizedDescription)")
                            DispatchQueue.main.async {
                                self.isSaving = false
                            }
                        }
                        return
                    }

                    print("💾 macOS OAuth completed via callback URL during save")
                    if self.isOneDrive && !self.showingOneDriveSelector {
                        DispatchQueue.main.async {
                            self.isSaving = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                self.showingOneDriveSelector = true
                            }
                        }
                    }
                }

                session.presentationContextProvider = self.authCoordinator
                session.prefersEphemeralWebBrowserSession = false

                self.authSession = session
                session.start()
            }

            if pollCount >= 300 {
                timer.invalidate()
                Rclone.getInstance().stopAuthURLCapture()
                if !configUpdateCompleted && self.authSession == nil {
                    return
                }
                if self.authSession != nil {
                    self.authSession?.cancel()
                    self.isSaving = false
                    self.alertTitle = String(localized: "Timeout")
                    self.alertMessage = String(localized: "Authentication timed out. Please try again.")
                    self.showingAlert = true
                }
            }
        }
        #endif
    }

    private func reauthenticate() {
        #if os(iOS)
        // Prevent multiple simultaneous auth attempts
        guard !isSaving else {
            print("🔐 Already authenticating, ignoring tap")
            return
        }

        isSaving = true
        oauthCompletedSuccessfully = false

        // Clear any previous auth state
        Rclone.getInstance().clearAuthState()
        Rclone.getInstance().startAuthURLCapture()
        print("🔐 Starting OAuth re-auth flow")

        // Track if config update completed
        var configUpdateCompleted = false

        // The form params round-trip EVERY loaded config key — including the
        // OLD token. Passing that to config/update would restore the token we
        // delete below and rclone would skip OAuth again (the original
        // "says success, never opens the browser" bug).
        var authParams = params
        authParams.removeValue(forKey: "token")

        // Start config/update in background - it starts rclone's auth server and blocks waiting for OAuth
        Task.detached { [rcloneManager, remoteName, authParams, isOneDrive] in
            do {
                // Force a FRESH OAuth grant: with the old token still in the
                // config, rclone treats it as valid and config/update finishes
                // "successfully" without ever opening the browser — which left
                // Google remotes carrying new client credentials but still
                // riding a token minted by the OLD client. Re-authenticate
                // must mean re-authenticate.
                try await rcloneManager.deleteRemoteConfigKeys(name: remoteName, keys: ["token"])
                try await rcloneManager.updateRemoteConfig(name: remoteName, parameters: authParams, nonInteractive: true)
                configUpdateCompleted = true
                print("🔐 Config update completed successfully")

                await MainActor.run {
                    Rclone.getInstance().stopAuthURLCapture()

                    // Cancel auth session
                    self.authSession?.cancel()
                    self.authSession = nil

                    self.markReauthCompleted()

                    // For providers with post-auth config, show the config view
                    if self.hasPostAuthFlow && !self.showingOneDriveSelector && !self.showingPostAuthConfig {
                        self.isSaving = false
                        if isOneDrive {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                self.showingOneDriveSelector = true
                            }
                        } else if let flow = PostAuthFlowRegistry.flow(for: self.remoteType) {
                            self.activePostAuthFlow = flow
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                self.showingPostAuthConfig = true
                            }
                        }
                    } else if !self.hasPostAuthFlow {
                        self.isSaving = false
                        self.alertTitle = String(localized: "Success")
                        self.alertMessage = String(localized: "Successfully re-authenticated.")
                        self.showingAlert = true
                    }
                }
            } catch {
                print("🔐 Config update error: \(error)")
                await MainActor.run {
                    // Cancel auth session on error
                    self.authSession?.cancel()
                    self.authSession = nil

                    // If we've already shown a post-auth config, don't show error
                    // (config update timing out after OAuth is expected)
                    if (isOneDrive && self.showingOneDriveSelector) || self.showingPostAuthConfig {
                        return
                    }

                    self.isSaving = false
                    if !error.localizedDescription.contains("cancelled") {
                        self.alertTitle = String(localized: "Error")
                        self.alertMessage = String(localized: "Re-authentication failed: \(error.localizedDescription)")
                        self.showingAlert = true
                    }
                }
            }
        }

        // Poll for auth URL and OAuth completion
        var pollCount = 0
        var authSessionStarted = false
        var lastAuthURL = ""

        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
            pollCount += 1

            // If config update completed, stop polling
            if configUpdateCompleted {
                timer.invalidate()
                if self.authSession != nil {
                    self.oauthCompletedSuccessfully = true
                    self.authSession?.cancel()
                }
                return
            }

            let authURL = Rclone.getInstance().authState

            // If auth session is active and auth URL cleared, OAuth is complete
            if authSessionStarted && !lastAuthURL.isEmpty && authURL.isEmpty {
                print("🔐 OAuth completed - auth URL cleared, closing session")
                self.markReauthCompleted()
                timer.invalidate()
                self.oauthCompletedSuccessfully = true

                // For providers with post-auth config, show the config view
                if self.hasPostAuthFlow && !self.showingOneDriveSelector && !self.showingPostAuthConfig {
                    self.isSaving = false
                    if self.isOneDrive {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            self.showingOneDriveSelector = true
                        }
                    } else if let flow = PostAuthFlowRegistry.flow(for: self.remoteType) {
                        self.activePostAuthFlow = flow
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            self.showingPostAuthConfig = true
                        }
                    }
                }

                self.authSession?.cancel()
                return
            }

            lastAuthURL = authURL

            // Start auth session if we have a URL and haven't started yet
            if !authURL.isEmpty && self.authSession == nil && !authSessionStarted {
                guard let url = URL(string: authURL) else {
                    print("🔐 Invalid auth URL: \(authURL)")
                    return
                }

                authSessionStarted = true

                // For SSO-prone providers, use WKWebView to handle multi-domain redirects
                if Self.ssoProneProviders.contains(self.remoteType.lowercased()) {
                    print("🔐 SSO-prone provider '\(self.remoteType)' - using WKWebView for re-auth: \(url)")
                    self.oauthWebViewURL = url
                    self.showingOAuthWebView = true
                    // Keep polling - authState clearing will handle the rest
                } else {
                    print("🔐 Opening auth URL with ASWebAuthenticationSession: \(url)")
                }

                guard !Self.ssoProneProviders.contains(self.remoteType.lowercased()) else {
                    // Don't create ASWebAuthenticationSession for SSO providers
                    return
                }

                let session = ASWebAuthenticationSession(
                    url: url,
                    callbackURLScheme: nil
                ) { callbackURL, error in
                    let wasSuccessful = self.oauthCompletedSuccessfully
                    self.authSession = nil

                    if let error = error {
                        // Check if this was a programmatic cancel after successful OAuth
                        if wasSuccessful {
                            print("🔐 Auth session closed after successful OAuth")
                            if self.isOneDrive && !self.showingOneDriveSelector {
                                DispatchQueue.main.async {
                                    self.isSaving = false
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                        self.showingOneDriveSelector = true
                                    }
                                }
                            }
                            return
                        }

                        // User cancelled
                        if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                            print("🔐 User cancelled OAuth")
                            Rclone.getInstance().cancelPendingAuth()
                            DispatchQueue.main.async {
                                self.isSaving = false
                                self.alertTitle = String(localized: "Cancelled")
                                self.alertMessage = String(localized: "Authentication was cancelled.")
                                self.showingAlert = true
                            }
                        } else {
                            print("🔐 OAuth error: \(error.localizedDescription)")
                            DispatchQueue.main.async {
                                self.isSaving = false
                            }
                        }
                        return
                    }

                    // OAuth completed via callback URL
                    print("🔐 OAuth completed via callback URL")
                    if self.isOneDrive && !self.showingOneDriveSelector {
                        DispatchQueue.main.async {
                            self.isSaving = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                self.showingOneDriveSelector = true
                            }
                        }
                    }
                }

                session.presentationContextProvider = self.authCoordinator
                session.prefersEphemeralWebBrowserSession = false

                self.authSession = session
                session.start()
            }

            // Timeout after 30 seconds
            // OAuth consent legitimately takes minutes (account picker,
            // unverified-app interstitials) — 5-minute budget, not 30s.
            if pollCount >= 1500 {
                timer.invalidate()
                Rclone.getInstance().stopAuthURLCapture()
                Rclone.getInstance().cancelPendingAuth()
                if self.authSession != nil {
                    self.authSession?.cancel()
                }
                self.isSaving = false
                self.alertTitle = String(localized: "Timeout")
                self.alertMessage = String(localized: "Authentication timed out. Please try again.")
                self.showingAlert = true
            }
        }
        #else
        // macOS uses system browser for re-authentication
        reauthenticateMacOS()
        #endif
    }

    private func reauthenticateMacOS() {
        #if os(macOS)
        // macOS: Use the same ASWebAuthenticationSession pattern as iOS
        isSaving = true
        oauthCompletedSuccessfully = false

        // Clear any previous auth state
        Rclone.getInstance().clearAuthState()
        Rclone.getInstance().startAuthURLCapture()
        print("🔐 Starting macOS OAuth re-auth flow")

        // Track if config update completed
        var configUpdateCompleted = false

        // Same token-stripping as the iOS variant — see reauthenticate().
        var authParams = params
        authParams.removeValue(forKey: "token")

        // Start config/update in background
        Task.detached { [rcloneManager, remoteName, authParams, isOneDrive] in
            do {
                // See the iOS variant: the stale token must be cleared or
                // rclone skips OAuth entirely and reports success without
                // opening the browser.
                try await rcloneManager.deleteRemoteConfigKeys(name: remoteName, keys: ["token"])
                try await rcloneManager.updateRemoteConfig(name: remoteName, parameters: authParams, nonInteractive: true)
                configUpdateCompleted = true
                print("🔐 macOS config update completed successfully")

                await MainActor.run {
                    Rclone.getInstance().stopAuthURLCapture()

                    self.authSession?.cancel()
                    self.authSession = nil

                    self.markReauthCompleted()

                    if isOneDrive && !self.showingOneDriveSelector {
                        self.isSaving = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            self.showingOneDriveSelector = true
                        }
                    } else if !isOneDrive {
                        self.isSaving = false
                        self.alertTitle = String(localized: "Success")
                        self.alertMessage = String(localized: "Successfully re-authenticated.")
                        self.showingAlert = true
                    }
                }
            } catch {
                print("🔐 macOS config update error: \(error)")
                await MainActor.run {
                    self.authSession?.cancel()
                    self.authSession = nil

                    if isOneDrive && self.showingOneDriveSelector {
                        return
                    }

                    self.isSaving = false
                    if !error.localizedDescription.contains("cancelled") {
                        self.alertTitle = String(localized: "Error")
                        self.alertMessage = String(localized: "Re-authentication failed: \(error.localizedDescription)")
                        self.showingAlert = true
                    }
                }
            }
        }

        // Poll for auth URL and OAuth completion
        var pollCount = 0
        var authSessionStarted = false
        var lastAuthURL = ""

        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
            pollCount += 1

            if configUpdateCompleted {
                timer.invalidate()
                if self.authSession != nil {
                    self.oauthCompletedSuccessfully = true
                    self.authSession?.cancel()
                }
                return
            }

            let authURL = Rclone.getInstance().authState

            if authSessionStarted && !lastAuthURL.isEmpty && authURL.isEmpty {
                print("🔐 macOS OAuth completed - auth URL cleared")
                self.markReauthCompleted()
                timer.invalidate()
                self.oauthCompletedSuccessfully = true

                if self.isOneDrive && !self.showingOneDriveSelector {
                    self.isSaving = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.showingOneDriveSelector = true
                    }
                }

                self.authSession?.cancel()
                return
            }

            lastAuthURL = authURL

            if !authURL.isEmpty && self.authSession == nil && !authSessionStarted {
                guard let url = URL(string: authURL) else {
                    print("🔐 Invalid auth URL: \(authURL)")
                    return
                }

                authSessionStarted = true

                // SSO-prone providers use WKWebView
                if Self.ssoProneProviders.contains(self.remoteType.lowercased()) {
                    print("🔐 macOS SSO-prone provider - using WKWebView for re-auth: \(url)")
                    self.oauthWebViewURL = url
                    self.showingOAuthWebView = true
                    return
                }

                // Open the DEFAULT browser. ASWebAuthenticationSession needs a
                // presentation anchor, which is unreliable from a menu-bar
                // (accessory-policy) app — it can silently fail to present,
                // leaving re-auth appearing to do nothing. Completion is
                // detected by rclone's authState clearing (its local callback
                // server handles the redirect), so no session wrapper is
                // needed — and OAuth belongs in the system browser anyway.
                print("🔐 macOS opening auth URL in default browser: \(url)")
                NSWorkspace.shared.open(url)
            }

            // OAuth consent legitimately takes minutes (account picker,
            // unverified-app interstitials) — 5-minute budget, not 30s.
            if pollCount >= 1500 {
                timer.invalidate()
                Rclone.getInstance().stopAuthURLCapture()
                Rclone.getInstance().cancelPendingAuth()
                if self.authSession != nil {
                    self.authSession?.cancel()
                }
                self.isSaving = false
                self.alertTitle = String(localized: "Timeout")
                self.alertMessage = String(localized: "Authentication timed out. Please try again.")
                self.showingAlert = true
            }
        }
        #endif
    }
}

#Preview {
    EditRemoteView(remoteName: "GoogleDrive", remoteType: "drive")
}

