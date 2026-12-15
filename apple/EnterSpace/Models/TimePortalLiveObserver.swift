//
//  TimePortalLiveObserver.swift
//  EnterSpace
//
//  Looks at a backup destination directly, for the cases where the catalog's
//  picture of it is known to be incomplete.
//
//  WHY THIS EXISTS
//  ---------------
//  The catalog learns what a destination holds from a listing taken after a
//  run. On a big destination that listing is cut short on every run (entry
//  cap, time budget), and a file past the cut that never changes is never
//  displaced into a version store either — so it has no catalog row of any
//  kind. It is in the backup and Time Portal could not show or restore it.
//
//  `PointInTimeResolver` knows how to fold a live observation in; this type
//  is the part that goes and gets one. It is deliberately tiny and does no
//  reasoning of its own: one level for a listing, a subtree for a restore
//  plan, both bounded, both failing to "no observation" rather than throwing.
//  A destination that cannot be reached leaves Time Portal exactly as it was
//  without this file.
//

import Foundation

nonisolated enum TimePortalLiveObserver {

    /// How long one level may take before the listing is shown without it.
    static let levelDeadline: TimeInterval = 20
    /// Wall-clock budget for the subtree walk behind a restore plan.
    static let subtreeBudget: TimeInterval = 180
    /// Entry cap for that walk. Past it the observation is `complete == false`
    /// and the plan says so.
    static let subtreeEntryCap = 400_000

    // MARK: One level

    /// The direct children of `target`'s folder at the destination, with
    /// tree-relative paths. nil when the destination could not be listed.
    static func level(_ target: UnifiedRecoveryIndex.LiveObservationTarget) async -> [LiveDestinationEntry]? {
        let (remote, rootPath) = BackupFs.split(target.destinationFs)
        guard let remote else {
            return localLevel(root: rootPath, relative: target.relativePath)
        }
        let path = BackupFs.split(BackupFs.appending("\(remote):\(rootPath)", target.relativePath)).path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        let files: [DirectRemoteFile]? = await withTaskGroup(of: [DirectRemoteFile]?.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    DirectRcloneInterface.shared.listFiles(remote: remote, path: path, onStart: nil) { result in
                        continuation.resume(returning: try? result.get())
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(levelDeadline * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let files else { return nil }
        return files.map {
            LiveDestinationEntry(path: join(target.relativePath, $0.name),
                                 isDirectory: $0.isDirectory,
                                 size: $0.size,
                                 modTime: parseModTime($0.modTime))
        }
    }

    // MARK: A subtree

    /// Everything at and under `target`'s path, for a restore plan. For a FILE
    /// target (`isDirectory == false`) that is the file's own row, found by
    /// listing its parent. nil when the destination could not be listed.
    static func subtree(_ target: UnifiedRecoveryIndex.LiveObservationTarget,
                        isDirectory: Bool) async -> LiveDestinationObservation? {
        guard isDirectory else {
            var parent = target
            parent.relativePath = parentPath(of: target.relativePath)
            guard let siblings = await level(parent) else { return nil }
            return LiveDestinationObservation(
                entries: siblings.filter { $0.path == target.relativePath && !$0.isDirectory },
                complete: true)
        }

        let (remote, rootPath) = BackupFs.split(target.destinationFs)
        guard let remote else {
            return localSubtree(root: rootPath, relative: target.relativePath)
        }
        let path = BackupFs.split(BackupFs.appending("\(remote):\(rootPath)", target.relativePath)).path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let listed = try? await DirectRcloneInterface.shared.listBackupContentsChecked(
            remote: remote, snapshotPath: path,
            maxEntries: subtreeEntryCap, timeoutSeconds: Int(subtreeBudget)) else { return nil }
        return LiveDestinationObservation(
            entries: listed.items.map {
                LiveDestinationEntry(path: join(target.relativePath, $0.path),
                                     isDirectory: $0.isDir,
                                     size: $0.size,
                                     modTime: parseModTime($0.modTime))
            },
            complete: listed.complete)
    }

    // MARK: Local destinations

    private static func localLevel(root: String, relative: String) -> [LiveDestinationEntry]? {
        let directory = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(relative)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: []) else { return nil }
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return LiveDestinationEntry(path: join(relative, url.lastPathComponent),
                                        isDirectory: values?.isDirectory ?? false,
                                        size: Int64(values?.fileSize ?? 0),
                                        modTime: values?.contentModificationDate ?? .distantPast)
        }
    }

    private static func localSubtree(root: String, relative: String) -> LiveDestinationObservation? {
        let directory = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(relative)
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              let walker = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: keys,
                options: [.producesRelativePathURLs]) else { return nil }
        var entries: [LiveDestinationEntry] = []
        var complete = true
        for case let url as URL in walker {
            if entries.count >= subtreeEntryCap { complete = false; break }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            entries.append(LiveDestinationEntry(path: join(relative, url.relativePath),
                                                isDirectory: false,
                                                size: Int64(values.fileSize ?? 0),
                                                modTime: values.contentModificationDate ?? .distantPast))
        }
        return LiveDestinationObservation(entries: entries, complete: complete)
    }

    // MARK: Helpers

    static func join(_ directory: String, _ name: String) -> String {
        let base = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let leaf = name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return base.isEmpty ? leaf : "\(base)/\(leaf)"
    }

    static func parentPath(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[path.startIndex..<slash])
    }

    /// rclone hands back RFC 3339, sometimes without fractional seconds. An
    /// unparseable time becomes `.distantPast`, never "now": "now" would make
    /// an old file look newly written and hide it from every earlier instant.
    static func parseModTime(_ raw: String) -> Date {
        guard !raw.isEmpty else { return .distantPast }
        if let date = iso8601WithFraction.date(from: raw) { return date }
        return iso8601Plain.date(from: raw) ?? .distantPast
    }

    // `ISO8601DateFormatter` is documented thread-safe; one of each rather
    // than two per entry across a 400,000-entry walk.
    nonisolated(unsafe) private static let iso8601WithFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let iso8601Plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
