//
//  BackupManifest.swift
//  Enter Space
//
//  A per-run record of what a backup actually put at the destination.
//
//  WHY THIS EXISTS
//  ---------------
//  Before manifests, the only record of a backup was the destination tree
//  itself plus whatever `--backup-dir` happened to catch. That made every
//  recovery question ("what did I have on June 1?", "is this file backed up at
//  all?") a live, recursive, network-bound guess against a remote — and the
//  answer was wrong by construction, because a backup dir only ever receives
//  files that were REPLACED or DELETED. A file copied once and never touched
//  again appears in no snapshot at all.
//
//  A manifest inverts that: each run writes down what it saw and what it moved,
//  so recovery becomes a query over a catalog instead of an inference over a
//  directory listing. It is the substrate for `BackupCatalog`,
//  `PointInTimeResolver`, and `BackupVerification`.
//
//  DURABILITY
//  ----------
//  Manifests are written to TWO places, deliberately:
//    - the local `BackupCatalog` (fast, offline, survives the remote going away)
//    - the destination itself, under
//      `.enterspace/manifests/<syncID>/<runID>.json.deflate`
//      (survives the MACHINE going away — a restore onto a fresh Mac can
//      rebuild the whole catalog from the destination alone)
//  Losing either copy must never make the backup unrecoverable; the resolver
//  degrades to live listings.
//

import Foundation

// MARK: - Manifest

