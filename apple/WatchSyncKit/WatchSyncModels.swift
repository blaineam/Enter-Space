//
//  WatchSyncModels.swift
//  WatchSyncKit
//
//  Shared models for the iPhone → Apple Watch offline-media pipeline.
//  Compiled into BOTH the EnterSpace app target (phone side, builds the
//  manifest and uploads blobs) and the EnterSpaceWatch target (fetches
//  the manifest and blobs, plays media). Keep this file dependency-free:
//  Foundation + CryptoKit only, no UIKit/WatchKit/CloudKit.
//
//  Identity model:
//    - itemID = SHA-256("remote\0path") hex. Stable across manifest
//      revisions, content-free (safe as a CloudKit record name and a
//      blob filename on the watch).
//    - version = "size|modTime" fingerprint of the SOURCE file. When
//      the source changes the version changes, which is what drives
//      re-transcode + re-upload in WatchSyncReconciler.
//

import Foundation
import CryptoKit

// MARK: - Media kind

public enum WatchMediaKind: String, Codable, Sendable, CaseIterable {
    case photo
    case video
    case audio

    /// Maps a MIME type to a watch-syncable media kind, or nil when the
    /// file is not media (documents are never synced to the watch).
    public static func from(mimeType: String) -> WatchMediaKind? {
        let lower = mimeType.lowercased()
        if lower.hasPrefix("image/") { return .photo }
        if lower.hasPrefix("video/") { return .video }
        if lower.hasPrefix("audio/") { return .audio }
        return nil
    }

    public var systemImageName: String {
        switch self {
        case .photo: return "photo"
        case .video: return "play.rectangle"
        case .audio: return "music.note"
        }
    }
}

// MARK: - Manifest entry

/// One media item in the watch library manifest. Everything here is
/// sealed (AES-GCM) before it leaves the phone — CloudKit only ever
/// sees ciphertext.
/// A synced song's own tags, read on the phone at sync time so the watch can
/// sort its music by artist and album. The watch copy is a re-encoded AAC file
/// that no longer carries them.
public struct WatchMusicTags: Codable, Equatable, Sendable {
    public var title: String?
    public var artist: String?
    public var album: String?
    public var albumArtist: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var year: Int?
    public var isCompilation: Bool?

    public init(title: String? = nil, artist: String? = nil, album: String? = nil,
                albumArtist: String? = nil, trackNumber: Int? = nil, discNumber: Int? = nil,
                year: Int? = nil, isCompilation: Bool? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.albumArtist = albumArtist
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.year = year
        self.isCompilation = isCompilation
    }
}

public struct WatchManifestEntry: Codable, Equatable, Sendable, Identifiable {
    /// SHA-256(remote NUL path) hex — see `itemID(remote:path:)`.
    public let id: String
    /// rclone remote (config section) name the original lives on.
    public var remote: String
    /// Remote-relative path of the ORIGINAL file.
    public var path: String
    /// Display file name ("sunset.heic").
    public var name: String
    /// Display folder ("Drive:Photos/Vacation") for Library grouping.
    public var folder: String
    public var kind: WatchMediaKind
    /// Source fingerprint: "size|modTime" of the original.
    public var version: String
    /// Encrypted transcoded blob size in bytes (what the watch stores).
    public var encryptedBytes: Int64
    /// Original (un-transcoded) size, for "original on iPhone" labels.
    public var originalBytes: Int64
    public var isFavorite: Bool
    /// True when this item's SOURCE REMOTE is hidden on the phone
    /// (`SharedData.isRemoteHidden`). Hidden items still sync (encrypted,
    /// same pipeline) but the watch excludes them from the normal listing
    /// until the user reveals them with the custom hidden-content passcode.
    /// Defaults false so manifests written before this field existed decode
    /// as "not hidden" (backward-compatible).
    public var hidden: Bool

    /// Path of this item RELATIVE TO THE SYNCED ROOT folder that produced
    /// it ("sunset.heic", "Sub/clip.mov"). Lets the watch build a navigable
    /// folder hierarchy under each synced root when the selection is in
    /// PRESERVE-STRUCTURE mode, without re-deriving it from the absolute
    /// `path`/`folder`. nil for manifests written before this field existed
    /// ⇒ the watch falls back to a FLAT render (backward-compatible).
    public var relativePath: String?

    /// When true, the synced root this item belongs to was set to PRESERVE
    /// FOLDER STRUCTURE on the phone: the watch should render a navigable
    /// folder browser under that root rather than one flat list. Defaults
    /// false (FLAT) so older manifests, and roots the user left flat, render
    /// exactly as before.
    public var browseStructured: Bool

    /// Small watch-sized poster image (JPEG bytes): a representative frame
    /// for video, a downscaled image for photos, nil for audio (or for any
    /// item synced before thumbnails existed). The manifest as a whole is
    /// sealed (AES-GCM) on the wire, so these bytes never leave the phone
    /// in the clear — they ride INSIDE the encrypted manifest, no separate
    /// transport hop. Kept tiny (≈watch row height) so the manifest stays
    /// small. Base64-coded in JSON via the synthesized Data coding.
    /// Backward-compatible: absent key decodes to nil ⇒ no image (blank
    /// row, exactly the pre-thumbnail behaviour).
    public var thumbnail: Data?

