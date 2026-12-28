//
//  FileChangeVersioning.swift
//  Enter Space
//
//  Where a file-change run puts the files it replaces or deletes, and when it
//  must stop deleting.
//
//  A full run gives rclone one dated folder per run. A watcher run can fire
//  every few minutes, so one folder per run would mean hundreds a day. Runs
//  share a folder per clock hour instead, and the FIRST copy saved there wins:
//  rclone overwrites whatever already sits in a backup dir, so a file that is
//  already saved this hour is replaced without being saved again. A deletion is
//  never dropped that way — it goes to a folder of its own run.
//

import Foundation

struct FileChangeVersioning: Sendable, Equatable {

    /// Folder shared by every watcher run that starts in the same hour.
    let hourFs: String
    /// Folder of this run alone, for anything the hourly one cannot take.
    let runFs: String
    /// When version history keeps one undated folder there is nothing to
    /// protect by hour: behave as a full run does.
    let isDated: Bool

    /// nil when the sync keeps no version history.
    init?(sync: ScheduledSync, runStartedAt: Date, calendar: Calendar = .current) {
        let hour = calendar.dateInterval(of: .hour, for: runStartedAt)?.start ?? runStartedAt
        guard let hourPath = sync.getFullBackupDirPath(forDate: hour),
              var runPath = sync.getFullBackupDirPath(forDate: runStartedAt) else { return nil }
        isDated = sync.backupDirUseDateSuffix
        // A date format too coarse to tell one run from another, or from its hour.
        if isDated, runPath == hourPath || !sync.backupDirDateFormat.contains("ss") {
            var finer = sync
            finer.backupDirDateFormat = "yyyy-MM-dd_HH-mm-ss"
            runPath = finer.getFullBackupDirPath(forDate: runStartedAt) ?? runPath
            // A run in the hour's first second would otherwise share its folder.
            if runPath == hourPath {
                runPath = finer.getFullBackupDirPath(forDate: runStartedAt.addingTimeInterval(1)) ?? runPath
            }
        }
        hourFs = BackupFs.make(remote: sync.destinationRemote, path: hourPath)
        runFs = BackupFs.make(remote: sync.destinationRemote, path: runPath)
    }

    static func key(_ relPath: String) -> String {
        relPath.precomposedStringWithCanonicalMapping
    }

    /// Splits changed files into those whose old copy must be saved and those
    /// already saved this hour. `held` is nil when the hourly folder could not
    /// be read: then everything goes to the run's own folder.
    func copyPlan<T>(_ files: [T], held: Set<String>?, path: (T) -> String)
        -> [(backupDir: String?, files: [T])] {
        guard isDated else { return [(hourFs, files)] }
        guard let held else { return [(runFs, files)] }
        var fresh: [T] = [], saved: [T] = []
        for file in files {
            if held.contains(Self.key(path(file))) { saved.append(file) } else { fresh.append(file) }
        }
        var plan: [(backupDir: String?, files: [T])] = []
        if !fresh.isEmpty { plan.append((hourFs, fresh)) }
        if !saved.isEmpty { plan.append((nil, saved)) }
        return plan
    }

    /// The folder a deleted file is moved into. Never one that already holds it.
    func deletionDir(for relPath: String, held: Set<String>?) -> String {
        guard isDated else { return hourFs }
        guard let held, !held.contains(Self.key(relPath)) else { return runFs }
        return hourFs
    }
}

/// The delete guard's in-transfer brake for a run that deletes one file at a
/// time, where rclone's `--max-delete` has nothing to act on.
struct FileChangeDeleteBudget: Sendable {
    let maxFiles: Int?
    let maxBytes: Int64?
    private(set) var files = 0
    private(set) var bytes: Int64 = 0

    var isLimited: Bool { maxFiles != nil || maxBytes != nil }

    init(maxFiles: Int?, maxBytes: Int64?) {
        self.maxFiles = maxFiles
        self.maxBytes = maxBytes
    }

    /// Counts one deletion of `size` bytes. False when it would exceed a cap.
    mutating func take(size: Int64) -> Bool {
        if let maxFiles, files + 1 > maxFiles { return false }
        if let maxBytes, bytes + max(0, size) > maxBytes { return false }
        files += 1
        bytes += max(0, size)
        return true
    }
}
