//
//  PhotosAssetBundle.swift
//  EnterSpaceShared
//
//  ONE LOGICAL PHOTO, MANY FILES.
//
//  Apple Photos treats a Live Photo (still + motion), a RAW+JPEG pair, and an
//  edited photo (original + render + adjustment data) as a single asset. A
//  backup flattens each of those into several files on the remote. This file
//  is the shared vocabulary for putting them back together:
//
//    • `PhotosBackupSidecar` — the `<stem>.json` sidecar Photos Backup writes,
//      read loosely. Format 2 adds an explicit resource manifest, the iCloud
//      identifier, hidden state and album folder paths. Format 1 sidecars
//      (everything written before 7.1) still parse; their missing fields are
//      nil and the resolver falls back to naming conventions.
//    • `PhotosAssetBundle` — the resolved set of files for one asset, each
//      tagged with the PhotoKit resource role it plays.
//    • `PhotosAssetBundleResolver` — builds a bundle from a folder listing,
//      preferring the sidecar's manifest and falling back to the conventions
//      Photos Backup and Apple's own exports use.
//
//  Foundation only and `nonisolated`, so it compiles into every target that
//  syncs EnterSpaceShared, tvOS included (the scanner uses it to fold
//  companion files into one timeline item).
//

import Foundation

// MARK: - Roles

/// The part a file plays in a Photos asset. Raw values mirror
/// `PHAssetResourceType` case names and are written into format-2 sidecars,
/// so they are a persisted contract: never rename one.
public nonisolated enum PhotosAssetRole: String, Codable, Sendable, CaseIterable {
    /// The original still (HEIC/JPEG, or the DNG of a RAW-only capture).
    case photo
    /// The original movie of a video asset.
    case video
    /// A Live Photo's motion component.
    case pairedVideo
    /// The RAW half of a RAW+JPEG capture.
    case alternatePhoto
    /// The rendered still of an edited photo.
    case fullSizePhoto
    /// The rendered movie of an edited video.
    case fullSizeVideo
    /// The rendered motion of an edited Live Photo.
    case fullSizePairedVideo
    /// Photos' adjustment envelope (the `.AAE` / `Adjustments.plist` plist).
    case adjustmentData

    /// Roles that only make sense together with an edit.
    public var isEditComponent: Bool {
        switch self {
        case .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo, .adjustmentData: return true
        case .photo, .video, .pairedVideo, .alternatePhoto: return false
        }
    }
}

// MARK: - Bundle

public nonisolated struct PhotosAssetComponent: Equatable, Hashable, Sendable {
    public var role: PhotosAssetRole
    /// Path within the remote (same form as `MediaIndexItem.path`).
    public var path: String
    /// Size as listed on the remote; nil when it wasn't in a listing.
    public var size: Int64?

    public init(role: PhotosAssetRole, path: String, size: Int64? = nil) {
        self.role = role
        self.path = path
        self.size = size
    }

    public var name: String { (path as NSString).lastPathComponent }
}

public nonisolated struct PhotosAssetBundle: Equatable, Sendable {
    /// The file that represents the asset (the still or the movie).
    public var primary: PhotosAssetComponent
    /// Every other file that belongs to the asset, in role order.
    public var companions: [PhotosAssetComponent]
    /// `<stem>.json` next to the primary, when one exists.
    public var sidecarPath: String?

    public init(primary: PhotosAssetComponent,
                companions: [PhotosAssetComponent] = [],
                sidecarPath: String? = nil) {
        self.primary = primary
        self.companions = companions
        self.sidecarPath = sidecarPath
    }

    public var allComponents: [PhotosAssetComponent] { [primary] + companions }

    public func component(_ role: PhotosAssetRole) -> PhotosAssetComponent? {
        allComponents.first { $0.role == role }
    }

    public var isLivePhoto: Bool { primary.role == .photo && component(.pairedVideo) != nil }
    public var hasRAW: Bool {
        component(.alternatePhoto) != nil
            || (primary.role == .photo && PhotosAssetBundleResolver.isRAW(primary.path))
    }
    public var hasEdits: Bool { companions.contains { $0.role.isEditComponent } }

    /// Sum of the listed sizes (unknown sizes count as zero).
    public var totalSize: Int64 { allComponents.reduce(0) { $0 + ($1.size ?? 0) } }
}

// MARK: - Sidecar

