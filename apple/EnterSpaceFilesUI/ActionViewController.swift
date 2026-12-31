//
//  ActionViewController.swift
//  EnterSpaceFilesUI
//
//  File Provider UI extension for Enter Space - handles Public Link action
//

import UIKit
import SwiftUI
import FileProvider
import FileProviderUI
import os.log

private let logger = Logger(subsystem: "com.blainemiller.ReSpace.EnterSpaceFilesUI", category: "ActionVC")

class ActionViewController: FPUIActionExtensionViewController {

    private var hostingController: UIHostingController<AnyView>?

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        // Links the Go rclone runtime: a write to a closed socket/pipe must
        // fail with EPIPE rather than kill the extension with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    required init?(coder: NSCoder) {
        signal(SIGPIPE, SIG_IGN)
        super.init(coder: coder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        logger.info("[FPUI] viewDidLoad")
        view.backgroundColor = .systemBackground
    }

    private var currentActionIdentifier: String?

    override func prepare(forAction actionIdentifier: String, itemIdentifiers: [NSFileProviderItemIdentifier]) {
        logger.info("[FPUI] prepare(forAction:) - \(LogRedaction.text(actionIdentifier), privacy: .public), items: \(itemIdentifiers.count)")

        currentActionIdentifier = actionIdentifier

        guard let firstItem = itemIdentifiers.first else {
            showError("No item selected")
            return
        }

        logger.info("[FPUI] Raw identifier: \(LogRedaction.text(firstItem.rawValue), privacy: .public)")

        // Get the domain from the extension context
        let domainIdentifier = extensionContext.domainIdentifier
        logger.info("[FPUI] Domain identifier: \(LogRedaction.text(domainIdentifier?.rawValue ?? "nil"), privacy: .public)")

        // Try to resolve the item using NSFileProviderManager
        Task {
            await resolveItemAndShowUI(itemIdentifier: firstItem, domainIdentifier: domainIdentifier)
        }
    }

