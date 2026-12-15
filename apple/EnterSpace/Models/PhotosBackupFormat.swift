//
//  PhotosBackupFormat.swift
//  Enter Space
//
//  Backup format 2: everything a restore needs to rebuild a Photos asset.
//
//  Format 1 (every backup made before 7.1) saved the main file, a Live
//  Photo's motion, an edited render and a sidecar with album names. That
//  can't rebuild an asset faithfully:
//    • a RAW+JPEG pair lost its RAW (only the primary resource was exported),
//    • stills were re-requested through PHImageManager instead of copied from
//      the resource, so their bytes weren't guaranteed to be the original's,
//    • an edited Live Photo's rendered motion was never saved,
//    • the sidecar had no iCloud identifier (localIdentifier differs per
//      device, so a restore on another device couldn't tell what's already
//      there), no album folders, and no list of the files that make up the
//      asset.
//
//  Format 2 fixes all of that going forward, and MIGRATES existing backups
//  in place: each run checks every already-backed-up asset against the
//  `.pbsdb` `asset_format` table and, for any not yet on format 2, lists its
//  day folder once, uploads only what is missing or isn't byte-identical to
//  the PhotoKit resource, rewrites the sidecar, and records the asset. Nothing
//  that's already correct is re-sent, and progress is recorded per asset, so
//  an interrupted migration resumes rather than restarts.
//

import Foundation
@preconcurrency import Photos

// MARK: - Album catalog

/// Every album an asset belongs to, built once per run.
///
/// Replaces the old per-platform split (a full `[id: [title]]` dictionary on
/// macOS, a per-asset lookup over EVERY album on iOS). The per-asset lookup
/// was O(albums) PhotoKit fetches per photo — tolerable for the few sidecars a
/// normal run refreshes, ruinous for a migration that rewrites all of them.
/// Membership is stored as small indexes into one title table, which keeps a
/// 100k-photo library to a few MB.
final class PhotosAlbumCatalog: @unchecked Sendable {
    struct Album {
        let title: String
        /// Folder path ending in the album title; nil for smart albums.
        let userPath: [String]?
    }

    private(set) var albums: [Album] = []
    private var membership: [String: [Int32]] = [:]

    static let empty = PhotosAlbumCatalog()

    /// Smart albums that have always been recorded in the flat `albums` list
    /// (kept for the Photos Library's album sidebar). They are NOT restorable
    /// albums — Photos maintains them itself.
    static let recordedSmartAlbums: [PHAssetCollectionSubtype] = [
        .smartAlbumFavorites, .smartAlbumScreenshots, .smartAlbumSelfPortraits,
        .smartAlbumPanoramas, .smartAlbumLivePhotos, .smartAlbumDepthEffect, .smartAlbumBursts,
    ]

    /// Flat titles (user + smart), as format 1 wrote them.
    func titles(for localIdentifier: String) -> [String] {
        var seen = Set<String>()
        return (membership[localIdentifier] ?? []).compactMap { index in
            let title = albums[Int(index)].title
            return seen.insert(title).inserted ? title : nil
        }
    }

    /// User albums only, each as its folder path.
    func userAlbumPaths(for localIdentifier: String) -> [[String]] {
        (membership[localIdentifier] ?? []).compactMap { albums[Int($0)].userPath }
    }

    /// Titles of the albums Photos manages itself (smart, shared, synced):
    /// listed so a restore knows NOT to recreate them as ordinary albums.
    func otherAlbumTitles(for localIdentifier: String) -> [String] {
        var seen = Set<String>()
        return (membership[localIdentifier] ?? []).compactMap { index in
            let album = albums[Int(index)]
            guard album.userPath == nil else { return nil }
            return seen.insert(album.title).inserted ? album.title : nil
        }
    }

