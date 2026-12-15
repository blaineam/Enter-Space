//
//  FileProviderItem.swift
//  Enter SpaceFiles
//
//  Created by Blaine Miller on 5/21/25.
//

import FileProvider
import UniformTypeIdentifiers

class FileProviderItem: NSObject, NSFileProviderItem {
    /// Document types stored as a folder on disk (and on the service) but shown as one file.
    static let packageExtensions = FileProviderLogic.packageExtensions

    static func isPackageName(_ name: String) -> Bool {
        FileProviderLogic.isPackageName(name)
    }

    /// Enter Space's own bookkeeping files on the remote (file-lock markers).
    /// On macOS they are never shown to the system: `fetchContents` refuses them,
    /// and Finder's "Download Now" fails a whole folder when any child it listed
    /// can't be fetched — so a folder holding one lock file never downloaded.
    ///
    /// Both platforms. It was macOS-only for a while because iOS looked worse
    /// with it — that was the config race and the paused domain, not this. The
    /// iOS trace then showed every failed fetch in a folder download to be one
    /// of these markers: `-1005 The file doesn't exist`.
    static func isInternalFile(_ name: String) -> Bool {
        FileProviderLogic.isInternalFile(name)
    }

    private let identifier: NSFileProviderItemIdentifier
    private var isDirectory: Bool = false
    private var modificationDate: String = Date().ISO8601Format()
    private var size: Int64 = 0
    /// The on-disk date to report instead of the server's. The version stays keyed
    /// on `modificationDate`; only the date the system writes to the file changes.
    private var localContentModificationDate: Date?

    /// Expose the raw modification date string for version consistency
    /// This is critical - converting Date back to String can produce different formats
    /// which causes version mismatches and stuck sync states
    var rawModificationDate: String {
        return modificationDate
    }

    init(identifier: NSFileProviderItemIdentifier, isDirectory: Bool = false, modificationDate: String = Date().ISO8601Format(), size: Int64 = 0, localContentModificationDate: Date? = nil) {
        self.identifier = identifier
        self.isDirectory = isDirectory
        self.modificationDate = modificationDate
        self.size = size
        self.localContentModificationDate = localContentModificationDate
    }
    
    var itemIdentifier: NSFileProviderItemIdentifier {
        return identifier
    }
    
    var parentItemIdentifier: NSFileProviderItemIdentifier {
        if identifier == NSFileProviderItemIdentifier.rootContainer || identifier == NSFileProviderItemIdentifier.trashContainer || identifier == NSFileProviderItemIdentifier.workingSet {
            return NSFileProviderItemIdentifier.rootContainer
        }
        // Write-routing override: items that are direct children of the configured
        // routing destination are surfaced AT root, so their parent must report as
        // .rootContainer rather than the real path under <remote>/<destPath>. This
        // is the ONLY place the routing rule visibly affects identifier-tree shape.
        // Deeper descendants of the routing destination fall through to normal
        // parent derivation so navigating into a routed folder works as expected.
        if WriteRoutingResolver.isDirectChildOfRoutedRoot(identifier) {
            return NSFileProviderItemIdentifier.rootContainer
        }
        guard let parent = FileProviderLogic.parentIdentifier(of: identifier.rawValue) else {
            return NSFileProviderItemIdentifier.rootContainer
        }
        return NSFileProviderItemIdentifier(parent)
    }
    
