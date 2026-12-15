//
//  MusicTagReaderTests.swift
//  EnterSpaceTests
//
//  `MusicTagReader` against hand-built files of every supported container.
//  The fixtures are assembled byte by byte here (no binary resources), so each
//  test states exactly which on-disk layout it covers.
//

import XCTest
@testable import EnterSpace

// MARK: - Fixture builders

enum MusicFixture {
    static func be32(_ value: Int) -> [UInt8] {
        [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    static func le32(_ value: Int) -> [UInt8] { be32(value).reversed() }

    static func syncsafe(_ value: Int) -> [UInt8] {
        [UInt8((value >> 21) & 0x7F), UInt8((value >> 14) & 0x7F), UInt8((value >> 7) & 0x7F), UInt8(value & 0x7F)]
    }

    static let image: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0] + (0..<60).map { UInt8($0) } + [0xFF, 0xD9]

    /// One MPEG-1 Layer III frame header (128 kbps, 44.1 kHz, stereo) plus padding.
    static func mpegAudio(bytes: Int) -> [UInt8] {
        [0xFF, 0xFB, 0x90, 0x00] + [UInt8](repeating: 0, count: max(0, bytes - 4))
    }

    // ID3

    static func latin1(_ text: String) -> [UInt8] { [0] + Array(text.utf8) }
    static func utf8(_ text: String) -> [UInt8] { [3] + Array(text.utf8) }
    static func utf16(_ text: String) -> [UInt8] {
        [1, 0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }

    static func apic(_ image: [UInt8], type: UInt8 = 3) -> [UInt8] {
        [0] + Array("image/jpeg".utf8) + [0, type, 0] + image
    }

    static func id3(version: UInt8, frames: [(String, [UInt8])], flags: UInt8 = 0) -> [UInt8] {
        var body: [UInt8] = []
        for (id, data) in frames {
            body += Array(id.utf8)
            switch version {
            case 2: body += Array(be32(data.count).dropFirst())
            case 3: body += be32(data.count) + [0, 0]
            default: body += syncsafe(data.count) + [0, 0]
            }
            body += data
        }
        return Array("ID3".utf8) + [version, 0, flags] + syncsafe(body.count) + body
    }

    static func id3v1(title: String, artist: String, album: String, year: String, track: UInt8) -> [UInt8] {
        func field(_ text: String, _ length: Int) -> [UInt8] {
            let bytes = Array(text.utf8.prefix(length))
            return bytes + [UInt8](repeating: 0, count: length - bytes.count)
        }
        return Array("TAG".utf8) + field(title, 30) + field(artist, 30) + field(album, 30) + field(year, 4)
            + [UInt8](repeating: 0, count: 28) + [0, track, 12]
    }

    // MP4

    static func atom(_ type: [UInt8], _ payload: [UInt8]) -> [UInt8] { be32(8 + payload.count) + type + payload }
    static func atom(_ type: String, _ payload: [UInt8]) -> [UInt8] { atom(Array(type.utf8), payload) }

    static func ilstItem(_ type: [UInt8], dataType: Int, _ value: [UInt8]) -> [UInt8] {
        atom(type, atom("data", be32(dataType) + be32(0) + value))
    }

    static func copyright(_ rest: String) -> [UInt8] { [0xA9] + Array(rest.utf8) }

    static func mvhd(timescale: Int, duration: Int) -> [UInt8] {
        atom("mvhd", be32(0) + be32(0) + be32(0) + be32(timescale) + be32(duration) + [UInt8](repeating: 0, count: 80))
    }

    // Vorbis comments

    static func vorbisComments(_ entries: [String]) -> [UInt8] {
        let vendor = Array("fixture".utf8)
        var out = le32(vendor.count) + vendor + le32(entries.count)
        for entry in entries { out += le32(entry.utf8.count) + Array(entry.utf8) }
        return out
    }

    // FLAC

    static func flacBlock(_ type: UInt8, _ payload: [UInt8], last: Bool = false) -> [UInt8] {
        [type | (last ? 0x80 : 0)] + Array(be32(payload.count).dropFirst()) + payload
    }

    static func streamInfo(sampleRate: Int, samples: Int) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 34)
        b[10] = UInt8((sampleRate >> 12) & 0xFF)
        b[11] = UInt8((sampleRate >> 4) & 0xFF)
        b[12] = UInt8((sampleRate & 0x0F) << 4) | (1 << 1)
        b[13] = 0xF0 | UInt8((samples >> 32) & 0x0F)
        b[14] = UInt8((samples >> 24) & 0xFF)
        b[15] = UInt8((samples >> 16) & 0xFF)
        b[16] = UInt8((samples >> 8) & 0xFF)
        b[17] = UInt8(samples & 0xFF)
        return b
    }

