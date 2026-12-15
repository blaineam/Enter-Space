//
//  SSLCertificateView.swift
//  Enter Space
//
//  SSL Certificate generation and management UI
//

import SwiftUI
#if os(macOS)
import AppKit
#endif

struct SSLCertificateView: View {
    @State private var enableExternalHTTPS = SharedData.enableExternalHTTPS
    @State private var hasCertificates = false
    @State private var certificateInfo = ""
    @State private var isGenerating = false
    @State private var showingAlert = false
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showingFilePicker = false
    @State private var showingShareSheet = false
    @State private var importStep: ImportStep = .none
    @State private var importedCertPath: String?
    @State private var showImportInstructions = false
    @State private var urlCopied = false
    #if os(iOS)
    @State private var documentPickerDelegate: ImportCertificateDelegate?
    #endif
    @EnvironmentObject private var rcloneManager: RcloneManager

    enum ImportStep {
        case none
        case selectingPublicCert
        case selectingPrivateKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Certificate status and management (setup first, then enable)
            if hasCertificates {
                Text(certificateInfo)
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("No certificate")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            // Certificate management buttons - liquid glass pill style with tap gestures
            VStack(spacing: 8) {
                // Generate button
                HStack {
                    if isGenerating {
                        ProgressView()
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "doc.badge.plus")
                    }
                    Text("Generate Certificate")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .foregroundStyle(isGenerating ? .secondary : .primary)
                .contentShape(Rectangle())
                .glassEffect()
                .onTapGesture {
                    if !isGenerating {
                        generateCertificate()
                    }
                }

                HStack(spacing: 8) {
                    // Export button
                    Label("Export", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(hasCertificates ? .primary : .secondary)
                        .contentShape(Rectangle())
                        .glassEffect()
                        .onTapGesture {
                            if hasCertificates {
                                exportCertificates()
                            }
                        }

                    // Import button
                    Label("Import", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(.primary)
                        .contentShape(Rectangle())
                        .glassEffect()
                        .onTapGesture {
                            startImportCertificates()
                        }
                }
            }

            // Toggle for enabling external HTTPS (after certificate setup)
            Toggle(isOn: $enableExternalHTTPS) {
                Text("Enable External HTTPS")
                    .font(.subheadline)
                    .fontWeight(.medium)
            }
            .padding(.vertical, 8)
            .onChange(of: enableExternalHTTPS) { oldValue, newValue in
                handleToggleChange(newValue)
            }

            // Connection info when enabled
            if enableExternalHTTPS {
                if let localIP = String.getLocalIPAddress(type: .ipv4) {
                    let connectionURL = "https://\(localIP):\(Rclone.getInstance().httpsPort)"

                    HStack(spacing: 8) {
                        Text(connectionURL)
                            .font(.caption.monospaced())
                            .foregroundColor(.primary)

                        Spacer()

                        if urlCopied {
                            HStack(spacing: 4) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                    .font(.body)
                                Text("Copied!")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                            .transition(.scale.combined(with: .opacity))
                        } else {
                            Image(systemName: "doc.on.doc")
                                .foregroundColor(.primary)
                                .font(.body)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .contentShape(Capsule())
                    .glassEffect(.regular, in: .capsule)
                    .onTapGesture {
                        #if os(macOS)
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(connectionURL, forType: .string)
                        #elseif os(iOS)
                        UIPasteboard.general.string = connectionURL
                        #endif

                        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                            urlCopied = true
                        }

                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            withAnimation {
                                urlCopied = false
                            }
                        }
                    }
                    #if os(iOS)
                    .hoverEffect(.highlight)
                    #endif
                }
            }
        }
        .onAppear {
            checkCertificateStatus()
        }
#if os(iOS)
        .alert(alertTitle, isPresented: $showingAlert) {
            Button("OK") { }
        } message: {
            Text(alertMessage)
        }
        .confirmationDialog(
            importStep == .selectingPublicCert ?
                "Step 1: Select Public Certificate" :
                "Step 2: Select Private Key",
            isPresented: $showImportInstructions,
            titleVisibility: .visible
        ) {
            Button("Continue") {
                if importStep == .selectingPublicCert {
                    importPublicCertiOS()
                } else if importStep == .selectingPrivateKey {
                    importPrivateKeyiOS()
                }
            }
            Button("Cancel", role: .cancel) {
                importStep = .none
                importedCertPath = nil
            }
        } message: {
            Text(importStep == .selectingPublicCert ?
                "Please select the public certificate file (certificate.pem)" :
                "Please select the private key file (private_key.pem)")
        }
#endif
    }

    private func handleToggleChange(_ enabled: Bool) {
        if enabled && !hasCertificates {
            // Warn user they need to generate a certificate first
            showAlert(
                title: "Certificate Required",
                message: "Please generate a self-signed certificate before enabling external HTTPS access."
            )
            // Revert toggle
            enableExternalHTTPS = false
            return
        }

        SharedData.enableExternalHTTPS = enabled

        // Restart rclone server to apply changes
        Task {
            await rcloneManager.setupServer()
        }

        if enabled {
            showAlert(
                title: "External HTTPS Enabled",
                message: "The rclone server will now accept HTTPS connections from external devices. Make sure to share the certificate with devices that need to connect."
            )
        }
    }

    private func checkCertificateStatus() {
        if let certPath = SharedData.sslCertificatePath,
           let keyPath = SharedData.sslKeyPath,
           FileManager.default.fileExists(atPath: certPath),
           FileManager.default.fileExists(atPath: keyPath) {
            hasCertificates = true

            // Get certificate creation date
            if let attributes = try? FileManager.default.attributesOfItem(atPath: certPath),
               let creationDate = attributes[.creationDate] as? Date {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                certificateInfo = "Generated on \(formatter.string(from: creationDate))"
            } else {
                certificateInfo = "Certificate exists"
            }
        } else {
            hasCertificates = false
            certificateInfo = ""
        }
    }

    private func generateCertificate() {
        isGenerating = true

        Task {
            do {
                // Get device IP address or use localhost (prefer IPv4 for external access)
                let commonName = String.getLocalIPAddress(type: .ipv4) ?? "localhost"

                // Generate certificate
                let (certPath, keyPath) = try CertificateGenerator.generateSelfSignedCertificate(
                    commonName: commonName,
                    validityDays: 365,
                    keySize: 2048
                )

                // Save paths to SharedData
                SharedData.sslCertificatePath = certPath
                SharedData.sslKeyPath = keyPath

                await MainActor.run {
                    isGenerating = false
                    checkCertificateStatus()

                    showAlert(
                        title: "Certificate Generated",
                        message: "A new self-signed SSL certificate has been generated for '\(commonName)'. Valid for 365 days.\n\nCertificate: \(certPath)\nKey: \(keyPath)"
                    )
                }

                // Restart rclone if external HTTPS is already enabled
                if SharedData.enableExternalHTTPS {
                    await rcloneManager.setupServer()
                }

            } catch {
                await MainActor.run {
                    isGenerating = false

                    showAlert(
                        title: "Certificate Generation Failed",
                        message: "Failed to generate SSL certificate: \(error.localizedDescription)\n\nPlease check the console logs for more details."
                    )
                }
            }
        }
    }

    // MARK: - Export Certificates
    private func exportCertificates() {
        guard let certPath = SharedData.sslCertificatePath,
              let keyPath = SharedData.sslKeyPath,
              FileManager.default.fileExists(atPath: certPath),
              FileManager.default.fileExists(atPath: keyPath) else {
            showAlert(
                title: "Export Failed",
                message: "Certificate or key file not found"
            )
            return
        }

        // Create folder with both certificates
        let folderURL = createCertificateFolder(certPath: certPath, keyPath: keyPath)
        guard let folderURL = folderURL else {
            showAlert(
                title: "Export Failed",
                message: "Failed to create certificate folder"
            )
            return
        }

#if os(macOS)
        exportCertificateMacOS(folderPath: folderURL.path)
#else
        exportCertificateiOS(folderPath: folderURL.path)
#endif
    }

    private func createCertificateFolder(certPath: String, keyPath: String) -> URL? {
        let tempDir = FileManager.default.temporaryDirectory
        let folderURL = tempDir.appendingPathComponent("enter_space_certificates")

        // Remove existing folder if present
        try? FileManager.default.removeItem(at: folderURL)

        do {
            // Create folder
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true, attributes: nil)

            // Copy certificate
            let certDestURL = folderURL.appendingPathComponent("certificate.pem")
            try FileManager.default.copyItem(atPath: certPath, toPath: certDestURL.path)

            // Copy private key
            let keyDestURL = folderURL.appendingPathComponent("private_key.pem")
            try FileManager.default.copyItem(atPath: keyPath, toPath: keyDestURL.path)

            return folderURL
        } catch {
            print("Failed to create folder: \(error)")
            return nil
        }
    }

#if os(macOS)
    private func exportCertificateMacOS(folderPath: String) {
        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        savePanel.nameFieldStringValue = "enter_space_certificates"
        savePanel.title = "Export SSL Certificates"
        savePanel.message = "Choose where to save the certificate folder"
        savePanel.prompt = "Export"

        savePanel.begin { response in
            if response == .OK, let url = savePanel.url {
                do {
                    // Remove existing if present
                    try? FileManager.default.removeItem(at: url)

                    try FileManager.default.copyItem(atPath: folderPath, toPath: url.path)
                    self.showAlert(
                        title: "Export Successful",
                        message: "Certificates exported to:\n\(url.path)\n\nFolder contains:\n• certificate.pem (public)\n• private_key.pem (private)"
                    )
                } catch {
                    self.showAlert(
                        title: "Export Failed",
                        message: "Failed to export certificates: \(error.localizedDescription)"
                    )
                }
            }
        }
    }
#else
    private func exportCertificateiOS(folderPath: String) {
        let folderURL = URL(fileURLWithPath: folderPath)

        // Share individual PEM files — iOS share sheet can't handle directories
        let certFile = folderURL.appendingPathComponent("certificate.pem")
        let keyFile = folderURL.appendingPathComponent("private_key.pem")

        let activityViewController = UIActivityViewController(
            activityItems: [certFile, keyFile],
            applicationActivities: nil
        )

        // Walk to the topmost presented view controller for reliable presentation
        guard let windowScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first,
              let window = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first,
              var topVC = window.rootViewController else {
            showAlert(title: "Export Failed", message: "Unable to present share sheet")
            return
        }
        while let presented = topVC.presentedViewController {
            topVC = presented
        }

        // For iPad, set source view
        if let popoverController = activityViewController.popoverPresentationController {
            popoverController.sourceView = topVC.view
            popoverController.sourceRect = CGRect(x: topVC.view.bounds.midX,
                                                   y: topVC.view.bounds.midY,
                                                   width: 0, height: 0)
            popoverController.permittedArrowDirections = []
        }

        topVC.present(activityViewController, animated: true)
    }
#endif

