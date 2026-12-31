//
//  ShareViewController.swift
//  EnterSpaceShare
//
//  iOS Share Extension entry point. Presents a SwiftUI sheet that lets the
//  user pick "Open in Code Editor" or "Open in Media Gallery" for the items
//  the user shared. Selected actions are copied into the App Group and queued
//  for the main app via `ShareInbox.appendPendingShareAction(_:)`.
//
//  The main app drains the queue on `applicationDidBecomeActive`.
//
//  IMPORTANT: This file lives outside the Xcode project's filesystem-
//  synchronized groups. To activate the Share Extension you must:
//    1. In Xcode → File → New → Target → Share Extension, name it
//       "EnterSpaceShare", bundle id `com.blainemiller.ReSpace.EnterSpaceShare`.
//    2. Delete Xcode's stub `ShareViewController.swift`, `Info.plist`, and
//       `MainInterface.storyboard`.
//    3. Drag this folder into the new target, choosing "Create folder
//       references" and adding to the EnterSpaceShare target.
//    4. Set the target's Info.plist to `EnterSpaceShare/Info.plist` and
//       its Code Sign Entitlements to `EnterSpaceShare/EnterSpaceShare.entitlements`.
//    5. Add `EnterSpaceShared/ShareInbox.swift` to the EnterSpaceShare
//       target's Compile Sources (the only EnterSpaceShared file the
//       extension needs — the host app's full SharedData has too many
//       transitive deps for an extension target).
//

#if canImport(UIKit)
import UIKit
import SwiftUI
import Social
import UniformTypeIdentifiers
import os

private let shareLogger = os.Logger(
    subsystem: "com.blainemiller.ReSpace.EnterSpaceShare",
    category: "ShareViewController"
)

@objc(ShareViewController)
class ShareViewController: UIViewController {

    private var hostingController: UIHostingController<ShareSheetRoot>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let attachments = collectAttachments()
        shareLogger.info("Collected \(attachments.count) attachments")