    static func flacPicture(_ image: [UInt8], type: Int = 3) -> [UInt8] {
        let mime = Array("image/jpeg".utf8)
        return be32(type) + be32(mime.count) + mime + be32(0) + be32(0) + be32(0) + be32(0) + be32(0)
            + be32(image.count) + image
    }

    // Ogg

    static func oggPage(granule: Int, serial: Int = 7, sequence: Int, packets: [[UInt8]]) -> [UInt8] {
        var table: [UInt8] = []
        var payload: [UInt8] = []
        for packet in packets {
            var remaining = packet.count
            while remaining >= 255 { table.append(255); remaining -= 255 }
            table.append(UInt8(remaining))
            payload += packet
        }
        var granuleBytes: [UInt8] = []
        for shift in stride(from: 0, to: 64, by: 8) { granuleBytes.append(UInt8((granule >> shift) & 0xFF)) }
        return Array("OggS".utf8) + [0, 0] + granuleBytes + le32(serial) + le32(sequence) + le32(0)
            + [UInt8(table.count)] + table + payload
    }
}

/// A byte source that records what was asked of it.
final class CountingMusicSource: @unchecked Sendable {
    private let lock = NSLock()
    private let bytes: Data
    private var _reads = 0
    private var _bytesRead = 0
    var failure: Error?

    init(_ bytes: [UInt8]) { self.bytes = Data(bytes) }

    var reads: Int { lock.lock(); defer { lock.unlock() }; return _reads }
    var bytesRead: Int { lock.lock(); defer { lock.unlock() }; return _bytesRead }

    /// Synchronous so the lock is never held across a suspension point.
    private func serve(_ offset: Int64, _ length: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        _reads += 1
        if let failure { throw failure }
        guard offset >= 0, offset < Int64(bytes.count), length > 0 else { return Data() }
        let end = min(bytes.count, Int(offset) + length)
        let chunk = bytes.subdata(in: Int(offset)..<end)
        _bytesRead += chunk.count
        return chunk
    }

    var source: MusicByteSource {
        MusicByteSource(size: Int64(bytes.count)) { [self] offset, length in
            try serve(offset, length)
        }
    }
}

// MARK: - Tests

final class MusicTagReaderTests: XCTestCase {

    private func read(_ bytes: [UInt8]) async throws -> MusicTags {
        try await MusicTagReader.read(MusicByteSource(data: Data(bytes)))
    }

    private func slice(_ bytes: [UInt8], _ range: MusicArtworkRange?) -> [UInt8]? {
        guard let range, range.offset >= 0, Int(range.offset) + range.length <= bytes.count else { return nil }
        return Array(bytes[Int(range.offset)..<(Int(range.offset) + range.length)])
    }

    // MARK: ID3

    func testID3v23ReadsTextNumbersAndCover() async throws {
        let file = MusicFixture.id3(version: 3, frames: [
            ("TIT2", MusicFixture.latin1("Blue in Green")),
            ("TPE1", MusicFixture.utf16("Miles Davis")),
            ("TALB", MusicFixture.latin1("Kind of Blue")),
            ("TPE2", MusicFixture.latin1("Miles Davis Sextet")),
            ("TRCK", MusicFixture.latin1("3/5")),
            ("TPOS", MusicFixture.latin1("1/1")),
            ("TYER", MusicFixture.latin1("1959")),
            ("TCON", MusicFixture.latin1("(8)Jazz")),
            ("APIC", MusicFixture.apic(MusicFixture.image)),
        ]) + MusicFixture.mpegAudio(bytes: 16_000)

        let tags = try await read(file)
        XCTAssertEqual(tags.title, "Blue in Green")
        XCTAssertEqual(tags.artist, "Miles Davis")
        XCTAssertEqual(tags.album, "Kind of Blue")
        XCTAssertEqual(tags.albumArtist, "Miles Davis Sextet")
        XCTAssertEqual(tags.trackNumber, 3)
        XCTAssertEqual(tags.discNumber, 1)
        XCTAssertEqual(tags.year, 1959)
        XCTAssertEqual(tags.genre, "Jazz")
        XCTAssertEqual(slice(file, tags.artwork), MusicFixture.image)
        // 16,000 bytes at 128 kbps is one second.
        XCTAssertEqual(tags.duration ?? 0, 1.0, accuracy: 0.01)
    }

