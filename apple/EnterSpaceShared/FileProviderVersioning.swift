//
//  FileProviderVersioning.swift
//  EnterSpaceShared
//
//  What the File Provider extension (EnterSpaceFiles) knows about versions:
//
//   1. IDENTITY. An item's content version is the server's modification time,
//      byte for byte as the listing reported it. Every one of the extension's
//      construction sites (listing, lookup, upload echo, download echo, rename
//      echo) carries that string and nothing else reliably, so anything richer
//      (size, hash, revision id) would differ between two sites describing the
//      same file and the system would read it as a remote edit: re-download
//      under an open document. Size and hashes therefore take part in conflict
//      DETECTION (below), not in the identifier.
//
//   2. CONFLICTS. modifyItem receives the version the edit was based on. If the
//      server's copy is no longer that version, uploading would silently
//      overwrite someone else's save.
//
//   3. HISTORY. A backend that keeps old object versions (S3 and compatible,
//      Backblaze B2) can list and restore them through rclone's `versions`
//      connection-string option. FileProvider has no public API for a
//      provider to publish revisions to the system's version browser, so this
//      is surfaced through the Files action extension (EnterSpaceFilesUI).
//
//  Pure Foundation, so it is unit-testable without the extension, the same
//  pattern as FileProviderLogic.
//

import Foundation