    /// Playback DURATION in seconds for time-based media (video/audio),
    /// captured at sync time so the watch can show it while browsing WITHOUT
    /// downloading the blob. nil for images, or for items synced before this
    /// field existed (backward-compatible).
    public var durationSeconds: Double?

    /// True when a VIDEO item likely carries an audio track (detected at sync
    /// time). Lets the watch show a "has sound" speaker glyph in the gallery so
    /// the user knows before selecting. nil/absent ⇒ unknown (older manifests).
    public var hasAudio: Bool?

    /// True when a PHOTO is an animated image (GIF / APNG / animated HEIC),
    /// detected at sync time. Lets the watch media-type filter separate
    /// "Animated" from still "Photos". nil/absent ⇒ treated as a still photo.
    public var isAnimated: Bool?

    /// Source modification time as a whole-second epoch, so the watch can SORT
    /// the library by date. nil for items synced before this field existed.
    public var sourceModified: Double?

    /// Embedded song tags for AUDIO items (title, artist, album…), captured at
    /// sync time. nil for other kinds, for untagged files, and for songs
    /// synced before this field existed — the watch then sorts those by file
    /// and folder name (backward-compatible).
    public var music: WatchMusicTags?

    /// What to call this item on screen: the song title when it has one.
    public var displayTitle: String {
        if let title = music?.title, !title.isEmpty { return title }
        return name
    }

    public init(
        id: String,
        remote: String,
        path: String,
        name: String,
        folder: String,
        kind: WatchMediaKind,
        version: String,
        encryptedBytes: Int64 = 0,
        originalBytes: Int64 = 0,
        isFavorite: Bool = false,
        hidden: Bool = false,
        thumbnail: Data? = nil,
        relativePath: String? = nil,
        browseStructured: Bool = false,
        durationSeconds: Double? = nil,
        hasAudio: Bool? = nil,
        isAnimated: Bool? = nil,
        sourceModified: Double? = nil,
        music: WatchMusicTags? = nil
    ) {
        self.id = id
        self.remote = remote
        self.path = path
        self.name = name
        self.folder = folder
        self.kind = kind
        self.version = version
        self.encryptedBytes = encryptedBytes
        self.originalBytes = originalBytes
        self.isFavorite = isFavorite
        self.hidden = hidden
        self.thumbnail = thumbnail
        self.relativePath = relativePath
        self.browseStructured = browseStructured
        self.durationSeconds = durationSeconds
        self.hasAudio = hasAudio
        self.isAnimated = isAnimated
        self.sourceModified = sourceModified
        self.music = music
    }

    // Backward-compatible decoding: manifests sealed before `hidden`
    // existed have no such key. A custom decoder defaults it to false so
    // an old manifest still decodes (synthesized Codable would throw on
    // the missing key).
    private enum CodingKeys: String, CodingKey {
        case id, remote, path, name, folder, kind, version
        case encryptedBytes, originalBytes, isFavorite, hidden, thumbnail
        case relativePath, browseStructured, durationSeconds, hasAudio, isAnimated
        case sourceModified, music
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        remote = try c.decode(String.self, forKey: .remote)
        path = try c.decode(String.self, forKey: .path)
        name = try c.decode(String.self, forKey: .name)
        folder = try c.decode(String.self, forKey: .folder)
        kind = try c.decode(WatchMediaKind.self, forKey: .kind)
        version = try c.decode(String.self, forKey: .version)
        encryptedBytes = try c.decodeIfPresent(Int64.self, forKey: .encryptedBytes) ?? 0
        originalBytes = try c.decodeIfPresent(Int64.self, forKey: .originalBytes) ?? 0
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        thumbnail = try c.decodeIfPresent(Data.self, forKey: .thumbnail)
        relativePath = try c.decodeIfPresent(String.self, forKey: .relativePath)
        browseStructured = try c.decodeIfPresent(Bool.self, forKey: .browseStructured) ?? false
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds)
        hasAudio = try c.decodeIfPresent(Bool.self, forKey: .hasAudio)
        isAnimated = try c.decodeIfPresent(Bool.self, forKey: .isAnimated)
        sourceModified = try c.decodeIfPresent(Double.self, forKey: .sourceModified)
        music = try c.decodeIfPresent(WatchMusicTags.self, forKey: .music)
    }

    /// Stable, content-free identifier for (remote, path).
    public static func itemID(remote: String, path: String) -> String {
        let material = Data("\(remote)\u{0}\(path)".utf8)
        return SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
    }

    /// Source fingerprint used as the sync version. The modTime is NORMALIZED to
    /// a whole-second epoch so that formatting drift (fractional-seconds /
    /// timezone re-serialization of the SAME instant) doesn't read as a change
    /// on every sync — which would re-encode the whole library each time. Only a
    /// genuine size/time change flips the version, so unchanged media is skipped.
    public static func version(size: Int64, modTime: String) -> String {
        "\(size)|\(Self.normalizedModTime(modTime))"
    }

    private static let iso8601Frac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso8601Plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public static func normalizedModTime(_ s: String) -> String {
        if let d = iso8601Frac.date(from: s) ?? iso8601Plain.date(from: s) {
            return String(Int(d.timeIntervalSince1970.rounded()))
        }
        return s   // unparseable — keep the raw string (still stable if the source is)
    }
}