    private func resolveItemAndShowUI(itemIdentifier: NSFileProviderItemIdentifier, domainIdentifier: NSFileProviderDomainIdentifier?) async {
        var remoteName: String?
        var filePath: String?
        var fileName: String?

        // Method 1: Try to get user-visible URL from the manager
        if let domainId = domainIdentifier {
            let domain = NSFileProviderDomain(identifier: domainId, displayName: "Enter Space")
            if let manager = NSFileProviderManager(for: domain) {
                do {
                    let url = try await manager.getUserVisibleURL(for: itemIdentifier)
                    logger.info("[FPUI] User visible URL: \(LogRedaction.name(url.path), privacy: .public)")

                    // Parse the URL path to extract remote and file path
                    // URL format: /path/to/CloudStorage/EnterSpace-ReSpaceFiles/remoteName/path/to/file
                    let pathComponents = url.pathComponents
                    if let cloudStorageIndex = pathComponents.firstIndex(of: "CloudStorage"),
                       cloudStorageIndex + 1 < pathComponents.count {
                        // Find the domain folder (e.g., "Enter Space-ReSpaceFiles")
                        let afterCloudStorage = pathComponents.dropFirst(cloudStorageIndex + 1)
                        if afterCloudStorage.first != nil {
                            // Everything after domain folder is remote/path
                            let remainingComponents = Array(afterCloudStorage.dropFirst())
                            if !remainingComponents.isEmpty {
                                remoteName = remainingComponents.first
                                filePath = "/" + remainingComponents.dropFirst().joined(separator: "/")
                                if filePath == "/" {
                                    filePath = "/" + (remainingComponents.first ?? "")
                                }
                                fileName = url.lastPathComponent
                                logger.info("[FPUI] Parsed from URL - Remote: \(LogRedaction.name(remoteName ?? "nil"), privacy: .public), Path: \(LogRedaction.name(filePath ?? "nil"), privacy: .public)")
                            }
                        }
                    }
                } catch {
                    logger.error("[FPUI] Failed to get user visible URL: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                }
            }
        }

        // Method 2: Fallback - try parsing the raw identifier directly
        // Format might be "remoteName/path/to/file" for path-based identifiers
        if remoteName == nil {
            let rawValue = itemIdentifier.rawValue
            let components = rawValue.split(separator: "/", maxSplits: 1)

            if components.count >= 1 {
                let potentialRemote = String(components[0])
                // Check if this looks like a valid remote name (not internal iOS identifier)
                if !potentialRemote.hasPrefix("__") && !potentialRemote.hasPrefix("fs") {
                    remoteName = potentialRemote
                    filePath = components.count > 1 ? "/" + String(components[1]) : "/"
                    fileName = URL(fileURLWithPath: filePath ?? "/").lastPathComponent
                    logger.info("[FPUI] Parsed from raw identifier - Remote: \(LogRedaction.name(remoteName ?? "nil"), privacy: .public), Path: \(LogRedaction.name(filePath ?? "nil"), privacy: .public)")
                }
            }
        }

        // If we still don't have valid values, show error
        guard let remote = remoteName, let path = filePath else {
            await MainActor.run {
                showError("Could not resolve file information.\n\nIdentifier: \(itemIdentifier.rawValue)")
            }
            return
        }

        let name = fileName ?? URL(fileURLWithPath: path).lastPathComponent

        // Time Portal and public links are paid tools; an earlier version of
        // one file (Version History) is not.
        let action = currentActionIdentifier?.components(separatedBy: ".").last ?? ""
        if let tool = FreeTierRules.tool(forAction: action), !FreeAccess.allows(tool: tool) {
            await MainActor.run {
                embedSwiftUIView(PaidActionView { [weak self] in
                    self?.extensionContext.completeRequest()
                })
            }
            return
        }

        // Route to appropriate UI based on action
        let isTimePortalAction = currentActionIdentifier?.contains("TimePortal") ?? false

        if currentActionIdentifier?.contains("VersionHistory") == true {
            let normalizedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            await MainActor.run {
                embedSwiftUIView(ObjectVersionsView(
                    remoteName: remote,
                    filePath: normalizedPath,
                    fileName: name,
                    onDismiss: { [weak self] in self?.extensionContext.completeRequest() }
                ))
            }
            return
        }

        if isTimePortalAction {
            // Check if this is a directory by querying the remote
            var normalizedPath = path
            while normalizedPath.hasPrefix("/") {
                normalizedPath = String(normalizedPath.dropFirst())
            }

            // Check if it's a directory by trying to get file info
            let isDirectory = await checkIfDirectory(remote: remote, path: normalizedPath)
            logger.info("[FPUI] Path '\(LogRedaction.name(normalizedPath), privacy: .public)' isDirectory: \(isDirectory)")

            // Show Time Portal UI
            await MainActor.run {
                showTimePortalUI(remoteName: remote, filePath: path, fileName: name, isDirectory: isDirectory)
            }
        } else {
            // Default: Show Public Link UI
            let supportsLinkSharing = DirectRcloneInterface.shared.checkSupportsPublicLink(remote: remote)
            logger.info("[FPUI] Remote '\(LogRedaction.text(remote), privacy: .public)' supports public links: \(supportsLinkSharing)")

            await MainActor.run {
                showPublicLinkUI(remoteName: remote, filePath: path, fileName: name, supportsLinkSharing: supportsLinkSharing)
            }
        }
    }

    private func showPublicLinkUI(remoteName: String, filePath: String, fileName: String, supportsLinkSharing: Bool) {
        // Use the shared PublicLinkView via wrapper (same as Time Portal)
        let wrapperView = FPUIPublicLinkWrapper(
            remoteName: remoteName,
            filePath: filePath,
            fileName: fileName,
            supportsLinkSharing: supportsLinkSharing,
            onDismiss: { [weak self] in
                self?.extensionContext.completeRequest()
            }
        )

        embedSwiftUIView(wrapperView)
    }

    private func showTimePortalUI(remoteName: String, filePath: String, fileName: String, isDirectory: Bool = false) {
        // Normalize the file path (remove leading slash if present)
        var normalizedPath = filePath
        while normalizedPath.hasPrefix("/") {
            normalizedPath = String(normalizedPath.dropFirst())
        }

        // Create dismiss action for FPUI context
        let dismissAction: () -> Void = { [weak self] in
            self?.extensionContext.completeRequest()
        }

        if isDirectory {
            // For directories, show the full Time Portal with folder browse mode
            logger.info("[FPUI] Showing Time Portal folder browse for: \(LogRedaction.name(normalizedPath), privacy: .public)")

            let wrapperView = FPUITimePortalWrapper(
                remoteName: remoteName,
                currentPath: normalizedPath,
                onDismiss: dismissAction
            )

            embedSwiftUIView(wrapperView)
        } else {
            // For files, show file version timeline
            logger.info("[FPUI] Showing Time Portal file history for: \(LogRedaction.name(normalizedPath), privacy: .public)")
            let fileVersion = FileVersion(
                originalPath: normalizedPath,
                backupPath: "",
                timestamp: Date(),
                size: 0,
                source: .remoteVersioning(remoteName: remoteName)
            )

            let wrapperView = FPUIFileTimelineWrapper(
                file: fileVersion,
                remoteName: remoteName,
                onDismiss: dismissAction
            )

            embedSwiftUIView(wrapperView)
        }
    }

    override func prepare(forError error: Error) {
        logger.error("[FPUI] prepare(forError:) - \(LogRedaction.text(error.localizedDescription), privacy: .public)")

        let nsError = error as NSError
        let description = error.localizedDescription

        // Check if this is an auth or file provider error that needs the main app
        let isFileProviderError = nsError.domain == NSFileProviderErrorDomain
        let isNotAuthenticated = isFileProviderError && nsError.code == NSFileProviderError.notAuthenticated.rawValue

        if isNotAuthenticated {
            let isScryptMiss = description.contains("Encrypted Remote") || description.contains("decryption key")

            logger.info("[FPUI] Auth error detected - showing open app UI")

            // Read the pending crashed path from SharedData to build the URL
            let defaults = UserDefaults(suiteName: ESAppGroup.id)
            defaults?.synchronize()
            let pendingPath = defaults?.string(forKey: "pendingCrashedPath")

            // Build URL to open the main app
            let appURL: URL
            if let path = pendingPath,
               let url = URL(string: "enterspace://open?path=\(path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path)") {
                appURL = url
            } else {
                appURL = URL(string: "enterspace://")!
            }

            let isLockdown = defaults?.string(forKey: "pendingAuthReason") == "lockdown"

            showOpenAppUI(url: appURL, isScryptMiss: isScryptMiss, isLockdown: isLockdown)
            return
        }

        // For non-auth errors, show error with option to open the main app
        showErrorWithAppLink(description)
    }

    private func showOpenAppUI(url: URL, isScryptMiss: Bool, isLockdown: Bool) {
        let openAppView = OpenInAppView(
            isScryptMiss: isScryptMiss,
            isLockdown: isLockdown,
            onOpenApp: { [weak self] in
                self?.extensionContext.open(url) { success in
                    if success {
                        self?.extensionContext.completeRequest()
                    }
                }
            },
            onDismiss: { [weak self] in
                self?.extensionContext.completeRequest()
            }
        )
        embedSwiftUIView(openAppView)
    }

    // MARK: - Private Methods

    /// Check if a path is a directory
    /// Uses a simple heuristic: paths without file extensions are likely directories
    private func checkIfDirectory(remote: String, path: String) async -> Bool {
        // Simple heuristic: if the last path component has no extension, it's likely a directory
        let lastComponent = (path as NSString).lastPathComponent
        let ext = (lastComponent as NSString).pathExtension

        // No extension = likely a directory
        if ext.isEmpty {
            logger.info("[FPUI] Path '\(LogRedaction.name(path), privacy: .public)' has no extension - treating as directory")
            return true
        }

        // Has extension = likely a file
        logger.info("[FPUI] Path '\(LogRedaction.name(path), privacy: .public)' has extension '.\(LogRedaction.text(ext), privacy: .public)' - treating as file")
        return false
    }

    private func embedSwiftUIView<V: View>(_ view: V) {
        logger.info("[FPUI] embedSwiftUIView called")
        let hosting = UIHostingController(rootView: AnyView(view))
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(hosting.view)

        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: self.view.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor)
        ])

