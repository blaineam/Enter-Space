//
//  MacShareViewController.swift
//  EnterSpaceShareMac
//
//  macOS Share Extension entry point. Mirrors the iOS extension UI (5 actions:
//  open in code editor / media gallery, save to remote, secure drop send, add
//  folder bookmark) but uses AppKit + NSExtensionRequestHandling instead of
//  UIKit + extensionContext.open(_:). Auto-launches the host app on commit
//  via NSWorkspace.shared.open(_:) — the macOS equivalent of the iOS
//  responder-chain dance.
//
//  Shares the same App Group inbox as the iOS extension via ShareInbox.swift,
//  so the host app's existing ShareEntryDispatcher pipeline picks the queued
//  actions up unchanged on launch / focus.
//

#if canImport(AppKit)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import os

private let macShareLogger = os.Logger(
    subsystem: "com.blainemiller.ReSpace.EnterSpaceShareMac",
    category: "MacShareViewController"
)

@objc(MacShareViewController)
final class MacShareViewController: NSViewController {

    private var hostingController: NSHostingController<MacShareSheetRoot>?

    override func loadView() {
        // SwiftUI hosts everything; an empty NSView is fine as the
        // backing stage for the hosting controller's view.
        view = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 480))
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        let attachments = collectAttachments()
        macShareLogger.info("Collected \(attachments.count) attachments")

        let root = MacShareSheetRoot(
            attachmentCount: attachments.count,
            onSelect: { [weak self] kind in
                Task { [weak self] in
                    await self?.commitAction(kind: kind, attachments: attachments)
                }
            },
            onCancel: { [weak self] in
                self?.cancelRequest()
            }
        )

        let hosting = NSHostingController(rootView: root)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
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
            macShareLogger.error("App Group inbox missing — cannot stage files")
            cancelRequest()
            return
        }

        // One subfolder per share invocation so siblings from old
        // shares don't bleed into the gallery / file browser views.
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
            macShareLogger.error("Nothing was successfully staged; bailing")
            cancelRequest()
            return
        }

        // Split the staged items into two buckets:
        //  • "in-place"  — original user-picked URLs that we'll hand to
        //    the host via Launch Services so the host gets first-party
        //    sandbox access (same path "Open With" uses). No copy.
        //  • "inbox"     — synthetic NSData payloads we already wrote
        //    into the App Group; the host can read them directly.
        var inPlaceURLs: [URL] = []

        for item in staged {
            // Same kind-resolution rules as the iOS extension —
            // openMediaGallery on a folder switches to the folder
            // variant, openInCodeEditor on a folder stays as is so the
            // host opens the local file browser into that folder.
            let actualKind: ShareInbox.PendingShareActionKind = {
                switch kind {
                case .openMediaGalleryFolder, .addFolderBookmark:
                    return item.isDirectory ? kind : .openInMediaGallery
                case .openInMediaGallery:
                    return item.isDirectory ? .openMediaGalleryFolder : kind
                case .openInCodeEditor, .saveToRemote, .secureDropSend, .openInTimePortal:
                    // openInTimePortal accepts both files and folders — the host
                    // dispatcher decides what to do with each. No remap needed here.
                    return kind
                }
            }()

            // Canonicalize via standardizedFileURL so the path written
            // here matches what application(_:open:URLs:) gets from
            // Launch Services on the host side (macOS may rewrite
            // /var/... ↔ /private/var/... between the two processes).
            let action = ShareInbox.PendingShareAction(
                kind: actualKind,
                localPath: item.url.standardizedFileURL.path,
                bookmarkBase64: nil,
                displayName: item.url.lastPathComponent,
                isDirectory: item.isDirectory
            )
            ShareInbox.appendPendingShareAction(action)
            if item.isInPlace {
                inPlaceURLs.append(item.url)
            }
            macShareLogger.info(
                "Queued \(actualKind.rawValue, privacy: .public) for \(item.url.lastPathComponent, privacy: .public) (\(item.isInPlace ? "launch-services" : "inbox-copy", privacy: .public))"
            )
        }

        // Hand the in-place URLs to the host app via Launch Services.
        // This is the same mechanism Finder's "Open With" uses, and
        // it's the documented way for a sandboxed share extension to
        // give the host first-party access to user-picked files
        // without copying. The host's `application(_:open:URLs:)`
        // delegate fires with each URL ALREADY scoped by Launch
        // Services — the host then mints its own bookmarks via
        // BookmarkManager so access persists across launches.
        await MainActor.run {
            // Resolve the host app via THIS extension's bundle path —
            // not via LSCopyApplicationURLsForBundleIdentifier, which
            // would return whatever copy of Enter Space.app Launch
            // Services picked as canonical (often /Applications/...
            // when an older build is installed there). The share
            // extension lives at <hostApp>/Contents/PlugIns/<this>.appex
            // so the host is exactly three parent dirs up.
            let hostAppURL = Bundle.main.bundleURL
                .deletingLastPathComponent()  // PlugIns
                .deletingLastPathComponent()  // Contents
                .deletingLastPathComponent()  // Enter Space.app
            macShareLogger.info("Routing share to host at \(hostAppURL.path, privacy: .public)")
            if !inPlaceURLs.isEmpty {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.open(
                    inPlaceURLs,
                    withApplicationAt: hostAppURL,
                    configuration: config,
                    completionHandler: { _, error in
                        if let error {
                            macShareLogger.error("Launch Services handoff failed: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                )
            } else {
                // No in-place URLs (only NSData copies) — wake the host
                // app via the deep-link path so the drain still runs.
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                let url = URL(string: "enterspace://share-drained")!
                NSWorkspace.shared.open(
                    [url],
                    withApplicationAt: hostAppURL,
                    configuration: config,
                    completionHandler: { _, _ in }
                )
            }
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        }
    }

    private func cancelRequest() {
        extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    // MARK: - Staging

    private struct StagedItem {
        let url: URL
        let isDirectory: Bool
        /// True when `url` is the user's ORIGINAL location (we'll hand
        /// it to the host via Launch Services). False when `url` is an
        /// App Group inbox copy of an NSData payload (no Launch
        /// Services handoff possible — host reads it directly).
        let isInPlace: Bool
    }

    /// Capture the user's ORIGINAL URL (no copy, no bookmark). The
    /// caller hands these URLs to Launch Services via
    /// `NSWorkspace.shared.open(_:withApplicationAt:configuration:)`
    /// so the host process gets first-party sandbox access for them.
    /// NSData payloads (web-clipped text, etc.) fall through to an
    /// App Group inbox write since there's no underlying URL to
    /// hand off.
    private func stage(provider: NSItemProvider, into inbox: URL) async -> StagedItem? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            do {
                let item = try await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier)
                if let url = item as? URL ?? Self.urlFromOpaque(item) {
                    return inPlaceItem(url: url)
                }
            } catch {
                macShareLogger.error("loadItem(fileURL) failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        for typeID in provider.registeredTypeIdentifiers {
            do {
                let item = try await provider.loadItem(forTypeIdentifier: typeID)
                if let data = item as? Data {
                    let ext = UTType(typeID)?.preferredFilenameExtension ?? "bin"
                    let dest = inbox.appendingPathComponent("share-\(UUID().uuidString.prefix(8)).\(ext)")
                    try data.write(to: dest, options: .atomic)
                    return StagedItem(url: dest, isDirectory: false, isInPlace: false)
                }
                if let url = item as? URL ?? Self.urlFromOpaque(item) {
                    return inPlaceItem(url: url)
                }
            } catch {
                continue
            }
        }
        return nil
    }

    /// Wrap a user-picked URL as an in-place item. We need the
    /// `isDirectory` flag at queue time so the host can decide whether
    /// to route an `openInMediaGallery` to the folder variant. Reading
    /// it here is fine — the share extension still owns the temporary
    /// scope NSItemProvider granted us at this point.
    private func inPlaceItem(url: URL) -> StagedItem? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return nil
        }
        return StagedItem(url: url, isDirectory: isDir.boolValue, isInPlace: true)
    }


    private static func urlFromOpaque(_ item: NSSecureCoding?) -> URL? {
        if let u = item as? URL { return u }
        if let s = item as? String { return URL(fileURLWithPath: s) }
        if let d = item as? Data, let s = String(data: d, encoding: .utf8) {
            return URL(string: s)
        }
        return nil
    }
}

