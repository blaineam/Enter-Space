//
//  PublicLinkWindowView.swift
//  Enter Space
//
//  Created by Claude on 1/16/26.
//
//  Main app wrapper for SharedPublicLinkView - provides RcloneManager integration
//

import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Target for opening Public Link window on macOS
struct PublicLinkTarget: Hashable, Codable {
    let remoteName: String
    let remotePath: String
    let fileName: String

    static func remote(name: String, path: String) -> PublicLinkTarget {
        let fileName = (path as NSString).lastPathComponent
        return PublicLinkTarget(remoteName: name, remotePath: path, fileName: fileName)
    }
}

// MARK: - Main App Public Link Content View

/// Content view for public link UI in main app - wraps SharedPublicLinkView with RcloneManager
struct PublicLinkContentView: View {
    let remoteName: String
    let filePath: String
    let fileName: String
    let rcloneManager: RcloneManager
    let onDismiss: (() -> Void)?

    /// Whether the remote supports LinkSharing
    private var supportsLinkSharing: Bool {
        rcloneManager.supportsLinkSharing(remoteName: remoteName)
    }

    init(remoteName: String, filePath: String, fileName: String, rcloneManager: RcloneManager, onDismiss: (() -> Void)? = nil) {
        self.remoteName = remoteName
        self.filePath = filePath.hasPrefix("/") ? filePath : "/\(filePath)"
        self.fileName = fileName
        self.rcloneManager = rcloneManager
        self.onDismiss = onDismiss
    }

    var body: some View {
        SharedPublicLinkView(
            remoteName: remoteName,
            filePath: filePath,
            fileName: fileName,
            supportsLinkSharing: supportsLinkSharing,
            onGenerateLink: { expire in
                // Use DirectRcloneInterface directly (same as FPUI)
                return try DirectRcloneInterface.shared.createPublicLinkSync(
                    remote: remoteName,
                    path: filePath,
                    expire: expire,
                    unlink: false
                )
            },
            onUnlink: {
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

// MARK: - macOS Window View

#if os(macOS)
/// Standalone window view for generating public links on macOS
struct PublicLinkWindowView: View {
    let target: PublicLinkTarget
    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PublicLinkContentView(
            remoteName: target.remoteName,
            filePath: target.remotePath,
            fileName: target.fileName,
            rcloneManager: rcloneManager,
            onDismiss: { dismiss() }
        )
        .frame(minWidth: 450, idealWidth: 500, minHeight: 400)
    }
}
#endif