    // MARK: - Import Certificates (Two-Step Process)
    private func startImportCertificates() {
        importStep = .selectingPublicCert
        importedCertPath = nil

#if os(macOS)
        // On macOS, show alert with callback to open picker
        showAlertWithCallback(
            title: "Import Certificates - Step 1",
            message: "Please select the public certificate file (certificate.pem)",
            onOK: {
                self.importPublicCertMacOS()
            }
        )
#else
        // On iOS, show confirmation dialog with instructions
        showImportInstructions = true
#endif
    }

#if os(macOS)
    private func importPublicCertMacOS() {
        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [.init(filenameExtension: "pem")!]
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.title = "Select Public Certificate"
        openPanel.message = "Select the public certificate file (certificate.pem)"

        openPanel.begin { response in
            if response == .OK, let url = openPanel.url {
                self.processPublicCertImport(from: url)
            } else {
                self.importStep = .none
            }
        }
    }

    private func importPrivateKeyMacOS() {
        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [.init(filenameExtension: "pem")!]
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.allowsMultipleSelection = false
        openPanel.title = "Select Private Key"
        openPanel.message = "Select the private key file (private_key.pem)"

        openPanel.begin { response in
            if response == .OK, let url = openPanel.url {
                self.processPrivateKeyImport(from: url)
            } else {
                self.importStep = .none
            }
        }
    }
#else
    private func importPublicCertiOS() {
        let delegate = ImportCertificateDelegate { url in
            self.processPublicCertImport(from: url)
        }
        documentPickerDelegate = delegate

        let documentPicker = UIDocumentPickerViewController(forOpeningContentTypes: [.init(filenameExtension: "pem")!])
        documentPicker.allowsMultipleSelection = false
        documentPicker.delegate = delegate

        // iOS doesn't support custom messages, but we can use title
        // Note: UIDocumentPickerViewController doesn't expose title property
        // The system shows "Select a document"

        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first,
           let rootViewController = window.rootViewController {

            // Dismiss any existing presented controllers first
            if let presented = rootViewController.presentedViewController {
                presented.dismiss(animated: false) {
                    rootViewController.present(documentPicker, animated: true)
                }
            } else {
                rootViewController.present(documentPicker, animated: true)
            }
        }
    }

