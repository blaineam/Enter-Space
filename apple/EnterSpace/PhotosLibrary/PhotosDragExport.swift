//
//  PhotosDragExport.swift
//  Enter Space
//
//  Drag-OUT support for the Photos Library grids, mirroring the Remote Files
//  browser's pattern (RemoteFilesView.onDrag): an `NSItemProvider` whose file
//  representation is a DEFERRED download-to-temp, so Finder/other apps
//  receive a real file only when the drop actually lands.
//
//    • Single item  — a provider typed by the file's extension whose deferred
//      representation exports the item's bytes to a temp file.
//    • Multi-select — one folder-typed provider (SwiftUI's onDrag returns a
//      single provider) whose deferred representation materializes EVERY
//      selected item into a temp folder, exactly like the Remote Files
//      multi-drag.
//
//  OFFLINE-FIRST: items stored in the photos OfflineMediaStore export their
//  decrypted local bytes with zero network; everything else downloads through
//  DirectRcloneInterface (the same engine the Share action uses).
//
//  iOS/macOS only — excluded from tvOS via the whole-file guard.
//

#if !os(tvOS)

import SwiftUI
import UniformTypeIdentifiers

/// Nonisolated on purpose: `onDrag` closures build providers synchronously
/// and the offline store is a Sendable `let` on the manager, so nothing here
/// needs the main actor.
enum PhotosDragExport {

    /// Provider for a drag beginning on `items` (already resolved to the full
    /// selection when the dragged cell is part of one).
    static func provider(for items: [MediaIndexItem]) -> NSItemProvider {
        guard let first = items.first else { return NSItemProvider() }
        if items.count == 1 {
            return singleProvider(first)
        }
        return folderProvider(items)
    }

    // MARK: - Single item

    private static func singleProvider(_ item: MediaIndexItem) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = item.fileName
        let ext = (item.fileName as NSString).pathExtension
        let typeIdentifier = UTType(filenameExtension: ext)?.identifier
            ?? UTType.data.identifier
        let store = PhotosOfflineMedia.manager.store
        provider.registerFileRepresentation(
            forTypeIdentifier: typeIdentifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            deferredExport(items: [item], store: store, folderName: nil) { url, error in
                completion(url, false, error)
            }
        }
        return provider
    }

    // MARK: - Multi selection (folder provider)

    private static func folderProvider(_ items: [MediaIndexItem]) -> NSItemProvider {
        let provider = NSItemProvider()
        let folderName = "Photos (\(items.count) items)"
        provider.suggestedName = folderName
        let store = PhotosOfflineMedia.manager.store
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.folder.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            deferredExport(items: items, store: store, folderName: folderName) { url, error in
                completion(url, false, error)
            }
        }
        return provider
    }

    // MARK: - Deferred materialization

    /// Export `items` into a fresh temp location. Single item (`folderName ==
    /// nil`) completes with the FILE url; multi completes with the FOLDER url.
    private nonisolated static func deferredExport(
        items: [MediaIndexItem],
        store: OfflineMediaStore,
        folderName: String?,
        completion: @escaping @Sendable (URL?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(items.count))
        progress.kind = .file
        progress.fileOperationKind = .downloading

        Task.detached(priority: .userInitiated) {
            do {
                guard let tempBase = getWritableTempDirectory() else {
                    throw NSError(
                        domain: "PhotosDragExport", code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "No writable temp directory"]
                    )
                }
                let scratch = tempBase.appendingPathComponent(
                    "photos-drag-\(UUID().uuidString)", isDirectory: true
                )
                let container: URL
                if let folderName {
                    container = scratch.appendingPathComponent(folderName, isDirectory: true)
                } else {
                    container = scratch
                }
                try FileManager.default.createDirectory(
                    at: container, withIntermediateDirectories: true
                )

                var firstFileURL: URL?
                var firstError: Error?
                for item in items {
                    if progress.isCancelled { break }
                    let dest = container.appendingPathComponent(item.name)
                    var exported = false
                    // OFFLINE-FIRST: decrypted local bytes, zero network.
                    if await store.isStored(item.id) {
                        do {
                            try await store.export(item.id, to: dest)
                            exported = FileManager.default.fileExists(atPath: dest.path)
                        } catch {
                            exported = false
                        }
                    }
                    if !exported {
                        do {
                            try await DirectRcloneInterface.shared.downloadFile(
                                remote: item.remote,
                                remotePath: item.path,
                                localPath: dest.path
                            )
                            exported = FileManager.default.fileExists(atPath: dest.path)
                        } catch {
                            if firstError == nil { firstError = error }
                        }
                    }
                    if exported, firstFileURL == nil { firstFileURL = dest }
                    progress.completedUnitCount += 1
                }

                if folderName != nil {
                    // Multi: succeed if ANYTHING materialized (best-effort,
                    // like Finder), fail only on a total wipeout.
                    if firstFileURL != nil {
                        completion(container, nil)
                    } else {
                        completion(nil, firstError ?? NSError(
                            domain: "PhotosDragExport", code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "Export failed"]
                        ))
                    }
                } else if let firstFileURL {
                    completion(firstFileURL, nil)
                } else {
                    completion(nil, firstError ?? NSError(
                        domain: "PhotosDragExport", code: -2,
                        userInfo: [NSLocalizedDescriptionKey: "Export failed"]
                    ))
                }
            } catch {
                completion(nil, error)
            }
        }
        return progress
    }
}

#endif