    func testID3v24UsesSyncsafeFrameSizesAndUTF8() async throws {
        let long = String(repeating: "é", count: 100)   // 200 bytes: plain and syncsafe sizes differ
        let file = MusicFixture.id3(version: 4, frames: [
            ("TIT2", MusicFixture.utf8(long)),
            ("TPE1", MusicFixture.utf8("Björk")),
            ("TDRC", MusicFixture.utf8("2001-08-27")),
            ("TCMP", MusicFixture.utf8("1")),
            ("TLEN", MusicFixture.utf8("215000")),
        ]) + MusicFixture.mpegAudio(bytes: 4_000)

        let tags = try await read(file)
        XCTAssertEqual(tags.title, long)
        XCTAssertEqual(tags.artist, "Björk")
        XCTAssertEqual(tags.year, 2001)
        XCTAssertTrue(tags.isCompilation)
        XCTAssertEqual(tags.duration, 215)
    }

    func testID3v22ThreeCharacterFrames() async throws {
        let picture: [UInt8] = [0] + Array("JPG".utf8) + [3, 0] + MusicFixture.image
        let file = MusicFixture.id3(version: 2, frames: [
            ("TT2", MusicFixture.latin1("Old Song")),
            ("TP1", MusicFixture.latin1("Old Artist")),
            ("TAL", MusicFixture.latin1("Old Album")),
            ("TRK", MusicFixture.latin1("7")),
            ("PIC", picture),
        ]) + MusicFixture.mpegAudio(bytes: 2_000)

        let tags = try await read(file)
        XCTAssertEqual(tags.title, "Old Song")
        XCTAssertEqual(tags.artist, "Old Artist")
        XCTAssertEqual(tags.album, "Old Album")
        XCTAssertEqual(tags.trackNumber, 7)
        XCTAssertEqual(slice(file, tags.artwork), MusicFixture.image)
    }

    func testFrontCoverWinsOverOtherPictures() async throws {
        let back: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
        let file = MusicFixture.id3(version: 3, frames: [
            ("APIC", MusicFixture.apic(back, type: 4)),
            ("APIC", MusicFixture.apic(MusicFixture.image, type: 3)),
        ]) + MusicFixture.mpegAudio(bytes: 1_000)
        let tags = try await read(file)
        XCTAssertEqual(slice(file, tags.artwork), MusicFixture.image)
    }

    func testID3v1FillsInWhenThereIsNoV2Tag() async throws {
        let file = MusicFixture.mpegAudio(bytes: 8_000)
            + MusicFixture.id3v1(title: "Trailer Title", artist: "Trailer Artist", album: "Trailer Album",
                                 year: "1994", track: 9)
        let tags = try await read(file)
        XCTAssertEqual(tags.title, "Trailer Title")
        XCTAssertEqual(tags.artist, "Trailer Artist")
        XCTAssertEqual(tags.album, "Trailer Album")
        XCTAssertEqual(tags.year, 1994)
        XCTAssertEqual(tags.trackNumber, 9)
        XCTAssertNotNil(tags.duration)
    }

    func testXingFrameCountGivesVBRDuration() async throws {
        // Header, 32 bytes of side info, then "Xing" with the frames flag.
        var audio: [UInt8] = [0xFF, 0xFB, 0x90, 0x00] + [UInt8](repeating: 0, count: 32)
        audio += Array("Xing".utf8) + MusicFixture.be32(1) + MusicFixture.be32(10_000)
        audio += [UInt8](repeating: 0, count: 2_000)
        let file = MusicFixture.id3(version: 3, frames: [("TIT2", MusicFixture.latin1("VBR"))]) + audio
        let tags = try await read(file)
        // 10,000 frames × 1152 samples at 44.1 kHz.
        XCTAssertEqual(tags.duration ?? 0, 10_000.0 * 1152 / 44_100, accuracy: 0.01)
    }