    private func importPrivateKeyiOS() {
        let delegate = ImportCertificateDelegate { url in
            self.processPrivateKeyImport(from: url)
        }
        documentPickerDelegate = delegate

        let documentPicker = UIDocumentPickerViewController(forOpeningContentTypes: [.init(filenameExtension: "pem")!])
        documentPicker.allowsMultipleSelection = false
        documentPicker.delegate = delegate

        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first,
           let rootViewController = window.rootViewController {

            // Dismiss any existing presented controllers first
            if let presented = rootViewController.presentedViewController {
                presented.dismiss(animated: false) {
                    rootViewController.present(documentPicker, animated: true)
                }
            } else {
                rootViewController.present(documentPicker, animated: true)
            }
        }
    }
#endif

    private func processPublicCertImport(from url: URL) {
        guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            showAlert(
                title: "Import Failed",
                message: "Could not access app group container"
            )
            importStep = .none
            return
        }

        let certsDir = appGroupUrl.appendingPathComponent("Certificates", isDirectory: true)

        do {
            try? FileManager.default.createDirectory(at: certsDir, withIntermediateDirectories: true, attributes: nil)

            let timestamp = Int(Date().timeIntervalSince1970)
            let certPath = certsDir.appendingPathComponent("imported_cert_\(timestamp).pem").path

            let _ = url.startAccessingSecurityScopedResource()
            defer { url.stopAccessingSecurityScopedResource() }

            try FileManager.default.copyItem(atPath: url.path, toPath: certPath)

            importedCertPath = certPath
            importStep = .selectingPrivateKey

#if os(macOS)
            // On macOS, show alert with callback to open picker
            showAlertWithCallback(
                title: "Import Certificates - Step 2",
                message: "Public certificate imported. Now select the private key file (private_key.pem)",
                onOK: {
                    self.importPrivateKeyMacOS()
                }
            )
#else
            // On iOS, show confirmation dialog for step 2
            // Short delay to let the first picker dismiss fully
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.showImportInstructions = true
            }
#endif

        } catch {
            showAlert(
                title: "Import Failed",
                message: "Failed to import public certificate: \(error.localizedDescription)"
            )
            importStep = .none
        }
    }

    private func processPrivateKeyImport(from url: URL) {
        guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
            showAlert(
                title: "Import Failed",
                message: "Could not access app group container"
            )
            importStep = .none
            return
        }

        let certsDir = appGroupUrl.appendingPathComponent("Certificates", isDirectory: true)

        do {
            try? FileManager.default.createDirectory(at: certsDir, withIntermediateDirectories: true, attributes: nil)

            let timestamp = Int(Date().timeIntervalSince1970)
            let keyPath = certsDir.appendingPathComponent("imported_key_\(timestamp).pem").path

            let _ = url.startAccessingSecurityScopedResource()
            defer { url.stopAccessingSecurityScopedResource() }

            try FileManager.default.copyItem(atPath: url.path, toPath: keyPath)

            // Save both paths
            if let certPath = importedCertPath {
                SharedData.sslCertificatePath = certPath
                SharedData.sslKeyPath = keyPath

                checkCertificateStatus()

                showAlert(
                    title: "Import Successful",
                    message: "Certificates imported successfully!\n\n✓ Public certificate\n✓ Private key"
                )

                // Restart rclone if external HTTPS is enabled
                if SharedData.enableExternalHTTPS {
                    Task {
                        await rcloneManager.setupServer()
                    }
                }
            }

            importStep = .none
            importedCertPath = nil

        } catch {
            showAlert(
                title: "Import Failed",
                message: "Failed to import private key: \(error.localizedDescription)"
            )
            importStep = .none
            importedCertPath = nil
        }
    }

    // MARK: - Alert Helper
    private func showAlert(title: String, message: String) {
#if os(macOS)
        showMacAlert(title: title, message: message)
#else
        alertTitle = title
        alertMessage = message
        showingAlert = true
#endif
    }

