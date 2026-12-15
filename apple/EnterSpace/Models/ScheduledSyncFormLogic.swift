//
//  ScheduledSyncFormLogic.swift
//  Enter Space
//
//  The pure rules behind the scheduled-sync editor (AddScheduledSyncView and
//  its TriggerPickerView): whether the form may be saved, how the compact
//  period strings of the value pickers ("30d", "5m", "1w") convert to days,
//  seconds and minutes, and which path is an external drive. They used to be
//  private members of a 3,000-line view and could only be reached by driving
//  the UI; as plain functions they are unit-tested table-first.
//

import Foundation
#if !os(tvOS)
import Photos
#endif

nonisolated enum ScheduledSyncFormLogic {

    // MARK: - Save validation

    /// The editor fields `isValid` looks at.
    struct Fields {
        var name = ""
        var sourcePath = ""
        var destinationPath = ""
        var syncType: ScheduledSync.SyncType = .sync
        var singleFileDestinationName = ""
        var backupDirEnabled = false
        var backupDirPath = ""
        var maxAge = ""
        var minAge = ""
        var maxSize = ""
        var minSize = ""
    }

    /// Whether Save is enabled for these fields.
    static func isValid(_ f: Fields) -> Bool {
        // Basic fields - Photos Backup doesn't need source path
        guard !f.name.isEmpty && !f.destinationPath.isEmpty else { return false }

        // Non-Photos Backup syncs require a source path
        if f.syncType != .photosBackup && f.sourcePath.isEmpty { return false }

        // "Save as" is a name, never a path: the destination FOLDER is what the
        // user granted access to, so a separator here would aim the write at a
        // directory nobody picked. Refused in the editor as well as stripped in
        // the model — a silently rewritten name is worse than a blocked Save.
        if f.singleFileDestinationName.contains("/") { return false }

        // Photos Backup only requires name and destination (permissions checked at runtime)
        if f.syncType == .photosBackup { return true }

        // The versions folder must not sit inside the destination it protects.
        if f.backupDirEnabled && !f.backupDirPath.isEmpty
            && isBackupDirWithinDestination(backupDir: f.backupDirPath, destination: f.destinationPath) {
            return false
        }

        if !f.maxAge.isEmpty && !ScheduledSync.validateAgeFilter(f.maxAge) { return false }
        if !f.minAge.isEmpty && !ScheduledSync.validateAgeFilter(f.minAge) { return false }
        if !f.maxSize.isEmpty && !ScheduledSync.validateSizeFilter(f.maxSize) { return false }
        if !f.minSize.isEmpty && !ScheduledSync.validateSizeFilter(f.minSize) { return false }
        return true
    }

    /// True when `backupDir` equals `destination` or lies beneath it
    /// (a trailing slash on either is ignored).
    static func isBackupDirWithinDestination(backupDir: String, destination: String) -> Bool {
        let dest = destination.hasSuffix("/") ? String(destination.dropLast()) : destination
        let backup = backupDir.hasSuffix("/") ? String(backupDir.dropLast()) : backupDir
        return backup.hasPrefix(dest + "/") || backup == dest
    }

    // MARK: - External drives

    static func isExternalDrive(_ path: String) -> Bool { path.hasPrefix("/Volumes/") }

    /// `/Volumes/Name` for any path on that drive; nil for a path elsewhere.
    static func driveRoot(_ path: String) -> String? {
        guard isExternalDrive(path) else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        if components.count >= 2 && components[0] == "Volumes" {
            return "/\(components[0])/\(components[1])"
        }
        return nil
    }

    // MARK: - Period strings

    /// "30d", "1w", "2M" (months), "1y" → whole days; a bare number is days.
    /// Empty → nil. Anything else falls back to a plain integer, else nil.
    static func periodToDays(_ period: String) -> Int? {
        guard !period.isEmpty else { return nil }
        let pattern = #"^(\d+(?:\.\d+)?)\s*([dDwWmMyY]?)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: period, range: NSRange(period.startIndex..., in: period)),
              let valueRange = Range(match.range(at: 1), in: period) else {
            return Int(period)
        }
        guard let value = Double(String(period[valueRange])) else { return nil }
        let unitRange = Range(match.range(at: 2), in: period)
        let unit = unitRange.map { String(period[$0]).lowercased() } ?? "d"
        switch unit {
        case "d", "": return Int(value)
        case "w": return Int(value * 7)
        case "m": return Int(value * 30)
        case "y": return Int(value * 365)
        default: return Int(value)
        }
    }

    /// "5m", "1h", "30s", "250ms" … → seconds. Empty or unparseable → the
    /// 300 s default of the file-change debounce.
    static func periodToSeconds(_ period: String) -> Double {
        guard !period.isEmpty else { return 300.0 }
        let pattern = #"^(\d+(?:\.\d+)?)\s*(ms|s|m|h|d|w|M|y)?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: period, range: NSRange(period.startIndex..., in: period)),
              let valueRange = Range(match.range(at: 1), in: period),
              let value = Double(period[valueRange]) else {
            return 300.0
        }
        let unit = Range(match.range(at: 2), in: period).map { String(period[$0]) } ?? ""
        switch unit {
        case "ms": return value / 1000.0
        case "s", "": return value
        case "m": return value * 60
        case "h": return value * 3600
        case "d": return value * 86400
        case "w": return value * 604800
        case "M": return value * 2592000
        case "y": return value * 31536000
        default: return value
        }
    }

    /// Seconds → the most compact exact period ("1h", "5m"), else whole seconds.
    static func secondsToPeriod(_ seconds: Double) -> String {
        if seconds >= 3600, seconds.truncatingRemainder(dividingBy: 3600) == 0 {
            return "\(Int(seconds / 3600))h"
        } else if seconds >= 60, seconds.truncatingRemainder(dividingBy: 60) == 0 {
            return "\(Int(seconds / 60))m"
        } else {
            return "\(Int(seconds))s"
        }
    }

    /// "30m", "1h", "2d", "1w" → minutes; a bare number is minutes; 0 when unusable.
    static func periodToMinutes(_ period: String) -> Int {
        guard !period.isEmpty else { return 0 }
        let pattern = #"^(\d+(?:\.\d+)?)\s*([mMhHdDwW]?)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: period, range: NSRange(period.startIndex..., in: period)),
              let valueRange = Range(match.range(at: 1), in: period) else {
            return Int(period) ?? 0
        }
        guard let value = Double(String(period[valueRange])) else { return 0 }
        let unitRange = Range(match.range(at: 2), in: period)
        let unit = unitRange.map { String(period[$0]).lowercased() } ?? "m"
        switch unit {
        case "m", "": return Int(value)
        case "h": return Int(value * 60)
        case "d": return Int(value * 60 * 24)
        case "w": return Int(value * 60 * 24 * 7)
        default: return Int(value)
        }
    }

    /// The compact period string for an existing interval trigger, so the
    /// picker opens on "2d" rather than "2880m".
    static func minutesToPeriod(_ totalMinutes: Int) -> String {
        if totalMinutes % (60 * 24 * 7) == 0 && totalMinutes >= 60 * 24 * 7 {
            return "\(totalMinutes / (60 * 24 * 7))w"
        } else if totalMinutes % (60 * 24) == 0 && totalMinutes >= 60 * 24 {
            return "\(totalMinutes / (60 * 24))d"
        } else if totalMinutes % 60 == 0 && totalMinutes >= 60 {
            return "\(totalMinutes / 60)h"
        } else {
            return "\(totalMinutes)m"
        }
    }

    /// The interval trigger a period string describes.
    static func intervalTrigger(forPeriod period: String) -> SyncTrigger {
        let total = periodToMinutes(period)
        return .timeInterval(hours: total / 60, minutes: total % 60, name: "Interval")
    }

    // MARK: - Photos access label

    #if !os(tvOS)
    static func photosAuthorizationText(_ status: PHAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "Not yet requested"
        case .restricted: return "Restricted by parental controls"
        case .denied: return "Access denied"
        case .authorized: return "Full access granted"
        case .limited: return "Limited access"
        @unknown default: return "Unknown"
        }
    }
    #endif
}