        let root = ShareSheetRoot(
            attachmentCount: attachments.count,
            onSelect: { [weak self] kind in
                Task { [weak self] in
                    await self?.commitAction(kind: kind, attachments: attachments)
                }
            },
            onCancel: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            }
        )

        let hosting = UIHostingController(rootView: root)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hosting.didMove(toParent: self)
        hostingController = hosting
    }

    // MARK: - Attachment Collection

    private func collectAttachments() -> [NSItemProvider] {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else { return [] }
        return items.flatMap { $0.attachments ?? [] }
    }

    // MARK: - Commit Action

    private func commitAction(kind: ShareInbox.PendingShareActionKind,
                              attachments: [NSItemProvider]) async {
        guard let inboxRoot = ShareInbox.shareInboxDirectory() else {
            shareLogger.error("App Group inbox missing — cannot stage files")
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            return
        }
        // Each share gets its own subfolder. The Media Gallery
        // targets the file's PARENT directory and lists every sibling
        // — sharing into the inbox root meant a single-file share
        // showed up alongside leftovers from previous shares (and
        // crashed when the gallery tried to play those orphan
        // entries). Per-share subfolder isolates each invocation.
        let perShareInbox = inboxRoot.appendingPathComponent(
            "share-\(UUID().uuidString)",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: perShareInbox, withIntermediateDirectories: true)

        var staged: [StagedItem] = []

        for provider in attachments {
            if let result = await stage(provider: provider, into: perShareInbox) {
                staged.append(result)
            }
        }

        if staged.isEmpty {
            shareLogger.error("Nothing was successfully staged; bailing")
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            return
        }

        for item in staged {
            // Pick the most-specific kind for what was actually
            // shared. saveToRemote and secureDropSend are
            // kind-agnostic. openInCodeEditor on a folder stays as
            // openInCodeEditor — the host opens a local file browser
            // into the folder rather than redirecting to the media
            // gallery (which was a wrong-app surprise for the user).
            let actualKind: ShareInbox.PendingShareActionKind = {
                switch kind {
                case .openMediaGalleryFolder, .addFolderBookmark:
                    return item.isDirectory ? kind : .openInMediaGallery
                case .openInMediaGallery:
                    return item.isDirectory ? .openMediaGalleryFolder : kind
                case .openInCodeEditor, .saveToRemote, .secureDropSend, .openInTimePortal:
                    // openInTimePortal lives at file OR folder granularity — the host
                    // resolves the shared path to its covering ScheduledSync, no remap.
                    return kind
                }
            }()

            let action = ShareInbox.PendingShareAction(
                kind: actualKind,
                localPath: item.url.path,
                bookmarkBase64: item.bookmark?.base64EncodedString(),
                displayName: item.url.lastPathComponent,
                isDirectory: item.isDirectory
            )
            ShareInbox.appendPendingShareAction(action)
            shareLogger.info(
                "Queued \(actualKind.rawValue, privacy: .public) for \(item.url.lastPathComponent, privacy: .private) (\(item.bookmark != nil ? "in-place" : "inbox", privacy: .public))"
            )
        }

        // Wake the host app right after queueing so the user doesn't
        // have to manually switch back to Enter Space. We try two
        // paths in order:
        //   1. extensionContext.open(_:completionHandler:) — works on
        //      modern iOS for share extensions despite older docs
        //      saying it's action-extension only.
        //   2. Walk the responder chain for any object that responds
        //      to `openURL:` — the historical reliable fallback.
        await MainActor.run {
            let url = URL(string: "enterspace://share-drained")!
            extensionContext?.open(url) { [weak self] success in
                // Completion handler is nonisolated — hop back to the
                // main actor for the responder-chain walk and request
                // completion (both touch UIKit / extensionContext state).
                Task { @MainActor in
                    if !success {
                        _ = self?.openHostApp(url: url)
                    }
                    self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
                }
            }
        }
    }

    /// Result of staging one provider: the URL to record in the action
    /// (either an in-place URL or an inbox copy), whether it's a
    /// directory, and an optional security-scoped bookmark for the
    /// in-place case so the host app can re-acquire access later.
    private struct StagedItem {
        let url: URL
        let isDirectory: Bool
        let bookmark: Data?
    }

    /// Stage one provider. Prefers an in-place URL + security-scoped
    /// bookmark (so the host edits / views the file in its original
    /// location, no copy) and falls back to copying into the App Group
    /// inbox for anything the source app only lends us temporarily.
    private func stage(provider: NSItemProvider, into inbox: URL) async -> StagedItem? {
        // Prefer file URL representation when available — this is what
        // Files.app / Finder hands us, and it's the one we can bookmark.
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            do {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
                if let url = item as? URL ?? Self.urlFromOpaque(item) {
                    // A temp export (Photos videos) vanishes once we exit;
                    // bookmarking it leaves the host a dangling path.
                    if !Self.isEphemeral(url), let inPlace = bookmarkInPlace(url: url) {
                        return inPlace
                    }
                    if let copy = Self.copyIntoInbox(source: url, inbox: inbox,
                                                     suggestedName: provider.suggestedName) {
                        return copy
                    }
                }
            } catch {
                shareLogger.error("loadItem(fileURL) failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        // Media / data shares (Photos): ask for a FILE representation and
        // copy it into the inbox inside the completion handler. The file
        // iOS hands back is deleted as soon as that handler returns, and
        // loading a video as Data instead would blow the extension's
        // memory budget. Never bookmark these — they're Photos' temp
        // exports, gone by the time the host app looks (7.1.1 bug:
        // "could not be found … after being shared").
        for typeID in provider.registeredTypeIdentifiers {
            guard let type = UTType(typeID), type.conforms(to: .data) else { continue }
            if let copy = await Self.copyFileRepresentation(of: provider, typeID: typeID, into: inbox) {
                return copy
            }
        }

        // Last resort: whatever loadItem gives us, written straight into the inbox.
        for typeID in provider.registeredTypeIdentifiers {
            do {
                let item = try await provider.loadItem(forTypeIdentifier: typeID)
                if let data = item as? Data {
                    let ext = UTType(typeID)?.preferredFilenameExtension ?? "bin"
                    let dest = inbox.appendingPathComponent("share-\(UUID().uuidString.prefix(8)).\(ext)")
                    try data.write(to: dest, options: .atomic)
                    return StagedItem(url: dest, isDirectory: false, bookmark: nil)
                }
                if let url = item as? URL ?? Self.urlFromOpaque(item),
                   let copy = Self.copyIntoInbox(source: url, inbox: inbox,
                                                 suggestedName: provider.suggestedName) {
                    return copy
                }
            } catch {
                continue
            }
        }
        return nil
    }

    /// Copy the provider's file representation for `typeID` into the inbox.
    /// The copy must finish inside the completion handler — iOS deletes the
    /// temporary file the moment it returns.
    private static func copyFileRepresentation(of provider: NSItemProvider,
                                               typeID: String,
                                               into inbox: URL) async -> StagedItem? {
        let suggestedName = provider.suggestedName
        return await withCheckedContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, error in
                guard let url else {
                    shareLogger.error("loadFileRepresentation(\(typeID, privacy: .public)) failed: \(error?.localizedDescription ?? "no URL", privacy: .public)")
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: copyIntoInbox(source: url, inbox: inbox,
                                                             suggestedName: suggestedName))
            }
        }
    }

    /// True for URLs the source app only lends us for the duration of the
    /// share — temp / cache exports that won't exist when the host app runs.
    private static func isEphemeral(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().path
        return path.hasPrefix(tmp)
            || path.contains("/tmp/")
            || path.contains("/Library/Caches/")
            || path.contains("/PluginKitPlugin/")
    }

    /// Snapshot a security-scoped bookmark for an in-place URL the
    /// share extension was handed. The host app uses this to
    /// re-acquire access later — so editing/viewing happens in the
    /// original location and folders aren't deep-copied into the App
    /// Group inbox. Returns nil when bookmarking isn't possible
    /// (the host will then fall back to the inbox copy path).
    private func bookmarkInPlace(url: URL) -> StagedItem? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return nil
        }
        // iOS doesn't expose the macOS `withSecurityScope` flag; the
        // private bookmark format that share extensions can hand back
        // to the host is just the standard one. Empty options work.
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return nil
        }
        return StagedItem(url: url, isDirectory: isDir.boolValue, bookmark: data)
    }

    /// Copy `source` into the per-share inbox. Uses the provider's
    /// suggested name (e.g. "IMG_1234") over Photos' UUID temp filename.
    private static func copyIntoInbox(source: URL, inbox: URL, suggestedName: String? = nil) -> StagedItem? {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir) else {
            shareLogger.error("copyIntoInbox: source missing at \(source.path, privacy: .private)")
            return nil
        }

        let fileName: String = {
            guard let name = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, !name.contains("/") else { return source.lastPathComponent }
            let ext = source.pathExtension
            if ext.isEmpty || (name as NSString).pathExtension.caseInsensitiveCompare(ext) == .orderedSame {
                return name
            }
            return "\(name).\(ext)"
        }()
        let dest = inbox.appendingPathComponent(fileName)
        // If a previous share left a same-named file, prefix with a unique tag.
        let finalDest: URL
        if FileManager.default.fileExists(atPath: dest.path) {
            let prefix = UUID().uuidString.prefix(6)
            finalDest = inbox.appendingPathComponent("\(prefix)-\(fileName)")
        } else {
            finalDest = dest
        }

        do {
            try FileManager.default.copyItem(at: source, to: finalDest)
            return StagedItem(url: finalDest, isDirectory: isDir.boolValue, bookmark: nil)
        } catch {
            shareLogger.error("copyItem failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// `NSSecureCoding` opaque container — sometimes Data, sometimes NSURL,
    /// sometimes NSString. Squeeze any URL out of it.
    private static func urlFromOpaque(_ item: NSSecureCoding?) -> URL? {
        if let u = item as? URL { return u }
        if let s = item as? String { return URL(fileURLWithPath: s) }
        if let d = item as? Data, let s = String(data: d, encoding: .utf8) {
            return URL(string: s)
        }
        return nil
    }

    // MARK: - Open Host App

    /// Walk the responder chain to find an object that responds to `openURL:`.
    /// This is the documented workaround for Share Extensions wanting to open
    /// the host app — `extensionContext.open(_:)` is unavailable for the
    /// `com.apple.share-services` extension point.
    @MainActor
    private func openHostApp(url: URL) -> Bool {
        var responder: UIResponder? = self
        let selector = NSSelectorFromString("openURL:")
        while responder != nil {
            if let app = responder as? UIApplication, app.responds(to: selector) {
                _ = app.perform(selector, with: url)
                return true
            }
            responder = responder?.next
        }
        return false
    }
}

// MARK: - SwiftUI

private struct ShareSheetRoot: View {
    let attachmentCount: Int
    let onSelect: (ShareInbox.PendingShareActionKind) -> Void
    let onCancel: () -> Void

    /// SwiftUI's environment-provided URL opener. Inside a share
    /// extension this still routes through the system, so a custom
    /// scheme like `enterspace://` will launch the host app even
    /// though `extensionContext.open(_:)` is documented as
    /// share-extension-unsupported. This is what auto-launches Enter
    /// Space after the user picks an action.
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text(attachmentCount == 1 ? "1 item shared" : "\(attachmentCount) items shared")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                ScrollView {
                    VStack(spacing: 12) {
                        actionButton(
                            title: ShareInbox.paidTitle("Open in Code Editor"),
                            icon: "doc.text",
                            kind: .openInCodeEditor
                        )
                        actionButton(
                            title: "Open in Media Gallery",
                            icon: "photo.on.rectangle.angled",
                            kind: .openInMediaGallery
                        )
                        actionButton(
                            title: ShareInbox.paidTitle("Save to Remote"),
                            icon: "square.and.arrow.down.on.square",
                            kind: .saveToRemote
                        )
                        actionButton(
                            title: ShareInbox.paidTitle("Send via Secure Drop"),
                            icon: "lock.icloud",
                            kind: .secureDropSend
                        )
                        actionButton(
                            title: "Add to Enter Space (Folder)",
                            icon: "folder.badge.plus",
                            kind: .addFolderBookmark
                        )
                        // First-pass filter: hide entirely when no sync is currently
                        // eligible. The host dispatcher still toasts on per-file
                        // misses, so this only filters the "obviously no" case.
                        if ShareInbox.hasAnyTimePortalEligiblePath() {
                            actionButton(
                                title: ShareInbox.paidTitle("Open in Time Portal"),
                                icon: "clock.arrow.circlepath",
                                kind: .openInTimePortal
                            )
                        }
                    }
                    .padding(.horizontal)
                }

                Spacer()
            }
            .padding(.top, 24)
            .navigationTitle("Enter Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
            }
        }
    }

    private func actionButton(title: String,
                              icon: String,
                              kind: ShareInbox.PendingShareActionKind) -> some View {
        Button {
            // Fire the SwiftUI openURL action FIRST so iOS gets the
            // launch request while we still own user interaction.
            // ShareViewController's commitAction will complete the
            // request shortly after; by then iOS has already begun
            // bringing Enter Space to the foreground.
            openURL(URL(string: "enterspace://share-drained")!)
            onSelect(kind)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .frame(width: 24)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
                    .font(.caption)
            }
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

#endif
