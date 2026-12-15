//
//  MusicTagReader.swift
//  Enter Space
//
//  Reads the embedded tags of an audio file through small ranged reads, so a
//  remote music folder can be indexed without downloading the songs. Pure
//  byte parsing — no AVFoundation, no network knowledge: the caller supplies
//  a `MusicByteSource` (in the app, `DirectRcloneInterface.readRange`; in
//  tests, an in-memory blob).
//
//  Formats: MP3 (ID3v2.2/2.3/2.4, ID3v1 fallback), MP4/M4A/ALAC (iTunes
//  `ilst` atoms, wherever `moov` sits), FLAC (Vorbis comments + PICTURE) and
//  Ogg Vorbis / Opus (Vorbis comments). Artwork is reported as a byte range
//  inside the file rather than read, so the scanner fetches one cover per
//  album instead of one per track.
//
//  Every type is `nonisolated`: the tvOS target builds with
//  SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor and these run off the main actor.
//

import Foundation

// MARK: - Byte source

/// Random access to a file's bytes. `read` may return fewer bytes than asked
/// for at the end of the file; it throws only for transport failures.
nonisolated struct MusicByteSource: Sendable {
    let size: Int64
    let read: @Sendable (_ offset: Int64, _ length: Int) async throws -> Data

    init(size: Int64, read: @escaping @Sendable (_ offset: Int64, _ length: Int) async throws -> Data) {
        self.size = size
        self.read = read
    }

    /// An in-memory file (tests, already-downloaded files).
    init(data: Data) {
        let bytes = Data(data)
        self.size = Int64(bytes.count)
        self.read = { offset, length in
            guard offset >= 0, offset < Int64(bytes.count), length > 0 else { return Data() }
            let start = Int(offset)
            let end = min(bytes.count, start + length)
            return bytes.subdata(in: start..<end)
        }
    }
}

// MARK: - Result

/// Where an embedded cover image sits inside its file.
nonisolated struct MusicArtworkRange: Codable, Hashable, Sendable {
    var offset: Int64
    var length: Int
}

nonisolated struct MusicTags: Equatable, Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var trackNumber: Int?
    var discNumber: Int?
    var year: Int?
    /// Seconds.
    var duration: Double?
    var isCompilation = false
    var artwork: MusicArtworkRange?

    /// Values already present win; `other` only fills the gaps.
    mutating func fillGaps(from other: MusicTags) {
        if title == nil { title = other.title }
        if artist == nil { artist = other.artist }
        if album == nil { album = other.album }
        if albumArtist == nil { albumArtist = other.albumArtist }
        if genre == nil { genre = other.genre }
        if trackNumber == nil { trackNumber = other.trackNumber }
        if discNumber == nil { discNumber = other.discNumber }
        if year == nil { year = other.year }
        if duration == nil { duration = other.duration }
        if artwork == nil { artwork = other.artwork }
        if other.isCompilation { isCompilation = true }
    }
}

nonisolated enum MusicTagReaderError: Error, Equatable {
    /// A malformed file made the parser ask for an unreasonable number of
    /// ranges; the scan gives up on its tags rather than hammering the remote.
    case readBudgetExceeded
}

// MARK: - Buffered window

/// Chunked read-through cache over a `MusicByteSource`. Parsers ask for a few
/// bytes at a time (frame headers, atom headers); this turns those into a
/// handful of 64 KB ranged reads and lets them skip megabytes of artwork or
/// audio without fetching it.
nonisolated struct MusicByteWindow {
    static let chunkSize = 64 * 1024
    /// Upper bound on ranged reads for one file.
    static let readBudget = 40

    let source: MusicByteSource
    private var chunks: [Int64: [UInt8]] = [:]
    private var order: [Int64] = []
    private(set) var readCount = 0

    init(_ source: MusicByteSource) { self.source = source }

    var size: Int64 { source.size }

    /// Up to `count` bytes starting at `offset` (fewer at end of file).
    mutating func bytes(_ offset: Int64, _ count: Int) async throws -> [UInt8] {
        guard offset >= 0, offset < size, count > 0 else { return [] }
        let end = min(size, offset + Int64(count))
        var out: [UInt8] = []
        out.reserveCapacity(Int(end - offset))
        var position = offset
        while position < end {
            let index = position / Int64(Self.chunkSize)
            let chunk = try await chunk(index)
            let within = Int(position - index * Int64(Self.chunkSize))
            guard within < chunk.count else { break }
            let take = min(chunk.count - within, Int(end - position))
            out.append(contentsOf: chunk[within..<(within + take)])
            position += Int64(take)
        }
        return out
    }

    private mutating func chunk(_ index: Int64) async throws -> [UInt8] {
        if let cached = chunks[index] { return cached }
        guard readCount < Self.readBudget else { throw MusicTagReaderError.readBudgetExceeded }
        readCount += 1
        let data = try await source.read(index * Int64(Self.chunkSize), Self.chunkSize)
        let bytes = [UInt8](data)
        chunks[index] = bytes
        order.append(index)
        if order.count > 6 {
            chunks[order.removeFirst()] = nil
        }
        return bytes
    }
}

