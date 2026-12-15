//
//  AppleSidecarIngestion.swift
//  EnterSpaceShared
//
//  Parses the sidecar shapes that show up next to Apple-Photos-exported
//  media (Phase A of docs/PHOTOS-AND-THEATER-PLAN.md):
//
//    1. ".json" — the shape Enter Space's own Photos backup writes
//       (PhotosBackupManager.exportMetadataSidecar → PhotoMetadata:
//       ISO-8601 dates, isFavorite, albums[], location{latitude,...},
//       pixelWidth/Height, duration). This is the authoritative, most
//       common shape in the wild for ES users.
//    2. ".xmp" — XMP packets (exiftool, Lightroom, some Photos export
//       paths): exif:DateTimeOriginal / photoshop:DateCreated /
//       xmp:CreateDate, exif:GPSLatitude in "51,30.1234N" DMs form or
//       plain decimal, xmp:Rating, GPano:ProjectionType for 360s. Both
//       element and rdf:Description-attribute forms are handled.
//    3. ".xml" — old-style iPhoto/Aperture "AlbumData.xml" plists
//       (library-wide album catalog: "List of Albums" + "Master Image
//       List"), and defensively any per-file plist that carries
//       PhotoMetadata-like keys.
//
//  Pure parsing — no store access, no network — so it is trivially unit
//  testable and usable from any target (Foundation only).
//

import Foundation

// MARK: - Parse results

public nonisolated struct AppleSidecarMetadata: Equatable, Sendable {
    public var originalFilename: String?
    public var captureDate: Date?
    public var favorite: Bool?
    /// "photo" / "video" when the sidecar states it.
    public var mediaType: String?
    public var albums: [String] = []
    public var latitude: Double?
    public var longitude: Double?
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var duration: Double?
    /// 1...5 star rating (XMP).
    public var rating: Int?
    /// XMP GPano says the paired media is an equirectangular 360.
    public var isEquirectangular: Bool = false

    public init() {}

    public var isEmpty: Bool {
        originalFilename == nil && captureDate == nil && favorite == nil
            && mediaType == nil && albums.isEmpty && latitude == nil
            && longitude == nil && pixelWidth == nil && pixelHeight == nil
            && duration == nil && rating == nil && !isEquirectangular
    }
}

/// One album from a library-wide catalog sidecar (AlbumData.xml).
public nonisolated struct AppleSidecarAlbum: Equatable, Sendable {
    public var name: String
    /// Paths as recorded in the catalog; match against index items by
    /// suffix (catalogs use absolute source-machine paths).
    public var imagePaths: [String]

    public init(name: String, imagePaths: [String]) {
        self.name = name
        self.imagePaths = imagePaths
    }
}

public nonisolated enum AppleSidecarParseResult: Equatable, Sendable {
    /// Metadata for the single media file sharing the sidecar's stem.
    case itemMetadata(AppleSidecarMetadata)
    /// A library-wide album catalog (applies to many files).
    case albumCatalog([AppleSidecarAlbum])
}

// MARK: - Ingestion

