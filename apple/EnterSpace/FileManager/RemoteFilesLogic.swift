//
//  RemoteFilesLogic.swift
//  Enter Space
//
//  The decisions RemoteFilesView makes, lifted out of the 7,000-line view so
//  they can be read, and tested, on their own: which rows are visible and in
//  what order, breadcrumbs and back-navigation, name/format helpers, what kind
//  of file a name is, whether Time Portal applies, and how an import's outcome
//  reads. The view calls these; nothing here touches view state.
//

import Foundation
import UniformTypeIdentifiers

nonisolated enum RemoteFilesLogic {

    // MARK: - Visible rows (filter + sort)

    /// Shift-click range: every shown path from `anchor` to `target`, inclusive, in the order shown.
    /// With no anchor, or an anchor that is no longer shown (a search or folder change), it is just the target.
    static func rangeSelection(anchor: String?, target: String, among shown: [String]) -> Set<String> {
        guard let t = shown.firstIndex(of: target) else { return [target] }
        guard let anchor, let a = shown.firstIndex(of: anchor) else { return [target] }
        return Set(shown[min(a, t)...max(a, t)])
    }

    /// Selection after "Invert Selection": every shown path that was NOT selected.
    /// Paths that are selected but no longer shown (a search narrowed the list)
    /// are dropped, so an invert never silently keeps hidden items selected.
    static func inverted(selected: Set<String>, among shown: [String]) -> Set<String> {
        Set(shown).subtracting(selected)
    }

    /// The selected items as the user sees them: what is shown (search results included) first, then the
    /// current folder's listing, de-duplicated by path. Search results come from subfolders and are not in
    /// the listing, so resolving a selection against the listing alone dropped them silently.
    static func resolveSelection(selected: Set<String>, shown: [RemoteFile], listing: [RemoteFile]) -> [RemoteFile] {
        var seen = Set<String>()
        var result: [RemoteFile] = []
        for file in shown + listing where selected.contains(file.path) && seen.insert(file.path).inserted {
            result.append(file)
        }
        return result
    }

    /// What the file list shows: the search source, the hidden / system-file
    /// rules, de-duplication by path, then the chosen sort. A pure function of
    /// its inputs so it can run on a background task.
    ///
    /// - `searchResults` win over a local name filter while a recursive search
    ///   is running or has produced results.
    /// - Dot files need `showHidden`; versioning folders and `.lock` files
    ///   additionally need developer mode (`allowSystemFiles`).
    /// - Name sort keeps directories first; date and size sorts mix them.
    static func visibleFiles(
        files: [RemoteFile],
        searchText: String,
        searchResults: [RemoteFile],
        isSearching: Bool,
        showHidden: Bool,
        developerMode: Bool,
        sortOrder: RemoteFilesView.SortOrder,
        ascending: Bool,
        decodeBase64Names: Bool,
        matcher: FileSearchMatcher? = nil,
        isCancelled: () -> Bool = { false }
    ) -> [RemoteFile] {
        var result: [RemoteFile]

        if searchText.isEmpty {
            result = files
        } else if !searchResults.isEmpty || isSearching {
            result = searchResults
        } else {
            // `matcher` carries the user's wildcard level; nil = plain "contains".
            let nameMatcher = matcher ?? FileSearchMatcher(query: searchText, level: .any)
            result = files.filter { file in
                let nameToSearch = decodeBase64Names ? file.decodedDisplayName : file.name
                return nameMatcher.matches(nameToSearch)
            }
        }

        let allowSystemFiles = developerMode && showHidden
        var seenPaths = Set<String>()
        seenPaths.reserveCapacity(result.count)
        result = result.filter { file in
            if !showHidden && file.name.hasPrefix(".") { return false }
            if !allowSystemFiles {
                if file.name.hasPrefix(".") && file.name.hasSuffix("-versioning") { return false }
                if file.name.hasSuffix(".lock") { return false }
            }
            return seenPaths.insert(file.path).inserted
        }

        guard !isCancelled() else { return result }

        switch sortOrder {
        case .name:
            result.sort {
                if $0.isDir != $1.isDir { return $0.isDir }
                let name0 = decodeBase64Names ? $0.decodedDisplayName : $0.name
                let name1 = decodeBase64Names ? $1.decodedDisplayName : $1.name
                let comparison = name0.localizedCaseInsensitiveCompare(name1) == .orderedAscending
                return ascending ? comparison : !comparison
            }
            return result

        case .date:
            // Pre-parse every date once with one shared formatter: parsing
            // inside the comparator would allocate per comparison.
            let formatter = ISO8601DateFormatter()
            let formatOptionsList: [ISO8601DateFormatter.Options] = [
                [.withInternetDateTime, .withFractionalSeconds, .withTimeZone],
                [.withInternetDateTime, .withTimeZone],
                [.withInternetDateTime, .withFractionalSeconds],
                [.withInternetDateTime]
            ]
            let dated: [(RemoteFile, Date)] = result.map { file in
                var date: Date?
                for options in formatOptionsList {
                    formatter.formatOptions = options
                    if let d = formatter.date(from: file.modTime) { date = d; break }
                }
                return (file, date ?? Date.distantPast)
            }
            return dated
                .sorted { ascending ? ($0.1 < $1.1) : ($0.1 > $1.1) }
                .map { $0.0 }

        case .size:
            result.sort { ascending ? ($0.size < $1.size) : ($0.size > $1.size) }
            return result
        }
    }

    /// Rows whose paths are in `paths`, in listing order.
    static func selectedFiles(in files: [RemoteFile], paths: Set<String>) -> [RemoteFile] {
        files.filter { paths.contains($0.path) }
    }

    // MARK: - Time Portal

    /// True when the list shows rclone-style versioning folders (`.x-versioning`).
    static func hasVersioningFolders(_ files: [RemoteFile]) -> Bool {
        files.contains { $0.name.hasPrefix(".") && $0.name.hasSuffix("-versioning") && $0.isDir }
    }

    /// Whether Time Portal applies to the folder being viewed: not at the
    /// root, and the remote has versioning on, or versioning folders are in the
    /// list, or a scheduled sync keeps a backup directory covering this path.
    @MainActor
    static func timePortalAvailable(
        path: String,
        remote: String,
        versioningEnabled: Bool,
        hasVersioningFolders: Bool,
        syncs: [ScheduledSync]
    ) -> Bool {
        guard path != "/" && !path.isEmpty else { return false }
        if versioningEnabled || hasVersioningFolders { return true }

        let current = path.hasPrefix("/") ? String(path.dropFirst()) : path
        for sync in syncs {
            if sync.backupDirEnabled && sync.destinationRemote == remote {
                if current == sync.destinationPath
                    || current.hasPrefix(sync.destinationPath + "/")
                    || sync.destinationPath.hasPrefix(current + "/") {
                    return true
                }
            }
            if sync.syncType == .bisync {
                if sync.bisyncBackupDir1Enabled && sync.sourceRemote == remote { return true }
                if sync.bisyncBackupDir2Enabled && sync.destinationRemote == remote { return true }
            }
        }
        return false
    }

    /// The per-folder variant (context menu): any folder but the root, when the
    /// remote is versioned, a sync with a backup directory touches the remote,
    /// or versioning folders are in view.
    @MainActor
    static func timePortalAvailable(
        forFolder folderPath: String,
        remote: String,
        versioningEnabled: Bool,
        hasVersioningFolders: Bool,
        syncs: [ScheduledSync]
    ) -> Bool {
        guard !folderPath.isEmpty else { return false }
        if versioningEnabled { return true }
        for sync in syncs {
            if sync.backupDirEnabled && (sync.destinationRemote == remote || sync.sourceRemote == remote) {
                return true
            }
            if sync.syncType == .bisync,
               sync.bisyncBackupDir1Enabled || sync.bisyncBackupDir2Enabled,
               sync.sourceRemote == remote || sync.destinationRemote == remote {
                return true
            }
        }
        return hasVersioningFolders
    }

    // MARK: - Navigation

    /// Breadcrumb trail for `path`, always starting at "Root".
    static func pathComponents(of path: URL, decodeBase64Names: Bool) -> [(name: String, url: URL)] {
        var components: [(name: String, url: URL)] = []
        var currentPath = path

        while currentPath.path != "/" {
            let rawName = currentPath.lastPathComponent.isEmpty ? "Root" : currentPath.lastPathComponent
            let name = (decodeBase64Names && rawName != "Root")
                ? Base64FileNameHelper.displayName(for: rawName, isDir: true)
                : rawName
            components.insert((name: name, url: currentPath), at: 0)
            currentPath = currentPath.deletingLastPathComponent()
            if currentPath.path.isEmpty { break }
        }

        if components.isEmpty || components.first?.name != "Root" {
            components.insert((name: "Root", url: URL(string: "/")!), at: 0)
        }
        return components
    }

    enum BackAction: Equatable {
        case leaveSelectionMode
        case dismiss
        case goUp(URL)
    }

    /// What the back button does: leave multi-select, close the browser at the
    /// root, or go to the parent folder.
    static func backAction(path: URL, isSelectionMode: Bool) -> BackAction {
        if isSelectionMode { return .leaveSelectionMode }
        if path.path == "/" { return .dismiss }
        let parent = path.deletingLastPathComponent()
        if parent.path.isEmpty || parent.path == "." {
            return .goUp(URL(fileURLWithPath: "/"))
        }
        return .goUp(parent)
    }

    // MARK: - Directory index

    /// Common "directory index" filenames matched case-insensitively.
    /// Order = priority, first match wins.
    static let indexFilenames: [String] = [
        "index.html", "index.htm",
        "default.html", "default.htm",
        "home.html", "home.htm"
    ]

    /// The first file in `allFiles` whose name matches an index-style
    /// filename, or nil. Folders never match.
    static func indexFile(in allFiles: [RemoteFile]) -> RemoteFile? {
        // Names that differ only by case ("README.md" and "readme.md" on a
        // case-sensitive remote) share a key; the first listed wins. A plain
        // `uniqueKeysWithValues` trapped on them.
        let lookup = Dictionary(
            allFiles.filter { !$0.isDir }.map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for name in indexFilenames {
            if let f = lookup[name] { return f }
        }
        return nil
    }

    // MARK: - Names

    /// "name copy.ext", then "name copy 2.ext", ... — the first not in use.
    static func duplicateName(for originalName: String, existingNames: Set<String>) -> String {
        let nsName = originalName as NSString
        let ext = nsName.pathExtension
        let baseName = ext.isEmpty ? originalName : nsName.deletingPathExtension

        var copyNumber = 1
        var newName: String
        repeat {
            if copyNumber == 1 {
                newName = ext.isEmpty ? "\(baseName) copy" : "\(baseName) copy.\(ext)"
            } else {
                newName = ext.isEmpty ? "\(baseName) copy \(copyNumber)" : "\(baseName) copy \(copyNumber).\(ext)"
            }
            copyNumber += 1
        } while existingNames.contains(newName)
        return newName
    }

    /// Folder name given to a multi-file drag export: "<remote> - <folder>",
    /// with the separators a file system would reject replaced.
    static func dragExportFolderName(remoteDisplayName: String, path: URL) -> String {
        let folderName = path.path == "/" ? "Root" : path.lastPathComponent
        return "\(remoteDisplayName) - \(folderName)"
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
    }

    /// `NSItemProvider.suggestedName` for a single-file drag-out. The system
    /// appends the registered type's extension to this name when it
    /// materializes the file, so a name that already ends in that extension
    /// lands in Finder as "Handout.pdf.pdf". Strip it when it is the extension
    /// the system will add; anything else (unknown types, aliases such as
    /// .jpg vs .jpeg, directories) is left exactly as named.
    static func dragSuggestedName(displayName: String, isDir: Bool) -> String {
        guard !isDir else { return displayName }
        let ext = (displayName as NSString).pathExtension
        guard !ext.isEmpty,
              let type = UTType(filenameExtension: ext),
              type.preferredFilenameExtension?.lowercased() == ext.lowercased() else { return displayName }
        return (displayName as NSString).deletingPathExtension
    }

    // MARK: - Import outcome

    struct ImportSummary: Equatable {
        enum Kind: Equatable { case success, error }
        let kind: Kind
        let message: String
    }

    /// The alert shown after an upload batch.
    static func importSummary(successCount: Int, errorCount: Int) -> ImportSummary {
        if successCount > 0 {
            if errorCount == 0 {
                return ImportSummary(kind: .success,
                                     message: String(localized: "Successfully uploaded \(successCount) file(s)"))
            }
            return ImportSummary(kind: .error,
                                 message: String(localized: "Uploaded \(successCount) file(s), \(errorCount) failed"))
        }
        return ImportSummary(kind: .error, message: String(localized: "Failed to upload files"))
    }

    // MARK: - File kinds

    static func iconForFile(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "txt", "md", "rtf", "json", "xml", "html", "css", "js", "ts", "swift", "py", "java", "c", "cpp", "h":
            return "doc.text"
        case "pdf":
            return "doc.fill"
        case "jpg", "jpeg", "png", "gif", "heic", "webp", "bmp", "tiff":
            return "photo"
        case "mp4", "mov", "avi", "mkv", "wmv", "flv":
            return "video"
        case "mp3", "wav", "m4a", "flac", "aac", "ogg":
            return "music.note"
        case "zip", "tar", "gz", "rar", "7z":
            return "doc.zipper"
        case "log":
            return "list.bullet.rectangle"
        default:
            return "doc"
        }
    }

    /// Extensions treated as binary (not offered as text). No extension counts as text.
    static let binaryExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "ico", "heic", "heif", "svg",
        "raw", "cr2", "cr3", "nef", "dng", "arw", "orf", "rw2", "pef", "srw", "raf", "3fr", "rwl", "mrw", "nrw", "srf",
        "mp4", "mov", "avi", "mkv", "wmv", "flv", "webm", "m4v", "mpeg", "mpg", "3gp", "3g2",
        "mp3", "wav", "aac", "flac", "ogg", "wma", "m4a", "aiff", "alac", "opus",
        "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "lz", "lzma", "cab", "iso", "dmg", "pkg",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages", "numbers", "keynote",
        "exe", "dll", "so", "dylib", "app", "ipa", "apk", "deb", "rpm", "msi", "bin", "dat",
        "o", "obj", "class", "pyc", "pyo", "wasm",
        "db", "sqlite", "sqlite3", "mdb", "accdb",
        "ttf", "otf", "woff", "woff2", "eot",
        "psd", "ai", "sketch", "fig", "xd", "blend", "fbx", "stl", "3ds",
        "swf", "fla", "jar", "war", "ear"
    ]

    static func isBinaryFile(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ext.isEmpty { return false }
        return binaryExtensions.contains(ext)
    }

    static func isHTMLFile(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ext == "html" || ext == "htm"
    }

    static func isSWFFile(_ filename: String) -> Bool {
        (filename as NSString).pathExtension.lowercased() == "swf"
    }

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "ico", "heic", "heif", "svg", "avif",
        "jfif", "jfi", "jpe",
        "jp2", "j2k", "jpf", "jpx", "j2c", "jpm",
        "jxl",
        "exr",
        "hdr", "rgbe",
        "tga",
        "psd",
        "pbm", "pgm", "ppm", "pnm",
        "icns",
        "pct", "pict",
        "sgi",
        "raw", "dng",
        "cr2", "cr3", "crw",
        "nef", "nrw",
        "arw", "srf", "sr2",
        "orf",
        "raf",
        "rw2",
        "pef",
        "srw",
        "3fr",
        "dcr", "kdc",
        "mrw",
        "erf",
        "mef", "mos",
        "rwl",
        "iiq",
        "x3f"
    ]

    static let videoExtensions: Set<String> = [
        "mp4", "mov", "avi", "mkv", "wmv", "flv", "webm", "m4v", "mpeg", "mpg", "3gp", "3g2",
        "qt", "dv"
    ]

    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "alac", "ogg", "wma", "opus", "caf",
        "ac3", "eac3", "ec3", "m4r", "amr", "au", "snd", "adts"
    ]

    /// Gallery-openable media; AppleDouble resource forks ("._x") never are.
    static func isMediaFile(_ filename: String) -> Bool {
        if filename.hasPrefix("._") { return false }
        let ext = (filename as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext) || videoExtensions.contains(ext) || audioExtensions.contains(ext)
    }

    static func isAudioFile(_ filename: String) -> Bool {
        audioExtensions.contains((filename as NSString).pathExtension.lowercased())
    }

    static func isVideoFile(_ filename: String) -> Bool {
        videoExtensions.contains((filename as NSString).pathExtension.lowercased())
    }

    // MARK: - Formatting

    static func formatFileSize(_ size: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    /// Transfer-row byte counts: KB / MB / GB with the unit.
    static func formatTransferBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.includesUnit = true
        return formatter.string(fromByteCount: bytes)
    }

    /// rclone's modTime in any of the spellings it produces, else nil.
    static func parseModTimeIfValid(_ isoString: String) -> Date? {
        // Runs per row and per sort comparison: formatters are built once
        // (ICU setup is slow enough to stall the main thread) and results memoized.
        let key = isoString as NSString
        if let hit = modTimeMemo.object(forKey: key) { return hit as Date }
        let date = isoFractional.date(from: isoString)
            ?? isoPlain.date(from: isoString)
            ?? rfc3339Nanos.date(from: isoString)
            ?? rfc3339Simple.date(from: isoString)
        if let date { modTimeMemo.setObject(date as NSDate, forKey: key) }
        return date
    }

    private static let modTimeMemo: NSCache<NSString, NSDate> = {
        let c = NSCache<NSString, NSDate>()
        c.countLimit = 50_000
        return c
    }()
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static func posixUTC(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = format
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(abbreviation: "UTC")
        return f
    }
    private static let rfc3339Nanos = posixUTC("yyyy-MM-dd'T'HH:mm:ss.SSSSSSSSS'Z'")
    private static let rfc3339Simple = posixUTC("yyyy-MM-dd'T'HH:mm:ss'Z'")

    static func parseModTime(_ isoString: String) -> Date {
        parseModTimeIfValid(isoString) ?? Date.distantPast
    }

    private static let rowTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()
    private static let rowRelativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    /// Row date text: the time for today, otherwise a relative phrase.
    static func formatDate(_ isoString: String, now: Date = Date()) -> String {
        guard let validDate = parseModTimeIfValid(isoString) else {
            print("⚠️ Could not parse date string: \(isoString)")
            return "Unknown"
        }
        if Calendar.current.isDate(validDate, inSameDayAs: now) {
            return rowTimeFormatter.string(from: validDate)
        }
        return rowRelativeFormatter.localizedString(for: validDate, relativeTo: now)
    }

    // MARK: - Dropped data

    /// File extension for dropped bytes: the magic number wins, then the
    /// declared type.
    static func detectFileExtension(from data: Data, typeIdentifier: String) -> String {
        guard data.count >= 12 else {
            return extensionFromTypeIdentifier(typeIdentifier)
        }
        let bytes = [UInt8](data.prefix(12))

        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "gif" }

        if bytes.starts(with: [0x52, 0x49, 0x46, 0x46]) {
            if [UInt8](data[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        }

        if [UInt8](data[4..<8]) == [0x66, 0x74, 0x79, 0x70] { // "ftyp"
            let brand = String(bytes: [UInt8](data[8..<12]), encoding: .ascii) ?? ""
            if brand.hasPrefix("heic") || brand.hasPrefix("heix") || brand.hasPrefix("mif1") { return "heic" }
            if brand.hasPrefix("hevc") || brand.hasPrefix("hevx") { return "heic" }
            if brand.hasPrefix("isom") || brand.hasPrefix("mp4") || brand.hasPrefix("M4V") { return "mp4" }
            if brand.hasPrefix("qt") { return "mov" }
        }

        if bytes.starts(with: [0x42, 0x4D]) { return "bmp" }
        if bytes.starts(with: [0x49, 0x49, 0x2A, 0x00]) || bytes.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return "tiff" }
        if bytes.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "pdf" }

        return extensionFromTypeIdentifier(typeIdentifier)
    }

    static func extensionFromTypeIdentifier(_ typeIdentifier: String) -> String {
        if let uti = UTType(typeIdentifier), let ext = uti.preferredFilenameExtension {
            return ext
        }
        switch typeIdentifier {
        case UTType.image.identifier: return "png"
        case UTType.movie.identifier, UTType.video.identifier: return "mov"
        case UTType.audio.identifier: return "m4a"
        default: return "dat"
        }
    }

    /// Total bytes of everything that is not a directory under `url` (0 if it cannot be read).
    static func localDirectorySize(at url: URL) -> Int64 {
        var totalSize: Int64 = 0
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey], options: [], errorHandler: nil) else {
            return 0
        }
        for case let fileURL as URL in enumerator {
            do {
                let resourceValues = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                if resourceValues.isDirectory != true {
                    totalSize += Int64(resourceValues.fileSize ?? 0)
                }
            } catch {
                print("⚠️ Error getting size for \(fileURL.path): \(error)")
            }
        }
        return totalSize
    }
}