// MARK: - Reader

nonisolated enum MusicTagReader {

    /// Reads whatever tags the file carries. Unknown or untagged formats yield
    /// empty tags; only transport errors (and a blown read budget) throw.
    static func read(_ source: MusicByteSource) async throws -> MusicTags {
        var window = MusicByteWindow(source)
        let head = try await window.bytes(0, 12)
        guard head.count >= 4 else { return MusicTags() }

        if matches(head, 0, "ID3") {
            guard let (id3, audioStart) = try await ID3.parseV2(&window) else { return MusicTags() }
            var tags = id3
            let next = try await window.bytes(audioStart, 4)
            if matches(next, 0, "fLaC") {
                var flac = try await FLAC.parse(&window, start: audioStart)
                flac.fillGaps(from: tags)
                return flac
            }
            if tags.duration == nil {
                tags.duration = try await MPEGAudio.duration(&window, audioStart: audioStart)
            }
            if tags.title == nil || tags.artist == nil || tags.album == nil {
                if let v1 = try await ID3.parseV1(&window) { tags.fillGaps(from: v1) }
            }
            return tags
        }
        if matches(head, 0, "fLaC") {
            return try await FLAC.parse(&window, start: 0)
        }
        if head.count >= 8, matches(head, 4, "ftyp") {
            return try await MP4.parse(&window)
        }
        if matches(head, 0, "OggS") {
            return try await Ogg.parse(&window)
        }
        if MPEGAudio.looksLikeFrame(head, at: 0) || head[0] == 0xFF {
            var tags = try await ID3.parseV1(&window) ?? MusicTags()
            tags.duration = try await MPEGAudio.duration(&window, audioStart: 0)
            return tags
        }
        return MusicTags()
    }

    // MARK: Byte helpers

    static func matches(_ bytes: [UInt8], _ at: Int, _ ascii: String) -> Bool {
        let wanted = Array(ascii.utf8)
        guard at >= 0, bytes.count >= at + wanted.count else { return false }
        for (i, b) in wanted.enumerated() where bytes[at + i] != b { return false }
        return true
    }

    static func be32(_ b: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, b.count >= at + 4 else { return 0 }
        return UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
    }

    static func be64(_ b: [UInt8], _ at: Int) -> UInt64 {
        UInt64(be32(b, at)) << 32 | UInt64(be32(b, at + 4))
    }

    static func be16(_ b: [UInt8], _ at: Int) -> Int {
        guard at >= 0, b.count >= at + 2 else { return 0 }
        return Int(b[at]) << 8 | Int(b[at + 1])
    }

    static func le32(_ b: [UInt8], _ at: Int) -> UInt32 {
        guard at >= 0, b.count >= at + 4 else { return 0 }
        return UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    static func syncsafe(_ b: [UInt8], _ at: Int) -> Int {
        guard at >= 0, b.count >= at + 4 else { return 0 }
        return Int(b[at] & 0x7F) << 21 | Int(b[at + 1] & 0x7F) << 14 | Int(b[at + 2] & 0x7F) << 7 | Int(b[at + 3] & 0x7F)
    }

    // MARK: Value helpers

    static func clean(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return trimmed.isEmpty ? nil : trimmed
    }

    /// "3", "03/12", "3 of 12" → 3. Zero and garbage are nil.
    static func leadingNumber(_ text: String?) -> Int? {
        guard let text = clean(text) else { return nil }
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 6, let value = Int(digits), value > 0 else { return nil }
        return value
    }

    /// First plausible four-digit year in "2019", "2019-05-01", "May 2019".
    static func year(_ text: String?) -> Int? {
        guard let text = clean(text) else { return nil }
        var run = ""
        for character in text + " " {
            if character.isASCII, character.isNumber {
                run.append(character)
            } else {
                if run.count == 4, let value = Int(run), (1000...2999).contains(value) { return value }
                run = ""
            }
        }
        return nil
    }

    static func truthy(_ text: String?) -> Bool {
        guard let text = clean(text)?.lowercased() else { return false }
        return text == "1" || text == "true" || text == "yes"
    }

    /// Applies one Vorbis-comment style `KEY=value` pair.
    static func apply(vorbisKey rawKey: String, value rawValue: String, to tags: inout MusicTags) {
        guard let value = clean(rawValue) else { return }
        switch rawKey.uppercased() {
        case "TITLE": if tags.title == nil { tags.title = value }
        case "ARTIST": if tags.artist == nil { tags.artist = value }
        case "ALBUM": if tags.album == nil { tags.album = value }
        case "ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST": if tags.albumArtist == nil { tags.albumArtist = value }
        case "GENRE": if tags.genre == nil { tags.genre = value }
        case "TRACKNUMBER", "TRACK": if tags.trackNumber == nil { tags.trackNumber = leadingNumber(value) }
        case "DISCNUMBER", "DISC": if tags.discNumber == nil { tags.discNumber = leadingNumber(value) }
        case "DATE", "YEAR", "ORIGINALDATE": if tags.year == nil { tags.year = year(value) }
        case "COMPILATION": if truthy(value) { tags.isCompilation = true }
        default: break
        }
    }

    /// Parses a Vorbis comment block (vendor string, then length-prefixed
    /// UTF-8 `KEY=value` entries). Tolerates truncation: an entry that runs
    /// past the buffer ends the parse with what was read so far.
    static func parseVorbisComments(_ b: [UInt8], from start: Int, into tags: inout MusicTags) {
        var i = start
        guard b.count >= i + 8 else { return }
        let vendorLength = Int(le32(b, i))
        i += 4
        guard vendorLength >= 0, b.count >= i + vendorLength + 4 else { return }
        i += vendorLength
        let count = Int(le32(b, i))
        i += 4
        var seen = 0
        while seen < count, seen < 4096, b.count >= i + 4 {
            let length = Int(le32(b, i))
            i += 4
            guard length >= 0, b.count >= i + length else { return }
            // Embedded pictures arrive as huge base64 values; never decode them.
            if length <= 8192, let entry = String(bytes: b[i..<(i + length)], encoding: .utf8),
               let equals = entry.firstIndex(of: "=") {
                apply(vorbisKey: String(entry[..<equals]),
                      value: String(entry[entry.index(after: equals)...]), to: &tags)
            }
            i += length
            seen += 1
        }
    }
}

// MARK: - ID3

extension MusicTagReader {
    nonisolated enum ID3 {

        /// Parses the ID3v2 tag at the start of the file. Returns the tags and
        /// the offset of the first byte after the tag, or nil if there is none.
        static func parseV2(_ window: inout MusicByteWindow) async throws -> (MusicTags, Int64)? {
            let header = try await window.bytes(0, 10)
            guard header.count == 10, matches(header, 0, "ID3") else { return nil }
            let major = Int(header[3])
            let flags = header[5]
            let tagSize = syncsafe(header, 6)
            let hasFooter = major == 4 && flags & 0x10 != 0
            let tagEnd = min(window.size, 10 + Int64(tagSize))
            let audioStart = min(window.size, tagEnd + (hasFooter ? 10 : 0))
            var tags = MusicTags()
            guard (2...4).contains(major) else { return (tags, audioStart) }
            // v2.2 "compression" was never defined; such tags are unreadable.
            if major == 2, flags & 0x40 != 0 { return (tags, audioStart) }
            let tagUnsync = flags & 0x80 != 0

            var position: Int64 = 10
            if major >= 3, flags & 0x40 != 0 {
                let ext = try await window.bytes(position, 4)
                guard ext.count == 4 else { return (tags, audioStart) }
                position += major == 4 ? Int64(max(syncsafe(ext, 0), 4)) : Int64(be32(ext, 0)) + 4
            }

            let headerLength = major == 2 ? 6 : 10
            var artworkIsFrontCover = false
            var frames = 0
            while position + Int64(headerLength) <= tagEnd, frames < 512 {
                frames += 1
                let fh = try await window.bytes(position, headerLength)
                guard fh.count == headerLength, fh[0] != 0 else { break }
                let idLength = major == 2 ? 3 : 4
                guard fh[0..<idLength].allSatisfy({ ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x30 && $0 <= 0x39) }),
                      let id = String(bytes: fh[0..<idLength], encoding: .ascii) else { break }
                let frameSize: Int
                switch major {
                case 2: frameSize = Int(fh[3]) << 16 | Int(fh[4]) << 8 | Int(fh[5])
                case 3: frameSize = Int(be32(fh, 4))
                default: frameSize = syncsafe(fh, 4)
                }
                let bodyStart = position + Int64(headerLength)
                let next = bodyStart + Int64(frameSize)
                guard frameSize > 0, next <= tagEnd else { break }
                position = next

                // Frame-level flags.
                var prefix = 0
                var unsync = tagUnsync
                if major == 3 {
                    if fh[9] & 0xC0 != 0 { continue }          // compressed / encrypted
                    if fh[9] & 0x20 != 0 { prefix += 1 }       // grouping identity
                } else if major == 4 {
                    if fh[9] & 0x0C != 0 { continue }          // compressed / encrypted
                    if fh[9] & 0x40 != 0 { prefix += 1 }       // grouping identity
                    if fh[9] & 0x01 != 0 { prefix += 4 }       // data length indicator
                    if fh[9] & 0x02 != 0 { unsync = true }
                }
                guard frameSize > prefix else { continue }

                switch id {
                case "APIC", "PIC":
                    // Unsynchronised image bytes are not a plain file range.
                    guard !unsync, !artworkIsFrontCover else { continue }
                    let probe = try await window.bytes(bodyStart + Int64(prefix), min(frameSize - prefix, 512))
                    guard let (dataOffset, pictureType) = pictureDataOffset(probe, isV22: major == 2) else { continue }
                    let length = frameSize - prefix - dataOffset
                    guard length > 16 else { continue }
                    if tags.artwork == nil || pictureType == 3 {
                        tags.artwork = MusicArtworkRange(offset: bodyStart + Int64(prefix + dataOffset), length: length)
                        artworkIsFrontCover = pictureType == 3
                    }
                default:
                    guard let field = field(for: id), frameSize - prefix <= 16 * 1024 else { continue }
                    var body = try await window.bytes(bodyStart + Int64(prefix), frameSize - prefix)
                    if unsync { body = removeUnsynchronisation(body) }
                    guard let text = decodeText(body) else { continue }
                    apply(field, text, to: &tags)
                }
            }
            return (tags, audioStart)
        }

        enum Field { case title, artist, album, albumArtist, track, disc, year, genre, compilation, length }

        static func field(for id: String) -> Field? {
            switch id {
            case "TIT2", "TT2": return .title
            case "TPE1", "TP1": return .artist
            case "TALB", "TAL": return .album
            case "TPE2", "TP2": return .albumArtist
            case "TRCK", "TRK": return .track
            case "TPOS", "TPA": return .disc
            case "TDRC", "TYER", "TYE", "TDOR", "TORY": return .year
            case "TCON", "TCO": return .genre
            case "TCMP", "TCP": return .compilation
            case "TLEN", "TLE": return .length
            default: return nil
            }
        }

        static func apply(_ field: Field, _ text: String, to tags: inout MusicTags) {
            switch field {
            case .title: if tags.title == nil { tags.title = text }
            case .artist: if tags.artist == nil { tags.artist = text }
            case .album: if tags.album == nil { tags.album = text }
            case .albumArtist: if tags.albumArtist == nil { tags.albumArtist = text }
            case .track: if tags.trackNumber == nil { tags.trackNumber = leadingNumber(text) }
            case .disc: if tags.discNumber == nil { tags.discNumber = leadingNumber(text) }
            case .year: if tags.year == nil { tags.year = year(text) }
            case .genre: if tags.genre == nil { tags.genre = genre(text) }
            case .compilation: if truthy(text) { tags.isCompilation = true }
            case .length:
                if tags.duration == nil, let ms = Double(text), ms > 0 { tags.duration = ms / 1000 }
            }
        }

        /// ID3v1-style numeric references ("(13)", "13") carry no readable
        /// name; "(13)Pop" keeps the refinement.
        static func genre(_ text: String) -> String? {
            var value = text
            while value.hasPrefix("("), let close = value.firstIndex(of: ")") {
                value = String(value[value.index(after: close)...])
            }
            guard let cleaned = clean(value), Int(cleaned) == nil else { return nil }
            return cleaned
        }

        /// Text frame body: one encoding byte, then the string. v2.4 may pack
        /// several null-separated values; the first one is used.
        static func decodeText(_ body: [UInt8]) -> String? {
            guard let encoding = body.first else { return nil }
            var payload = Array(body.dropFirst())
            let decoded: String?
            switch encoding {
            case 1, 2:
                var end = payload.count - payload.count % 2
                var i = 0
                while i + 1 < end {
                    if payload[i] == 0, payload[i + 1] == 0 { end = i; break }
                    i += 2
                }
                payload = Array(payload[0..<end])
                if encoding == 2 {
                    decoded = String(bytes: payload, encoding: .utf16BigEndian)
                } else if payload.count >= 2, payload[0] == 0xFE, payload[1] == 0xFF {
                    decoded = String(bytes: payload.dropFirst(2), encoding: .utf16BigEndian)
                } else if payload.count >= 2, payload[0] == 0xFF, payload[1] == 0xFE {
                    decoded = String(bytes: payload.dropFirst(2), encoding: .utf16LittleEndian)
                } else {
                    decoded = String(bytes: payload, encoding: .utf16LittleEndian)
                }
            case 3:
                if let zero = payload.firstIndex(of: 0) { payload = Array(payload[0..<zero]) }
                decoded = String(bytes: payload, encoding: .utf8) ?? String(bytes: payload, encoding: .isoLatin1)
            default:
                if let zero = payload.firstIndex(of: 0) { payload = Array(payload[0..<zero]) }
                decoded = String(bytes: payload, encoding: .isoLatin1)
            }
            return clean(decoded)
        }

        static func removeUnsynchronisation(_ bytes: [UInt8]) -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(bytes.count)
            var i = 0
            while i < bytes.count {
                out.append(bytes[i])
                if bytes[i] == 0xFF, i + 1 < bytes.count, bytes[i + 1] == 0 { i += 1 }
                i += 1
            }
            return out
        }

        /// Offset of the image bytes inside an APIC (or v2.2 PIC) frame body,
        /// plus the picture type. Nil when the description runs past `probe`.
        static func pictureDataOffset(_ probe: [UInt8], isV22: Bool) -> (Int, UInt8)? {
            guard probe.count > 6 else { return nil }
            let encoding = probe[0]
            var i = 1
            if isV22 {
                i += 3
            } else {
                guard let zero = probe[i...].firstIndex(of: 0) else { return nil }
                i = zero + 1
            }
            guard i < probe.count else { return nil }
            let pictureType = probe[i]
            i += 1
            if encoding == 1 || encoding == 2 {
                while true {
                    guard i + 1 < probe.count else { return nil }
                    if probe[i] == 0, probe[i + 1] == 0 { i += 2; break }
                    i += 2
                }
            } else {
                guard let zero = probe[i...].firstIndex(of: 0) else { return nil }
                i = zero + 1
            }
            guard i < probe.count else { return nil }
            return (i, pictureType)
        }

        /// The fixed 128-byte ID3v1 trailer.
        static func parseV1(_ window: inout MusicByteWindow) async throws -> MusicTags? {
            guard window.size > 128 else { return nil }
            let b = try await window.bytes(window.size - 128, 128)
            guard b.count == 128, matches(b, 0, "TAG") else { return nil }
            func text(_ range: Range<Int>) -> String? {
                var slice = Array(b[range])
                if let zero = slice.firstIndex(of: 0) { slice = Array(slice[0..<zero]) }
                return clean(String(bytes: slice, encoding: .isoLatin1))
            }
            var tags = MusicTags()
            tags.title = text(3..<33)
            tags.artist = text(33..<63)
            tags.album = text(63..<93)
            tags.year = year(text(93..<97))
            // ID3v1.1: a zero byte then the track number end the comment field.
            if b[125] == 0, b[126] != 0 { tags.trackNumber = Int(b[126]) }
            return tags
        }
    }
}