/// Loose reader for the `<stem>.json` sidecar Photos Backup writes.
///
/// Deliberately NOT a Codable round-trip of `PhotoMetadata`: third-party and
/// hand-edited sidecars miss fields, and `AppleSidecarWriter` patches these
/// files as dictionaries for the same reason. Every field is optional.
public nonisolated struct PhotosBackupSidecar: Equatable, Sendable {

    /// The sidecar format Photos Backup writes today. Format 1 has no
    /// `formatVersion` key at all.
    public static let currentFormatVersion = 2

    /// One entry of the format-2 resource manifest. `filename` is relative to
    /// the sidecar's own folder ("IMG_0001.MOV", "IMG_0001 Edits/FullSizeRender.HEIC").
    public struct Resource: Codable, Equatable, Hashable, Sendable {
        public var role: PhotosAssetRole
        public var filename: String
        /// The name PhotoKit reported for the resource (what Photos shows as
        /// the original filename, and what a restore hands back to it).
        public var originalFilename: String?
        public var fileSize: Int64?
        /// Uniform type identifier PhotoKit reported for the resource.
        public var uniformTypeIdentifier: String?

        public init(role: PhotosAssetRole, filename: String, originalFilename: String? = nil,
                    fileSize: Int64? = nil, uniformTypeIdentifier: String? = nil) {
            self.role = role
            self.filename = filename
            self.originalFilename = originalFilename
            self.fileSize = fileSize
            self.uniformTypeIdentifier = uniformTypeIdentifier
        }
    }

    public var formatVersion: Int = 1
    public var localIdentifier: String?
    /// `PHCloudIdentifier.stringValue` — stable across devices on the same
    /// iCloud Photos library, unlike `localIdentifier`.
    public var cloudIdentifier: String?
    public var originalFilename: String?
    public var creationDate: Date?
    public var modificationDate: Date?
    public var isFavorite: Bool?
    public var isHidden: Bool?
    /// "photo" / "video".
    public var mediaType: String?
    public var mediaSubtypes: [String] = []
    /// Flat album titles. Format 1 also lists smart albums ("Favorites",
    /// "Live Photos", …) here, which a restore must not recreate.
    public var albums: [String] = []
    /// Format 2: user albums only, each as its folder path
    /// (["Trips", "2024", "Italy"] = album "Italy" in folder Trips › 2024).
    public var albumPaths: [[String]] = []
    /// Format 2: albums Photos manages itself (smart, shared, synced). They're
    /// in `albums` too; a restore must not recreate them.
    public var otherAlbums: [String] = []
    public var latitude: Double?
    public var longitude: Double?
    public var altitude: Double?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var duration: Double?
    public var hasAdjustments: Bool?
    public var burstIdentifier: String?
    public var resources: [Resource] = []

    public init() {}

    public var isLivePhoto: Bool {
        mediaSubtypes.contains("photoLive") || resources.contains { $0.role == .pairedVideo }
    }

    /// Parse sidecar bytes; nil when they aren't a Photos Backup sidecar.
    public static func parse(_ data: Data) -> PhotosBackupSidecar? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        // Same authenticity gate as AppleSidecarIngestion.parseJSON.
        let markerKeys = ["localIdentifier", "originalFilename", "creationDate", "isFavorite", "mediaType"]
        guard markerKeys.contains(where: { dict[$0] != nil }) else { return nil }

        var sidecar = PhotosBackupSidecar()
        sidecar.formatVersion = int(dict["formatVersion"]) ?? 1
        sidecar.localIdentifier = nonEmpty(dict["localIdentifier"])
        sidecar.cloudIdentifier = nonEmpty(dict["cloudIdentifier"])
        sidecar.originalFilename = nonEmpty(dict["originalFilename"])
        sidecar.creationDate = date(dict["creationDate"])
        sidecar.modificationDate = date(dict["modificationDate"])
        sidecar.isFavorite = dict["isFavorite"] as? Bool
        sidecar.isHidden = dict["isHidden"] as? Bool
        sidecar.mediaType = nonEmpty(dict["mediaType"])
        sidecar.mediaSubtypes = (dict["mediaSubtypes"] as? [Any])?.compactMap { $0 as? String } ?? []
        sidecar.albums = (dict["albums"] as? [Any])?.compactMap { $0 as? String } ?? []
        sidecar.albumPaths = (dict["albumPaths"] as? [Any])?.compactMap { entry -> [String]? in
            let components = (entry as? [Any])?.compactMap { $0 as? String } ?? []
            return components.isEmpty ? nil : components
        } ?? []
        sidecar.otherAlbums = (dict["otherAlbums"] as? [Any])?.compactMap { $0 as? String } ?? []
        if let location = dict["location"] as? [String: Any] {
            sidecar.latitude = double(location["latitude"])
            sidecar.longitude = double(location["longitude"])
            sidecar.altitude = double(location["altitude"])
        }
        sidecar.pixelWidth = int(dict["pixelWidth"])
        sidecar.pixelHeight = int(dict["pixelHeight"])
        sidecar.duration = double(dict["duration"])
        sidecar.hasAdjustments = dict["hasAdjustments"] as? Bool
        sidecar.burstIdentifier = nonEmpty(dict["burstIdentifier"])
        if let resources = dict["resources"] as? [Any] {
            sidecar.resources = resources.compactMap { entry in
                guard let resource = entry as? [String: Any],
                      let roleRaw = resource["role"] as? String,
                      let role = PhotosAssetRole(rawValue: roleRaw),
                      let filename = nonEmpty(resource["filename"]) else { return nil }
                return Resource(
                    role: role,
                    filename: filename,
                    originalFilename: nonEmpty(resource["originalFilename"]),
                    fileSize: int64(resource["fileSize"]),
                    uniformTypeIdentifier: nonEmpty(resource["uniformTypeIdentifier"])
                )
            }
        }
        return sidecar
    }

    // MARK: Loose value helpers

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else { return nil }
        return string
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private static func date(_ value: Any?) -> Date? {
        guard let string = value as? String else { return nil }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: string) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string)
    }
}