    /// Must run on the Photos work queue (see `photosWorkQueue`).
    static func build() -> PhotosAlbumCatalog {
        let catalog = PhotosAlbumCatalog()

        // Folder paths for user albums, by walking the folder tree.
        var pathsByAlbumID: [String: [String]] = [:]
        func walk(_ collections: PHFetchResult<PHCollection>, parents: [String]) {
            collections.enumerateObjects { collection, _, _ in
                let title = collection.localizedTitle ?? ""
                if let list = collection as? PHCollectionList {
                    walk(PHCollection.fetchCollections(in: list, options: nil), parents: parents + [title])
                } else if collection is PHAssetCollection {
                    pathsByAlbumID[collection.localIdentifier] = parents + [title]
                }
            }
        }
        walk(PHCollection.fetchTopLevelUserCollections(with: nil), parents: [])

        func add(_ collection: PHAssetCollection, userPath: [String]?) {
            let title = collection.localizedTitle ?? (userPath == nil ? "Smart Album" : "Untitled Album")
            let index = Int32(catalog.albums.count)
            catalog.albums.append(Album(title: title, userPath: userPath))
            autoreleasepool {
                PHAsset.fetchAssets(in: collection, options: nil).enumerateObjects { asset, _, _ in
                    catalog.membership[asset.localIdentifier, default: []].append(index)
                }
            }
        }

        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            .enumerateObjects { collection, _, _ in
                // Only albums the user made are restorable as albums; shared
                // and synced albums keep their flat title for the sidebar.
                guard collection.assetCollectionSubtype == .albumRegular else {
                    add(collection, userPath: nil)  // flat title only
                    return
                }
                add(collection, userPath: pathsByAlbumID[collection.localIdentifier]
                    ?? [collection.localizedTitle ?? "Untitled Album"])
            }

        PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
            .enumerateObjects { collection, _, _ in
                guard recordedSmartAlbums.contains(collection.assetCollectionSubtype) else { return }
                add(collection, userPath: nil)
            }
        return catalog
    }
}

// MARK: - Resource layout

/// Where each of an asset's PhotoKit resources lives in a backup.
///
/// Paths are relative to the asset's day folder ("2024/06/15"). The names are
/// format 1's names wherever format 1 already saved the file, so a migrated
/// backup and a fresh one are indistinguishable.
struct PhotosBackupResourceLayout {
    struct Entry {
        let role: PhotosAssetRole
        let resource: PHAssetResource
        /// Relative to the day folder.
        let relativePath: String
        let expectedSize: Int64

        var filename: String { (relativePath as NSString).lastPathComponent }
        /// "" for the day folder itself, else the edits folder name.
        var subfolder: String { (relativePath as NSString).deletingLastPathComponent }
    }

    let entries: [Entry]

    func entry(_ role: PhotosAssetRole) -> Entry? { entries.first { $0.role == role } }

    /// - Parameters:
    ///   - originalFilename: the name the primary was (or will be) saved as.
    ///   - includeEdits: the sync backs up edited versions and the asset has some.
    static func make(asset: PHAsset, resources: [PHAssetResource],
                     originalFilename: String, includeEdits: Bool) -> PhotosBackupResourceLayout {
        let size: (PHAssetResource) -> Int64 = { resource in
            (resource.value(forKey: "fileSize") as? Int64) ?? 0
        }
        var entries: [Entry] = []

        if let primary = resources.first(where: { $0.type == .photo || $0.type == .video }) {
            entries.append(Entry(role: primary.type == .video ? .video : .photo, resource: primary,
                                 relativePath: originalFilename, expectedSize: size(primary)))
        }
        if let motion = resources.first(where: { $0.type == .pairedVideo }) {
            entries.append(Entry(role: .pairedVideo, resource: motion,
                                 relativePath: motion.originalFilename, expectedSize: size(motion)))
        }
        if let raw = resources.first(where: { $0.type == .alternatePhoto }),
           raw.originalFilename.lowercased() != originalFilename.lowercased() {
            entries.append(Entry(role: .alternatePhoto, resource: raw,
                                 relativePath: raw.originalFilename, expectedSize: size(raw)))
        }

        if includeEdits, asset.hasAdjustments {
            let stem = (originalFilename as NSString).deletingPathExtension
            let ext = (originalFilename as NSString).pathExtension
            let editsFolder = PhotosAssetBundleResolver.editsFolderName(forStem: stem)
            // Format 1 named the render after the ORIGINAL's extension, even
            // when the render itself is a JPEG. Kept so migrated folders match.
            if let render = resources.first(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) {
                entries.append(Entry(role: render.type == .fullSizeVideo ? .fullSizeVideo : .fullSizePhoto,
                                     resource: render,
                                     relativePath: "\(editsFolder)/FullSizeRender.\(ext)",
                                     expectedSize: size(render)))
            }
            if let motionRender = resources.first(where: { $0.type == .fullSizePairedVideo }) {
                entries.append(Entry(role: .fullSizePairedVideo, resource: motionRender,
                                     relativePath: "\(editsFolder)/FullSizeRender.mov",
                                     expectedSize: size(motionRender)))
            }
            if let adjustments = resources.first(where: { $0.type == .adjustmentData }) {
                entries.append(Entry(role: .adjustmentData, resource: adjustments,
                                     relativePath: "\(editsFolder)/\(PhotosAssetBundleResolver.adjustmentsFilename)",
                                     expectedSize: size(adjustments)))
            }
        }
        return PhotosBackupResourceLayout(entries: entries)
    }