// MARK: - MPEG audio duration

extension MusicTagReader {
    nonisolated enum MPEGAudio {
        private static let bitratesV1L1 = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448]
        private static let bitratesV1L2 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384]
        private static let bitratesV1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
        private static let bitratesV2L1 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256]
        private static let bitratesV2L23 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]

        struct FrameHeader {
            var sampleRate: Int
            var bitrate: Int            // bits per second
            var samplesPerFrame: Int
            var sideInfoLength: Int
        }

        static func looksLikeFrame(_ b: [UInt8], at i: Int) -> Bool { header(b, at: i) != nil }

        static func header(_ b: [UInt8], at i: Int) -> FrameHeader? {
            guard i >= 0, b.count >= i + 4, b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { return nil }
            let versionBits = (b[i + 1] >> 3) & 0x03      // 0 = 2.5, 2 = 2, 3 = 1
            let layerBits = (b[i + 1] >> 1) & 0x03        // 1 = III, 2 = II, 3 = I
            let bitrateIndex = Int(b[i + 2] >> 4)
            let rateIndex = Int((b[i + 2] >> 2) & 0x03)
            guard versionBits != 1, layerBits != 0, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }
            let isV1 = versionBits == 3
            let baseRates = [44100, 48000, 32000]
            let sampleRate = baseRates[rateIndex] / (isV1 ? 1 : (versionBits == 2 ? 2 : 4))
            let table: [Int]
            switch (isV1, layerBits) {
            case (true, 3): table = bitratesV1L1
            case (true, 2): table = bitratesV1L2
            case (true, _): table = bitratesV1L3
            case (false, 3): table = bitratesV2L1
            default: table = bitratesV2L23
            }
            let samples: Int
            switch layerBits {
            case 3: samples = 384
            case 2: samples = 1152
            default: samples = isV1 ? 1152 : 576
            }
            let mono = (b[i + 3] >> 6) == 3
            let sideInfo = isV1 ? (mono ? 17 : 32) : (mono ? 9 : 17)
            return FrameHeader(sampleRate: sampleRate, bitrate: table[bitrateIndex] * 1000,
                               samplesPerFrame: samples, sideInfoLength: sideInfo)
        }

        /// Duration from the Xing/Info or VBRI frame count when present,
        /// otherwise a constant-bitrate estimate from the first frame.
        static func duration(_ window: inout MusicByteWindow, audioStart: Int64) async throws -> Double? {
            let b = try await window.bytes(audioStart, 8 * 1024)
            var i = 0
            while i + 4 <= b.count {
                // Two consecutive plausible headers guard against false syncs.
                if let frame = header(b, at: i) {
                    let xing = i + 4 + frame.sideInfoLength
                    if matches(b, xing, "Xing") || matches(b, xing, "Info") {
                        if be32(b, xing + 4) & 1 != 0 {
                            let frames = Double(be32(b, xing + 8))
                            if frames > 0 { return frames * Double(frame.samplesPerFrame) / Double(frame.sampleRate) }
                        }
                    }
                    let vbri = i + 4 + 32
                    if matches(b, vbri, "VBRI") {
                        let frames = Double(be32(b, vbri + 14))
                        if frames > 0 { return frames * Double(frame.samplesPerFrame) / Double(frame.sampleRate) }
                    }
                    let audioBytes = window.size - audioStart - Int64(i)
                    guard audioBytes > 0, frame.bitrate > 0 else { return nil }
                    return Double(audioBytes) * 8 / Double(frame.bitrate)
                }
                i += 1
            }
            return nil
        }
    }
}

