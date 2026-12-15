//
//  TVRemoteFilesLogic.swift
//  EnterSpaceTV
//
//  Sorting, filtering and path rules of the Apple TV folder browser plus the
//  per-file card's classification and sizing, separated from the SwiftUI so
//  they can be unit tested with plain RemoteFile values.
//

import SwiftUI
import MediaStream

enum TVRemoteFilesLogic {

    // MARK: Classification (grid)

    static func pathExtension(_ name: String) -> String {
        URL(fileURLWithPath: name).pathExtension.lowercased()
    }

    static func isImage(_ name: String) -> Bool {
        ["jpg", "jpeg", "png", "gif", "bmp", "webp", "heic", "heif", "tiff", "tif", "svg"].contains(pathExtension(name))
    }

    static func isVideo(_ name: String) -> Bool {
        ["mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv"].contains(pathExtension(name))
    }

    static func isAudio(_ name: String) -> Bool {
        ["mp3", "m4a", "flac", "wav", "aac", "ogg", "wma"].contains(pathExtension(name))
    }

    static func isComic(_ name: String) -> Bool {
        CBZGalleryOpener.isComicArchiveFile(name)
    }

    /// Anything the TV browser can open: the canonical tvOS extension sets
    /// plus comic archives.
    static func isMedia(_ name: String) -> Bool {
        let ext = pathExtension(name)
        return tvImageExtensions.contains(ext)
            || tvVideoExtensions.contains(ext)
            || tvAudioExtensions.contains(ext)
            || isComic(name)
    }

    // MARK: Filters

    /// Filter pills: only offered when the folder mixes at least two media
    /// kinds (the "All" pill plus two or more specific ones).
    static func availableFilters(_ files: [RemoteFile]) -> [TVRemoteFilesView.MediaTypeFilter] {
        let nonDirs = files.filter { !$0.isDir }
        var filters: [TVRemoteFilesView.MediaTypeFilter] = [.all]
        if nonDirs.contains(where: { isImage($0.name) }) { filters.append(.images) }
        if nonDirs.contains(where: { isVideo($0.name) }) { filters.append(.videos) }
        if nonDirs.contains(where: { isAudio($0.name) }) { filters.append(.audio) }
        return filters.count > 2 ? filters : []
    }

    /// Thumbnails / JSON sidecars paired with a media file are hidden.
    static func companionNames(_ files: [RemoteFile]) -> Set<String> {
        let allNames = files.filter { !$0.isDir }.map { $0.name }
        let pairings = MediaSidecarResolver.resolve(filenames: allNames)
        return Set(pairings.filter { $0.value.isCompanionFile }.map { $0.key })
    }

    // MARK: Sorting / display

