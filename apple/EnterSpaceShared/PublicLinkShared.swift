//
//  PublicLinkShared.swift
//  EnterSpaceShared
//
//  Shared public link UI and storage for main app and FPE extension
//

import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Stored Public Link

/// Stores information about generated public links
public struct StoredPublicLink: Codable, Identifiable {
    public let id: UUID
    public let url: String
    public let remote: String
    public let path: String
    public let createdAt: Date
    public let expiresAt: Date?
    public let isSecureDrop: Bool?
    public let secureDropEntryId: UUID?

    public init(id: UUID = UUID(), url: String, remote: String, path: String, createdAt: Date, expiresAt: Date?, isSecureDrop: Bool? = nil, secureDropEntryId: UUID? = nil) {
        self.id = id
        self.url = url
        self.remote = remote
        self.path = path
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.isSecureDrop = isSecureDrop
        self.secureDropEntryId = secureDropEntryId
    }

    public var isExpired: Bool {
        guard let expiresAt = expiresAt else { return false }
        return Date() > expiresAt
    }

    /// Key for grouping links by file (remote:path)
    public var fileKey: String {
        "\(remote):\(path)"
    }
}

// MARK: - Public Link Storage

/// Manages persistence of public links in shared app group
public class PublicLinkStorage {
    public static let shared = PublicLinkStorage()

    private let storageKey = "StoredPublicLinks"
    private let defaults: UserDefaults?

    /// `defaults` is injectable so tests never touch the App Group store.
    init(defaults: UserDefaults? = UserDefaults(suiteName: ESAppGroup.id)) {
        self.defaults = defaults
    }

    /// Get all stored links
    public func getAllLinks() -> [StoredPublicLink] {
        guard let data = defaults?.data(forKey: storageKey),
              let links = try? JSONDecoder().decode([StoredPublicLink].self, from: data) else {
            return []
        }
        return links
    }

    /// Save a new public link (allows multiple links per file)
    public func saveLink(_ link: StoredPublicLink) {
        var links = getAllLinks()
        // Check if a link with the same URL already exists (avoid duplicates)
        if !links.contains(where: { $0.url == link.url }) {
            links.append(link)
            saveAll(links)
        }
    }

    /// Get all links for a specific file (returns multiple links)
    public func getLinks(remote: String, path: String) -> [StoredPublicLink] {
        let key = "\(remote):\(path)"
        return getAllLinks().filter { $0.fileKey == key && !$0.isExpired }
    }

    /// Get existing link for a file (returns first non-expired, for backward compatibility)
    public func getLink(remote: String, path: String) -> StoredPublicLink? {
        return getLinks(remote: remote, path: path).first
    }

    /// Remove a specific link by ID
    public func removeLinkById(_ id: UUID) {
        var links = getAllLinks()
        links.removeAll { $0.id == id }
        saveAll(links)
    }

    /// Remove all links for a file
    public func removeAllLinks(remote: String, path: String) {
        let key = "\(remote):\(path)"
        var links = getAllLinks()
        links.removeAll { $0.fileKey == key }
        saveAll(links)
    }

    /// Remove a stored link (backward compatibility - removes all for file)
    public func removeLink(remote: String, path: String) {
        removeAllLinks(remote: remote, path: path)
    }

    /// Remove all expired links (cleanup)
    public func removeExpiredLinks() {
        var links = getAllLinks()
        links.removeAll { $0.isExpired }
        saveAll(links)
    }

    private func saveAll(_ links: [StoredPublicLink]) {
        guard let data = try? JSONEncoder().encode(links) else { return }
        defaults?.set(data, forKey: storageKey)
    }

    /// Parse expiration string to Date
    public static func parseExpiration(_ expiration: String?, from createdAt: Date) -> Date? {
        guard let expiration = expiration, expiration != "none" else { return nil }

        let value = Int(expiration.dropLast()) ?? 0
        let unit = expiration.last

        switch unit {
        case "h": return Calendar.current.date(byAdding: .hour, value: value, to: createdAt)
        case "d": return Calendar.current.date(byAdding: .day, value: value, to: createdAt)
        case "M": return Calendar.current.date(byAdding: .month, value: value, to: createdAt)
        default: return nil
        }
    }
}

// MARK: - Shared Public Link Content View