        hosting.didMove(toParent: self)
        hostingController = hosting
        logger.info("[FPUI] SwiftUI view embedded successfully")
    }

    private func showError(_ message: String) {
        let errorView = ErrorView(message: message, onOpenApp: nil) { [weak self] in
            self?.extensionContext.cancelRequest(withError: NSError(
                domain: "com.blainemiller.ReSpace.EnterSpaceFilesUI",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: message]
            ))
        }
        embedSwiftUIView(errorView)
    }

    private func showErrorWithAppLink(_ message: String) {
        let errorView = ErrorView(
            message: message,
            onOpenApp: { [weak self] in
                if let url = URL(string: "enterspace://") {
                    self?.extensionContext.open(url) { success in
                        if success {
                            self?.extensionContext.completeRequest()
                        }
                    }
                }
            },
            onDismiss: { [weak self] in
                self?.extensionContext.cancelRequest(withError: NSError(
                    domain: "com.blainemiller.ReSpace.EnterSpaceFilesUI",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: message]
                ))
            }
        )
        embedSwiftUIView(errorView)
    }
}

// MARK: - Paid actions

/// What a paid File Provider action shows without a plan.
struct PaidActionView: View {
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Paid Feature")
                .font(.title2.weight(.semibold))
            Text("This tool is part of a paid plan. Opening and managing the files in your free storage stays free.")
                .multilineTextAlignment(.center)
            Text("Paid plans are optional. Nothing you saved is deleted.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Done", action: onDone)
                .buttonStyle(.borderedProminent)
        }
        .padding(28)
    }
}

