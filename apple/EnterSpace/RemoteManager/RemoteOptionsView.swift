//
//  RemoteOptionsView.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import SwiftUI
import Rclone
import AuthenticationServices

/// Coordinator for ASWebAuthenticationSession that provides the presentation anchor
class AuthSessionCoordinator: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(iOS)
        // Get the key window from the connected scenes
        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first(where: { $0.isKeyWindow }) {
            return window
        }
        // Fallback: get any window from the first scene
        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first {
            return window
        }
        // Last resort: create window from the scene
        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            return UIWindow(windowScene: windowScene)
        }
        fatalError("No window scene available for authentication")
        #else
        return NSApplication.shared.keyWindow ?? NSWindow()
        #endif
    }
}

struct RemoteOptionsView: View {
    let chosenName: String
    let providerName: String
    let allOptions: [ProviderOptions]
    @EnvironmentObject private var rcloneManager: RcloneManager
    @State private var params: [String: Any] = [:]
    /// Client-certificate (mTLS) selection, written to the config right after the remote is created.
    @State private var clientCertChoice: ClientCertificateChoice = .none
    @State private var showingAlert = false
    @State private var alertMessage = ""
    @State private var showingOneDriveSelector = false
    @State private var showingPostAuthConfig = false
    @State private var activePostAuthFlow: PostAuthConfigFlow? = nil
    @State private var createdRemoteName: String = ""
    @State private var oneDriveFlowHandled = false
    @State private var postAuthFlowHandled = false
    @State private var authSession: ASWebAuthenticationSession? = nil
    @State private var oauthCompletedSuccessfully = false  // Track if we're cancelling due to success
    @State private var authPollTimer: Timer? = nil
    @State private var showingOAuthWebView = false
    @State private var oauthWebViewURL: URL? = nil
    /// Which of a preset's hosts to connect to (pCloud: US or EU gateway).
    @State private var presetHostChoiceID: String = ""
    private let authCoordinator = AuthSessionCoordinator()

    /// Set when `providerName` is one of the app's presets rather than an
    /// rclone type: the form hides the prefilled options and Next creates a
    /// remote of the preset's base backend.
    private var preset: RemotePreset? { RemotePreset.preset(for: providerName) }
    public var dismiss: DismissAction
    /// Opens the Optional and Advanced sections too (they start collapsed).
    /// Lets a hosted test render every option row without tapping.
    var expandAllSections = false
#if os(macOS)
    // In the add-remote WINDOW, the plain `dismiss` action only pops the
    // navigation stack — the window itself stayed open after the post-auth
    // flow finished. Close the hosting window explicitly instead.
    @Environment(\.dismissWindow) private var dismissWindow
#endif

    /// Providers known to use SSO (Okta, SAML, etc.) that break ASWebAuthenticationSession
    /// due to multi-domain redirect chains. These use WKWebView-based OAuth instead.
    private static let ssoProneProviders: Set<String> = ["box"]

    private var uniqueOptions: [ProviderOptions] {
        // Filter out hidden options first (the schema's, then the preset's)
        let presetHidden = preset?.hiddenOptions ?? []
        let visibleOptions = allOptions.filter { $0.hide == 0 && !presetHidden.contains($0.name) }

        // Group by name, preferring options where optionRequired is true
        var optionsByName: [String: ProviderOptions] = [:]
        for option in visibleOptions {
            if let existing = optionsByName[option.name] {
                // Keep the one with optionRequired = true, or keep existing if neither is required
                if option.optionRequired && !existing.optionRequired {
                    optionsByName[option.name] = option
                }
            } else {
                optionsByName[option.name] = option
            }
        }

        // Preserve original order based on first appearance
        var seen = Set<String>()
        return visibleOptions.compactMap { option in
            if seen.contains(option.name) {
                return nil
            }
            seen.insert(option.name)
            return optionsByName[option.name]
        }
    }

    private var optionsBySection: [SectionType: [ProviderOptions]] {
        var sections: [SectionType: [ProviderOptions]] = [:]
        let forced = forcedRequiredOptionNames
        sections[.required] = uniqueOptions.filter { $0.optionRequired || forced.contains($0.name) }
        sections[.optional] = uniqueOptions.filter { !$0.advanced && !$0.optionRequired && !forced.contains($0.name) }
        sections[.advanced] = uniqueOptions.filter { $0.advanced && !$0.optionRequired && !forced.contains($0.name) }
        return sections
    }