/// Everything one backup run did, in a form that can answer recovery questions
/// without touching the network.
///
/// Encoded as JSON and DEFLATE-compressed at rest (see `BackupManifestCodec`
/// for why it is not gzip). `formatVersion` gates migrations —
/// a decoder that meets a NEWER version than it understands must fail softly
/// (return nil, let the caller fall back to live listings) rather than throw
/// into a sync.
public nonisolated struct BackupManifest: Codable, Hashable, Identifiable {

    /// Bump when the on-disk shape changes incompatibly. Readers refuse
    /// anything greater than the version they were built against.
    public static let currentFormatVersion = 1

    public var id: UUID { runID }

    public var formatVersion: Int
    public var runID: UUID
    public var syncID: UUID
    public var syncName: String

    public var startedAt: Date
    public var finishedAt: Date

    /// The fs the run READ from, as an rclone fs string.
    /// Remote: `"b2crypt:Backup/Home"`. Local: `"/Users/me"`. Never nil —
    /// a run with no identifiable source must not produce a manifest.
    public var sourceFs: String

    /// The fs the run WROTE to, same encoding as `sourceFs`.
    public var destinationFs: String

    /// Where this run parked files it replaced or deleted, INCLUDING the dated
    /// component (`"b2crypt:.previous-versions/Backup-Home/2026-08-03_02-00-00"`).
    /// nil when the sync has no backup dir configured — in that case
    /// `versionedEntries` must be empty.
    public var backupDirFs: String?

    public var outcome: Outcome
    public var stats: Stats

    /// The previous versions this run displaced — i.e. the contents of
    /// `backupDirFs` after the run. Paths are relative to `backupDirFs`.
    ///
    /// This is the ONLY authoritative record of what a dated snapshot holds.
    /// Deriving it by listing the backup dir later works but is slow and
    /// breaks once retention prunes; recording it here means the catalog knows
    /// what USED to exist even after the bytes are gone (see
    /// `Entry.presence`).
    public var versionedEntries: [Entry]

    /// Whether `versionedEntries` is everything this run displaced. nil on
    /// manifests written before this was recorded.
    public var versionedComplete: Bool?

    /// The live destination tree as of `finishedAt`. Paths are relative to
    /// `destinationFs`.
    ///
    /// This is what makes "browse my backup" answerable at all: the live tree
    /// is the current version of every file that has never changed, which is
    /// most of them. See `treeCoverage` before trusting it to be complete.
    public var liveEntries: [Entry]

    /// How complete `liveEntries` is. A run that was cancelled, errored out
    /// mid-enumeration, or deliberately skipped a full listing (very large
    /// trees, metered connections) records `.partial` or `.none` so the
    /// resolver knows not to treat absence as proof of non-existence.
    public var treeCoverage: TreeCoverage

    // MARK: Nested types

    /// One file, in either the live tree or a versioned snapshot.
    public struct Entry: Codable, Hashable {
        /// Path relative to the tree root. Never leading- or trailing-slashed,
        /// always `/`-separated, always precomposed-NFC-preserving (do NOT
        /// round-trip through `URL(fileURLWithPath:)` — see the remote-path
        /// NFC trap).
        public var path: String
        public var size: Int64
        public var modTime: Date
        /// Backend-provided hash, hex-encoded, when one was available WITHOUT
        /// extra API calls or downloads. nil is normal and must not be treated
        /// as an error — crypt remotes and many backends have none.
        public var hash: String?
        /// `"md5"`, `"sha1"`, … Paired with `hash`; nil iff `hash` is nil.
        public var hashKind: String?
        /// Whether the bytes are believed to still be at rest. Retention
        /// pruning flips surviving catalog rows to `.prunedByRetention` rather
        /// than deleting them, so Time Portal can honestly say "a version
        /// existed here on June 1 but has since been pruned" instead of
        /// silently showing nothing.
        public var presence: Presence

        public init(
            path: String,
            size: Int64,
            modTime: Date,
            hash: String? = nil,
            hashKind: String? = nil,
            presence: Presence = .present
        ) {
            self.path = path
            self.size = size
            self.modTime = modTime
            self.hash = hash
            self.hashKind = hashKind
            self.presence = presence
        }
    }

    public enum Presence: String, Codable, Hashable {
        case present
        case prunedByRetention
        case missingUnexpectedly
    }

    public enum Outcome: String, Codable, Hashable {
        case completed
        case completedWithErrors
        case failed
        /// Refused to run, or stopped itself — e.g. the delete guard tripped.
        /// An aborted run still writes a manifest: "we did nothing, and here
        /// is why" is exactly what the watchdog and the health banner need.
        case aborted
    }

    public enum TreeCoverage: String, Codable, Hashable {
        /// `liveEntries` is a complete listing of the destination.
        case full
        /// `liveEntries` holds some of the tree. Absence proves nothing.
        case partial
        /// No live listing was taken this run.
        case none
    }

    public struct Stats: Codable, Hashable {
        public var filesTransferred: Int
        public var filesDeleted: Int
        public var filesChecked: Int
        public var bytesTransferred: Int64
        public var errors: Int
        /// Set when `outcome == .aborted` or `.failed`, for the watchdog and
        /// the health banner to quote back to the user verbatim.
        public var abortReason: String?

        public init(
            filesTransferred: Int = 0,
            filesDeleted: Int = 0,
            filesChecked: Int = 0,
            bytesTransferred: Int64 = 0,
            errors: Int = 0,
            abortReason: String? = nil
        ) {
            self.filesTransferred = filesTransferred
            self.filesDeleted = filesDeleted
            self.filesChecked = filesChecked
            self.bytesTransferred = bytesTransferred
            self.errors = errors
            self.abortReason = abortReason
        }
    }

    public init(
        formatVersion: Int = BackupManifest.currentFormatVersion,
        runID: UUID = UUID(),
        syncID: UUID,
        syncName: String,
        startedAt: Date,
        finishedAt: Date,
        sourceFs: String,
        destinationFs: String,
        backupDirFs: String? = nil,
        outcome: Outcome,
        stats: Stats = Stats(),
        versionedEntries: [Entry] = [],
        versionedComplete: Bool? = nil,
        liveEntries: [Entry] = [],
        treeCoverage: TreeCoverage = .none
    ) {
        self.formatVersion = formatVersion
        self.runID = runID
        self.syncID = syncID
        self.syncName = syncName
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.sourceFs = sourceFs
        self.destinationFs = destinationFs
        self.backupDirFs = backupDirFs
        self.outcome = outcome
        self.stats = stats
        self.versionedEntries = versionedEntries
        self.versionedComplete = versionedComplete
        self.liveEntries = liveEntries
        self.treeCoverage = treeCoverage
    }
}

// MARK: - Fs strings

