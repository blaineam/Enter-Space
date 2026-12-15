//
//  FileProviderNudge.swift
//  Enter Space
//
//  Asks the Files extension to check the service for changes right now.
//
//  Nothing can push a remote change to a File Provider on iOS without a
//  server, and the system stops an idle extension. So the app (launch,
//  foreground, background refresh) and the "Check for Changes" Shortcuts
//  action stamp a request in the App Group and signal the working set, which
//  starts the extension; it then re-lists recently used folders at once.
//

import FileProvider
import Foundation

enum FileProviderNudge {
    /// Same string as `FolderChangeTracker.externalRequestKey` (extension).
    static let requestKey = "fpeCheckForChangesRequestedAt"
    static let domainIdentifier = "ReSpaceFiles"

    /// Don't ask more than once in this many seconds from automatic triggers.
    static let minimumGap: TimeInterval = 20
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastAutomatic = Date.distantPast

    /// Returns true when the request was made. `automatic` triggers (foreground,
    /// background refresh) are rate limited; the Shortcuts action is not.
    @discardableResult
    static func checkForChanges(automatic: Bool = true) async -> Bool {
        if automatic {
            let allowed = lock.withLock { () -> Bool in
                guard Date().timeIntervalSince(lastAutomatic) >= minimumGap else { return false }
                lastAutomatic = Date()
                return true
            }
            guard allowed else { return false }
        }
        SharedData.defaultsGroup?.set(Date().timeIntervalSince1970, forKey: requestKey)
        let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier(rawValue: domainIdentifier),
                                          displayName: "Enter Space")
        guard let manager = NSFileProviderManager(for: domain) else { return false }
        do {
            try await manager.signalEnumerator(for: .workingSet)
            return true
        } catch {
            return false
        }
    }
}