    /// Google discontinued shared OAuth-client access for Drive/Photos API
    /// scopes, so these providers must be configured with the user's OWN
    /// client credentials or authentication will be disrupted. rclone's
    /// provider schema still marks client_id/client_secret as advanced
    /// optionals — override them into the Required section for Google.
    static func googleRequiresOwnCredentials(_ providerType: String) -> Bool {
        ["drive", "google photos", "googlephotos"].contains(providerType.lowercased())
    }
    /// Google needs both a client ID and a client secret (whitespace-only is empty).
    static func googleCredentialsMissing(_ params: [String: Any]) -> Bool {
        let clientId = ((params["client_id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let clientSecret = ((params["client_secret"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        return clientId.isEmpty || clientSecret.isEmpty
    }
    static let googleCredentialFields: Set<String> = ["client_id", "client_secret"]
    static let googleClientIDGuideURL = URL(string: "https://rclone.org/drive/#making-your-own-client-id")!

    private var forcedRequiredOptionNames: Set<String> {
        var forced: Set<String> = Self.googleRequiresOwnCredentials(providerName) ? Self.googleCredentialFields : []
        if let preset { forced.formUnion(preset.requiredOptions) }
        return forced
    }

    /// The host picker a preset with several gateways shows above its fields.
    @ViewBuilder
    private func presetHeader(_ preset: RemotePreset) -> some View {
        if preset.hostChoices.count > 1 {
            VStack(alignment: .leading, spacing: 8) {
                Text("Account region").font(.title)
                Picker("Account region", selection: $presetHostChoiceID) {
                    ForEach(preset.hostChoices) { choice in
                        Text(choice.title).tag(choice.id)
                    }
                }
                .labelsHidden()
                #if os(macOS)
                .pickerStyle(.radioGroup)
                #else
                .pickerStyle(.segmented)
                #endif
                Text("Choose the region your pCloud account was created in; a login on the other gateway is refused.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
        }
    }

    /// What the person should know before connecting (reach, first-login
    /// approval, in-place edits), under the form.
    private func presetFooter(_ preset: RemotePreset) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(preset.footer.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 4)
    }

    /// Explanation + guide link rendered under Google's credential fields.
    /// The Link opens in the user's DEFAULT browser (never the in-app one).
    @ViewBuilder
    static func googleCredentialHelp() -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Due to a decision by Google, access to Google Drive and Google Photos requires supplying your own API credentials to avoid any disruptions.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("How to create your own client ID and secret", destination: googleClientIDGuideURL)
                .font(.caption)
        }
        .padding(.leading, 4)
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
        ExpandableSection(
            sectionType: .required,
            isExpanded: true
        ),
        ExpandableSection(
            sectionType: .optional,
            isExpanded: false
        ),
        ExpandableSection(
            sectionType: .advanced,
            isExpanded: false
        )
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let preset { presetHeader(preset) }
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
                                                StringOptionView(option: option, params: $params)
                                            }

                                            // Show help text for Filen api_key field
                                            if providerName == "filen" && option.name == "api_key" {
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
                                            if Self.googleRequiresOwnCredentials(providerName) && option.name == "client_id" {
                                                Self.googleCredentialHelp()
                                            }

                                            // A preset's one-line hint under a field it kept
                                            if let hint = preset?.fieldHelp[option.name] {
                                                Text(hint)
                                                    .font(.caption)
                                                    .foregroundColor(.secondary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                                    .padding(.leading, 4)
                                            }
                                        }
                                    }
                                }
                            }
                            Divider()
                        }
                    }
                    if preset == nil && ClientCertificateLogic.supports(remoteType: providerName) {
                        Divider()
                        ClientCertificateSection(remoteType: providerName, choice: $clientCertChoice)
                    }
                    if let preset { presetFooter(preset) }
                }
                .padding()
            }
            .navigationTitle("Configure \(chosenName)")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Next") {
                        // Google providers must carry the user's own OAuth
                        // credentials — block creation without them.
                        if Self.googleRequiresOwnCredentials(providerName) {
                            if Self.googleCredentialsMissing(params) {
                                alertMessage = String(localized: "Google requires your own API credentials for \(Provider.displayName(for: providerName)). Enter a Client ID and Client Secret — see the linked guide under the Client ID field for a walkthrough.")
                                showingAlert = true
                                return
                            }
                        }

                        // A preset's required fields must be filled before anything
                        // reaches rclone (an empty pCloud email is a refused login,
                        // not a schema error).
                        if let preset, !preset.missingRequired(in: params).isEmpty {
                            alertMessage = String(localized: "Enter your pCloud email and password.")
                            showingAlert = true
                            return
                        }

                        // Reset the post-auth gating for every attempt. These are
                        // @State and persist across taps on the SAME view instance,
                        // so a first attempt that failed (or that the user backed
                        // out of) would otherwise leave them `true` and suppress the
                        // post-auth prompt on every subsequent try — the reported
                        // "I only ever see the extra config the first time" bug.
                        postAuthFlowHandled = false
                        oneDriveFlowHandled = false

                        // Check if this provider needs to skip rclone's interactive config/create
                        // (e.g. Jottacloud blocks on stdin waiting for a personal login token)
                        if let flow = PostAuthFlowRegistry.flow(for: providerName),
                           flow.skipInteractiveCreate {
                            // Create a bare remote entry directly, then show the config flow
                            Task {
                                do {
                                    try await rcloneManager.createRemoteDirect(
                                        name: chosenName,
                                        type: providerName,
                                        parameters: params
                                    )
                                    await MainActor.run {
                                        postAuthFlowHandled = true
                                        createdRemoteName = chosenName
                                        activePostAuthFlow = flow
                                        showingPostAuthConfig = true
                                    }
                                } catch {
                                    await MainActor.run {
                                        alertMessage = error.localizedDescription
                                        showingAlert = true
                                    }
                                }
                            }
                            return
                        }

                        // Shut down any in-progress OAuth session before starting a new one
                        authPollTimer?.invalidate()
                        authPollTimer = nil
                        authSession?.cancel()
                        authSession = nil
                        Rclone.getInstance().cancelPendingAuth()
                        Rclone.getInstance().stopAuthURLCapture()

                        // Clear any previous auth state
                        Rclone.getInstance().clearAuthState()
                        Rclone.getInstance().startAuthURLCapture()

                        // Track if remote creation completed (for dismissing auth session)
                        var remoteCreationCompleted = false

                        // Capture params on main actor before entering detached task.
                        // A preset resolves to its base backend here: the remote
                        // rclone creates is an ordinary one of that type.
                        let capturedParams: [String: Any]
                        let createType: String
                        if let preset {
                            let resolved = preset.resolve(params: params, hostChoiceID: presetHostChoiceID)
                            createType = resolved.type
                            capturedParams = resolved.parameters
                        } else {
                            createType = providerName
                            capturedParams = params
                        }

                        // Start remote creation in background (may trigger OAuth)
                        let certChoice = clientCertChoice
                        Task.detached { [providerName] in
                            do {
                                let paramsToSave = capturedParams

                                try await rcloneManager.createRemote(name: chosenName, type: createType, parameters: paramsToSave)
                                remoteCreationCompleted = true
                                try await ClientCertificateApply.apply(certChoice, remoteName: chosenName,
                                                                       remoteType: createType, rcloneManager: rcloneManager)

                                // Index the new source's file names right away
                                // (names-first crawl; the encrypted/private
                                // gates still apply inside the manager).
                                await MainActor.run {
                                    SpotlightIndexManager.shared.remoteWasAdded(chosenName)
                                }

                                await MainActor.run {
                                    Rclone.getInstance().stopAuthURLCapture()

                                    // Cancel any active auth session
                                    authSession?.cancel()
                                    authSession = nil

                                    // Check if provider needs post-auth configuration
                                    // Skip if OAuth completion already handled this
                                    if let flow = PostAuthFlowRegistry.flow(for: providerName),
                                       !postAuthFlowHandled {
                                        postAuthFlowHandled = true
                                        oneDriveFlowHandled = true  // Keep legacy flag in sync
                                        createdRemoteName = chosenName
                                        activePostAuthFlow = flow
                                        // Small delay to let OAuth sheet dismiss before showing config
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                            showingPostAuthConfig = true
                                        }
                                    } else if !PostAuthFlowRegistry.needsPostAuthConfig(providerName) {
                                        dismiss()
                                    }
                                }
                            } catch {
                                await MainActor.run {
                                    // Cancel any active auth session on error
                                    authSession?.cancel()
                                    authSession = nil

                                    // For OneDrive, if OAuth completed and we've shown the selector,
                                    // don't show an error - config/create timing out is expected
                                    if providerName == "onedrive" && oneDriveFlowHandled {
                                        return
                                    }
                                    alertMessage = error.localizedDescription
                                    showingAlert = true
                                }
                            }
                        }

                        // Reset OAuth success flag
                        oauthCompletedSuccessfully = false

                        // Poll for auth URL and OAuth completion
                        var pollCount = 0
                        var authSessionStarted = false
                        var lastAuthURL = ""

                        authPollTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
                            pollCount += 1

                            // If remote creation completed, stop polling and close auth session
                            if remoteCreationCompleted {
                                timer.invalidate()
                                if authSession != nil {
                                    oauthCompletedSuccessfully = true
                                    authSession?.cancel()
                                }
                                return
                            }

                            // Check for auth URL
                            let authURL = Rclone.getInstance().authState

                            // If auth session is active and auth URL cleared, OAuth is complete
                            if authSessionStarted && !lastAuthURL.isEmpty && authURL.isEmpty {
                                print("🔐 OAuth completed - auth URL cleared, closing session")
                                timer.invalidate()
                                oauthCompletedSuccessfully = true

                                // For providers with post-auth config, show the config view
                                // Don't rely on the completion handler since @State updates may not propagate in time
                                if let flow = PostAuthFlowRegistry.flow(for: providerName),
                                   !postAuthFlowHandled {
                                    postAuthFlowHandled = true
                                    oneDriveFlowHandled = true
                                    createdRemoteName = chosenName
                                    activePostAuthFlow = flow
                                    // Show config after a brief delay to let the auth session dismiss
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                        showingPostAuthConfig = true
                                    }
                                }

                                authSession?.cancel()
                                return
                            }

                            lastAuthURL = authURL

                            // Start auth session if we have a URL and haven't started yet
                            if !authURL.isEmpty && authSession == nil && !authSessionStarted {
                                guard let url = URL(string: authURL) else {
                                    print("🔐 Invalid auth URL: \(authURL)")
                                    return
                                }

                                #if os(iOS)
                                authSessionStarted = true

                                // For SSO-prone providers (Box+Okta, etc.), use WKWebView instead
                                // of ASWebAuthenticationSession. ASWebAuthenticationSession with
                                // callbackURLScheme:nil fails on multi-domain SSO redirect chains
                                // (Box -> Okta -> Box -> localhost) because it can't auto-complete
                                // on HTTP redirects and may report false cancellations.
                                if Self.ssoProneProviders.contains(providerName.lowercased()) {
                                    print("🔐 SSO-prone provider '\(providerName)' - using WKWebView for OAuth: \(url)")
                                    oauthWebViewURL = url
                                    showingOAuthWebView = true
                                    // The WKWebView detects the localhost callback with code param
                                    // and calls onCodeReceived. We keep polling authState to detect
                                    // when rclone completes the token exchange.
                                } else {
                                    print("🔐 Opening auth URL with ASWebAuthenticationSession: \(url)")

                                    // Use ASWebAuthenticationSession - the proper iOS authentication flow
                                    let session = ASWebAuthenticationSession(
                                        url: url,
                                        callbackURLScheme: nil
                                    ) { callbackURL, error in
                                        let wasSuccessful = oauthCompletedSuccessfully
                                        authSession = nil

                                        if let error = error {
                                            // Check if this was a programmatic cancel after successful OAuth
                                            if wasSuccessful {
                                                print("🔐 Auth session closed after successful OAuth")
                                                // For providers with post-auth config, show the config view
                                                if let flow = PostAuthFlowRegistry.flow(for: providerName),
                                                   !postAuthFlowHandled {
                                                    DispatchQueue.main.async {
                                                        postAuthFlowHandled = true
                                                        oneDriveFlowHandled = true
                                                        createdRemoteName = chosenName
                                                        activePostAuthFlow = flow
                                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                                            showingPostAuthConfig = true
                                                        }
                                                    }
                                                }
                                                return
                                            }

                                            // User cancelled or error occurred (includes denying 127.0.0.1 prompt)
                                            if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                                                print("🔐 User cancelled OAuth (or denied localhost access)")
                                                // Shut down the rclone OAuth server so it doesn't sit waiting
                                                Rclone.getInstance().cancelPendingAuth()
                                                Rclone.getInstance().stopAuthURLCapture()
                                                timer.invalidate()
                                                authPollTimer?.invalidate()
                                                authPollTimer = nil
                                                DispatchQueue.main.async {
                                                    alertMessage = String(localized: "Authentication was cancelled")
                                                    showingAlert = true
                                                }
                                            } else {
                                                print("🔐 OAuth error: \(error.localizedDescription)")
                                                Rclone.getInstance().cancelPendingAuth()
                                                Rclone.getInstance().stopAuthURLCapture()
                                                timer.invalidate()
                                                authPollTimer?.invalidate()
                                                authPollTimer = nil
                                            }
                                            return
                                        }

                                        // OAuth completed via callback URL (shouldn't happen with localhost)
                                        print("🔐 OAuth completed via callback URL")
                                        if let flow = PostAuthFlowRegistry.flow(for: providerName),
                                           !postAuthFlowHandled {
                                            DispatchQueue.main.async {
                                                postAuthFlowHandled = true
                                                oneDriveFlowHandled = true
                                                createdRemoteName = chosenName
                                                activePostAuthFlow = flow
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                                    showingPostAuthConfig = true
                                                }
                                            }
                                        }
                                    }

                                    session.presentationContextProvider = authCoordinator
                                    session.prefersEphemeralWebBrowserSession = false

                                    authSession = session
                                    session.start()
                                }
                                #else
                                // On macOS, rclone's Go code opens the browser directly
                                print("🔐 macOS: rclone will open browser for auth URL: \(url)")
                                authSessionStarted = true
                                #endif

                                // Don't return - keep polling to detect when OAuth completes
                            }

                            // Timeout after 30 seconds
                            if pollCount >= 150 {
                                timer.invalidate()
                                authPollTimer?.invalidate()
                                authPollTimer = nil
                                Rclone.getInstance().cancelPendingAuth()
                                Rclone.getInstance().stopAuthURLCapture()
                                if authSession != nil {
                                    authSession?.cancel()
                                }
                            }
                        }
                    }
                }
            }
            .alert(isPresented: $showingAlert) {
                Alert(title: Text("Error"), message: Text(alertMessage), dismissButton: .default(Text("OK")) {
                    dismiss()
                })
            }
            #if os(iOS)
            .sheet(isPresented: $showingOAuthWebView) {
                if let url = oauthWebViewURL {
                    OAuthWebViewContainer(
                        url: url,
                        onComplete: {
                            // WKWebView detected the localhost callback with auth code
                            // rclone has received the code and is exchanging it for tokens
                            print("🔐 WKWebView OAuth completed for SSO provider")
                            showingOAuthWebView = false
                            oauthCompletedSuccessfully = true
                            // The polling timer will detect authState cleared and handle
                            // post-auth config flow. If it already did, we're done.
                        },
                        onCancel: {
                            print("🔐 WKWebView OAuth cancelled by user")
                            showingOAuthWebView = false
                            Rclone.getInstance().cancelPendingAuth()
                            Rclone.getInstance().stopAuthURLCapture()
                            authPollTimer?.invalidate()
                            authPollTimer = nil
                            alertMessage = String(localized: "Authentication was cancelled")
                            showingAlert = true
                        }
                    )
                }
            }
            #endif
            .sheet(isPresented: $showingPostAuthConfig, onDismiss: {
                // Tear down the whole add-remote flow only AFTER the post-auth
                // sheet has fully dismissed. Calling dismiss() inline with
                // `showingPostAuthConfig = false` dismissed two presentations in
                // the same SwiftUI update, which left the underlying
                // RemoteOptionsView on screen — tapping "Next" then re-ran OAuth.
#if os(macOS)
                // dismissWindow(id:) alone proved unreliable here — also close
                // the hosting NSWindow directly. SwiftUI Window scenes carry
                // their scene id inside the NSWindow identifier.
                dismissWindow(id: "add-remote-window")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    for window in NSApplication.shared.windows
                    where window.identifier?.rawValue.contains("add-remote-window") == true {
                        window.close()
                    }
                    // Reset the window scene's content so the NEXT open starts
                    // at a fresh New Remote page instead of this finished flow.
                    NotificationCenter.default.post(name: .addRemoteFlowFinished, object: nil)
                }
#else
                dismiss()
#endif
            }) {
                if let flow = activePostAuthFlow {
                    PostAuthConfigView(
                        remoteName: createdRemoteName,
                        flow: flow,
                        onComplete: {
                            showingPostAuthConfig = false
                        },
                        onCancel: {
                            showingPostAuthConfig = false
                        }
                    )
                    .environmentObject(rcloneManager)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 600, minHeight: 400, idealHeight: 500, maxHeight: 600)
        #endif
        .onAppear {
            if expandAllSections {
                for index in sections.indices { sections[index].isExpanded = true }
            }
            if let preset, presetHostChoiceID.isEmpty {
                presetHostChoiceID = preset.defaultHostChoiceID
            }
        }
    }
}