// MARK: - Manifest

/// The complete watch library description. Phone seals the JSON of this
/// under the shared media key and publishes it (CloudKit asset / WC
/// payload); the watch decrypts, diffs against local storage, and
/// fetches whatever is missing.
/// A Music playlist as the watch sees it: a name and the synced songs in it,
/// in order. Only songs that are actually on the watch are listed.
public struct WatchPlaylist: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    /// Manifest entry ids, in play order.
    public var itemIDs: [String]
    /// True for playlists the phone builds itself (Most Played…).
    public var isAutomatic: Bool?

    public init(id: String, name: String, itemIDs: [String], isAutomatic: Bool? = nil) {
        self.id = id
        self.name = name
        self.itemIDs = itemIDs
        self.isAutomatic = isAutomatic
    }
}

public struct WatchManifest: Codable, Equatable, Sendable {
    /// Monotonically increasing revision. The watch skips refresh work
    /// when the fetched rev matches what it already has.
    public var rev: Int
    public var generatedAt: Date
    public var entries: [WatchManifestEntry]
    /// The phone's Music playlists, cut down to the songs on the watch. Nil
    /// in manifests written before playlists existed (backward-compatible).
    public var playlists: [WatchPlaylist]?

    public init(rev: Int, generatedAt: Date = Date(), entries: [WatchManifestEntry],
                playlists: [WatchPlaylist]? = nil) {
        self.rev = rev
        self.generatedAt = generatedAt
        self.entries = entries
        self.playlists = playlists
    }
}

// MARK: - Wire JSON coding

/// The ONE pair of coders used for every sealed JSON payload that
/// crosses a transport (manifests, browse listings). Dates as ISO-8601
/// so the phone-side encoder and the watch-side decoder can never
/// drift apart (a default-strategy encoder against an iso8601 decoder
/// fails to decode — found the hard way).
public enum WatchSyncJSON {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}

// MARK: - Wire schema constants

/// CloudKit + WatchConnectivity naming, kept in one place so the phone
/// uplink and the watch downlink can never drift apart.
public enum WatchSyncSchema {
    /// Existing app container (same one TVUnlockCloudKit uses) — no new
    /// container needed, only the watch target gains the entitlement.
    public static let containerIdentifier = "iCloud.com.blainemiller.ReSpace"

    // CloudKit record types (private database, default zone). Fetched
    // exclusively by record ID — no CKQuery, so no queryable-index
    // setup step in the CloudKit dashboard is ever needed.
    public static let itemRecordType = "WatchMediaItem"
    public static let manifestRecordType = "WatchMediaManifest"
    public static let manifestRecordName = "watch-media-manifest"

    // WatchMediaItem fields
    public static let fieldItemId = "itemId"
    public static let fieldVersion = "version"
    /// AES-GCM sealed JSON of the item's WatchManifestEntry.
    public static let fieldSealedMeta = "sealedMeta"
    /// CKAsset holding the ESWMED01 ciphertext blob.
    public static let fieldBlob = "blob"

    // WatchMediaManifest fields
    public static let fieldManifestRev = "rev"
    /// CKAsset holding the ESWMED01-sealed manifest JSON.
    public static let fieldManifestAsset = "manifestAsset"

    public static func itemRecordName(_ itemID: String) -> String {
        "wm-\(itemID)"
    }

    // MARK: WatchConnectivity message keys

    /// applicationContext: raw media key bytes (Data) — seed path so a
    /// freshly paired watch works before iCloud Keychain converges.
    public static let wcKeyField = "wmKey"
    /// applicationContext: latest manifest revision (Int).
    public static let wcManifestRevField = "wmRev"
    /// Message request discriminator. (The old "stream"/"browse"
    /// requests — phone-reachable streaming of originals — were removed
    /// per user decision; the synced library is the watch experience.)
    public static let wcRequestField = "wmReq"
    public static let wcRequestManifest = "manifest"
    public static let wcRequestItem = "item"
    /// Message/transfer payload fields.
    public static let wcItemIdField = "wmItem"
    public static let wcVersionField = "wmVersion"
    public static let wcManifestDataField = "wmManifest"
    public static let wcErrorField = "wmError"
    /// Watch → phone application context: the ids of the items the watch
    /// holds, so the phone can say what has really arrived.
    public static let wcHeldItemsField = "wmHeld"
}