// MARK: - SwiftUI

private struct MacShareSheetRoot: View {
    let attachmentCount: Int
    let onSelect: (ShareInbox.PendingShareActionKind) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Enter Space").font(.headline)
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 8)

            Text(attachmentCount == 1 ? "1 item shared" : "\(attachmentCount) items shared")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.bottom, 12)

            ScrollView {
                VStack(spacing: 10) {
                    actionButton(
                        title: ShareInbox.paidTitle(String(localized: "Open in Code Editor")),
                        icon: "doc.text",
                        kind: .openInCodeEditor
                    )
                    actionButton(
                        title: "Open in Media Gallery",
                        icon: "photo.on.rectangle.angled",
                        kind: .openInMediaGallery
                    )
                    actionButton(
                        title: ShareInbox.paidTitle(String(localized: "Save to Remote")),
                        icon: "square.and.arrow.down.on.square",
                        kind: .saveToRemote
                    )
                    actionButton(
                        title: ShareInbox.paidTitle(String(localized: "Send via Secure Drop")),
                        icon: "lock.icloud",
                        kind: .secureDropSend
                    )
                    actionButton(
                        title: "Add to Enter Space (Folder)",
                        icon: "folder.badge.plus",
                        kind: .addFolderBookmark
                    )
                    // "Open in Time Portal" — surfaces version history for any
                    // shared file/folder that lives inside a backed-up source.
                    // First-pass filter: hide entirely when no sync is currently
                    // eligible (cheap check, no URL resolution needed). The host
                    // dispatcher still toasts on per-file misses, so the UI here
                    // is the "obviously no" case; the dispatcher handles "maybe."
                    if ShareInbox.hasAnyTimePortalEligiblePath() {
                        actionButton(
                            title: ShareInbox.paidTitle(String(localized: "Open in Time Portal")),
                            icon: "clock.arrow.circlepath",
                            kind: .openInTimePortal
                        )
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 16)
        }
        .frame(width: 460, height: 480)
    }

    private func actionButton(title: String,
                              icon: String,
                              kind: ShareInbox.PendingShareActionKind) -> some View {
        Button {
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
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#endif