// MARK: - FLAC

extension MusicTagReader {
    nonisolated enum FLAC {
        static func parse(_ window: inout MusicByteWindow, start: Int64) async throws -> MusicTags {
            var tags = MusicTags()
            var position = start + 4
            var artworkIsFrontCover = false
            var blocks = 0
            while blocks < 128 {
                blocks += 1
                let h = try await window.bytes(position, 4)
                guard h.count == 4 else { break }
                let isLast = h[0] & 0x80 != 0
                let type = h[0] & 0x7F
                let length = Int(h[1]) << 16 | Int(h[2]) << 8 | Int(h[3])
                let body = position + 4
                position = body + Int64(length)
                switch type {
                case 0:
                    let b = try await window.bytes(body, 18)
                    if b.count >= 18 {
                        let sampleRate = Int(b[10]) << 12 | Int(b[11]) << 4 | Int(b[12]) >> 4
                        let samples = UInt64(b[13] & 0x0F) << 32 | UInt64(be32(b, 14))
                        if sampleRate > 0, samples > 0 { tags.duration = Double(samples) / Double(sampleRate) }
                    }
                case 4:
                    let b = try await window.bytes(body, min(length, 256 * 1024))
                    parseVorbisComments(b, from: 0, into: &tags)
                case 6:
                    guard !artworkIsFrontCover else { break }
                    let b = try await window.bytes(body, min(length, 4096))
                    guard b.count >= 32 else { break }
                    let pictureType = be32(b, 0)
                    let mimeLength = Int(be32(b, 4))
                    let descriptionAt = 8 + mimeLength
                    guard mimeLength >= 0, b.count >= descriptionAt + 4 else { break }
                    let descriptionLength = Int(be32(b, descriptionAt))
                    let dataLengthAt = descriptionAt + 4 + descriptionLength + 16
                    guard descriptionLength >= 0, b.count >= dataLengthAt + 4 else { break }
                    let dataLength = Int(be32(b, dataLengthAt))
                    guard dataLength > 16, dataLengthAt + 4 + dataLength <= length else { break }
                    if tags.artwork == nil || pictureType == 3 {
                        tags.artwork = MusicArtworkRange(offset: body + Int64(dataLengthAt + 4), length: dataLength)
                        artworkIsFrontCover = pictureType == 3
                    }
                default:
                    break
                }
                if isLast || position >= window.size { break }
            }
            return tags
        }
    }
}