#if os(macOS)
    private func showAlertWithCallback(title: String, message: String, onOK: @escaping () -> Void) {
        let alertView = SSLCertificateAlertView(
            title: title,
            message: message,
            onClose: onOK
        )

        let hostingController = NSHostingController(rootView: alertView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = title
        window.setContentSize(NSSize(width: 450, height: 200))
        window.styleMask = [.titled, .closable]
        window.center()

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func showMacAlert(title: String, message: String) {
        let alertView = SSLCertificateAlertView(
            title: title,
            message: message,
            onClose: { }
        )

        let hostingController = NSHostingController(rootView: alertView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = title
        window.setContentSize(NSSize(width: 450, height: 200))
        window.styleMask = [.titled, .closable]
        window.center()

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
#endif
}

// Custom label style for bullet points
struct BulletPointLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .top, spacing: 4) {
            configuration.icon
                .font(.system(size: 4))
            configuration.title
        }
    }
}

#if os(macOS)
struct SSLCertificateAlertView: View {
    let title: String
    let message: String
    let onClose: () -> Void

    var isError: Bool {
        title.contains("Failed") || title.contains("Error") || title.contains("Required")
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: isError ? "exclamationmark.triangle" : "checkmark.seal.fill")
                .font(.system(size: 40))
                .foregroundColor(isError ? .orange : .green)

            Text(title)
                .font(.headline)

            Text(message)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .font(.subheadline)

            Button("OK") {
                onClose()
                closeWindow()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding()
        .frame(width: 450)
    }

    private func closeWindow() {
        if let window = NSApp.windows.first(where: { $0.title == title }) {
            window.close()
        }
    }
}
#endif

#if os(iOS)
import UIKit

// Document picker delegate for iOS certificate import
class ImportCertificateDelegate: NSObject, UIDocumentPickerDelegate {
    var onImport: ((URL) -> Void)?

    init(onImport: @escaping (URL) -> Void) {
        self.onImport = onImport
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        onImport?(url)
    }
}
#endif

#Preview {
    SSLCertificateView()
        .environmentObject(RcloneManager())
        .padding()
}
