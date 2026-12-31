//
//  ServeSettingsView.swift
//  EnterSpace
//
//  Serve configuration UI for the Settings tab. Replaces the previous
//  "Web Access" and "Platform Integration" sections with a general-purpose
//  serve manager that supports all rclone serve types.
//
//  iOS & macOS: serve configuration and management.
//  macOS only:  TOTP helper integration for mounting WebDAV volumes,
//               rclone CLI setup command.
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Serve List Section (embeddable in Settings)

struct ServeSettingsSectionContent: View {
    @ObservedObject var serveManager = ServeManager.shared
    @EnvironmentObject private var rcloneManager: RcloneManager
    @State private var showingAddServe = false
    @State private var editingConfig: ServeConfiguration? = nil
    @State private var showingDeleteConfirmation: ServeConfiguration? = nil
    #if os(macOS)
    @State private var helperAvailable: Bool? = nil
    #endif

    // Web access credentials (migrated from old Web Access section)
    @Binding var webUsername: String
    @Binding var webPassword: String
    let updateWebCredentials: (Bool) -> Void
    let openWebGUI: () -> Void
    let openSSLCertificateWindow: (() -> Void)?

    @ObservedObject private var subscriptionManager = SubscriptionManager.shared

    var body: some View {
        // Serving and the web interface are paid. Saved serves are kept.
        if subscriptionManager.status == .notSubscribed && !EnterSpaceScreenshotMode.isActive {
            PaidSectionNotice(feature: .serving)
        } else {
            settings
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Web Access subsection (RC API credentials + HTTPS)
            webAccessSubsection

            Divider()
                .padding(.vertical, 4)

            // Serve Configurations
            Text("Serve Configurations")
                .font(.subheadline)
                .fontWeight(.semibold)

            Text("Create rclone serve instances to expose your remotes over WebDAV, HTTP, FTP, SFTP, DLNA, Restic, or S3. Serves can start automatically on app launch.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if serveManager.configurations.isEmpty {
                Text("No serves configured.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 4)
            } else {
                ForEach(serveManager.configurations) { config in
                    serveConfigRow(config)
                }
            }

            // Add Serve button
            addServeButton
        }
        #if os(iOS)
        .sheet(isPresented: $showingAddServe) {
            ServeConfigEditorView(
                config: ServeConfiguration(),
                isNew: true,
                onSave: { config in
                    serveManager.addConfiguration(config)
                    showingAddServe = false
                },
                onCancel: { showingAddServe = false },
                availableRemotes: rcloneManager.displayRemotes
            )
        }
        .sheet(item: $editingConfig) { config in
            ServeConfigEditorView(
                config: config,
                isNew: false,
                onSave: { updated in
                    serveManager.updateConfiguration(updated)
                    editingConfig = nil
                },
                onCancel: { editingConfig = nil },
                availableRemotes: rcloneManager.displayRemotes
            )
        }
        #else
        .onChange(of: showingAddServe) { _, show in
            if show {
                openServeEditorWindow(
                    config: ServeConfiguration(),
                    isNew: true,
                    onSave: { config in
                        serveManager.addConfiguration(config)
                    }
                )
                showingAddServe = false
            }
        }
        .onChange(of: editingConfig) { _, config in
            if let config = config {
                openServeEditorWindow(
                    config: config,
                    isNew: false,
                    onSave: { updated in
                        serveManager.updateConfiguration(updated)
                    }
                )
                editingConfig = nil
            }
        }
        #endif
        .confirmationDialog(
            "Delete Serve?",
            isPresented: Binding(
                get: { showingDeleteConfirmation != nil },
                set: { if !$0 { showingDeleteConfirmation = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let config = showingDeleteConfirmation {
                Button("Delete \"\(config.name)\"", role: .destructive) {
                    serveManager.deleteConfiguration(config)
                    showingDeleteConfirmation = nil
                }
                Button("Cancel", role: .cancel) {
                    showingDeleteConfirmation = nil
                }
            }
        } message: {
            Text("This will stop the serve if running and remove it from your configurations.")
        }
        #if os(macOS)
        .onAppear {
            Task {
                helperAvailable = await serveManager.isHelperAvailable()
            }
        }
        #endif
    }

    // MARK: - Standalone Editor Window (macOS)

    #if os(macOS)
    private func openServeEditorWindow(config: ServeConfiguration, isNew: Bool,
                                        onSave: @escaping (ServeConfiguration) -> Void) {
        let editorView = ServeConfigEditorView(
            config: config,
            isNew: isNew,
            onSave: { updated in
                onSave(updated)
                NSApp.keyWindow?.close()
            },
            onCancel: {
                NSApp.keyWindow?.close()
            },
            availableRemotes: rcloneManager.displayRemotes
        )

        let hostingController = NSHostingController(rootView: editorView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = isNew ? "New Serve" : "Edit Serve — \(config.name)"
        window.setContentSize(NSSize(width: 500, height: 600))
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 420, height: 480)
        window.center()

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    #endif

    // MARK: - Web Access Subsection

    @ViewBuilder
    private var webAccessSubsection: some View {
        Text("Web Access")
            .font(.subheadline)
            .fontWeight(.semibold)

        Text("Credentials for the rclone RC API and web interface.")
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        HStack {
            Text("Username:")
            #if os(iOS)
            TextField("Username", text: $webUsername, onCommit: {
                commitWebCredentials()
            })
            .textFieldStyle(CapsuleInputStyle())
            .autocapitalization(.none)
            .disableAutocorrection(true)
            #else
            TextField("", text: $webUsername, prompt: Text("enter-space").foregroundColor(.secondary))
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: 180)
                .background(Color.primary.opacity(0.05))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
            #endif
        }
        .onChange(of: webUsername) { _, newValue in
            KeychainManager.shared.setString(newValue, forKey: KeychainManager.webUsernameKey)
            if !newValue.isEmpty && !webPassword.isEmpty {
                updateWebCredentials(false)
            }
        }

        HStack {
            Text("Password:")
            SecureInputField("Password", text: $webPassword) {
                commitWebCredentials()
            }
            #if os(macOS)
            .frame(maxWidth: 200)
            #endif
        }
        .onChange(of: webPassword) { _, newValue in
            KeychainManager.shared.setString(newValue, forKey: KeychainManager.webPasswordKey)
            if !webUsername.isEmpty && !newValue.isEmpty {
                updateWebCredentials(false)
            }
        }

        Text("HTTPS")
            .font(.subheadline)
            .fontWeight(.semibold)

        #if os(iOS)
        SSLCertificateView()
        #else
        if let openSSL = openSSLCertificateWindow {
            Button {
                openSSL()
            } label: {
                Text("Configure HTTPS...")
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect()
        }
        #endif

        // Open Web Interface button
        #if os(iOS)
        Label("Open Rclone Web Interface", systemImage: "globe")
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture { openWebGUI() }
        #else
        Button(action: { openWebGUI() }) {
            Text("Open Rclone Web Interface")
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .glassEffect()
        #endif
    }

    private func commitWebCredentials() {
        if !webUsername.isEmpty && !webPassword.isEmpty {
            updateWebCredentials(false)
        }
    }

    // MARK: - Serve Config Row

    @ViewBuilder
    private func serveConfigRow(_ config: ServeConfiguration) -> some View {
        let instance = serveManager.instances[config.id]
        let isRunning = instance?.isRunning == true

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: config.serveType.icon)
                    .foregroundColor(.accentColor)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(config.name)
                        .fontWeight(.medium)
                    Text(serveSubtitle(config))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()

                // Status indicator
                Circle()
                    .fill(isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
            }

            if let instance, !instance.statusMessage.isEmpty {
                Text(instance.statusMessage)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            #if os(macOS)
            if config.serveType.isMountable && config.mountWithHelper {
                if let avail = helperAvailable, !avail {
                    helperNotAvailableView
                }
                if let instance, instance.isMounted, let path = instance.mountPath {
                    Button {
                        Task { await serveManager.openInFinder(path: path) }
                    } label: {
                        Text("Open in Finder")
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .glassEffect()
                }
            }
            #endif

            // Action buttons
            HStack(spacing: 8) {
                if isRunning {
                    actionButton("Stop", color: .orange) {
                        Task { await serveManager.stopServe(configId: config.id) }
                    }
                } else {
                    actionButton("Start", color: .accentColor) {
                        Task { await serveManager.startServe(config: config) }
                    }
                }

                actionButton("Edit", color: .primary) {
                    editingConfig = config
                }

                actionButton("Delete", color: .red) {
                    #if os(macOS)
                    // SwiftUI .confirmationDialog dies inside the
                    // MenuBarExtra popover (the popover dismisses on
                    // focus loss before the dialog finishes wiring
                    // up). Use the AppKit-backed MenuBarAlert helper
                    // instead — it presents an app-modal NSAlert that
                    // stays up independent of the popover.
                    MenuBarAlert.confirm(
                        title: "Delete Serve?",
                        message: "This will stop the serve if running and remove it from your configurations.",
                        confirmLabel: "Delete \"\(config.name)\"",
                        destructive: true
                    ) {
                        serveManager.deleteConfiguration(config)
                    }
                    #else
                    showingDeleteConfirmation = config
                    #endif
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.03))
        .cornerRadius(8)
    }

    @ViewBuilder
    private func actionButton(_ label: String, color: Color, action: @escaping () -> Void) -> some View {
        #if os(iOS)
        Text(label)
            .font(.caption)
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture { action() }
        #else
        Button {
            action()
        } label: {
            Text(label)
                .font(.caption)
                .foregroundStyle(color)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .glassEffect()
        #endif
    }

    private func serveSubtitle(_ config: ServeConfiguration) -> String {
        ServeEditorLogic.subtitle(for: config)
    }

    // MARK: - Add Serve Button

    @ViewBuilder
    private var addServeButton: some View {
        #if os(iOS)
        Label("Add Serve", systemImage: "plus.circle")
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundStyle(Color.accentColor)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture { showingAddServe = true }
        #else
        Button {
            showingAddServe = true
        } label: {
            Label("Add Serve", systemImage: "plus.circle")
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .glassEffect()
        #endif
    }

    // MARK: - Helper Not Available (macOS)

    #if os(macOS)
    @ViewBuilder
    private var helperNotAvailableView: some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.caption)
            Text("Mount helper not installed.")
                .font(.caption)
                .foregroundColor(.secondary)
            Text("Download")
                .font(.caption)
                .foregroundColor(.accentColor)
                .onTapGesture {
                    if let url = URL(string: "https://wemiller.com/apps/enter-space/helper.dmg") {
                        NSWorkspace.shared.open(url)
                    }
                }
        }
    }

    #endif
}

// MARK: - Serve Configuration Editor

struct ServeConfigEditorView: View {
    @State var config: ServeConfiguration
    let isNew: Bool
    let onSave: (ServeConfiguration) -> Void
    let onCancel: () -> Void
    let availableRemotes: [Remote]
    /// Which manager answers the mount-helper / hostname probes. nil = the
    /// shared one; unit tests inject an instance that owns no saved serves.
    var helperManager: ServeManager? = nil
    private var serveHelper: ServeManager { helperManager ?? ServeManager.shared }
    @State private var selectedRemoteMode: Int = 0 // 0 = all, 1 = single
    @State private var selectedRemoteName: String = ""
    @State private var remotePath: String = ""
    @State private var locationType: LocationType = .local
    @State private var remoteNameBinding: String? = nil
    @State private var portString: String = ""
    #if os(macOS)
    @State private var helperAvailable: Bool? = nil
    /// True when the running helper reports the "nfs" feature in its
    /// ping response. False when the helper is too old (< 5.2.0, the
    /// release in which NFS mounting and feature reporting both shipped).
    /// Nil while we haven't checked yet.
    @State private var helperSupportsNFS: Bool? = nil
    @State private var hostnameInstalled: Bool? = nil
    @State private var hostnameSetupInProgress = false
    @State private var hostnameSetupFailed = false
    #endif
    // SSL certificate state
    @State private var isGeneratingCert = false
    @State private var hasCertificates = false
    @State private var certificateInfo = ""
    @State private var importStep: SSLImportStep = .none
    @State private var importedCertPath: String?
    #if os(iOS)
    @State private var documentPickerDelegate: ImportCertificateDelegate?
    @State private var showingImportPicker = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showingCertAlert = false
    #endif

    private enum SSLImportStep {
        case none, selectingPublicCert, selectingPrivateKey
    }

    var body: some View {
        NavigationStack {
            formContent
                .navigationTitle(isNew ? "New Serve" : "Edit Serve")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { onCancel() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { save() }
                            .disabled(isSaveDisabled)
                    }
                }
        }
        #if os(iOS)
        .alert(alertTitle, isPresented: $showingCertAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(alertMessage)
        }
        #endif
        .onAppear {
            loadState()
            #if os(macOS)
            Task {
                helperAvailable = await serveHelper.isHelperAvailable()
                // NFS support requires helper 5.2.0+ — check the feature
                // list in ping so we can warn the user before they save a
                // config that would fail at mount time.
                helperSupportsNFS = await serveHelper.helperSupports(feature: "nfs")
            }
            #endif
        }
    }

    @ViewBuilder
    private var formContent: some View {
        #if os(iOS)
        Form {
            formSections
        }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                formSections
            }
            .padding()
        }
        #endif
    }

    @ViewBuilder
    private var formSections: some View {
        // Name
        editorSection("Name") {
            StandardTextField("Serve Name", text: $config.name, autocorrection: false, autocapitalization: .never)
                #if os(macOS)
                .onChange(of: config.name) { _, _ in
                    // Pre-populate hostname from name if user hasn't customized it
                    if config.useCustomHostname && config.customHostname.isEmpty {
                        // Will use effectiveHostname which derives from name
                    }
                }
                #endif
        }

        // Type & Port side by side
        editorSection("Type & Port") {
            HStack(spacing: 8) {
                Picker("Type", selection: $config.serveType) {
                    ForEach(ServeType.allCases) { type in
                        Label(type.displayName, systemImage: type.icon).tag(type)
                    }
                }
                .labelsHidden()

                StandardTextField("Port (auto)", text: $portString, keyboardType: .number, autocorrection: false)
                    .frame(maxWidth: 100)
                    .onChange(of: portString) { _, newValue in
                        switch ServeEditorLogic.portUpdate(for: newValue) {
                        case .set(let p): config.port = p
                        case .clear: config.port = nil
                        case .keep: break
                        }
                    }
            }
        }

        // Remote Source
        editorSection("Remote") {
            remoteSourcePicker
        }

        // SSL
        if config.serveType.supportsSSL {
            editorSection("SSL") {
                sslFields
            }
        }

        // Authentication
        if config.serveType.supportsAuth {
            editorSection("Authentication") {
                authFields
            }
        }

        // Startup
        editorSection("Startup") {
            Toggle("Start on App Launch", isOn: $config.startOnLaunch)
        }

        // Mount with Helper (macOS only, mountable types only)
        #if os(macOS)
        if config.serveType.isMountable {
            editorSection("Finder Volume Mount") {
                mountHelperFields
            }
        }
        #endif
    }

    // MARK: - Section Helper

    @ViewBuilder
    private func editorSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        #if os(iOS)
        Section(title) {
            content()
        }
        #else
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline).fontWeight(.semibold)
            content()
        }
        #endif
    }