// MARK: - MP4 / M4A

extension MusicTagReader {
    nonisolated enum MP4 {
        struct Atom {
            var type: UInt32
            var bodyStart: Int64
            var end: Int64
        }

        static func code(_ text: String) -> UInt32 {
            var value: UInt32 = 0
            for scalar in text.unicodeScalars { value = value << 8 | (scalar.value & 0xFF) }
            return value
        }

        /// The direct children of `range`, read header by header.
        static func children(_ window: inout MusicByteWindow, _ range: Range<Int64>) async throws -> [Atom] {
            var atoms: [Atom] = []
            var position = range.lowerBound
            while position + 8 <= range.upperBound, atoms.count < 512 {
                let h = try await window.bytes(position, 16)
                guard h.count >= 8 else { break }
                var size = Int64(be32(h, 0))
                var headerLength: Int64 = 8
                if size == 1 {
                    guard h.count >= 16 else { break }
                    size = Int64(clamping: be64(h, 8))
                    headerLength = 16
                } else if size == 0 {
                    size = range.upperBound - position
                }
                guard size >= headerLength, position + size <= range.upperBound else { break }
                atoms.append(Atom(type: be32(h, 4), bodyStart: position + headerLength, end: position + size))
                position += size
            }
            return atoms
        }

        static func parse(_ window: inout MusicByteWindow) async throws -> MusicTags {
            var tags = MusicTags()
            let top = try await children(&window, 0..<window.size)
            guard let moov = top.first(where: { $0.type == code("moov") }) else { return tags }
            let inMoov = try await children(&window, moov.bodyStart..<moov.end)

            if let mvhd = inMoov.first(where: { $0.type == code("mvhd") }) {
                let b = try await window.bytes(mvhd.bodyStart, 32)
                if let version = b.first {
                    if version == 1, b.count >= 32 {
                        let scale = Double(be32(b, 20)), duration = Double(be64(b, 24))
                        if scale > 0, duration > 0 { tags.duration = duration / scale }
                    } else if b.count >= 20 {
                        let scale = Double(be32(b, 12)), duration = Double(be32(b, 16))
                        if scale > 0, duration > 0, be32(b, 16) != UInt32.max { tags.duration = duration / scale }
                    }
                }
            }

            // iTunes metadata lives in moov/udta/meta/ilst; a few writers put
            // meta straight under moov.
            var metas: [Atom] = inMoov.filter { $0.type == code("meta") }
            if let udta = inMoov.first(where: { $0.type == code("udta") }) {
                metas += try await children(&window, udta.bodyStart..<udta.end).filter { $0.type == code("meta") }
            }
            for meta in metas {
                // `meta` is a full atom: 4 bytes of version/flags precede its children.
                let inMeta = try await children(&window, (meta.bodyStart + 4)..<meta.end)
                guard let ilst = inMeta.first(where: { $0.type == code("ilst") }) else { continue }
                for item in try await children(&window, ilst.bodyStart..<ilst.end) {
                    let parts = try await children(&window, item.bodyStart..<item.end)
                    guard let data = parts.first(where: { $0.type == code("data") }) else { continue }
                    // data body: 4 bytes type, 4 bytes locale, then the value.
                    let valueStart = data.bodyStart + 8
                    let valueLength = Int(data.end - valueStart)
                    guard valueLength > 0 else { continue }
                    try await apply(item.type, valueStart: valueStart, valueLength: valueLength,
                                    window: &window, tags: &tags)
                }
                break
            }
            return tags
        }

        private static func apply(_ type: UInt32, valueStart: Int64, valueLength: Int,
                                  window: inout MusicByteWindow, tags: inout MusicTags) async throws {
            func text() async throws -> String? {
                guard valueLength <= 4096 else { return nil }
                let b = try await window.bytes(valueStart, valueLength)
                return clean(String(bytes: b, encoding: .utf8))
            }
            switch type {
            case 0xA96E_616D: if tags.title == nil { tags.title = try await text() }          // ©nam
            case 0xA941_5254: if tags.artist == nil { tags.artist = try await text() }        // ©ART
            case 0xA961_6C62: if tags.album == nil { tags.album = try await text() }          // ©alb
            case code("aART"): if tags.albumArtist == nil { tags.albumArtist = try await text() }
            case 0xA967_656E: if tags.genre == nil { tags.genre = try await text() }          // ©gen
            case 0xA964_6179: if tags.year == nil { tags.year = year(try await text()) }      // ©day
            case code("trkn"), code("disk"):
                let b = try await window.bytes(valueStart, min(valueLength, 8))
                guard b.count >= 4 else { return }
                let number = be16(b, 2)
                guard number > 0 else { return }
                if type == code("trkn") { if tags.trackNumber == nil { tags.trackNumber = number } }
                else if tags.discNumber == nil { tags.discNumber = number }
            case code("cpil"):
                let b = try await window.bytes(valueStart, 1)
                if let flag = b.first, flag != 0 { tags.isCompilation = true }
            case code("covr"):
                if tags.artwork == nil, valueLength > 16 {
                    tags.artwork = MusicArtworkRange(offset: valueStart, length: valueLength)
                }
            default:
                break
            }
        }
    }
}