/// Builds and parses rclone fs strings (`"remote:path"` or `"/local/path"`).
///
/// Time Portal was keyed on a bare `remoteName` end to end, which is why a
/// backup to an external drive or any other local destination produced NOTHING
/// — `discoverSnapshotsFromSync` bailed out with "local backups not supported"
/// and the whole UI had no way to express a destination that isn't a remote.
/// One string type that can carry either removes that entire class of hole.
public nonisolated enum BackupFs {

    /// `"b2crypt:Backup/Home"` for a remote, `"/Volumes/Archive/Home"` for local.
    /// Joins are `/`-separated with no doubled or trailing slashes.
    public static func make(remote: String?, path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let remote, !remote.isEmpty else {
            return path.hasPrefix("/") ? "/" + trimmed : trimmed
        }
        return "\(remote):\(trimmed)"
    }

    /// Split back into `(remote, path)`. `remote` is nil for local paths.
    /// A leading `/` means local; the first `:` otherwise separates the remote.
    public static func split(_ fs: String) -> (remote: String?, path: String) {
        if fs.hasPrefix("/") { return (nil, fs) }
        guard let colon = fs.firstIndex(of: ":") else { return (nil, fs) }
        return (String(fs[fs.startIndex..<colon]), String(fs[fs.index(after: colon)...]))
    }

    /// Append a tree-relative path to an fs string.
    public static func appending(_ fs: String, _ relative: String) -> String {
        let rel = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if rel.isEmpty { return fs }
        let base = fs.hasSuffix("/") ? String(fs.dropLast()) : fs
        if base.hasSuffix(":") { return base + rel }
        return "\(base)/\(rel)"
    }

    /// True when `fs` refers to the local filesystem rather than an rclone remote.
    public static func isLocal(_ fs: String) -> Bool { split(fs).remote == nil }
}

// MARK: - Codec

/// Encode/decode manifests for storage. Compressed because a full
/// home-directory listing is a few hundred thousand entries and JSON
/// compresses ~10x.
///
/// COMPRESSION FORMAT — and why the extension is `.deflate`, not `.gz`
/// -------------------------------------------------------------------
/// The original design said "gzip". Foundation's only dependency-free
/// compressor is `NSData.compressed(using:)`, and its `.zlib` algorithm emits
/// RAW DEFLATE — no gzip header, no gzip trailer, no CRC32. Naming those bytes
/// `.gz` would have produced files that every other tool on the machine
/// (`gunzip`, Finder's Archive Utility, `file`) refuses to open, and the first
/// person to debug a backup by hand would have concluded the manifests were
/// corrupt. Adding a real gzip dependency to buy a header is not worth it, so
/// the filename tells the truth instead: `.json.deflate`.
///
/// Nothing outside this type is allowed to assume the container format — go
/// through `encode`/`decode`.
/// Files Enter Space itself writes AT A DESTINATION, which are therefore not
/// backup content and must never be treated as such.
///
/// WHY THIS EXISTS
/// --------------
/// We write bookkeeping next to the data we back up — the photos-backup
/// database, the remote media index, and manifest copies. Enumerating a
/// destination picks them up like any other file, and once they are in a
/// manifest they are catalogued as "files this backup contains". Two things
/// then go wrong:
///
///   1. Restore verification samples them and fails FOREVER. We keep writing
///      them after the run that recorded their size finishes, so the recorded
///      size is stale by construction and re-running the backup cannot
///      converge — the run itself touches them again on the way out. Observed
///      on a Photos -> FORTRESS backup that failed every check on `.pbsdb`
///      (13,815,808 -> 13,852,672 bytes, nine 4 KiB SQLite pages of growth)
///      and `.enterspace/media-index/manifest.{json,meta}` (+5 bytes each).
///   2. The catalog carries a row per run for a multi-megabyte database that
///      changes constantly, and "what is in this backup" shows the user our
///      internals instead of their files.
///
/// Local enumeration never had this problem because it walks with
/// `.skipsHiddenFiles`, and every one of these names is hidden. Remote
/// enumeration has no such filter, which is why the report came from an SFTP
/// destination.
public nonisolated enum BackupControlFiles {

    /// Reserved directory for everything Enter Space stores at a destination:
    /// manifest copies, the media index, thumbnail caches.
    public static let namespaceDirectory = ".enterspace"

    /// Is `path` (destination-relative) one of ours rather than the user's?
    ///
    /// Matched as WHOLE path components and dotfile prefixes, never as
    /// substrings. Skipping a user's real file because its name resembles one
    /// of ours would be a far worse bug than the one this prevents — a photo
    /// silently dropped from a backup beats a false alarm every time. So
    /// `enterspace/photo.jpg`, `.enterspace-backup/x`, and `Archive/pbsdb.db`
    /// are all the user's.
    public static func isOurs(_ path: String) -> Bool {
        if (path as NSString).pathComponents.contains(namespaceDirectory) { return true }

        let name = (path as NSString).lastPathComponent
        // The photos-backup database, its lock, and any SQLite sidecar
        // (-wal, -shm, -journal). Owner: `PhotosBackupSQLiteStore` in the app
        // target, which this shared file cannot import.
        if name.hasPrefix(".pbsdb") { return true }
        // Legacy JSON form of the same database, on destinations that have not
        // migrated to `.pbsdb` yet.
        if name == ".pbson" { return true }
        return false
    }
}