    var sidecarResources: [PhotosBackupSidecar.Resource] {
        entries.map {
            PhotosBackupSidecar.Resource(
                role: $0.role,
                filename: $0.relativePath,
                originalFilename: $0.resource.originalFilename,
                fileSize: $0.expectedSize > 0 ? $0.expectedSize : nil,
                uniformTypeIdentifier: $0.resource.uniformTypeIdentifier
            )
        }
    }
}

// MARK: - Destination folder listings

/// Lists one destination folder at a time, remembering the last few.
///
/// The checker walks the library in creation-date order, so consecutive
/// migrations land in the same day folder; a handful of cached listings means
/// roughly one list call per day of photos rather than one per photo.
actor PhotosBackupFolderLister {
    struct Listing {
        /// Lowercased file name → size.
        var files: [String: Int64]
        /// Lowercased names of subfolders.
        var folders: Set<String>
    }

    private let remote: String?
    private let basePath: String
    private let localRoot: URL?
    private var cache: [String: Listing] = [:]
    private var order: [String] = []
    private let capacity = 6

    init(remote: String?, basePath: String, localRoot: URL?) {
        self.remote = remote
        self.basePath = basePath
        self.localRoot = localRoot
    }

    /// nil when the folder couldn't be listed — the caller must not read that
    /// as "empty", or it would re-upload everything in it.
    func listing(_ relativeFolder: String) async -> Listing? {
        if let cached = cache[relativeFolder] { return cached }
        guard let listing = await fetch(relativeFolder) else { return nil }
        cache[relativeFolder] = listing
        order.append(relativeFolder)
        if order.count > capacity { cache[order.removeFirst()] = nil }
        return listing
    }

    /// Record a file this run just wrote, so the next asset in the same folder
    /// sees it without a fresh listing.
    func noteWritten(_ relativeFolder: String, name: String, size: Int64) {
        cache[relativeFolder]?.files[name.lowercased()] = size
    }

    /// Absent subfolder = empty, not an error (the parent listing proves it).
    func subfolderListing(_ parentFolder: String, name: String) async -> Listing? {
        guard let parent = await listing(parentFolder) else { return nil }
        guard parent.folders.contains(name.lowercased()) else { return Listing(files: [:], folders: []) }
        return await listing(parentFolder.isEmpty ? name : "\(parentFolder)/\(name)")
    }

    private func fetch(_ relativeFolder: String) async -> Listing? {
        if let localRoot {
            let url = relativeFolder.isEmpty ? localRoot : localRoot.appendingPathComponent(relativeFolder)
            guard FileManager.default.fileExists(atPath: url.path) else { return Listing(files: [:], folders: []) }
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) else { return nil }
            var listing = Listing(files: [:], folders: [])
            for item in contents {
                let values = try? item.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                if values?.isDirectory == true {
                    listing.folders.insert(item.lastPathComponent.lowercased())
                } else {
                    listing.files[item.lastPathComponent.lowercased()] = Int64(values?.fileSize ?? 0)
                }
            }
            return listing
        }
        guard let remote else { return nil }
        let folderPath = basePath.isEmpty ? relativeFolder
            : (relativeFolder.isEmpty ? basePath : "\(basePath)/\(relativeFolder)")
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/list")
        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty, let login = "\(defaultUser):\(password)".data(using: .utf8) {
            request.setValue("Basic \(login.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        let params: [String: Any] = [
            "fs": "\(remote):",
            "remote": folderPath,
            "opt": ["recurse": false, "noMimeType": true, "noModTime": true],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: params)
        guard let (data, response) = try? await CertificateTrustHelper.sharedTrustingSession.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if http.statusCode != 200 {
            // A day folder that doesn't exist yet is empty, not a failure.
            let message = (json["error"] as? String ?? "").lowercased()
            if message.contains("directory not found") || message.contains("not found") {
                return Listing(files: [:], folders: [])
            }
            return nil
        }
        guard let list = json["list"] as? [[String: Any]] else { return nil }
        var listing = Listing(files: [:], folders: [])
        for item in list {
            guard let name = item["Name"] as? String else { continue }
            if item["IsDir"] as? Bool == true {
                listing.folders.insert(name.lowercased())
            } else {
                listing.files[name.lowercased()] = (item["Size"] as? NSNumber)?.int64Value ?? -1
            }
        }
        return listing
    }
}