    // MARK: - Remote Source Picker

    @ViewBuilder
    private var remoteSourcePicker: some View {
        Picker("Source", selection: $selectedRemoteMode) {
            Text("All Enabled Remotes").tag(0)
            Text("Single Remote").tag(1)
        }
        .pickerStyle(.segmented)
        .onChange(of: selectedRemoteMode) { _, newValue in
            if newValue == 0 {
                config.remoteSource = .allEnabled
            } else if !selectedRemoteName.isEmpty {
                config.remoteSource = .single(selectedRemoteName)
            }
        }

        if selectedRemoteMode == 1 {
            if remotes.isEmpty {
                Text("No remotes available")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Picker("Remote", selection: $selectedRemoteName) {
                    Text("Select a remote…").tag("")
                    ForEach(remotes, id: \.name) { remote in
                        if let name = remote.name {
                            let rawDisplayName = remote.displayName.isEmpty ? name : remote.displayName
                            let displayName = DeviceIdentifier.displayName(for: rawDisplayName)
                            HStack(spacing: 8) {
                                ProviderIcon(providerType: remote.type, size: 16)
                                    .frame(width: 16, height: 16)
                                Text(displayName)
                            }
                            .tag(name)
                        }
                    }
                }
                .onChange(of: selectedRemoteName) { _, newValue in
                    if !newValue.isEmpty {
                        config.remoteSource = .single(newValue)
                        remoteNameBinding = newValue
                        locationType = .remote(name: newValue)
                    }
                }

                if !selectedRemoteName.isEmpty {
                    LocationPathPicker(
                        label: "",
                        locationType: .constant(.remote(name: selectedRemoteName)),
                        path: $remotePath,
                        remoteName: $remoteNameBinding,
                        volumePath: .constant(nil),
                        remotes: remotes,
                        volumes: [],
                        showLocationPicker: false,
                        onBookmarkCreated: nil
                    )
                }
            }
        }

        if selectedRemoteMode == 0 {
            Text("Serves all remotes enabled for Finder/Files integration as subfolders of a single share.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - SSL Fields

    @ViewBuilder
    private var sslFields: some View {
        Toggle("Use HTTPS (SSL)", isOn: $config.useSSL)
        if config.useSSL {
            // Certificate status
            if hasCertificates {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.caption)
                    Text(certificateInfo)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.caption)
                    Text("No SSL certificate configured")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            // Bind address picker. NFS has no in-protocol auth, so we
            // hide the toggle entirely and pin the bind to loopback —
            // exposing it would give anyone on the LAN read access to
            // the decrypted crypt remote.
            if config.serveType.forceLoopbackOnly {
                HStack {
                    Text("Bind Address")
                    Spacer()
                    Text("Localhost only (127.0.0.1)")
                        .foregroundStyle(.secondary)
                }
                Text("\(config.serveType.displayName) has no authentication and is always bound to the loopback interface.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Bind Address", selection: $config.bindAllInterfaces) {
                    Text("Localhost only (127.0.0.1)").tag(false)
                    Text("All interfaces (0.0.0.0)").tag(true)
                }

                if config.bindAllInterfaces {
                    Text("Accessible from other devices on your network. Use a CA-signed certificate for production use.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Certificate hostname for generation
            let hostnameLabel = ServeEditorLogic.certificateHostname(
                for: config, localIP: config.bindAllInterfaces ? String.getLocalIPAddress(type: .ipv4) : nil)

            // Certificate action buttons
            VStack(spacing: 8) {
                // Generate self-signed
                HStack {
                    if isGeneratingCert {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "doc.badge.plus")
                    }
                    Text("Generate Certificate for \(hostnameLabel)")
                }
                .font(.caption)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .foregroundStyle(isGeneratingCert ? .secondary : .primary)
                .contentShape(Rectangle())
                .glassEffect()
                .onTapGesture {
                    if !isGeneratingCert {
                        generateCertificate(commonName: hostnameLabel)
                    }
                }

                HStack(spacing: 8) {
                    // Export
                    Label("Export", systemImage: "square.and.arrow.up")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .foregroundStyle(hasCertificates ? .primary : .secondary)
                        .contentShape(Rectangle())
                        .glassEffect()
                        .onTapGesture {
                            if hasCertificates {
                                exportCertificates()
                            }
                        }

                    // Import
                    Label("Import", systemImage: "square.and.arrow.down")
                        .font(.caption)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .foregroundStyle(.primary)
                        .contentShape(Rectangle())
                        .glassEffect()
                        .onTapGesture {
                            startImportCertificates()
                        }
                }
            }

            Text("Generate a self-signed certificate, or import a CA-signed certificate for production use.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Auth Fields

    /// The credential fields, in the vocabulary the serve type's own clients
    /// use. Everything but S3 asks for a username and a password; S3 clients
    /// have no such fields and ask for an Access Key ID and a Secret Access Key.
    @ViewBuilder
    private var authFields: some View {
        Toggle("Enable Authentication", isOn: $config.useAuth)
            .onChange(of: config.useAuth) { _, enabled in
                // Generating is the easy path: switching auth on for a brand
                // new S3 serve fills in a strong AWS-shaped pair rather than
                // leaving two empty boxes to hand-type something weak into.
                if enabled,
                   config.serveType.authVocabulary == .s3AccessKeys,
                   config.authUsername.isEmpty, config.authPassword.isEmpty {
                    generateS3Credentials()
                }
            }
        if config.useAuth {
            switch config.serveType.authVocabulary {
            case .usernamePassword:
                StandardTextField("Username", text: $config.authUsername, autocorrection: false, autocapitalization: .never)
                SecureInputField("Password", text: $config.authPassword)
            case .s3AccessKeys:
                s3CredentialFields
            }
        } else if config.serveType.authVocabulary == .s3AccessKeys {
            Text("Without credentials this S3 serve answers anyone who can reach it, so it stays on 127.0.0.1.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// S3 credentials: named the way an S3 client names them, both readable and
    /// copyable, with one tap to generate a pair that is known to work.
    @ViewBuilder
    private var s3CredentialFields: some View {
        // Labelled with Text(), not just as a placeholder: StandardTextField and
        // SecureInputField take a plain String, which SwiftUI does not localize.
        VStack(alignment: .leading, spacing: 4) {
            Text("Access Key ID")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(spacing: 6) {
                StandardTextField("AKIA…", text: $config.authUsername, autocorrection: false, autocapitalization: .never)
                copyFieldButton(config.authUsername, help: "Copy Access Key ID")
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("Secret Access Key")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(spacing: 6) {
                SecureInputField("••••••••", text: $config.authPassword)
                copyFieldButton(config.authPassword, help: "Copy Secret Access Key")
            }
        }

        Label("Generate New Key Pair", systemImage: "key.horizontal")
            .font(.caption)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
            .glassEffect()
            .onTapGesture { generateS3Credentials() }

        if let problem = S3ServeCredentials.firstMessage(
            accessKeyID: config.authUsername,
            secretAccessKey: config.authPassword
        ) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .font(.caption)
                Text(problem)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text("Enter this key and secret in your S3 client, with path-style addressing and any region.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        Text("Saving restarts a running serve, so the server never keeps enforcing the old pair.")
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func copyFieldButton(_ value: String, help: LocalizedStringKey) -> some View {
        Image(systemName: "doc.on.doc")
            .font(.body)
            .foregroundColor(value.isEmpty ? .secondary : .primary)
            .padding(12)
            .contentShape(Circle())
            .glassEffect(.regular, in: .circle)
            .help(help)
            .onTapGesture {
                guard !value.isEmpty else { return }
                copyToPasteboard(value)
            }
    }

    private func copyToPasteboard(_ value: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #else
        UIPasteboard.general.string = value
        #endif
    }

    /// Replaces both fields with a fresh AWS-shaped pair from the system CSPRNG.
    private func generateS3Credentials() {
        let pair = S3ServeCredentials.generatePair()
        config.authUsername = pair.accessKeyID
        config.authPassword = pair.secretAccessKey
    }

    // MARK: - Mount Helper Fields (macOS)

    #if os(macOS)
    @ViewBuilder
    private var mountHelperFields: some View {
        let isNFS = config.serveType == .nfs
        Toggle(isNFS ? "Mount as local folder" : "Mount as Finder volume", isOn: $config.mountWithHelper)
        Text(isNFS
             ? "NFS mounts under ~/Library/Application Support/Enter Space/Mounts/ via mount_nfs. Skips /Volumes/ to avoid Spotlight indexing the cloud tree."
             : "Mounts the serve as a volume in Finder using the EnterSpaceMount helper app.")
            .font(.caption)
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        // NFS requires helper 5.2.0+ (the older helper has no mount-nfs
        // action and the mount would fail with "Unknown action").
        if isNFS, config.mountWithHelper, helperAvailable == true, helperSupportsNFS == false {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Helper update required")
                        .font(.caption.bold())
                    Text("NFS mounting was added in helper 5.2.0. Update the helper to enable it.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Download")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                        .onTapGesture {
                            if let url = URL(string: "https://wemiller.com/apps/enter-space/helper.dmg") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                }
            }
        }

        if config.mountWithHelper {
            if let avail = helperAvailable {
                HStack(spacing: 4) {
                    Image(systemName: avail ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(avail ? .green : .orange)
                        .font(.caption)
                    Text(avail ? "Helper is installed and responding" : "Helper not found")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if !avail {
                        Text("Download")
                            .font(.caption)
                            .foregroundColor(.accentColor)
                            .onTapGesture {
                                if let url = URL(string: "https://wemiller.com/apps/enter-space/helper.dmg") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                    }
                }

                if avail {
                    Toggle("Use custom hostname", isOn: $config.useCustomHostname)
                        .onChange(of: config.useCustomHostname) { _, enabled in
                            if enabled && config.customHostname.isEmpty {
                                // Pre-populate with sanitized name
                                config.customHostname = config.effectiveHostname
                            }
                            if !enabled {
                                hostnameSetupFailed = false
                            }
                        }

                    if config.useCustomHostname {
                        StandardTextField("e.g. my-server or files.example.com", text: $config.customHostname, autocorrection: false, autocapitalization: .never)
                            .onChange(of: config.customHostname) { _, _ in
                                // Reset validation state when hostname changes
                                hostnameInstalled = nil
                                hostnameSetupFailed = false
                            }

                        if config.effectiveHostname.contains(".") {
                            Text("FQDN — make sure DNS resolves to this machine.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Will register in /etc/hosts. Requires admin password.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            hostnameStatusView
                        }

                        if hostnameSetupFailed {
                            HStack(spacing: 4) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                    .font(.caption)
                                Text("Hostname setup failed. Change the hostname, disable custom hostname, or try again to save.")
                                    .font(.caption)
                                    .foregroundColor(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: 4) {
                    ProgressView().scaleEffect(0.6)
                    Text("Checking helper...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var hostnameStatusView: some View {
        if let installed = hostnameInstalled {
            HStack(spacing: 4) {
                Image(systemName: installed ? "checkmark.circle.fill" : "xmark.circle")
                    .foregroundColor(installed ? .green : .secondary)
                    .font(.caption)
                Text(installed ? "Hostname \"\(config.effectiveHostname)\" is active" : "Hostname not set up yet")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if !installed {
                    Text("Set Up")
                        .font(.caption)
                        .foregroundColor(.accentColor)
                        .onTapGesture {
                            Task {
                                let ok = await serveHelper.setupHostname(hostname: config.effectiveHostname)
                                hostnameInstalled = ok
                            }
                        }
                } else {
                    Text("Remove")
                        .font(.caption)
                        .foregroundColor(.red)
                        .onTapGesture {
                            Task {
                                let ok = await serveHelper.removeHostname(hostname: config.effectiveHostname)
                                hostnameInstalled = ok ? false : true
                            }
                        }
                }
            }
        } else {
            HStack(spacing: 4) {
                ProgressView().scaleEffect(0.6)
                Text("Checking hostname...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .onAppear {
                Task {
                    hostnameInstalled = await serveHelper.isHostnameInstalled(hostname: config.effectiveHostname)
                }
            }
        }
    }
    #endif

    // MARK: - Actions

    private var isSaveDisabled: Bool {
        var hostnameBusy = false
        #if os(macOS)
        hostnameBusy = hostnameSetupInProgress || hostnameSetupFailed
        #endif
        return ServeEditorLogic.isSaveDisabled(config, hostnameBusy: hostnameBusy)
    }

    private func save() {
        config = ServeEditorLogic.finalized(config, remotePath: remotePath)

        #if os(macOS)
        // If custom hostname is enabled and it's a local hostname (no dots),
        // ensure it's installed before saving.
        if config.useCustomHostname && !config.effectiveHostname.contains(".") {
            hostnameSetupInProgress = true
            hostnameSetupFailed = false
            Task {
                let installed = await serveHelper.isHostnameInstalled(hostname: config.effectiveHostname)
                if installed {
                    await MainActor.run {
                        hostnameSetupInProgress = false
                        onSave(config)
                    }
                    return
                }
                // Try to set it up
                let ok = await serveHelper.setupHostname(hostname: config.effectiveHostname)
                await MainActor.run {
                    hostnameSetupInProgress = false
                    if ok {
                        hostnameInstalled = true
                        onSave(config)
                    } else {
                        hostnameSetupFailed = true
                    }
                }
            }
            return
        }
        #endif

        onSave(config)
    }

    private var remotes: [Remote] {
        availableRemotes
    }

    private func loadState() {
        switch config.remoteSource {
        case .allEnabled:
            selectedRemoteMode = 0
        case .single(let name):
            selectedRemoteMode = 1
            selectedRemoteName = name
            locationType = .remote(name: name)
            remoteNameBinding = name
            remotePath = config.remotePath
        }
        if let port = config.port {
            portString = "\(port)"
        }
        checkCertificateStatus()
    }

    private func checkCertificateStatus() {
        if let certPath = SharedData.sslCertificatePath,
           let keyPath = SharedData.sslKeyPath,
           FileManager.default.fileExists(atPath: certPath),
           FileManager.default.fileExists(atPath: keyPath) {
            hasCertificates = true
            if let attributes = try? FileManager.default.attributesOfItem(atPath: certPath),
               let creationDate = attributes[.creationDate] as? Date {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                certificateInfo = "Certificate generated \(formatter.string(from: creationDate))"
            } else {
                certificateInfo = "Certificate configured"
            }
        } else {
            hasCertificates = false
            certificateInfo = ""
        }
    }

    private func generateCertificate(commonName: String) {
        isGeneratingCert = true
        Task {
            do {
                let (certPath, keyPath) = try CertificateGenerator.generateSelfSignedCertificate(
                    commonName: commonName,
                    validityDays: 365,
                    keySize: 2048
                )
                SharedData.sslCertificatePath = certPath
                SharedData.sslKeyPath = keyPath
                await MainActor.run {
                    isGeneratingCert = false
                    checkCertificateStatus()
                }
            } catch {
                await MainActor.run {
                    isGeneratingCert = false
                }
                fputs("[ServeEditor] Certificate generation failed: \(error)\n", stderr)
            }
        }
    }

    // MARK: - Certificate Export

    private func exportCertificates() {
        guard let certPath = SharedData.sslCertificatePath,
              let keyPath = SharedData.sslKeyPath,
              FileManager.default.fileExists(atPath: certPath),
              FileManager.default.fileExists(atPath: keyPath) else {
            showCertAlert(title: "Export Failed", message: "Certificate or key file not found")
            return
        }

        let tempDir = FileManager.default.temporaryDirectory
        let folderURL = tempDir.appendingPathComponent("enter_space_certificates")
        try? FileManager.default.removeItem(at: folderURL)

        do {
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            try FileManager.default.copyItem(atPath: certPath, toPath: folderURL.appendingPathComponent("certificate.pem").path)
            try FileManager.default.copyItem(atPath: keyPath, toPath: folderURL.appendingPathComponent("private_key.pem").path)
        } catch {
            fputs("[ServeEditor] Export failed: \(error)\n", stderr)
            showCertAlert(title: "Export Failed", message: "Failed to create certificate folder")
            return
        }

        #if os(macOS)
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        savePanel.nameFieldStringValue = "enter_space_certificates"
        savePanel.title = "Export SSL Certificates"
        savePanel.message = "Choose where to save the certificate folder"
        savePanel.prompt = "Export"
        savePanel.begin { response in
            if response == .OK, let url = savePanel.url {
                do {
                    try? FileManager.default.removeItem(at: url)
                    try FileManager.default.copyItem(atPath: folderURL.path, toPath: url.path)
                    self.showCertAlert(
                        title: "Export Successful",
                        message: "Certificates exported to:\n\(url.path)\n\nFolder contains:\n• certificate.pem (public)\n• private_key.pem (private)"
                    )
                } catch {
                    self.showCertAlert(
                        title: "Export Failed",
                        message: "Failed to export certificates: \(error.localizedDescription)"
                    )
                }
            }
        }
        #else
        // Share individual PEM files — iOS share sheet can't handle directories
        let certFile = folderURL.appendingPathComponent("certificate.pem")
        let keyFile = folderURL.appendingPathComponent("private_key.pem")
        let avc = UIActivityViewController(activityItems: [certFile, keyFile], applicationActivities: nil)

        // Walk to the topmost presented view controller for reliable presentation
        guard let windowScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first,
              let window = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first,
              var topVC = window.rootViewController else {
            showCertAlert(title: "Export Failed", message: "Unable to present share sheet")
            return
        }
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        if let popover = avc.popoverPresentationController {
            popover.sourceView = topVC.view
            popover.sourceRect = CGRect(x: topVC.view.bounds.midX, y: topVC.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        topVC.present(avc, animated: true)
        #endif
    }

    private func showCertAlert(title: String, message: String) {
        #if os(macOS)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = title.contains("Failed") ? .warning : .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
        #else
        alertTitle = title
        alertMessage = message
        showingCertAlert = true
        #endif
    }

    // MARK: - Certificate Import

    private func startImportCertificates() {
        importStep = .selectingPublicCert
        importedCertPath = nil

        #if os(macOS)
        importFileMacOS(title: "Select Public Certificate", message: "Select the public certificate file (.pem)") { url in
            processPublicCertImport(from: url)
        }
        #else
        importFileiOS()
        #endif
    }

    #if os(macOS)
    private func importFileMacOS(title: String, message: String, onSelect: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "pem")!]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = title
        panel.message = message
        panel.begin { response in
            if response == .OK, let url = panel.url {
                onSelect(url)
            } else {
                importStep = .none
            }
        }
    }
    #else
    private func importFileiOS() {
        let delegate = ImportCertificateDelegate { url in
            if importStep == .selectingPublicCert {
                processPublicCertImport(from: url)
            } else {
                processPrivateKeyImport(from: url)
            }
        }
        documentPickerDelegate = delegate

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.init(filenameExtension: "pem")!])
        picker.allowsMultipleSelection = false
        picker.delegate = delegate

        // Present the picker from the topmost view controller to avoid dismissing
        // the serve editor sheet. Walking the presentedViewController chain ensures
        // the picker appears on top of whatever is currently presented.
        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first,
           var topVC = window.rootViewController {
            while let presented = topVC.presentedViewController {
                topVC = presented
            }
            topVC.present(picker, animated: true)
        }
    }
    #endif

    private func processPublicCertImport(from url: URL) {
        guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            importStep = .none
            return
        }
        let certsDir = appGroupUrl.appendingPathComponent("Certificates", isDirectory: true)
        try? FileManager.default.createDirectory(at: certsDir, withIntermediateDirectories: true)

        do {
            let timestamp = Int(Date().timeIntervalSince1970)
            let destPath = certsDir.appendingPathComponent("imported_cert_\(timestamp).pem").path
            _ = url.startAccessingSecurityScopedResource()
            defer { url.stopAccessingSecurityScopedResource() }
            try FileManager.default.copyItem(atPath: url.path, toPath: destPath)
            importedCertPath = destPath
            importStep = .selectingPrivateKey

            #if os(macOS)
            importFileMacOS(title: "Select Private Key", message: "Now select the private key file (.pem)") { keyURL in
                processPrivateKeyImport(from: keyURL)
            }
            #else
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                importFileiOS()
            }
            #endif
        } catch {
            fputs("[ServeEditor] Import cert failed: \(error)\n", stderr)
            importStep = .none
        }
    }

    private func processPrivateKeyImport(from url: URL) {
        guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            importStep = .none
            return
        }
        let certsDir = appGroupUrl.appendingPathComponent("Certificates", isDirectory: true)
        try? FileManager.default.createDirectory(at: certsDir, withIntermediateDirectories: true)

        do {
            let timestamp = Int(Date().timeIntervalSince1970)
            let destPath = certsDir.appendingPathComponent("imported_key_\(timestamp).pem").path
            _ = url.startAccessingSecurityScopedResource()
            defer { url.stopAccessingSecurityScopedResource() }
            try FileManager.default.copyItem(atPath: url.path, toPath: destPath)

            if let certPath = importedCertPath {
                SharedData.sslCertificatePath = certPath
                SharedData.sslKeyPath = destPath
                checkCertificateStatus()
            }
        } catch {
            fputs("[ServeEditor] Import key failed: \(error)\n", stderr)
        }
        importStep = .none
        importedCertPath = nil
    }
}



// MARK: - Editor rules (pure)

/// The decisions the serve editor makes, kept free of view state so they can be
/// unit-tested.
enum ServeEditorLogic {

    enum PortUpdate: Equatable {
        case set(Int)
        case clear
        case keep
    }

    /// The Port field accepts 1...65535; an empty field means "auto"; anything
    /// else leaves the previous port alone.
    static func portUpdate(for text: String) -> PortUpdate {
        if let p = Int(text), p > 0 && p <= 65535 { return .set(p) }
        if text.isEmpty { return .clear }
        return .keep
    }

    /// "WebDAV | All Enabled Remotes | port 8080 | auto-start".
    static func subtitle(for config: ServeConfiguration) -> String {
        var parts: [String] = [config.serveType.displayName]
        parts.append(config.remoteSource.displayName)
        if let port = config.port { parts.append("port \(port)") }
        else { parts.append("auto port") }
        if config.startOnLaunch { parts.append("auto-start") }
        return parts.joined(separator: " | ")
    }

    /// Common name for a generated self-signed certificate.
    static func certificateHostname(for config: ServeConfiguration, localIP: String?) -> String {
        if config.useCustomHostname && !config.effectiveHostname.isEmpty {
            return config.effectiveHostname
        }
        if config.bindAllInterfaces {
            return localIP ?? "localhost"
        }
        return "localhost"
    }

    /// Save is blocked by an empty name, an unusable S3 key pair (it would
    /// either refuse every client or let in anyone who knows the key), or a
    /// hostname set-up that is running or failed.
    static func isSaveDisabled(_ config: ServeConfiguration, hostnameBusy: Bool) -> Bool {
        if config.name.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        if config.useAuth, config.serveType.authVocabulary == .s3AccessKeys,
           !S3ServeCredentials.isValidPair(accessKeyID: config.authUsername,
                                           secretAccessKey: config.authPassword) {
            return true
        }
        return hostnameBusy
    }

    /// The configuration Save hands back: a blank name falls back to the serve
    /// type's name, and the sub-path only applies to a single-remote serve.
    static func finalized(_ config: ServeConfiguration, remotePath: String) -> ServeConfiguration {
        var out = config
        if out.name.trimmingCharacters(in: .whitespaces).isEmpty {
            out.name = out.serveType.displayName
        }
        if case .single = out.remoteSource {
            out.remotePath = remotePath
        } else {
            out.remotePath = ""
        }
        return out
    }
}
