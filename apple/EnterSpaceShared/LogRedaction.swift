//
//  LogRedaction.swift
//  EnterSpaceShared
//
//  Takes the names of the user's files and folders out of log text.
//
//  Used two ways:
//    - EnterSpace.log (LogPrivacy in Logger.swift): standard logging keeps
//      problem lines only and passes them through `redact`.
//    - The system log (os.Logger): values that were interpolated with
//      `privacy: .public` go through `text(_:)` or `name(_:)` first, so a
//      sysdiagnose is as name-free as the app's own log.
//
//  Debug Logging (Settings > Advanced) is the opt-in that turns all of it
//  off: everything is logged as written.
//
//  This file depends on nothing else in the app, so every extension that
//  logs can include it.
//
//  The redaction is by pattern, since the log statements are plain strings:
//  anything that looks like a path, a web address, or a file name with an
//  extension, plus the words of a multi-word name leading up to it. It errs
//  towards removing too much.
//

import Foundation

nonisolated enum LogRedaction {

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cachedVerbose = false
    nonisolated(unsafe) private static var cachedAt: UInt64 = 0
    nonisolated(unsafe) private static var hasRead = false

    /// The App Group the Debug Logging switch is stored in. Spelled out here
    /// (and not taken from ESAppGroup) so this file stands alone.
    #if ES_FSKIT_TEST
    private static let appGroup = "group.com.blainemiller.ReSpace.fskittest"
    #else
    private static let appGroup = "group.com.blainemiller.ReSpace"
    #endif

    /// Debug Logging is on. Read from the App Group at most every two
    /// seconds: this runs for every log statement.
    static var isVerbose: Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        if !hasRead || now &- cachedAt > 2_000_000_000 {
            cachedVerbose = UserDefaults(suiteName: appGroup)?.bool(forKey: "debugModeEnabled") ?? false
            cachedAt = now
            hasRead = true
        }
        return cachedVerbose
    }

    // MARK: Values for the system log

    /// A value for the system log: as it is with Debug Logging on, otherwise
    /// with anything that looks like a path, address or file name removed.
    static func text<T>(_ value: T) -> String {
        let string = "\(value)"
        // Nothing in it can be a path or a file name.
        guard string.contains("/") || string.contains(".") else { return string }
        return isVerbose ? string : redact(string)
    }

    /// A value that IS a name (a file, a folder, a title): as it is with
    /// Debug Logging on, otherwise "<name>".
    static func name<T>(_ value: T) -> String {
        isVerbose ? "\(value)" : "<name>"
    }

    // MARK: Lines

    private static let problemMarkers = [
        "❌", "⚠️", "🚨", "‼️", "🛑", "error", "fail", "fault", "crash", "uncaught", "exception",
        "denied", "refused", "timed out", "timeout", "hang", "stall", "corrupt", "could not",
        "couldn't", "couldn’t", "unable", "cannot", "can't", "can’t", "invalid", "missing",
        "not found", "unavailable", "unreachable", "rejected", "aborted", "out of memory",
    ]

    static func reportsProblem(_ message: String) -> Bool {
        let lower = message.lowercased()
        return problemMarkers.contains { lower.contains($0) }
    }

    /// rclone remote-control method names: "operations/list" is not a path.
    private static let methodPrefixes = [
        "operations/", "sync/", "core/", "config/", "rc/", "vfs/", "mount/", "backend/", "job/",
        "options/", "fscache/", "cache/", "serve/", "debug/", "pluginsctl/",
    ]

    /// The app's own files, which are fine to name.
    private static let knownFiles: Set<String> = [
        "enterspace.log", "enterspace.previous.log", "rclone.conf", "crash.log", "watchsync.sqlite",
        "music.sqlite", "manifest.esw", "rclone.log", "info.plist",
    ]

    /// Words that end a name when walking back from a file name: "Failed to
    /// upload My Holiday Video.mov" loses "My Holiday" too, and stops at "upload".
    private static let stopWords: Set<String> = [
        "a", "an", "the", "to", "of", "for", "in", "from", "at", "on", "with", "and", "or", "by", "as", "is",
        "was", "not", "no", "file", "files", "folder", "folders", "item", "items", "song", "songs", "photo",
        "photos", "video", "videos", "path", "name", "remote", "pin", "blob", "entry", "asset", "upload",
        "uploading", "uploaded", "download", "downloading", "downloaded", "sync", "syncing", "synced", "copy",
        "copying", "copied", "move", "moving", "moved", "delete", "deleting", "deleted", "remove", "removing",
        "removed", "read", "reading", "open", "opening", "opened", "save", "saving", "saved", "write",
        "writing", "wrote", "rename", "renaming", "renamed", "list", "listing", "stat", "transcode",
        "transcoding", "encode", "decode", "import", "importing", "export", "exporting", "failed", "fail",
        "error", "skipping", "skipped", "skip", "retrying", "retry", "into", "onto", "after", "before",
        "while", "when", "because", "couldn't", "couldn’t", "could", "cannot", "unable", "reason",
    ]

    private static let trimmed = CharacterSet(charactersIn: "\"'“”‘’()[]{}<>,;:!?…")

    static func redact(_ message: String) -> String {
        message.split(separator: "\n", omittingEmptySubsequences: false)
            .map { redactLine(String($0)) }
            .joined(separator: "\n")
    }

    private static func redactLine(_ line: String) -> String {
        var out: [String] = []
        for token in line.split(separator: " ", omittingEmptySubsequences: false).map(String.init) {
            let core = token.trimmingCharacters(in: trimmed)
            guard let placeholder = placeholder(for: core) else {
                out.append(token)
                continue
            }
            // The words of a multi-word name come before its last word.
            var swallowed = 0
            while swallowed < 6, let last = out.last, isNameWord(last) {
                out.removeLast()
                swallowed += 1
            }
            // A name with spaces arrives as several pieces: show it as one.
            var shown = placeholder
            if let last = out.last, last == "<path>" || last == "<file>" {
                out.removeLast()
                if last == "<path>" { shown = "<path>" }
            }
            // Keep the punctuation that was around the name.
            out.append(token.replacingOccurrences(of: core, with: shown))
        }
        return out.joined(separator: " ")
    }

    /// "<path>", "<url>" or "<file>" when `core` names something of the
    /// user's; nil when it is ordinary text.
    static func placeholder(for core: String) -> String? {
        guard !core.isEmpty, core.contains(where: \.isLetter) else { return nil }
        let lower = core.lowercased()
        if lower.contains("://") { return "<url>" }
        if lower.hasPrefix("com.blainemiller") || lower.hasPrefix("group.com.blainemiller")
            || lower.hasPrefix("com.apple.") || knownFiles.contains(lower) { return nil }
        if core.contains("/") {
            if methodPrefixes.contains(where: { lower.hasPrefix($0) }) { return nil }
            return "<path>"
        }
        // name.ext: an extension of 1 to 5 letters or digits that starts with a
        // letter. "7.10.0", "1.5GB" and "0.3s" are not file names.
        guard let dot = core.lastIndex(of: "."), dot != core.startIndex else { return nil }
        let ext = core[core.index(after: dot)...]
        guard (1...5).contains(ext.count), let first = ext.first, first.isLetter,
              ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        if lower.hasSuffix(".swift") || core.contains("(") || core.contains("=") { return nil }
        return "<file>"
    }

    private static func isNameWord(_ token: String) -> Bool {
        guard !token.isEmpty, !token.hasPrefix("<"), !token.hasPrefix("[") else { return false }
        guard let last = token.unicodeScalars.last, CharacterSet.alphanumerics.contains(last) else { return false }
        guard token.contains(where: \.isLetter) || token.allSatisfy(\.isNumber) else { return false }
        return !stopWords.contains(token.lowercased())
    }
}