// MARK: - Error Types

enum PublicLinkError: LocalizedError {
    case cancelled
    case invalidItem

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Operation was cancelled"
        case .invalidItem:
            return "Invalid item selected"
        }
    }
}

// MARK: - FPUI Public Link Wrapper

/// Wrapper that embeds the SharedPublicLinkView for consistent UI with main app
struct FPUIPublicLinkWrapper: View {
    let remoteName: String
    let filePath: String
    let fileName: String
    let supportsLinkSharing: Bool
    let onDismiss: () -> Void

    var body: some View {
        SharedPublicLinkView(
            remoteName: remoteName,
            filePath: filePath,
            fileName: fileName,
            supportsLinkSharing: supportsLinkSharing,
            onGenerateLink: { expire in
                // Use DirectRcloneInterface for FPUI (doesn't have RcloneManager)
                // This runs on a background thread (handled by SharedPublicLinkView)
                return try DirectRcloneInterface.shared.createPublicLinkSync(
                    remote: remoteName,
                    path: filePath,
                    expire: expire,
                    unlink: false
                )
            },
            onUnlink: {
                // Try to unlink (may fail, that's ok)
                _ = try DirectRcloneInterface.shared.createPublicLinkSync(
                    remote: remoteName,
                    path: filePath,
                    expire: nil,
                    unlink: true
                )
            },
            onDismiss: onDismiss
        )
    }
}

// MARK: - Open In App View

struct OpenInAppView: View {
    let isScryptMiss: Bool
    var isLockdown = false
    let onOpenApp: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: isLockdown ? "lock.fill" : isScryptMiss ? "lock.shield" : "arrow.up.forward.app")
                .font(.system(size: 50))
                .foregroundColor(.accentColor)

            title
                .font(.headline)

            explanation
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            Button(action: onOpenApp) {
                Label("Open Enter Space", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.borderedProminent)

            Button("Cancel") {
                onDismiss()
            }
            .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    private var title: Text {
        if isLockdown { return Text("This storage is locked") }
        return Text(isScryptMiss ? LocalizedStringKey("Encrypted Remote Setup Required") : LocalizedStringKey("Open in Enter Space"))
    }

    private var explanation: Text {
        if isLockdown { return Text("Unlock it in Enter Space, then come back to Files.") }
        if isScryptMiss {
            return Text("This encrypted remote needs to be opened once in Enter Space to securely cache its decryption key. After that, it will work seamlessly in the Files app.")
        }
        return Text("This folder needs to be opened in Enter Space. It may be too large for the Files app's memory limits.")
    }
}

// MARK: - Error View

struct ErrorView: View {
    let message: String
    let onOpenApp: (() -> Void)?
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 50))
                .foregroundColor(.orange)

            Text("Error")
                .font(.headline)

            Text(message)
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            if let onOpenApp = onOpenApp {
                Button(action: onOpenApp) {
                    Label("Open Enter Space", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.borderedProminent)

                Button("Dismiss") {
                    onDismiss()
                }
                .foregroundColor(.secondary)
            } else {
                Button("Dismiss") {
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}

// MARK: - FPUI Time Portal Wrapper Views

/// Simple wrapper that embeds the real TimePortalView with FPUI dismiss support
struct FPUITimePortalWrapper: View {
    let remoteName: String
    let currentPath: String
    let onDismiss: () -> Void

    var body: some View {
        TimePortalView(remoteName: remoteName, currentPath: currentPath)
            .environment(\.fpuiDismissAction, onDismiss)
    }
}

/// Simple wrapper that embeds TimePortalView in single-file mode with FPUI dismiss support
struct FPUIFileTimelineWrapper: View {
    let file: FileVersion
    let remoteName: String
    let onDismiss: () -> Void

    var body: some View {
        // Use TimePortalView with selectedFilePath to show single file history
        TimePortalView(
            remoteName: remoteName,
            currentPath: file.parentPath,
            selectedFilePath: file.originalPath
        )
        .environment(\.fpuiDismissAction, onDismiss)
    }
}
