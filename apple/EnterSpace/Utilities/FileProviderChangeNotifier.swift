//
//  FileProviderChangeNotifier.swift
//  EnterSpace
//
//  Tells the Files location about changes made inside the app.
//
//  Files shows a folder from the system's own copy of its listing. The extension
//  reports changes to that copy through the working set, but only when something
//  signals it (and the system stops an idle extension). Nothing signalled it after
//  the in-app browser deleted, renamed, moved, copied or uploaded something, so
//  Files kept showing the old listing.
//
//  `RemoteFiles.onRemoteChanged` fires after each successful change. Here the
//  folders holding what changed are queued for the extension (it re-lists them at
//  once) and the working set is signalled, with changes arriving in a burst
//  coalesced into one signal.
//
//  On iOS the app also nudges the working set every two minutes while it is in
//  the foreground, which relaunches a stopped extension so its scheduled checks
//  of the folders keep running (the macOS app does the same from its delegate).
//

import FileProvider
import Foundation
#if os(iOS)
import UIKit
#endif

enum FileProviderChangeNotifier {
    private static let lock = NSLock()
    private static var pending = Set<String>()
    private static var flushScheduled = false
    private static var started = false

    /// How long to wait for more changes before signalling.
    static let coalesceDelay: TimeInterval = 1.0

    static func start() {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }

        RemoteFiles.onRemoteChanged = { remote, paths in
            note(remote: remote, paths: paths)
        }
        #if os(iOS)
        startForegroundHeartbeat()
        #endif
    }

    /// Queue the folders holding `paths` and signal soon.
    static func note(remote: String, paths: [String]) {
        let folders = paths.map { FolderChangeLogic.parentFolderIdentifier(remote: remote, path: $0) }
        guard !folders.isEmpty else { return }
        lock.lock()
        pending.formUnion(folders)
        let schedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + coalesceDelay) { flush() }
    }

    private static func flush() {
        lock.lock()
        let folders = pending
        pending.removeAll()
        flushScheduled = false
        lock.unlock()
        guard !folders.isEmpty else { return }

        var queued = SharedData.fileProviderChangedFolders
        for folder in folders.sorted() where !queued.contains(folder) { queued.append(folder) }
        SharedData.fileProviderChangedFolders = Array(queued.suffix(200))

        // Files on iOS also asks a folder it has open for changes. A folder the
        // extension holds no stored listing of (listed by an older build, or
        // evicted) can't be diffed, so have the system list it again in full.
        SharedData.itemIdentifiersNeedingRefresh.formUnion(folders)

        Task.detached(priority: .utility) {
            let domain = NSFileProviderDomain(identifier: FileProviderHealer.domainIdentifier, displayName: "Enter Space")
            guard let manager = NSFileProviderManager(for: domain) else { return }
            try? await manager.signalEnumerator(for: .workingSet)
            for folder in folders {
                let identifier = NSFileProviderItemIdentifier(rawValue: folder)
                try? await manager.signalEnumerator(for: identifier)
            }
        }
    }

    #if os(iOS)
    private static func startForegroundHeartbeat() {
        Task.detached(priority: .utility) {
            let domain = NSFileProviderDomain(identifier: FileProviderHealer.domainIdentifier, displayName: "Enter Space")
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000_000)
                let active = await MainActor.run { UIApplication.shared.applicationState == .active }
                guard active else { continue }
                try? await NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet)
            }
        }
    }
    #endif
}