nonisolated enum FileProviderVersioning {

    // MARK: - Identity

    /// FileProvider rejects version components over this many bytes.
    static let maxVersionBytes = 128

    /// The content (and metadata) version bytes for a server modification time.
    /// The string is kept verbatim: reformatting "…:51Z" as "…:51.000Z" reads as
    /// a change. A component over the limit (never seen from a real backend) is
    /// shortened to a stable prefix plus a hash, so equal inputs stay equal.
    static func versionData(modTime: String) -> Data {
        let raw = Data(modTime.utf8)
        guard raw.count > maxVersionBytes else { return raw }
        var hash: UInt64 = 5381
        for byte in raw { hash = ((hash << 5) &+ hash) &+ UInt64(byte) }
        let suffix = "#" + String(hash, radix: 16)
        // The budget is in bytes, so count bytes: a prefix counted in characters
        // can run past the limit when the text is not ASCII.
        let budget = maxVersionBytes - suffix.utf8.count - 4
        var prefix = ""
        var used = 0
        for character in modTime {
            let width = String(character).utf8.count
            if used + width > budget { break }
            prefix.append(character)
            used += width
        }
        return Data((prefix + suffix).utf8)
    }

    /// The modification time a version carries, nil for anything that is not
    /// one of ours: empty (a template), the system's "before first sync"
    /// placeholder, or binary.
    static func modTime(fromVersion data: Data) -> String? {
        guard let string = String(data: data, encoding: .utf8), string.parseRcloneModTime() != nil else { return nil }
        return string
    }

    /// What a server copy is, as far as comparing it with a base version goes.
    struct ServerState: Equatable {
        var modTime: String
        var size: Int64
    }

    // MARK: - Conflicts

    /// What modifyItem does with an edit whose base version may be stale.
    enum ModifyResolution: Equatable {
        /// The server still holds the base version (or there is nothing to compare): upload.
        case upload
        /// The system asked to fail on conflict: refuse with `localVersionConflictingWithServer`.
        case failUpload
        /// The server changed under the edit and the system did not ask to fail:
        /// keep BOTH. The edit is uploaded beside the original under a conflict
        /// name, and the item reports the server's version so the system brings
        /// the server's contents back to the original path.
        case keepBoth
    }

    /// Whether the server's copy differs from the version an edit was based on.
    ///
    /// - base: the modTime the system's `baseVersion` carries (nil when it is a
    ///   placeholder or template: nothing to compare, never a conflict).
    /// - baseSize: the size the extension recorded for that same version, when
    ///   it still has it (nil otherwise). Catches an overwrite that kept the
    ///   modification time (a service rounding to the second).
    /// - server: nil when the file is gone or could not be read (a deletion on
    ///   the server is recreated by the upload; an unreadable server fails the
    ///   upload itself, with an error the system retries).
    static func serverChanged(base: String?, baseSize: Int64?, server: ServerState?) -> Bool {
        guard let base, let server else { return false }
        guard let baseDate = base.parseRcloneModTime(), let serverDate = server.modTime.parseRcloneModTime() else { return false }
        // A Go zero time or unset date on the server says nothing about change.
        if serverDate <= Date(timeIntervalSince1970: 0) && baseDate <= Date(timeIntervalSince1970: 0) {
            return baseSize.map { $0 != server.size && $0 >= 0 && server.size >= 0 } ?? false
        }
        if baseDate != serverDate { return true }
        if let baseSize, baseSize >= 0, server.size >= 0, baseSize != server.size { return true }
        return false
    }

    static func resolveModify(base: String?, baseSize: Int64?, server: ServerState?, failOnConflict: Bool) -> ModifyResolution {
        guard serverChanged(base: base, baseSize: baseSize, server: server) else { return .upload }
        return failOnConflict ? .failUpload : .keepBoth
    }

    /// The name the local edit is kept under when it conflicts:
    /// `Report (Conflict iPhone 2026-10-20 143005).docx`.
    static func conflictCopyName(filename: String, deviceName: String, date: Date) -> String {
        let ns = filename as NSString
        let ext = ns.pathExtension
        let stem = ext.isEmpty ? filename : ns.deletingPathExtension
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HHmmss"
        let device = deviceName.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        let tag = device.isEmpty ? "Conflict" : "Conflict \(device)"
        let name = "\(stem) (\(tag) \(f.string(from: date)))"
        return ext.isEmpty ? name : name + "." + ext
    }

    // MARK: - Native backend history

    /// What a remote's backend keeps for old versions of a file.
    enum HistorySupport: Equatable {
        /// rclone lists and restores old object versions (`versions` option).
        /// The bucket must have versioning switched on; if it has not, only the
        /// current version is listed and the UI says there is no history.
        case objectVersions
        /// The backend has revisions of its own that rclone does not expose, or
        /// none at all. Enter Space's own Time Portal (backup-dir) still applies.
        case none
    }

    /// S3-compatible services that do not implement object versioning at all
    /// (listing with `versions` would be an error or a no-op).
    static let s3ProvidersWithoutVersioning: Set<String> = [
        "cloudflare", "digitalocean", "idrive", "storj", "gcs", "leviia", "liara", "petabox", "rackcorp", "arvancloud",
    ]

    /// - backendType: the config section's `type`, lowercased.
    /// - s3Provider: the config section's `provider` (s3 only).
    /// Wrapper remotes (crypt, alias, chunker, union…) are `.none`: the
    /// `versions` option has to reach the wrapped backend, and a crypt remote
    /// would also show the encrypted names.
    static func historySupport(backendType: String, s3Provider: String?) -> HistorySupport {
        switch backendType.lowercased() {
        case "b2":
            return .objectVersions
        case "s3":
            let provider = (s3Provider ?? "").lowercased()
            return s3ProvidersWithoutVersioning.contains(provider) ? .none : .objectVersions
        default:
            return .none
        }
    }

    /// A value from a rclone config's `[section]`.
    static func configValue(config: String, section: String, key: String) -> String? {
        var inSection = false
        for line in config.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                inSection = String(trimmed.dropFirst().dropLast()) == section
                continue
            }
            guard inSection, let eq = trimmed.firstIndex(of: "=") else { continue }
            let name = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            if name == key {
                return trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// The rclone remote name that lists old versions: `mybucket` →
    /// `mybucket,versions` (a connection string; the remote's config applies).
    static func versionsRemote(_ remote: String) -> String {
        let clean = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        return "\(clean),versions"
    }

    /// A listed entry that is an old version of `filename`.
    struct ObjectVersion: Equatable, Identifiable {
        /// The name in the versioned listing (`report-v2026-01-02-030405-123.docx`),
        /// or the plain name for the live version.
        var listedName: String
        /// When this version was written, from the name; nil for the live one.
        var versionDate: Date?
        var modTime: String
        var size: Int64
        var isCurrent: Bool
        var id: String { listedName }
    }

    private static let versionSuffix = try! NSRegularExpression(pattern: #"-v(\d{4})-(\d{2})-(\d{2})-(\d{2})(\d{2})(\d{2})-(\d{3})$"#)

    /// rclone's `version.Add`: `base-vYYYY-MM-DD-HHMMSS-mmm` + ext, UTC.
    /// Returns the name without the version and the instant, nil if the name has none.
    static func splitVersionedName(_ name: String) -> (original: String, date: Date)? {
        let ns = name as NSString
        // rclone's splitExt: `.hidden` is all base, no extension.
        let hasExt = !ns.pathExtension.isEmpty && !ns.deletingPathExtension.isEmpty
        let base = hasExt ? ns.deletingPathExtension : name
        let tail = hasExt ? "." + ns.pathExtension : ""
        let range = NSRange(base.startIndex..., in: base)
        guard let m = versionSuffix.firstMatch(in: base, range: range), m.numberOfRanges == 8 else { return nil }
        func int(_ i: Int) -> Int? { Range(m.range(at: i), in: base).flatMap { Int(base[$0]) } }
        guard let y = int(1), let mo = int(2), let d = int(3), let h = int(4), let mi = int(5), let s = int(6), let ms = int(7) else { return nil }
        guard (1...12).contains(mo), (1...31).contains(d), h < 24, mi < 60, s < 60 else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        guard let date = cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)) else { return nil }
        guard let matched = Range(m.range, in: base) else { return nil }
        let original = String(base[..<matched.lowerBound]) + tail
        return (original, date.addingTimeInterval(Double(ms) / 1000))
    }

    /// The versions of `filename` in a versioned directory listing, newest first
    /// with the live one at the top. Entries for other files are ignored.
    static func objectVersions(of filename: String, in listing: [(name: String, isDir: Bool, size: Int64, modTime: String)]) -> [ObjectVersion] {
        let norm = filename.precomposedStringWithCanonicalMapping
        var out: [ObjectVersion] = []
        for entry in listing where !entry.isDir {
            let name = entry.name.precomposedStringWithCanonicalMapping
            if name == norm {
                out.append(ObjectVersion(listedName: entry.name, versionDate: nil, modTime: entry.modTime, size: entry.size, isCurrent: true))
            } else if let split = splitVersionedName(name), split.original == norm {
                out.append(ObjectVersion(listedName: entry.name, versionDate: split.date, modTime: entry.modTime, size: entry.size, isCurrent: false))
            }
        }
        return out.sorted { a, b in
            if a.isCurrent != b.isCurrent { return a.isCurrent }
            return (a.versionDate ?? .distantPast) > (b.versionDate ?? .distantPast)
        }
    }
}
