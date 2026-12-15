//
//  VirtualFolderLogic.swift
//  Enter Space
//
//  The pure half of the point-in-time folder browser: listing -> rows
//  merge, path/breadcrumb maths and the local-directory lister. Split out of
//  `VirtualFolderView` so every status decision (current / modified /
//  deleted) can be unit-tested with plain values.
//

import Foundation

/// Compact intermediate row used while listing a backup snapshot (about 40
/// bytes per entry instead of a ~200 byte `[String: Any]`).
struct VirtualFolderListItem: Sendable {
    let path: String
    let name: String
    let isDir: Bool
    let size: Int64
    let modTime: String
}

enum VirtualFolderLogic {

    /// The view state `buildMergedView` depends on.
    struct Context {
        var relativePath: String
        var topLevelFolder: String
        var isBackupDirectorySnapshot: Bool
        var snapshot: BackupSnapshot
    }

    static func isVersioningFolder(_ name: String) -> Bool {
        return name.hasPrefix(".") && name.hasSuffix("-versioning")
    }

    /// Enter Space's own version stores: `.previous-versions` (both backup
    /// templates) and the per-remote `.<folder>-versioning` convention
    /// (`RemoteVersioningConfig.backupDirPattern`). These hold history, not
    /// user content, and must never appear as a folder to browse into.
    static func isVersionStoreDirectory(_ name: String) -> Bool {
        name == ".previous-versions" || (name.hasPrefix(".") && name.hasSuffix("-versioning"))
    }

    /// The top-level folder extracted from the snapshot path. Backup
    /// directory snapshots browse from the snapshot root, so they have none.
    static func topLevelFolder(snapshotPath: String, isBackupDirectorySnapshot: Bool) -> String {
        if isBackupDirectorySnapshot { return "" }
        let components = snapshotPath.split(separator: "/")
        guard let first = components.first else { return "" }
        return String(first)
    }

    /// Path shown in the breadcrumb: the navigated path, else the entry path,
    /// without leading slashes.
    static func displayPath(navigatedPath: String, currentPath: String) -> String {
        var path = navigatedPath.isEmpty ? currentPath : navigatedPath
        while path.hasPrefix("/") {
            path = String(path.dropFirst())
        }
        return path
    }

    /// `displayPath` with the snapshot's top-level folder stripped.
    static func relativePath(navigatedPath: String, currentPath: String, topLevelFolder: String) -> String {
        var path = displayPath(navigatedPath: navigatedPath, currentPath: currentPath)
        if path.hasPrefix(topLevelFolder + "/") {
            path = String(path.dropFirst(topLevelFolder.count + 1))
        } else if path == topLevelFolder {
            path = ""
        }
        return path
    }

    /// Breadcrumb components for a display path.
    static func pathComponents(displayPath: String) -> [PathComponent] {
        let parts = displayPath.split(separator: "/").map(String.init)
        var result: [PathComponent] = []
        var accumulated = ""

        for (index, part) in parts.enumerated() {
            if accumulated.isEmpty {
                accumulated = part
            } else {
                accumulated += "/\(part)"
            }
            result.append(PathComponent(
                name: part,
                path: accumulated,
                isLast: index == parts.count - 1
            ))
        }

        return result
    }

    /// Map one level's raw listing to list items relative to the snapshot
    /// root. Directories get a trailing "/" so `buildMergedView`'s directory
    /// branch (which keys off "path continues below the current level") fires.
    static func levelItems(from files: [DirectRemoteFile], relativePath rel: String) -> [VirtualFolderListItem] {
        let prefix = rel.isEmpty ? "" : rel + "/"
        var items: [VirtualFolderListItem] = []
        items.reserveCapacity(files.count)
        for file in files {
            let fileName = (file.name as NSString).lastPathComponent
            // Never show Enter Space's own version stores as browsable content.
            if file.isDirectory && isVersionStoreDirectory(fileName) { continue }
            if file.isDirectory {
                items.append(VirtualFolderListItem(
                    path: prefix + fileName + "/",
                    name: fileName,
                    isDir: true,
                    size: 0,
                    modTime: file.modTime
                ))
            } else {
                items.append(VirtualFolderListItem(
                    path: prefix + fileName,
                    name: fileName,
                    isDir: false,
                    size: file.size,
                    modTime: file.modTime
                ))
            }
        }
        return items
    }