    func testHugeCoverIsSkippedNotDownloaded() async throws {
        let cover = [UInt8](repeating: 0xAB, count: 3 * 1024 * 1024)
        let file = MusicFixture.id3(version: 3, frames: [
            ("APIC", MusicFixture.apic(cover)),
            ("TIT2", MusicFixture.latin1("After The Cover")),
            ("TPE1", MusicFixture.latin1("Someone")),
            ("TALB", MusicFixture.latin1("Somewhere")),
        ]) + MusicFixture.mpegAudio(bytes: 100_000)

        let counter = CountingMusicSource(file)
        let tags = try await MusicTagReader.read(counter.source)
        XCTAssertEqual(tags.title, "After The Cover")
        XCTAssertEqual(tags.artwork?.length, cover.count)
        XCTAssertLessThanOrEqual(counter.reads, 4, "the 3 MB cover must be stepped over, not read")
        XCTAssertLessThan(counter.bytesRead, 400_000)
    }

    // MARK: MP4

    private func mp4(moovFirst: Bool) -> [UInt8] {
        let ilst = MusicFixture.atom("ilst",
            MusicFixture.ilstItem(MusicFixture.copyright("nam"), dataType: 1, Array("Teardrop".utf8))
            + MusicFixture.ilstItem(MusicFixture.copyright("ART"), dataType: 1, Array("Massive Attack".utf8))
            + MusicFixture.ilstItem(MusicFixture.copyright("alb"), dataType: 1, Array("Mezzanine".utf8))
            + MusicFixture.ilstItem(Array("aART".utf8), dataType: 1, Array("Massive Attack".utf8))
            + MusicFixture.ilstItem(MusicFixture.copyright("day"), dataType: 1, Array("1998-04-20".utf8))
            + MusicFixture.ilstItem(Array("trkn".utf8), dataType: 0, [0, 0, 0, 3, 0, 11, 0, 0])
            + MusicFixture.ilstItem(Array("disk".utf8), dataType: 0, [0, 0, 0, 2, 0, 2])
            + MusicFixture.ilstItem(Array("cpil".utf8), dataType: 21, [1])
            + MusicFixture.ilstItem(Array("covr".utf8), dataType: 13, MusicFixture.image))
        let meta = MusicFixture.atom("meta", MusicFixture.be32(0) + MusicFixture.atom("hdlr", [UInt8](repeating: 0, count: 25)) + ilst)
        let moov = MusicFixture.atom("moov",
            MusicFixture.mvhd(timescale: 1000, duration: 330_000)
            + MusicFixture.atom("trak", [UInt8](repeating: 0, count: 300))
            + MusicFixture.atom("udta", meta))
        let ftyp = MusicFixture.atom("ftyp", Array("M4A ".utf8) + MusicFixture.be32(0))
        let mdat = MusicFixture.atom("mdat", [UInt8](repeating: 0x11, count: 300_000))
        return moovFirst ? ftyp + moov + mdat : ftyp + mdat + moov
    }

    func testMP4ReadsITunesAtoms() async throws {
        let file = mp4(moovFirst: true)
        let tags = try await read(file)
        XCTAssertEqual(tags.title, "Teardrop")
        XCTAssertEqual(tags.artist, "Massive Attack")
        XCTAssertEqual(tags.album, "Mezzanine")
        XCTAssertEqual(tags.albumArtist, "Massive Attack")
        XCTAssertEqual(tags.year, 1998)
        XCTAssertEqual(tags.trackNumber, 3)
        XCTAssertEqual(tags.discNumber, 2)
        XCTAssertTrue(tags.isCompilation)
        XCTAssertEqual(tags.duration, 330)
        XCTAssertEqual(slice(file, tags.artwork), MusicFixture.image)
    }

    func testMP4WithMoovAfterTheAudioSkipsTheAudio() async throws {
        let file = mp4(moovFirst: false)
        let counter = CountingMusicSource(file)
        let tags = try await MusicTagReader.read(counter.source)
        XCTAssertEqual(tags.title, "Teardrop")
        XCTAssertEqual(slice(file, tags.artwork), MusicFixture.image)
        XCTAssertLessThanOrEqual(counter.reads, 3)
        XCTAssertLessThan(counter.bytesRead, 200_000, "the 300 KB of audio must not be fetched")
    }

    // MARK: FLAC

