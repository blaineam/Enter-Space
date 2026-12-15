//
//  AppleSidecarWriter.swift
//  Enter Space
//
//  Writes the per-item `<stem>.json` sidecars that `AppleSidecarIngestion`
//  reads, so album membership edited in the Photos library survives a rescan
//  and round-trips through anything else that reads the format.
//
//  WHY A DICTIONARY PATCH, NOT Codable
//  -----------------------------------
//  `PhotosBackupManager.PhotoMetadata` is the write-side struct for the Photos
//  Backup export, and it is WRITE-ONLY: nothing decodes it. Both readers
//  (`AppleSidecarIngestion.parseJSON` and the backup manager's own read-back)
//  parse loose dictionaries and tolerate every missing key.
//
//  Round-tripping through that struct would therefore be a downgrade, twice
//  over: decoding would FAIL outright on any sidecar missing a non-optional
//  field (`pixelWidth`, `hasAdjustments`, `representsBurst` — i.e. every
//  sidecar not written by our own exporter), and re-encoding would SILENTLY
//  DROP every key the struct doesn't model. Patching the dictionary preserves
//  unknown keys byte-for-byte, including `expectedFileSize`, which the backup
//  manager still reads.
//
//  Foundation only — this file compiles into tvOS, where `Photos` is absent.
//

import Foundation

public nonisolated enum AppleSidecarWriter {

    /// What we know about an item from the index, for the case where no
    /// sidecar exists yet and we're authoring one from scratch.
    public struct Synthesis: Sendable {
        public var originalFilename: String
        public var mediaType: String?
        public var creationDate: Date?
        public var pixelWidth: Int?
        public var pixelHeight: Int?
        public var duration: Double?
        public var isFavorite: Bool?

        public init(
            originalFilename: String,
            mediaType: String? = nil,
            creationDate: Date? = nil,
            pixelWidth: Int? = nil,
            pixelHeight: Int? = nil,
            duration: Double? = nil,
            isFavorite: Bool? = nil
        ) {
            self.originalFilename = originalFilename
            self.mediaType = mediaType
            self.creationDate = creationDate
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.duration = duration
            self.isFavorite = isFavorite
        }
    }

    /// The sidecar path for a media path: same stem, `.json` extension. Matches
    /// `PhotosBackupManager.exportMetadataSidecar`'s naming exactly, and the
    /// stem pairing `MediaIndexScanner.stemKey` uses to match them back up.
    public static func sidecarPath(forMediaPath path: String) -> String {
        (path as NSString).deletingPathExtension + ".json"
    }

    /// ISO8601 WITHOUT fractional seconds — `JSONEncoder.dateEncodingStrategy
    /// = .iso8601` (what the exporter uses) emits exactly this form, and
    /// `AppleSidecarIngestion` parses both. Matching the exporter keeps a
    /// hand-authored sidecar textually indistinguishable from an exported one.
    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Produce sidecar bytes with `albums` set to `albums`, preserving every
    /// other key in `existing`.
    ///
    /// `existing == nil` (no sidecar on the remote — the common case for media
    /// that didn't come from a Photos Backup export) authors a minimal one.
    /// We synthesize ONLY what we actually know: `originalFilename` is always
    /// included because `AppleSidecarIngestion`'s authenticity gate requires at
    /// least one marker key, and it's the one marker we can state truthfully.
    /// `localIdentifier`, `hasAdjustments`, `representsBurst` and
    /// `burstIdentifier` are deliberately OMITTED rather than faked — omitting
    /// is honest, and provably harmless since nothing decodes them.
    public static func patched(
        existing: Data?,
        albums: [String],
        synthesis: Synthesis
    ) throws -> Data {
        var dict = decodeDictionary(existing) ?? [:]

        if dict.isEmpty {
            dict["originalFilename"] = synthesis.originalFilename
            if let mediaType = synthesis.mediaType { dict["mediaType"] = mediaType }
            if let date = synthesis.creationDate { dict["creationDate"] = iso8601.string(from: date) }
            if let width = synthesis.pixelWidth { dict["pixelWidth"] = width }
            if let height = synthesis.pixelHeight { dict["pixelHeight"] = height }
            if let duration = synthesis.duration { dict["duration"] = duration }
            if let favorite = synthesis.isFavorite { dict["isFavorite"] = favorite }
        } else if dict["originalFilename"] == nil,
                  dict["localIdentifier"] == nil,
                  dict["creationDate"] == nil,
                  dict["isFavorite"] == nil,
                  dict["mediaType"] == nil {
            // An existing file that carries none of the marker keys would be
            // written back and then REJECTED by the parser's authenticity gate
            // — our albums would vanish on the next scan. Add the one marker we
            // can assert truthfully. (Existing values are never overwritten:
            // this branch only runs when there are none.)
            dict["originalFilename"] = synthesis.originalFilename
        }

        // The only field we own. Sorted for a stable diff; deduped because
        // membership is a set, not a list.
        dict["albums"] = Array(Set(albums)).sorted()

        return try JSONSerialization.data(
            withJSONObject: dict,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    /// Album titles currently recorded in a sidecar, or nil when the bytes
    /// aren't a usable JSON object.
    public static func albums(in data: Data) -> [String]? {
        guard let dict = decodeDictionary(data) else { return nil }
        return (dict["albums"] as? [Any])?.compactMap { $0 as? String } ?? []
    }

    private static func decodeDictionary(_ data: Data?) -> [String: Any]? {
        guard let data, !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        return dict
    }
}