// MARK: - Resolver

public nonisolated enum PhotosAssetBundleResolver {

    /// One file from a folder listing.
    public struct ListingFile: Equatable, Sendable {
        public var path: String
        public var size: Int64?

        public init(path: String, size: Int64? = nil) {
            self.path = path
            self.size = size
        }

        public var name: String { (path as NSString).lastPathComponent }
    }

    // Extension classes. Kept local rather than borrowing the scanner's sets
    // so this file has no dependency on MediaIndexScanner.
    static let stillExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tiff", "tif", "avif", "jxl",
    ]
    static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw", "x3f",
    ]
    static let movieExtensions: Set<String> = [
        "mov", "mp4", "m4v", "hevc", "avi", "3gp", "mts", "m2ts",
    ]

    /// Name of the folder Photos Backup puts an asset's edits in.
    public static let editsFolderSuffix = " Edits"
    /// Rendered edit inside an edits folder ("FullSizeRender.HEIC").
    public static let renderStem = "fullsizerender"
    /// Adjustment envelope inside an edits folder.
    public static let adjustmentsFilename = "Adjustments.plist"

    public static func editsFolderName(forStem stem: String) -> String {
        stem + editsFolderSuffix
    }

    static func ext(_ path: String) -> String {
        (path as NSString).pathExtension.lowercased()
    }

    static func stem(_ path: String) -> String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    static func directory(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }

    public static func isStill(_ path: String) -> Bool { stillExtensions.contains(ext(path)) }
    public static func isRAW(_ path: String) -> Bool { rawExtensions.contains(ext(path)) }
    public static func isMovie(_ path: String) -> Bool { movieExtensions.contains(ext(path)) }

    /// Apple's own export names an edited copy by inserting "E" after the
    /// prefix: "IMG_1234" → "IMG_E1234". Returns nil for stems without that
    /// shape (the convention only exists for camera-style names).
    public static func appleEditedStem(forStem stem: String) -> String? {
        guard let underscore = stem.firstIndex(of: "_") else { return nil }
        let prefix = stem[...underscore]
        let rest = stem[stem.index(after: underscore)...]
        guard !prefix.isEmpty, let first = rest.first, first.isNumber else { return nil }
        return prefix + "E" + rest
    }

    /// Inverse of `appleEditedStem`: "IMG_E1234" → "IMG_1234".
    public static func appleOriginalStem(forEditedStem stem: String) -> String? {
        guard let underscore = stem.firstIndex(of: "_") else { return nil }
        let rest = stem[stem.index(after: underscore)...]
        guard rest.count > 1, rest.first == "E",
              rest.dropFirst().first?.isNumber == true else { return nil }
        return String(stem[...underscore]) + rest.dropFirst()
    }

    /// Resolve the asset `primaryPath` belongs to.
    ///
    /// - Parameters:
    ///   - primaryPath: the indexed file (normally the still or the movie; a
    ///     RAW with a still sibling resolves to that still).
    ///   - siblings: files in the primary's folder (may include the primary).
    ///   - editsFolderFiles: files in "<stem> Edits/" next to it, if any.
    ///   - sidecar: the parsed `<stem>.json`, if any.
    public static func resolve(
        primaryPath: String,
        siblings: [ListingFile],
        editsFolderFiles: [ListingFile] = [],
        sidecar: PhotosBackupSidecar? = nil
    ) -> PhotosAssetBundle {
        let folder = directory(primaryPath)
        var byLowerName: [String: ListingFile] = [:]
        for file in siblings { byLowerName[file.name.lowercased()] = file }
        for file in editsFolderFiles {
            // Keyed by the path relative to the asset folder, so a manifest
            // filename like "IMG_1 Edits/FullSizeRender.HEIC" finds it.
            let relative = editsFolderRelativeName(file.path, folder: folder)
            byLowerName[relative.lowercased()] = file
        }
        let primaryStem = stem(primaryPath)
        let sidecarFile = byLowerName[(primaryStem + ".json").lowercased()]

        // 1. A format-2 manifest names every file explicitly.
        if let sidecar, !sidecar.resources.isEmpty,
           let bundle = resolveFromManifest(sidecar.resources, folder: folder,
                                            byLowerName: byLowerName,
                                            sidecarPath: sidecarFile?.path) {
            return bundle
        }

        // 2. Conventions.
        return resolveByConvention(primaryPath: primaryPath, folder: folder,
                                   siblings: siblings, editsFolderFiles: editsFolderFiles,
                                   sidecarPath: sidecarFile?.path)
    }

    private static func editsFolderRelativeName(_ path: String, folder: String) -> String {
        let prefix = folder.isEmpty ? "" : folder + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : (path as NSString).lastPathComponent
    }

    private static func resolveFromManifest(
        _ resources: [PhotosBackupSidecar.Resource],
        folder: String,
        byLowerName: [String: ListingFile],
        sidecarPath: String?
    ) -> PhotosAssetBundle? {
        var components: [PhotosAssetComponent] = []
        for resource in resources {
            // Only files that are really there: a manifest entry whose upload
            // failed must not send a restore after a file that doesn't exist.
            guard let listed = byLowerName[resource.filename.lowercased()] else { continue }
            components.append(PhotosAssetComponent(role: resource.role, path: listed.path, size: listed.size))
        }
        guard let primaryIndex = components.firstIndex(where: { $0.role == .photo || $0.role == .video }) else {
            return nil
        }
        let primary = components.remove(at: primaryIndex)
        return PhotosAssetBundle(primary: primary, companions: sortedByRole(components),
                                 sidecarPath: sidecarPath)
    }

    private static func resolveByConvention(
        primaryPath: String,
        folder: String,
        siblings: [ListingFile],
        editsFolderFiles: [ListingFile],
        sidecarPath: String?
    ) -> PhotosAssetBundle {
        let sizeOf: (String) -> Int64? = { path in
            siblings.first { $0.path == path }?.size
        }
        var primaryPath = primaryPath
        var stemLower = stem(primaryPath).lowercased()
        // An Apple "IMG_E1234" copy resolves to its "IMG_1234" original when
        // that original is here.
        if let originalStem = appleOriginalStem(forEditedStem: stem(primaryPath)),
           let original = siblings.first(where: {
               stem($0.path).lowercased() == originalStem.lowercased()
                   && (isStill($0.path) || isRAW($0.path) || isMovie($0.path))
           }) {
            primaryPath = original.path
            stemLower = originalStem.lowercased()
        }
        let sameStem = siblings.filter { stem($0.path).lowercased() == stemLower && $0.path != primaryPath }

        // A RAW whose still sibling exists is the alternate, not the primary.
        if isRAW(primaryPath), let still = sameStem.first(where: { isStill($0.path) }) {
            primaryPath = still.path
        }

        let primaryRole: PhotosAssetRole = isMovie(primaryPath) ? .video : .photo
        let primary = PhotosAssetComponent(role: primaryRole, path: primaryPath, size: sizeOf(primaryPath))
        var companions: [PhotosAssetComponent] = []
        let others = siblings.filter { stem($0.path).lowercased() == stemLower && $0.path != primaryPath }

        if primaryRole == .photo {
            if let motion = others.first(where: { ext($0.path) == "mov" }) {
                companions.append(PhotosAssetComponent(role: .pairedVideo, path: motion.path, size: motion.size))
            }
            if !isRAW(primaryPath), let raw = others.first(where: { isRAW($0.path) }) {
                companions.append(PhotosAssetComponent(role: .alternatePhoto, path: raw.path, size: raw.size))
            }
        }
        let isLive = companions.contains { $0.role == .pairedVideo }

        // Edits, Photos Backup layout: "<stem> Edits/FullSizeRender.*".
        for file in editsFolderFiles {
            let fileStem = stem(file.path).lowercased()
            if fileStem == renderStem {
                if isMovie(file.path) {
                    let role: PhotosAssetRole = primaryRole == .video ? .fullSizeVideo
                        : (isLive ? .fullSizePairedVideo : .fullSizeVideo)
                    if primaryRole == .video || isLive { appendOnce(&companions, role, file) }
                } else if isStill(file.path), primaryRole == .photo {
                    appendOnce(&companions, .fullSizePhoto, file)
                }
            } else if file.name.caseInsensitiveCompare(adjustmentsFilename) == .orderedSame
                        || ext(file.path) == "aae" {
                appendOnce(&companions, .adjustmentData, file)
            }
        }

        // Edits, Apple export layout: "IMG_E1234.*" + "IMG_1234.AAE".
        if let editedStem = appleEditedStem(forStem: stem(primaryPath))?.lowercased() {
            for file in siblings where stem(file.path).lowercased() == editedStem {
                if primaryRole == .photo, isStill(file.path) {
                    appendOnce(&companions, .fullSizePhoto, file)
                } else if isMovie(file.path) {
                    if primaryRole == .video {
                        appendOnce(&companions, .fullSizeVideo, file)
                    } else if isLive {
                        appendOnce(&companions, .fullSizePairedVideo, file)
                    }
                }
            }
        }
        if let aae = others.first(where: { ext($0.path) == "aae" }) {
            appendOnce(&companions, .adjustmentData, aae)
        }

        return PhotosAssetBundle(primary: primary, companions: sortedByRole(companions),
                                 sidecarPath: sidecarPath)
    }

    private static func appendOnce(_ companions: inout [PhotosAssetComponent],
                                   _ role: PhotosAssetRole, _ file: ListingFile) {
        guard !companions.contains(where: { $0.role == role }) else { return }
        companions.append(PhotosAssetComponent(role: role, path: file.path, size: file.size))
    }

    private static func sortedByRole(_ components: [PhotosAssetComponent]) -> [PhotosAssetComponent] {
        let order = PhotosAssetRole.allCases
        return components.sorted {
            (order.firstIndex(of: $0.role) ?? 0) < (order.firstIndex(of: $1.role) ?? 0)
        }
    }

    // MARK: - Scanner folding

    /// True when `path` is a companion file that belongs to another indexed
    /// asset and must not appear on the timeline by itself:
    ///   • the JPEG/HEIC of a RAW+JPEG pair — the RAW stays as the tile, so the
    ///     RAW category keeps every RAW and the viewer develops the real RAW,
    ///   • an Apple "IMG_E1234" edited copy whose "IMG_1234" original is there,
    ///   • a render / adjustment file inside "<stem> Edits/" whose "<stem>"
    ///     media sits in the parent folder.
    ///
    /// `mediaStemsByFolder` maps a lowercased folder path to the lowercased
    /// stems of the stills/movies/RAWs in it; `rawStemsByFolder` to the stems
    /// of its RAWs.
    public static func isFoldedCompanion(path: String,
                                         mediaStemsByFolder: [String: Set<String>],
                                         rawStemsByFolder: [String: Set<String>]) -> Bool {
        let folder = directory(path).lowercased()
        let fileStem = stem(path).lowercased()
        let fileExt = ext(path)

        if stillExtensions.contains(fileExt),
           rawStemsByFolder[folder]?.contains(fileStem) == true {
            return true
        }

        if stillExtensions.contains(fileExt) || movieExtensions.contains(fileExt) || rawExtensions.contains(fileExt),
           let originalStem = appleOriginalStem(forEditedStem: stem(path))?.lowercased(),
           mediaStemsByFolder[folder]?.contains(originalStem) == true {
            return true
        }

        let folderName = (folder as NSString).lastPathComponent
        if folderName.hasSuffix(editsFolderSuffix.lowercased()),
           fileStem == renderStem || fileExt == "aae" || fileExt == "plist" || fileExt == "json" {
            let assetStem = String(folderName.dropLast(editsFolderSuffix.count))
            let parent = directory(folder)
            if mediaStemsByFolder[parent]?.contains(assetStem) == true {
                return true
            }
        }
        return false
    }
}