/// Shared content view for public link UI - used by main app, sheet, window, and FPE extension
/// Uses synchronous closures for link generation so it works in both main app and FPE extension
public struct SharedPublicLinkView: View {
    let remoteName: String
    let filePath: String
    let fileName: String
    let supportsLinkSharing: Bool
    let onGenerateLink: (String?) throws -> String  // expiration -> link URL (runs on background thread)
    let onUnlink: () throws -> Void  // runs on background thread
    let onDismiss: (() -> Void)?

    @State private var selectedExpiration = "none"
    @State private var errorMessage: String?
    @State private var isGenerating = false
    @State private var existingLinks: [StoredPublicLink] = []
    @State private var unlinkingLinkId: UUID?
    @State private var highlightedLinkId: UUID?

    private let expirationOptions = [
        ("none", "No Expiration"),
        ("1h", "1 Hour"),
        ("1d", "1 Day"),
        ("7d", "7 Days"),
        ("30d", "30 Days"),
        ("90d", "90 Days")
    ]

    public init(
        remoteName: String,
        filePath: String,
        fileName: String,
        supportsLinkSharing: Bool,
        onGenerateLink: @escaping (String?) throws -> String,
        onUnlink: @escaping () throws -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.remoteName = remoteName
        self.filePath = filePath.hasPrefix("/") ? filePath : "/\(filePath)"
        self.fileName = fileName
        self.supportsLinkSharing = supportsLinkSharing
        self.onGenerateLink = onGenerateLink
        self.onUnlink = onUnlink
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            headerView

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // File info
                    fileInfoSection

                    // Check if remote supports LinkSharing
                    if !supportsLinkSharing {
                        unsupportedRemoteSection
                    } else {
                        // Existing links section - show all links
                        if !existingLinks.isEmpty {
                            existingLinksSection
                        }

                        // Generate new link section - always show option to create new
                        generateLinkSection
                    }
                }
                .padding()
            }
        }
        .onAppear {
            loadExistingLinks()
        }
    }

    // MARK: - Header

    private var headerView: some View {
        HStack {
            Image(systemName: "link")
                .font(.title2)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading) {
                Text("Public Link")
                    .font(.headline)
                Text(fileName)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()

            if onDismiss != nil {
                Button {
                    onDismiss?()
                } label: {
                    Text("Done")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
            }
        }
        .padding()
        #if os(macOS)
        .background(Color(NSColor.windowBackgroundColor))
        #endif
    }

    // MARK: - Item Info Section

    private var fileInfoSection: some View {
        GroupBox("Item Information") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Remote")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(remoteName)
                }
                HStack {
                    Text("Path")
                        .foregroundColor(.secondary)
                    Spacer()
                    Text(filePath)
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Unsupported Remote Section

    private var unsupportedRemoteSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.title2)
                    Text("Public Links Not Supported")
                        .font(.headline)
                }

                Text("The remote \"\(remoteName)\" does not support generating public links.")
                    .foregroundColor(.secondary)

                Divider()

                Text("Remotes that support public links:")
                    .font(.subheadline)
                    .fontWeight(.medium)

                VStack(alignment: .leading, spacing: 6) {
                    Label("Amazon S3", systemImage: "cloud.fill")
                    Label("Backblaze B2", systemImage: "externaldrive.connected.to.line.below.fill")
                    Label("Box", systemImage: "archivebox.fill")
                    Label("Dropbox", systemImage: "shippingbox.fill")
                    Label("Google Drive", systemImage: "externaldrive.fill")
                    Label("Mega", systemImage: "m.circle.fill")
                    Label("OneDrive", systemImage: "cloud.fill")
                    Label("pCloud", systemImage: "cloud.fill")
                    Label("Storj", systemImage: "network")
                }
                .font(.subheadline)
                .foregroundColor(.secondary)

                Text("To share files publicly, copy them to a remote that supports public links.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Existing Links Section

    private var existingLinksSection: some View {
        GroupBox("Existing Links (\(existingLinks.count))") {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(existingLinks) { link in
                    existingLinkRow(link)
                    if link.id != existingLinks.last?.id {
                        Divider()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    private func existingLinkRow(_ link: StoredPublicLink) -> some View {
        let isHighlighted = highlightedLinkId == link.id

        return VStack(alignment: .leading, spacing: 8) {
            Text(link.url)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(2)
                .padding(8)
                #if os(macOS)
                .background(isHighlighted ? Color.accentColor.opacity(0.2) : Color(NSColor.textBackgroundColor))
                #else
                .background(isHighlighted ? Color.accentColor.opacity(0.2) : Color(UIColor.secondarySystemBackground))
                #endif
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isHighlighted ? Color.accentColor : Color.clear, lineWidth: 2)
                )

            HStack {
                // Created date
                HStack(spacing: 4) {
                    Image(systemName: "calendar")
                    Text("Created: \(link.createdAt.formatted(date: .abbreviated, time: .shortened))")
                }
                .font(.caption2)
                .foregroundColor(.secondary)

                Spacer()

                // Expiration
                if let expiry = link.expiresAt {
                    HStack(spacing: 4) {
                        Image(systemName: "clock")
                        Text("Expires: \(expiry, style: .relative)")
                    }
                    .font(.caption2)
                    .foregroundColor(expiry < Date().addingTimeInterval(86400) ? .orange : .secondary)
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: "infinity")
                        Text("No expiration")
                    }
                    .font(.caption2)
                    .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button {
                    copyToClipboard(link.url)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)

                #if os(macOS)
                Button {
                    if let url = URL(string: link.url) {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Label("Open", systemImage: "safari")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)
                #else
                if let url = URL(string: link.url) {
                    ShareLink(item: url) {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                }
                #endif

                Spacer()

                Button(role: .destructive) {
                    removeLink(link)
                } label: {
                    Group {
                        if unlinkingLinkId == link.id {
                            ProgressView()
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "trash")
                        }
                    }
                    .frame(width: 32, height: 32)
                    .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .background(.ultraThinMaterial, in: Circle())
                .disabled(unlinkingLinkId != nil)
            }
        }
    }

    // MARK: - Generate Link Section

    private var generateLinkSection: some View {
        GroupBox("Generate New Link") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Expiration")
                        .foregroundColor(.secondary)
                    Spacer()
                    Picker("", selection: $selectedExpiration) {
                        ForEach(expirationOptions, id: \.0) { option in
                            Text(option.1).tag(option.0)
                        }
                    }
                    .labelsHidden()
                    #if os(macOS)
                    .pickerStyle(.menu)
                    #endif
                }

                Text("Note: Not all cloud providers support link expiration")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let error = errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundColor(.red)
                        .font(.caption)
                }

                Button {
                    generateLink()
                } label: {
                    HStack {
                        if isGenerating {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "link.badge.plus")
                            Text("Generate New Link")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: .capsule)
                .disabled(isGenerating)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Actions

    private func loadExistingLinks() {
        PublicLinkStorage.shared.removeExpiredLinks()
        existingLinks = PublicLinkStorage.shared.getLinks(remote: remoteName, path: filePath)
    }

    private func generateLink() {
        isGenerating = true
        errorMessage = nil

        let expire = selectedExpiration == "none" ? nil : selectedExpiration
        let remote = remoteName
        let path = filePath

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let link = try onGenerateLink(expire)

                DispatchQueue.main.async {
                    isGenerating = false

                    // Store the link
                    let createdAt = Date()
                    let expiresAt = PublicLinkStorage.parseExpiration(expire, from: createdAt)
                    let storedLink = StoredPublicLink(
                        url: link,
                        remote: remote,
                        path: path,
                        createdAt: createdAt,
                        expiresAt: expiresAt
                    )
                    PublicLinkStorage.shared.saveLink(storedLink)

                    // Add to existing links list at the top and highlight it
                    withAnimation {
                        existingLinks.insert(storedLink, at: 0)
                        highlightedLinkId = storedLink.id
                    }

                    // Clear the highlight after a few seconds
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        withAnimation {
                            highlightedLinkId = nil
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    errorMessage = error.localizedDescription
                    isGenerating = false
                }
            }
        }
    }

    private func removeLink(_ link: StoredPublicLink) {
        unlinkingLinkId = link.id

        DispatchQueue.global(qos: .userInitiated).async {
            // Try to unlink on remote (may fail, that's ok)
            do {
                try onUnlink()
            } catch {
                print("Unlink error (ignored): \(error)")
            }

            DispatchQueue.main.async {
                PublicLinkStorage.shared.removeLinkById(link.id)
                existingLinks.removeAll { $0.id == link.id }
                unlinkingLinkId = nil
            }
        }
    }

    private func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

}