    /// Directories first (always A-Z), then files in the chosen order.
    static func sorted(_ files: [RemoteFile], by order: TVRemoteFilesView.SortOrder) -> [RemoteFile] {
        let dirs = files.filter { $0.isDir }
        let nonDirs = files.filter { !$0.isDir }

        let sortedDirs = dirs.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let sortedNonDirs: [RemoteFile]
        switch order {
        case .nameAsc:
            sortedNonDirs = nonDirs.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        case .nameDesc:
            sortedNonDirs = nonDirs.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedDescending }
        case .dateAsc:
            sortedNonDirs = nonDirs.sorted { $0.modTime < $1.modTime }
        case .dateDesc:
            sortedNonDirs = nonDirs.sorted { $0.modTime > $1.modTime }
        case .sizeAsc:
            sortedNonDirs = nonDirs.sorted { $0.size < $1.size }
        case .sizeDesc:
            sortedNonDirs = nonDirs.sorted { $0.size > $1.size }
        }
        return sortedDirs + sortedNonDirs
    }

    /// The grid: sorted, filtered by media type, companions removed. Non-media
    /// files are always hidden on tvOS; directories always stay.
    static func displayFiles(
        _ files: [RemoteFile],
        order: TVRemoteFilesView.SortOrder,
        filter: TVRemoteFilesView.MediaTypeFilter
    ) -> [RemoteFile] {
        let sorted = sorted(files, by: order)
        let companions = companionNames(files)
        func keep(_ file: RemoteFile, _ matches: (String) -> Bool) -> Bool {
            file.isDir || (matches(file.name) && !companions.contains(file.name))
        }
        switch filter {
        case .all: return sorted.filter { keep($0, isMedia) }
        case .images: return sorted.filter { keep($0, isImage) }
        case .videos: return sorted.filter { keep($0, isVideo) }
        case .audio: return sorted.filter { keep($0, isAudio) }
        }
    }

    // MARK: Paths

    /// Child path inside `currentPath`, rooted at "/".
    static func childPath(currentPath: String, name: String) -> String {
        if currentPath == "/" || currentPath.isEmpty {
            return "/\(name)"
        }
        return "\(currentPath)/\(name)"
    }

    /// Header title: the remote's display name at the root, else the folder name.
    static func breadcrumbTitle(remote: String, currentPath: String) -> String {
        if currentPath == "/" || currentPath.isEmpty {
            return DeviceIdentifier.shared.removePrefix(from: remote) ?? remote
        }
        return URL(fileURLWithPath: currentPath).lastPathComponent
    }

    /// Name used for a favorite: the remote at the root, else the folder name.
    static func favoriteName(remote: String, currentPath: String) -> String {
        currentPath == "/" ? remote : URL(fileURLWithPath: currentPath).lastPathComponent
    }

    /// Path of a file inside `currentPath` relative to the remote root (no
    /// leading slash) — the disk-cache and HTTP path of a card.
    static func relativeFilePath(currentPath: String, name: String) -> String {
        if currentPath == "/" || currentPath.isEmpty {
            return name
        }
        let clean = currentPath.hasPrefix("/") ? String(currentPath.dropFirst()) : currentPath
        return "\(clean)/\(name)"
    }

    /// The list request path rclone wants: no leading slash.
    static func listRemotePath(_ currentPath: String) -> String {
        currentPath.hasPrefix("/") ? String(currentPath.dropFirst()) : currentPath
    }

    /// rclone lists dotfiles; the TV hides them.
    static func visibleEntries(_ list: [RemoteFile]) -> [RemoteFile] {
        list.filter { !$0.name.hasPrefix(".") }
    }
}

/// Classification and sizing of one `TVFileCard`.
enum TVFileCardLogic {

    static func isImage(_ name: String) -> Bool {
        ["jpg", "jpeg", "png", "gif", "bmp", "webp", "heic", "heif", "tiff", "tif"].contains(TVRemoteFilesLogic.pathExtension(name))
    }

    static func isVideo(_ name: String) -> Bool {
        ["mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv"].contains(TVRemoteFilesLogic.pathExtension(name))
    }

    static func isAudio(_ name: String) -> Bool {
        ["mp3", "m4a", "flac", "wav", "aac", "ogg", "wma"].contains(TVRemoteFilesLogic.pathExtension(name))
    }

    /// SF Symbol of the placeholder card.
    static func iconName(name: String, isDir: Bool) -> String {
        if isDir { return "folder.fill" }
        let ext = TVRemoteFilesLogic.pathExtension(name)
        if ["jpg", "jpeg", "png", "gif", "bmp", "webp", "heic", "heif", "tiff", "tif", "svg"].contains(ext) {
            return "photo"
        }
        if ["mp4", "mov", "m4v", "mkv", "avi"].contains(ext) {
            return "play.rectangle.fill"
        }
        if ["mp3", "m4a", "flac", "wav", "aac", "ogg"].contains(ext) {
            return "music.note"
        }
        return "doc"
    }

    static func iconColor(name: String, isDir: Bool) -> Color {
        if isDir { return .blue }
        let ext = TVRemoteFilesLogic.pathExtension(name)
        if ["jpg", "jpeg", "png", "gif", "bmp", "webp", "heic", "heif"].contains(ext) {
            return .green
        }
        if ["mp4", "mov", "m4v", "mkv", "avi"].contains(ext) {
            return .purple
        }
        if ["mp3", "m4a", "flac", "wav", "aac", "ogg"].contains(ext) {
            return .orange
        }
        return .secondary
    }

    /// Card aspect after VR cropping: SBS shows the left half only, TB the
    /// top half only. 16:9 without a usable thumbnail.
    static func aspectRatio(imageSize: CGSize?, vrProjection: VRProjection?) -> CGFloat {
        guard let size = imageSize else { return 16.0 / 9.0 }
        let w = size.width
        let h = size.height
        guard w > 0, h > 0 else { return 16.0 / 9.0 }
        if vrProjection?.isSBS == true {
            return (w / 2) / h
        } else if vrProjection?.isTB == true {
            return w / (h / 2)
        }
        return w / h
    }

    static func formatFileSize(_ size: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }
}