public nonisolated enum BackupManifestCodec {

    /// Directory within the destination where manifest copies live.
    /// Kept under the existing `.enterspace/` namespace the remote index cache
    /// already uses, so there's one hidden directory, not two.
    public static let destinationSubpath = ".enterspace/manifests"

    /// Filename extension for a manifest copy. Raw DEFLATE, see the type doc.
    public static let destinationFileExtension = "json.deflate"

    /// Filename for a run's manifest copy at the destination.
    public static func destinationFileName(runID: UUID) -> String {
        "\(runID.uuidString).\(destinationFileExtension)"
    }

    /// Full destination-relative path for a manifest copy.
    public static func destinationPath(syncID: UUID, runID: UUID) -> String {
        "\(destinationSubpath)/\(syncID.uuidString)/\(destinationFileName(runID: runID))"
    }

    /// Destination-relative directory holding one sync's manifest copies.
    public static func destinationDirectory(syncID: UUID) -> String {
        "\(destinationSubpath)/\(syncID.uuidString)"
    }

    /// True when `fileName` looks like a manifest copy this codec wrote.
    /// Used by catalog rebuild to skip anything else that lands in the folder.
    public static func runID(fromFileName fileName: String) -> UUID? {
        guard fileName.hasSuffix(".\(destinationFileExtension)") else { return nil }
        let stem = String(fileName.dropLast(destinationFileExtension.count + 1))
        return UUID(uuidString: stem)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    /// JSON-encode then compress. Dates are ISO-8601.
    /// - Throws: only on genuinely unencodable input; callers in the sync path
    ///   must treat a throw as "skip the manifest", never as a run failure.
    public static func encode(_ manifest: BackupManifest) throws -> Data {
        let json = try makeEncoder().encode(manifest)
        // Compression failure is not fatal: a slightly larger plain-JSON blob
        // still decodes (see `decode`'s uncompressed fallback), and refusing to
        // write a manifest at all would be strictly worse.
        guard let compressed = try? (json as NSData).compressed(using: .zlib) as Data else {
            return json
        }
        return compressed
    }

    /// Decompress then JSON-decode. Returns nil (never throws) for anything
    /// unreadable — a corrupt manifest must degrade to "no catalog data for
    /// this run", not break Time Portal.
    ///
    /// Returns nil when `formatVersion > currentFormatVersion`: a newer build
    /// may have written fields whose ABSENCE we would silently misread as
    /// "nothing there", and a recovery engine that quietly under-reports is the
    /// exact failure this subsystem exists to eliminate.
    public static func decode(_ data: Data) -> BackupManifest? {
        guard !data.isEmpty else { return nil }

        // Accept both containers. Old/degraded writers (and `encode`'s own
        // fallback above) can emit plain JSON, and a manifest that survived in
        // any readable form is worth reading.
        let candidates: [Data]
        if let inflated = try? (data as NSData).decompressed(using: .zlib) as Data {
            candidates = [inflated, data]
        } else {
            candidates = [data]
        }

        let decoder = makeDecoder()
        for candidate in candidates {
            guard let manifest = try? decoder.decode(BackupManifest.self, from: candidate) else { continue }
            guard manifest.formatVersion <= BackupManifest.currentFormatVersion else { return nil }
            return manifest
        }
        return nil
    }
}