// MARK: - Manager helpers

extension PhotosBackupManager {

    /// What makes an asset's backup layout "current". Stored per asset in
    /// `.pbsdb`; any change re-runs the format check for that asset.
    ///
    /// Deliberately NOT `modificationDate`: Photos bumps that for background
    /// analysis, which would re-check most of a library on every run. Edits and
    /// subtype changes are what alter the set of files an asset has.
    nonisolated static func formatSignature(for asset: PHAsset) -> String {
        "\(PhotosBackupSidecar.currentFormatVersion)|\(asset.hasAdjustments ? 1 : 0)|\(asset.mediaSubtypes.rawValue)"
    }

    nonisolated static func mediaSubtypeNames(_ subtypes: PHAssetMediaSubtype) -> [String] {
        var names: [String] = []
        let known: [(PHAssetMediaSubtype, String)] = [
            (.photoPanorama, "photoPanorama"), (.photoHDR, "photoHDR"),
            (.photoScreenshot, "photoScreenshot"), (.photoLive, "photoLive"),
            (.photoDepthEffect, "photoDepthEffect"), (.spatialMedia, "spatialMedia"),
            (.videoStreamed, "videoStreamed"), (.videoHighFrameRate, "videoHighFrameRate"),
            (.videoTimelapse, "videoTimelapse"), (.videoCinematic, "videoCinematic"),
        ]
        for (flag, name) in known where subtypes.contains(flag) { names.append(name) }
        return names
    }