// MARK: - Ogg Vorbis / Opus

extension MusicTagReader {
    nonisolated enum Ogg {
        static func parse(_ window: inout MusicByteWindow) async throws -> MusicTags {
            var tags = MusicTags()
            var packets: [[UInt8]] = [[]]
            var position: Int64 = 0
            var serial: UInt32?
            var pages = 0
            let packetCap = 256 * 1024

            // The identification and comment headers are the first two packets.
            pageLoop: while pages < 64, packets.count <= 2 {
                pages += 1
                let h = try await window.bytes(position, 27)
                guard h.count == 27, matches(h, 0, "OggS"), h[4] == 0 else { break }
                let segmentCount = Int(h[26])
                let table = try await window.bytes(position + 27, segmentCount)
                guard table.count == segmentCount else { break }
                let payloadLength = table.reduce(0) { $0 + Int($1) }
                let payloadStart = position + 27 + Int64(segmentCount)
                position = payloadStart + Int64(payloadLength)
                let pageSerial = le32(h, 14)
                if serial == nil { serial = pageSerial }
                guard pageSerial == serial else { continue }

                var offset = payloadStart
                for segment in table {
                    let index = packets.count - 1
                    if index >= 2 { break pageLoop }
                    let room = packetCap - packets[index].count
                    if room > 0, segment > 0 {
                        let chunk = try await window.bytes(offset, min(Int(segment), room))
                        packets[index].append(contentsOf: chunk)
                    }
                    offset += Int64(segment)
                    if segment < 255 { packets.append([]) }
                }
            }

            guard let identification = packets.first, !identification.isEmpty else { return tags }
            var sampleRate = 0.0
            var preSkip = 0.0
            var commentOffset: Int?
            if identification.count >= 16, identification[0] == 1, matches(identification, 1, "vorbis") {
                sampleRate = Double(le32(identification, 12))
                commentOffset = 7
            } else if identification.count >= 12, matches(identification, 0, "OpusHead") {
                sampleRate = 48000
                preSkip = Double(Int(identification[10]) | Int(identification[11]) << 8)
                commentOffset = 8
            }
            if let commentOffset, packets.count > 1 {
                let comments = packets[1]
                let isVorbis = comments.count > 7 && comments[0] == 3 && matches(comments, 1, "vorbis")
                let isOpus = matches(comments, 0, "OpusTags")
                if isVorbis || isOpus { parseVorbisComments(comments, from: commentOffset, into: &tags) }
            }

            // The last page's granule position is the total sample count.
            if sampleRate > 0, window.size > 27 {
                let tailLength = Int(min(window.size, 64 * 1024))
                let tail = try await window.bytes(window.size - Int64(tailLength), tailLength)
                var i = tail.count - 27
                while i >= 0 {
                    if tail[i] == 0x4F, matches(tail, i, "OggS"), tail[i + 4] == 0 {
                        let granule = UInt64(le32(tail, i + 6)) | UInt64(le32(tail, i + 10)) << 32
                        if granule != UInt64.max, granule > 0 {
                            let seconds = (Double(granule) - preSkip) / sampleRate
                            if seconds > 0 { tags.duration = seconds }
                            break
                        }
                    }
                    i -= 1
                }
            }
            return tags
        }
    }
}