    var capabilities: NSFileProviderItemCapabilities {
        // The root is read-only unless write routing is on: then it accepts new
        // items, which createItem redirects to the configured destination.
        // Evicting is set per item on iOS only (deprecated on macOS 13+, where
        // the root's contentPolicy decides).
        switch FileProviderLogic.capabilityClass(isRoot: identifier == .rootContainer, isDirectory: isDirectory,
                                                 identifier: identifier.rawValue, writeRoutingConfigured: WriteRoutingConfig.current.isFullyConfigured) {
        case .root(let acceptsNewItems):
            var caps: NSFileProviderItemCapabilities = [.allowsReading, .allowsContentEnumerating]
            if acceptsNewItems { caps.insert(.allowsAddingSubItems) }
            return caps
        case .remoteFolder:
            // No deleting, renaming or reparenting: deleting a remote's folder
            // in Finder/Files purged the whole remote.
            var caps: NSFileProviderItemCapabilities = [.allowsReading, .allowsWriting, .allowsAddingSubItems, .allowsContentEnumerating]
            #if !os(macOS)
            caps.insert(.allowsEvicting)
            #endif
            return caps
        case .folder:
            var caps: NSFileProviderItemCapabilities = [.allowsReading, .allowsWriting, .allowsAddingSubItems, .allowsContentEnumerating, .allowsDeleting, .allowsRenaming, .allowsReparenting]
            #if !os(macOS)
            caps.insert(.allowsEvicting)
            #endif
            return caps
        case .file:
            var caps: NSFileProviderItemCapabilities = [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            #if !os(macOS)
            caps.insert(.allowsEvicting)
            #endif
            return caps
        }
    }
    
    /// Only the root declares a policy; everything below inherits it.
    ///
    /// Stamping the policy on every item (as macOS builds did through 7.0.x)
    /// made Finder's "Download Now" on a folder fail outright, while the same
    /// command on a single file worked.
    ///
    /// Finder's "Keep Downloaded" is not ours to offer: macOS 27.0 enables
    /// pinning only for iCloud Drive (FPPinningIsEnabledForDomainID returns
    /// NO for every third-party domain, whatever the policy says).
    var contentPolicy: NSFileProviderContentPolicy {
        #if os(macOS)
        identifier == .rootContainer ? .downloadLazilyAndEvictOnRemoteUpdate : .inherited
        #else
        .inherited
        #endif
    }
    
    var itemVersion: NSFileProviderItemVersion {
        // Content and metadata share the server's modTime (see FileProviderVersioning for why).
        let version = FileProviderVersioning.versionData(modTime: modificationDate)
        return NSFileProviderItemVersion(contentVersion: version, metadataVersion: version)
    }
    
    var filename: String {
        // Without the device prefix ("__device_UUID__Name" -> "Name").
        FileProviderLogic.displayName(of: identifier.rawValue)
    }

    var contentModificationDate: Date? {
        // After an upload the file on disk already has the right date. The server's
        // copy is rounded to its own precision (pCloud: whole seconds), and handing
        // that back makes the system rewrite the file's mtime, which an open
        // document (TextEdit) reports as "changed by another application".
        if let localContentModificationDate {
            return localContentModificationDate
        }
        if !isDirectory || Self.isPackageName(filename),
           let remembered = FileProviderExtension.localDate(for: identifier.rawValue, version: modificationDate) {
            return remembered
        }
        // No date rather than year 0001 (Go zero time) or an unparseable one.
        return FileProviderLogic.displayDate(modTime: modificationDate)
    }
    
    var contentType: UTType {
        FileProviderLogic.contentType(name: filename, isDirectory: isDirectory, isRoot: identifier == .rootContainer)
    }
    
    var documentSize: NSNumber? {
        // rclone reports an unknown size as -1 (Google Docs, some WebDAV and
        // streaming objects; the remote root items are built with -1 too).
        // Passing that through reads as 2^64-1 to anything treating it as
        // unsigned — Time Machine crashed on one such placeholder. nil is the
        // File Provider contract for "size unknown".
        guard size >= 0 else { return nil }
        return NSNumber(value: self.size)
    }

    /// Custom userInfo dictionary for action activation rules
    /// Used with SUBQUERY predicate: SUBQUERY(fileproviderItems, $fp, $fp.userInfo."isMedia" == YES).@count > 0
    var userInfo: [AnyHashable: Any]? {
        let ct = contentType

        let isMedia = FileProviderLogic.isMedia(ct, isDirectory: isDirectory)
        let isCodeFile = FileProviderLogic.isCodeFile(ct, isDirectory: isDirectory)

        // Check if remote supports public links (from cached list)
        let remoteName = FileProviderLogic.remoteComponent(of: identifier.rawValue)
        let supportsPublicLink = SharedData.supportsPublicLink(remote: remoteName)

        // Return NSNumber booleans for predicate compatibility (== YES)
        return [
            "isMedia": NSNumber(value: isMedia),
            "isCodeFile": NSNumber(value: isCodeFile),
            "supportsPublicLink": NSNumber(value: supportsPublicLink),
            "supportsFileRequests": NSNumber(value: SharedData.supportsFileRequestsCached(remote: remoteName)),
            "isDirectory": NSNumber(value: isDirectory)
        ]
    }

    // Working set is returned as empty by the enumerator, and File Provider
    // manages it automatically. Returning nil avoids marking ALL items as
    // "recently used", which would bloat the working set and trigger excessive
    // change enumeration cycles (high CPU).
    var mostRecentlyUsedRank: NSNumber? {
        return nil
    }
}