    func testFLACReadsVorbisCommentsPictureAndDuration() async throws {
        let comments = MusicFixture.vorbisComments([
            "TITLE=So What", "artist=Miles Davis", "ALBUM=Kind of Blue", "ALBUMARTIST=Miles Davis",
            "TRACKNUMBER=1/5", "DISCNUMBER=1", "DATE=1959-08-17", "GENRE=Jazz",
        ])
        let file = Array("fLaC".utf8)
            + MusicFixture.flacBlock(0, MusicFixture.streamInfo(sampleRate: 44_100, samples: 441_000))
            + MusicFixture.flacBlock(4, comments)
            + MusicFixture.flacBlock(6, MusicFixture.flacPicture(MusicFixture.image), last: true)
            + [UInt8](repeating: 0x22, count: 50_000)

        let tags = try await read(file)
        XCTAssertEqual(tags.title, "So What")
        XCTAssertEqual(tags.artist, "Miles Davis")
        XCTAssertEqual(tags.album, "Kind of Blue")
        XCTAssertEqual(tags.albumArtist, "Miles Davis")
        XCTAssertEqual(tags.trackNumber, 1)
        XCTAssertEqual(tags.discNumber, 1)
        XCTAssertEqual(tags.year, 1959)
        XCTAssertEqual(tags.genre, "Jazz")
        XCTAssertEqual(tags.duration ?? 0, 10, accuracy: 0.001)
        XCTAssertEqual(slice(file, tags.artwork), MusicFixture.image)
    }

    func testFLACBehindAnID3TagStillParses() async throws {
        let flac = Array("fLaC".utf8)
            + MusicFixture.flacBlock(0, MusicFixture.streamInfo(sampleRate: 48_000, samples: 96_000))
            + MusicFixture.flacBlock(4, MusicFixture.vorbisComments(["TITLE=Inner"]), last: true)
        let file = MusicFixture.id3(version: 3, frames: [
            ("TIT2", MusicFixture.latin1("Outer")), ("TPE1", MusicFixture.latin1("Outer Artist")),
        ]) + flac
        let tags = try await read(file)
        XCTAssertEqual(tags.title, "Inner", "the FLAC's own comments win")
        XCTAssertEqual(tags.artist, "Outer Artist", "the ID3 tag fills what they lack")
        XCTAssertEqual(tags.duration ?? 0, 2, accuracy: 0.001)
    }

    // MARK: Ogg

    func testOggVorbisCommentsAndDuration() async throws {
        let identification: [UInt8] = [1] + Array("vorbis".utf8) + MusicFixture.le32(0) + [2]
            + MusicFixture.le32(44_100) + [UInt8](repeating: 0, count: 14)
        let comments: [UInt8] = [3] + Array("vorbis".utf8)
            + MusicFixture.vorbisComments(["TITLE=Windowlicker", "ARTIST=Aphex Twin", "TRACKNUMBER=2"])
        let file = MusicFixture.oggPage(granule: 0, sequence: 0, packets: [identification])
            + MusicFixture.oggPage(granule: 0, sequence: 1, packets: [comments, [5, 0, 0]])
            + MusicFixture.oggPage(granule: 44_100 * 6, sequence: 2, packets: [[UInt8](repeating: 9, count: 400)])

        let tags = try await read(file)
        XCTAssertEqual(tags.title, "Windowlicker")
        XCTAssertEqual(tags.artist, "Aphex Twin")
        XCTAssertEqual(tags.trackNumber, 2)
        XCTAssertEqual(tags.duration ?? 0, 6, accuracy: 0.001)
    }

    func testOpusTagsWithACommentPacketSpanningPages() async throws {
        let head: [UInt8] = Array("OpusHead".utf8) + [1, 2] + [0x38, 0x01] + MusicFixture.le32(48_000) + [0, 0, 0]
        // A base64 cover makes the comment packet far larger than one page.
        let picture = "METADATA_BLOCK_PICTURE=" + String(repeating: "A", count: 70_000)
        let tagsPacket: [UInt8] = Array("OpusTags".utf8)
            + MusicFixture.vorbisComments(["TITLE=Opus Song", "ALBUM=Opus Album", picture, "ARTIST=After Picture"])
        let firstHalf = Array(tagsPacket.prefix(255 * 200))
        let secondHalf = Array(tagsPacket.dropFirst(255 * 200))
        var continued = MusicFixture.oggPage(granule: 0, sequence: 1, packets: [firstHalf])
        // The builder terminates a packet that is an exact multiple of 255 with
        // a zero-length segment; drop it so the packet continues on the next page.
        let segments = Int(continued[26])
        continued.remove(at: 27 + segments - 1)
        continued[26] = UInt8(segments - 1)
        let file = MusicFixture.oggPage(granule: 0, sequence: 0, packets: [head])
            + continued
            + MusicFixture.oggPage(granule: 0, sequence: 2, packets: [secondHalf])
            + MusicFixture.oggPage(granule: 48_000 * 3 + 312, sequence: 3, packets: [[1, 2, 3]])

        let tags = try await read(file)
        XCTAssertEqual(tags.title, "Opus Song")
        XCTAssertEqual(tags.album, "Opus Album")
        XCTAssertEqual(tags.artist, "After Picture", "an entry after the embedded picture is still read")
        XCTAssertEqual(tags.duration ?? 0, 3, accuracy: 0.001)
    }