    /// List a local directory with FileManager. Hidden files are content, not
    /// noise: a backup of a home directory is mostly dotfiles. Returns [] when
    /// the directory cannot be read.
    static func listLocalDirectory(path: String) -> [VirtualFolderListItem] {
        let fileManager = FileManager.default
        let url = URL(fileURLWithPath: path)

        do {
            let contents = try fileManager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: []
            )

            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]

            return contents.compactMap { itemURL in
                let resourceValues = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let isDir = resourceValues?.isDirectory ?? false
                let size = resourceValues?.fileSize ?? 0
                let modDate = resourceValues?.contentModificationDate ?? Date()

                return VirtualFolderListItem(
                    path: "",
                    name: itemURL.lastPathComponent,
                    isDir: isDir,
                    size: Int64(size),
                    modTime: formatter.string(from: modDate)
                )
            }
        } catch {
            return []
        }
    }

    /// Merge one level of the backup listing with the live listing into the
    /// rows the browser shows. Pure: all inputs are explicit.
    static func buildMergedView(
        backupContents: [VirtualFolderListItem],
        currentContents: [VirtualFolderListItem],
        context: Context
    ) -> [VirtualFolderItem] {
        let relativePath = context.relativePath
        let topLevelFolder = context.topLevelFolder
        let isBackupDirectorySnapshot = context.isBackupDirectorySnapshot
        let snapshot = context.snapshot
        let pathPrefix = relativePath.isEmpty ? "" : relativePath + "/"
        var seenNames: Set<String> = []
        var result: [VirtualFolderItem] = []

        // Build lookup of current files by name with their metadata.
        // Pre-reserved capacity avoids dictionary rehashing on the way to
        // tens-of-thousands of entries.
        var currentFilesByName: [String: VirtualFolderListItem] = [:]
        currentFilesByName.reserveCapacity(currentContents.count)
        for item in currentContents {
            let fileName = (item.name as NSString).lastPathComponent
            if !isVersioningFolder(fileName) {
                currentFilesByName[fileName] = item
            }
        }

        // Track which directories have backed-up content (meaning they have changes)
        var directoriesWithBackups: Set<String> = []
        for item in backupContents {
            let path = item.path
            if !relativePath.isEmpty && !path.hasPrefix(pathPrefix) {
                continue
            }
            let itemRelativePath = relativePath.isEmpty ? path : String(path.dropFirst(pathPrefix.count))
            if let slashIndex = itemRelativePath.firstIndex(of: "/") {
                let dirName = String(itemRelativePath[..<slashIndex])
                if !isVersioningFolder(dirName) {
                    directoriesWithBackups.insert(dirName)
                }
            }
        }

        // ISO8601 formatter is reused — was being reallocated per item in
        // the date-comparison branch on every walk of backupContents,
        // which on a 500K-file snapshot is half a million allocations.
        let modTimeFormatter = ISO8601DateFormatter()
        modTimeFormatter.formatOptions = [.withInternetDateTime]

        // Process backup contents - these are what existed at snapshot time
        for item in backupContents {
            let path = item.path

            if !relativePath.isEmpty && !path.hasPrefix(pathPrefix) {
                continue
            }

            let itemRelativePath = relativePath.isEmpty ? path : String(path.dropFirst(pathPrefix.count))

            // Handle subdirectories
            if let slashIndex = itemRelativePath.firstIndex(of: "/") {
                let dirName = String(itemRelativePath[..<slashIndex])

                if isVersioningFolder(dirName) || seenNames.contains(dirName) {
                    continue
                }
                seenNames.insert(dirName)

                let existsNow = currentFilesByName[dirName] != nil
                // For backup directory snapshots, use relative path only (no topLevelFolder prefix)
                let dirPath: String
                if isBackupDirectorySnapshot {
                    dirPath = relativePath.isEmpty ? dirName : "\(relativePath)/\(dirName)"
                } else {
                    dirPath = topLevelFolder.isEmpty ? dirName : "\(topLevelFolder)/\(relativePath.isEmpty ? dirName : "\(relativePath)/\(dirName)")"
                }

                // Folder status:
                // For backup directory snapshots, folders contain modified files (that's why they're in the backup)
                // Otherwise, if it has backup contents it was modified, if not in current it was deleted
                let folderStatus: VirtualFolderItem.ItemStatus
                if isBackupDirectorySnapshot {
                    // Scheduled sync backup - folders contain modified content
                    folderStatus = .modified
                } else if !existsNow {
                    folderStatus = .deleted
                } else if directoriesWithBackups.contains(dirName) {
                    folderStatus = .modified  // Has backup = contents were changed
                } else {
                    folderStatus = .current
                }

                // Folders don't have backup versions - they're implicit containers
                // To restore a folder, navigate into it and restore the files
                result.append(VirtualFolderItem(
                    name: dirName,
                    path: dirPath,
                    isDirectory: true,
                    size: 0,
                    modTime: snapshot.timestamp,
                    status: folderStatus,
                    backupVersion: nil  // Folders can't be restored as objects
                ))
                continue
            }

            // It's a file at this level
            let fileName = itemRelativePath

            if isVersioningFolder(fileName) || seenNames.contains(fileName) {
                continue
            }
            seenNames.insert(fileName)

            let isDir = item.isDir
            let backupSize = item.size
            var backupModTime = snapshot.timestamp

            if let date = modTimeFormatter.date(from: item.modTime) {
                backupModTime = date
            }

            // For backup directory snapshots, use relative path only (no topLevelFolder prefix)
            let fullPath: String
            if isBackupDirectorySnapshot {
                fullPath = path
            } else {
                fullPath = topLevelFolder.isEmpty ? path : "\(topLevelFolder)/\(path)"
            }

            // Determine status
            // For backup directory snapshots, files are "modified" (that's why they're in the backup)
            var status: VirtualFolderItem.ItemStatus
            if isBackupDirectorySnapshot {
                // Scheduled sync backup - all files here were modified at this snapshot time
                status = .modified
            } else {
                status = .deleted  // Default for files not in current
                if let currentFile = currentFilesByName[fileName] {
                    let currentSize = currentFile.size
                    let currentModTime: Date? = modTimeFormatter.date(from: currentFile.modTime)

                    if currentSize == backupSize {
                        if let currMod = currentModTime, currMod > snapshot.timestamp {
                            status = .modified
                        } else {
                            status = .current
                        }
                    } else {
                        status = .modified
                    }
                }
            }

            let backupVersion = FileVersion(
                originalPath: fullPath,
                backupPath: "\(snapshot.path)/\(path)",
                timestamp: backupModTime,
                size: backupSize,
                source: snapshot.source
            )

            result.append(VirtualFolderItem(
                name: fileName,
                path: fullPath,
                isDirectory: isDir,
                size: backupSize,
                modTime: backupModTime,
                status: status,
                backupVersion: backupVersion
            ))
        }

        // Also include CURRENT folders/files that existed at or before the snapshot time
        // These are items that weren't modified so they don't appear in backup, but they existed
        for (name, item) in currentFilesByName {
            // Skip if already seen (was in backup)
            if seenNames.contains(name) || isVersioningFolder(name) {
                continue
            }

            let isDir = item.isDir
            let itemModTime: Date? = modTimeFormatter.date(from: item.modTime)

            // Only include if the item existed at or before the snapshot time
            // (i.e., its modTime is <= snapshot timestamp, meaning it wasn't created after)
            if let modTime = itemModTime, modTime > snapshot.timestamp {
                // This item was created/modified after the snapshot - don't show it
                continue
            }

            seenNames.insert(name)

            let itemPath: String
            if relativePath.isEmpty {
                itemPath = topLevelFolder.isEmpty ? name : "\(topLevelFolder)/\(name)"
            } else {
                itemPath = topLevelFolder.isEmpty ? "\(relativePath)/\(name)" : "\(topLevelFolder)/\(relativePath)/\(name)"
            }

            let size = item.size

            result.append(VirtualFolderItem(
                name: name,
                path: itemPath,
                isDirectory: isDir,
                size: size,
                modTime: itemModTime ?? snapshot.timestamp,
                status: .current,  // Unchanged since snapshot
                backupVersion: nil  // No backup version since it wasn't changed
            ))
        }

        return result
    }
}