    /// `PHCloudIdentifier` string for an asset; nil when the library isn't in
    /// iCloud Photos or PhotoKit can't map it.
    nonisolated static func cloudIdentifier(for localIdentifier: String) -> String? {
        let mappings = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: [localIdentifier])
        if case .success(let cloud) = mappings[localIdentifier] { return cloud.stringValue }
        return nil
    }

    /// Copy a resource's exact bytes to `url`. Returns the size written, or nil.
    nonisolated func writeResource(_ resource: PHAssetResource, to url: URL) async -> Int64? {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // Write beside the target and swap in only on success: on a local
        // destination `url` may be the only backup copy, and a failed iCloud
        // download must not leave it deleted with nothing in its place.
        let partial = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).partial")
        let written: Int64? = await withCheckedContinuation { continuation in
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            PHAssetResourceManager.default().writeData(for: resource, toFile: partial, options: options) { error in
                if let error {
                    print("❌ Failed to write \(resource.originalFilename): \(error.localizedDescription)")
                    continuation.resume(returning: nil)
                    return
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: partial.path))?[.size] as? Int64
                continuation.resume(returning: size ?? 0)
            }
        }
        guard let written else {
            try? FileManager.default.removeItem(at: partial)
            return nil
        }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: partial)
            } else {
                try FileManager.default.moveItem(at: partial, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            return nil
        }
        return written
    }

    // MARK: Migration

    /// Run the format-2 migration for one queued asset and account for it.
    nonisolated func runFormatUpgrade(
        asset: PHAsset,
        item: PhotoExportItem,
        includeEdits: Bool,
        writeSidecar: Bool,
        lister: PhotosBackupFolderLister,
        destinationRemote: String?,
        destinationPath: String?,
        destinationURL: URL?,
        rcBaseUrl: URL?,
        albumCatalog: PhotosAlbumCatalog,
        dbSession: BackupDatabaseSession,
        resultAccumulator: ResultAccumulator,
        isRemoteDestination: Bool
    ) async {
        let identifier = asset.localIdentifier
        let uuidPrefix = identifier.components(separatedBy: "/").first ?? identifier
        let signature = Self.formatSignature(for: asset)

        // Only touch a path this asset owns. Two photos with the same name on
        // the same day share a path, and a path recorded under a different
        // name ("IMG_0001 (1).HEIC") isn't where this asset lives — rewriting
        // either would overwrite another photo's sidecar or duplicate the
        // primary. Recorded as done so it isn't re-checked every run; the
        // files that are there stay exactly as they were.
        let owner = await dbSession.pathOwner(item.originalRelativePath.lowercased())
        guard let owner, owner.isEmpty || owner == identifier || owner == uuidPrefix else {
            // Deliberately NOT recorded: ownership flips once this device's
            // path match is written, and the next run then upgrades it. The
            // check costs one indexed lookup, no network.
            print("⏭️ Format upgrade skipped for \(item.originalRelativePath): path belongs to another asset or isn't recorded")
            await resultAccumulator.incrementSkipped()
            return
        }

        // Remote runs stage under the checker's temp folder, which is what
        // `localFolderPath` sits in ("<staging>/yyyy/MM/dd").
        let stagingRoot = destinationURL ?? item.localFolderPath
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        let outcome = await upgradeAssetFormat(
            asset: asset, item: item, includeEdits: includeEdits, writeSidecar: writeSidecar,
            lister: lister, destinationRemote: destinationRemote, destinationPath: destinationPath,
            destinationURL: destinationURL, stagingRoot: stagingRoot, rcBaseUrl: rcBaseUrl,
            albumCatalog: albumCatalog,
            canReplacePrimary: { existingSize in
                for key in [identifier, uuidPrefix] {
                    if await dbSession.recordedFileSize(identifier: key, path: item.originalRelativePath) == existingSize {
                        return true
                    }
                }
                return false
            }
        )

        if outcome.uploadedBytes > 0 {
            await resultAccumulator.addToTotalBytes(outcome.uploadedBytes)
            await resultAccumulator.addBytes(outcome.uploadedBytes)
        }
        for file in outcome.uploadedFiles {
            await resultAccumulator.addLogEntry(SyncLogEntry(
                timestamp: Date(),
                fileName: file,
                fileSize: 0,
                bytesTransferred: 0,
                operation: isRemoteDestination ? "uploaded" : "exported",
                isInProgress: false
            ))
        }

        if outcome.succeeded {
            await dbSession.markAssetFormat(identifier, signature: signature)
            await resultAccumulator.incrementSkipped()
            if AppSuspensionGate.isSuspending {
                await dbSession.flushToRemote()
            }
        } else {
            // Not recorded, so the next run tries again.
            await resultAccumulator.incrementErrors()
            await resultAccumulator.addLogEntry(SyncLogEntry(
                timestamp: Date(),
                fileName: item.originalRelativePath,
                fileSize: 0,
                bytesTransferred: 0,
                operation: "failed",
                error: "Couldn't update to the new backup format: \(outcome.failure ?? "unknown error")",
                isInProgress: false
            ))
        }
    }

    struct FormatUpgradeOutcome {
        var succeeded: Bool
        var uploadedFiles: [String] = []
        var uploadedBytes: Int64 = 0
        var failure: String?
    }

    /// Bring one already-backed-up asset to format 2.
    ///
    /// Lists the day folder (cached across assets), uploads each resource that
    /// is missing or whose size differs from the PhotoKit resource (format 1
    /// re-encoded nothing, but it requested stills through PHImageManager, so
    /// this is where a non-original still is replaced by the real bytes), then
    /// rewrites the sidecar. Never deletes anything.
    nonisolated func upgradeAssetFormat(
        asset: PHAsset,
        item: PhotoExportItem,
        includeEdits: Bool,
        writeSidecar: Bool,
        lister: PhotosBackupFolderLister,
        destinationRemote: String?,
        destinationPath: String?,
        destinationURL: URL?,
        stagingRoot: URL,
        rcBaseUrl: URL?,
        albumCatalog: PhotosAlbumCatalog,
        canReplacePrimary: (Int64) async -> Bool
    ) async -> FormatUpgradeOutcome {
        let resources = PHAssetResource.assetResources(for: asset)
        let layout = PhotosBackupResourceLayout.make(asset: asset, resources: resources,
                                                     originalFilename: item.originalFilename,
                                                     includeEdits: includeEdits)
        guard let dayListing = await lister.listing(item.relativeFolderPath) else {
            return FormatUpgradeOutcome(succeeded: false, failure: "Couldn't list \(item.relativeFolderPath)")
        }

        var outcome = FormatUpgradeOutcome(succeeded: true)
        for entry in layout.entries {
            let listing: PhotosBackupFolderLister.Listing?
            let folder: String
            if entry.subfolder.isEmpty {
                listing = dayListing
                folder = item.relativeFolderPath
            } else {
                listing = await lister.subfolderListing(item.relativeFolderPath, name: entry.subfolder)
                folder = "\(item.relativeFolderPath)/\(entry.subfolder)"
            }
            guard let listing else {
                outcome.succeeded = false
                outcome.failure = "Couldn't list \(folder)"
                continue
            }
            // FILL IN, DON'T REPLACE. Two assets with the same name on the
            // same day share these paths: a different photo's video or RAW
            // can sit exactly where this asset's companion would go, so an
            // existing companion is never overwritten, whatever its size.
            // The primary is the one exception, and only when the file there
            // is provably the one this asset exported (see below).
            if let existing = listing.files[entry.filename.lowercased()] {
                guard entry.role == .photo || entry.role == .video else { continue }
                // Unknown sizes (some remotes report -1), or already exact.
                if existing < 0 || entry.expectedSize <= 0 || existing == entry.expectedSize { continue }
                // Replace a non-original copy of the primary only when the file
                // at the path is the one THIS asset recorded exporting: same
                // path, same size as `.pbsdb` holds for this identifier. A
                // same-named photo from another asset never matches.
                guard await canReplacePrimary(existing) else { continue }
            }

            let staged: URL
            if let destinationURL {
                staged = destinationURL.appendingPathComponent(folder).appendingPathComponent(entry.filename)
            } else {
                staged = stagingRoot.appendingPathComponent(folder).appendingPathComponent(entry.filename)
            }
            guard let written = await writeResource(entry.resource, to: staged) else {
                outcome.succeeded = false
                outcome.failure = "Couldn't read \(entry.resource.originalFilename) from Photos"
                continue
            }
            if let remote = destinationRemote {
                let base = destinationPath ?? ""
                let remoteFolder = base.isEmpty ? folder : "\(base)/\(folder)"
                let failure = await uploadToRemote(localFile: staged, remote: remote,
                                                   remotePath: remoteFolder, rcBaseUrl: rcBaseUrl)
                try? FileManager.default.removeItem(at: staged)
                if let failure {
                    outcome.succeeded = false
                    outcome.failure = failure
                    continue
                }
            }
            await lister.noteWritten(folder, name: entry.filename, size: written)
            outcome.uploadedFiles.append("\(folder)/\(entry.filename)")
            outcome.uploadedBytes += written
        }

        // The sidecar is rewritten even when every file was already there:
        // format 1's has no manifest, cloud identifier or album folders.
        if writeSidecar, outcome.succeeded {
            let mediaURL = (destinationURL ?? stagingRoot)
                .appendingPathComponent(item.relativeFolderPath)
                .appendingPathComponent(item.originalFilename)
            try? FileManager.default.createDirectory(at: mediaURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            let primarySize = layout.entry(.photo)?.expectedSize ?? layout.entry(.video)?.expectedSize
            await exportMetadataSidecar(asset: asset, filename: item.originalFilename,
                                        expectedSize: primarySize ?? item.originalFileSize,
                                        to: mediaURL, albumCatalog: albumCatalog, layout: layout)
            if let remote = destinationRemote {
                let sidecarURL = mediaURL.deletingPathExtension().appendingPathExtension("json")
                let base = destinationPath ?? ""
                let remoteFolder = base.isEmpty ? item.relativeFolderPath : "\(base)/\(item.relativeFolderPath)"
                if FileManager.default.fileExists(atPath: sidecarURL.path) {
                    if let failure = await uploadToRemote(localFile: sidecarURL, remote: remote,
                                                          remotePath: remoteFolder, rcBaseUrl: rcBaseUrl) {
                        outcome.succeeded = false
                        outcome.failure = failure
                    }
                    try? FileManager.default.removeItem(at: sidecarURL)
                } else {
                    outcome.succeeded = false
                    outcome.failure = "Couldn't write the metadata sidecar"
                }
            }
        }
        return outcome
    }
}