    // MARK: Robustness

    func testUntaggedAndUnknownFilesYieldEmptyTags() async throws {
        let wav: [UInt8] = Array("RIFF".utf8) + MusicFixture.le32(1000) + Array("WAVEfmt ".utf8) + [UInt8](repeating: 0, count: 200)
        let wavTags = try await read(wav)
        XCTAssertEqual(wavTags, MusicTags())
        let emptyTags = try await read([])
        XCTAssertEqual(emptyTags, MusicTags())
        let tinyTags = try await read([0x49, 0x44])
        XCTAssertEqual(tinyTags, MusicTags())
    }

    func testTruncatedAndCorruptFilesNeverCrash() async throws {
        let good = MusicFixture.id3(version: 3, frames: [
            ("TIT2", MusicFixture.latin1("Title")), ("APIC", MusicFixture.apic(MusicFixture.image)),
        ]) + MusicFixture.mpegAudio(bytes: 500)
        for cut in stride(from: 1, to: good.count, by: 7) {
            _ = try await read(Array(good.prefix(cut)))
        }
        // A frame claiming to be larger than the tag ends the parse cleanly.
        let kept = MusicFixture.latin1("Kept")
        let body: [UInt8] = Array("TIT2".utf8) + MusicFixture.be32(kept.count) + [0, 0] + kept
            + Array("TALB".utf8) + MusicFixture.be32(0x7FFF_FFFF) + [0, 0] + MusicFixture.latin1("Lost")
        let lying: [UInt8] = Array("ID3".utf8) + [3, 0, 0] + MusicFixture.syncsafe(body.count) + body
        let lyingTags = try await read(lying)
        XCTAssertEqual(lyingTags.title, "Kept")

        // An MP4 whose atom sizes are zero or absurd must not loop.
        let ftyp = MusicFixture.atom("ftyp", Array("M4A ".utf8))
        let brokenTags = try await read(ftyp + MusicFixture.be32(4) + Array("moov".utf8) + [UInt8](repeating: 0xFF, count: 64))
        XCTAssertEqual(brokenTags, MusicTags())
        // A FLAC whose blocks never end stops at the end of the file.
        let endless = Array("fLaC".utf8) + [UInt8](repeating: 0x01, count: 4_000)
        _ = try await read(endless)
    }

    func testTransportErrorsAreThrownNotSwallowed() async {
        let counter = CountingMusicSource(MusicFixture.mpegAudio(bytes: 4_000))
        counter.failure = URLError(.notConnectedToInternet)
        do {
            _ = try await MusicTagReader.read(counter.source)
            XCTFail("a failed read must not look like an untagged file")
        } catch {
            XCTAssertTrue(error is URLError)
        }
    }

    func testValueHelpers() {
        XCTAssertEqual(MusicTagReader.leadingNumber("03/12"), 3)
        XCTAssertEqual(MusicTagReader.leadingNumber("7 of 9"), 7)
        XCTAssertNil(MusicTagReader.leadingNumber("0"))
        XCTAssertNil(MusicTagReader.leadingNumber("A1"))
        XCTAssertEqual(MusicTagReader.year("May 2019"), 2019)
        XCTAssertEqual(MusicTagReader.year("2019-05-01T10:00"), 2019)
        XCTAssertNil(MusicTagReader.year("19"))
        XCTAssertNil(MusicTagReader.ID3.genre("(13)"))
        XCTAssertEqual(MusicTagReader.ID3.genre("(13)Pop"), "Pop")
        XCTAssertEqual(MusicTagReader.ID3.removeUnsynchronisation([0xFF, 0x00, 0xE0, 0x01]), [0xFF, 0xE0, 0x01])
    }
}