public nonisolated enum AppleSidecarIngestion {

    /// File extensions that may be parseable sidecars.
    public static let sidecarExtensions: Set<String> = ["json", "xmp", "xml"]

    /// Parse sidecar bytes. `filename` picks the format; returns nil when
    /// the payload is unusable (never throws — remote trees are full of
    /// unrelated .json/.xml files and the scanner just moves on).
    public static func parse(data: Data, filename: String) -> AppleSidecarParseResult? {
        switch (filename as NSString).pathExtension.lowercased() {
        case "json":
            return parseJSON(data).flatMap { $0.isEmpty ? nil : .itemMetadata($0) }
        case "xmp":
            return parseXMP(data).flatMap { $0.isEmpty ? nil : .itemMetadata($0) }
        case "xml":
            return parseXML(data)
        default:
            return nil
        }
    }

    // MARK: - JSON (ES Photos-backup PhotoMetadata shape)

    private static func parseJSON(_ data: Data) -> AppleSidecarMetadata? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else { return nil }
        // Cheap authenticity check so arbitrary .json companions (e.g. the
        // MediaSidecarResolver caption sidecars) don't masquerade as Photos
        // metadata: require at least one Photos-export key.
        let markerKeys = ["localIdentifier", "originalFilename", "creationDate", "isFavorite", "mediaType"]
        guard markerKeys.contains(where: { dict[$0] != nil }) else { return nil }

        var meta = AppleSidecarMetadata()
        meta.originalFilename = dict["originalFilename"] as? String
        meta.captureDate = date(from: dict["creationDate"])
        meta.favorite = bool(from: dict["isFavorite"])
        meta.mediaType = dict["mediaType"] as? String
        meta.albums = (dict["albums"] as? [Any])?.compactMap { $0 as? String } ?? []
        if let location = dict["location"] as? [String: Any] {
            meta.latitude = double(from: location["latitude"])
            meta.longitude = double(from: location["longitude"])
        }
        meta.pixelWidth = int(from: dict["pixelWidth"])
        meta.pixelHeight = int(from: dict["pixelHeight"])
        meta.duration = double(from: dict["duration"])
        return meta
    }

    // MARK: - XMP

    private static func parseXMP(_ data: Data) -> AppleSidecarMetadata? {
        let collector = XMPCollector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        guard parser.parse() || !collector.values.isEmpty else { return nil }

        let values = collector.values
        var meta = AppleSidecarMetadata()
        meta.captureDate = values["exif:datetimeoriginal"].flatMap(parseXMPDate)
            ?? values["photoshop:datecreated"].flatMap(parseXMPDate)
            ?? values["xmp:createdate"].flatMap(parseXMPDate)
        if let ratingRaw = values["xmp:rating"], let rating = Int(ratingRaw) {
            meta.rating = rating
            // Common convention (incl. Apple Photos XMP exports): favorites
            // travel as a 5-star rating when no dedicated flag exists.
            if rating >= 5 { meta.favorite = true }
        }
        if let latRaw = values["exif:gpslatitude"] {
            meta.latitude = parseXMPCoordinate(latRaw, negativeSuffix: "S")
        }
        if let lonRaw = values["exif:gpslongitude"] {
            meta.longitude = parseXMPCoordinate(lonRaw, negativeSuffix: "W")
        }
        if values["gpano:projectiontype"]?.lowercased() == "equirectangular" {
            meta.isEquirectangular = true
        }
        meta.pixelWidth = values["exif:pixelxdimension"].flatMap { Int($0) }
        meta.pixelHeight = values["exif:pixelydimension"].flatMap { Int($0) }
        return meta
    }

    /// XMP dates are ISO-8601-ish: "2024-06-15T14:30:00", optional
    /// fraction/zone, or the EXIF colon form "2024:06:15 14:30:00".
    static func parseXMPDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let iso = date(fromISO8601: trimmed) { return iso }
        return exifDate(trimmed)
    }

    /// "51,30.1234N" (degrees,decimal-minutes + hemisphere) or plain
    /// decimal degrees, optionally hemisphere-suffixed.
    static func parseXMPCoordinate(_ raw: String, negativeSuffix: String) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var sign = 1.0
        if text.hasSuffix(negativeSuffix) {
            sign = -1
            text.removeLast()
        } else if let last = text.last, last.isLetter {
            text.removeLast()
        }
        let parts = text.split(separator: ",")
        if parts.count == 2, let degrees = Double(parts[0]), let minutes = Double(parts[1]) {
            return sign * (degrees + minutes / 60.0)
        }
        if let decimal = Double(text) {
            return sign * decimal
        }
        return nil
    }

    // MARK: - XML (plist catalogs)

    private static func parseXML(_ data: Data) -> AppleSidecarParseResult? {
        guard let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = object as? [String: Any] else { return nil }

        // iPhoto/Aperture AlbumData.xml: "List of Albums" + "Master Image List".
        if let albumList = dict["List of Albums"] as? [[String: Any]] {
            let masters = dict["Master Image List"] as? [String: Any] ?? [:]
            var albums: [AppleSidecarAlbum] = []
            for entry in albumList {
                guard let name = entry["AlbumName"] as? String else { continue }
                let keys = (entry["KeyList"] as? [Any])?.compactMap { key -> String? in
                    if let s = key as? String { return s }
                    if let n = key as? NSNumber { return n.stringValue }
                    return nil
                } ?? []
                let paths = keys.compactMap { key -> String? in
                    guard let master = masters[key] as? [String: Any] else { return nil }
                    return (master["ImagePath"] as? String) ?? (master["OriginalPath"] as? String)
                }
                albums.append(AppleSidecarAlbum(name: name, imagePaths: paths))
            }
            return albums.isEmpty ? nil : .albumCatalog(albums)
        }

        // Per-file plist with PhotoMetadata-like keys (defensive: some
        // export tools plist-encode the same shape the JSON path handles).
        var meta = AppleSidecarMetadata()
        meta.originalFilename = dict["originalFilename"] as? String
        meta.captureDate = date(from: dict["creationDate"])
        meta.favorite = bool(from: dict["isFavorite"])
        meta.mediaType = dict["mediaType"] as? String
        meta.albums = (dict["albums"] as? [Any])?.compactMap { $0 as? String } ?? []
        if let location = dict["location"] as? [String: Any] {
            meta.latitude = double(from: location["latitude"])
            meta.longitude = double(from: location["longitude"])
        }
        meta.pixelWidth = int(from: dict["pixelWidth"])
        meta.pixelHeight = int(from: dict["pixelHeight"])
        meta.duration = double(from: dict["duration"])
        return meta.isEmpty ? nil : .itemMetadata(meta)
    }

    // MARK: - Lenient value coercion

    private static func date(from value: Any?) -> Date? {
        if let d = value as? Date { return d }
        guard let raw = value as? String else {
            // Epoch seconds show up in some exporters.
            if let seconds = double(from: value), seconds > 0 {
                return Date(timeIntervalSince1970: seconds)
            }
            return nil
        }
        return date(fromISO8601: raw) ?? exifDate(raw)
    }

    private static func date(fromISO8601 raw: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFraction.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: raw) { return d }
        // Zone-less local timestamps ("2024-06-15T14:30:00").
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return local.date(from: raw)
    }

    /// EXIF-style "2024:06:15 14:30:00", interpreted in the local zone
    /// (EXIF has no zone; capture-local is the least-wrong reading).
    private static func exifDate(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: raw)
    }

    private static func bool(from value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String { return ["1", "true", "yes"].contains(s.lowercased()) }
        return nil
    }

    private static func double(from value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func int(from value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }
}

// MARK: - XMP collector

/// Accumulates lowercased "prefix:name" → value from both XMP encodings:
/// child elements (<exif:DateTimeOriginal>…</…>) and attributes on
/// rdf:Description (exif:DateTimeOriginal="…").
private nonisolated final class XMPCollector: NSObject, XMLParserDelegate {
    private(set) var values: [String: String] = [:]
    private var currentElement: String?
    private var currentText = ""

    /// Keys we harvest; everything else in the packet is ignored.
    private static let interesting: Set<String> = [
        "exif:datetimeoriginal", "photoshop:datecreated", "xmp:createdate",
        "xmp:rating", "exif:gpslatitude", "exif:gpslongitude",
        "gpano:projectiontype", "exif:pixelxdimension", "exif:pixelydimension",
    ]

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let key = elementName.lowercased()
        if Self.interesting.contains(key) {
            currentElement = key
            currentText = ""
        }
        for (attribute, value) in attributeDict {
            let attributeKey = attribute.lowercased()
            if Self.interesting.contains(attributeKey), values[attributeKey] == nil {
                values[attributeKey] = value
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentElement != nil { currentText += string }
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?
    ) {
        guard let element = currentElement, element == elementName.lowercased() else { return }
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, values[element] == nil {
            values[element] = trimmed
        }
        currentElement = nil
    }
}
