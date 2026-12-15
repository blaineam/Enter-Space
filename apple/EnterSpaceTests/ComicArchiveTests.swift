//
//  ComicArchiveTests.swift
//  EnterSpaceTests
//
//  CBZ/CBT parsing runs on files downloaded from arbitrary remotes, and
//  `CBZArchive.extractAll` unpacks File Request uploads from strangers. The
//  failure modes that matter: pages out of order (page10 before page2), a
//  malformed archive crashing the app instead of throwing, a zip-slip entry
//  writing outside the destination, and encrypted page caches leaking
//  plaintext to disk. Fixtures are synthesized in-test (no binary blobs).
//

import XCTest
import Compression
import CryptoKit
@testable import EnterSpace

// MARK: - Minimal archive writers

private struct ZipBuilder {
    struct Item { let name: String; let data: Data; let method: UInt16 }
    var items: [Item] = []

    mutating func add(_ name: String, _ data: Data, deflate: Bool = false, method: UInt16? = nil) {
        if deflate {
            items.append(Item(name: name, data: Self.deflate(data), method: 8))
            rawSizes[name] = data.count
        } else {
            items.append(Item(name: name, data: data, method: method ?? 0))
            rawSizes[name] = data.count
        }
    }
    private var rawSizes: [String: Int] = [:]

    static func deflate(_ data: Data) -> Data {
        var out = Data(count: data.count + 1024)
        let n = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                compression_encode_buffer(o.bindMemory(to: UInt8.self).baseAddress!, o.count,
                                          i.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        return out.prefix(n)
    }

    private func le16(_ v: Int) -> Data { Data([UInt8(v & 0xff), UInt8((v >> 8) & 0xff)]) }
    private func le32(_ v: Int) -> Data { Data((0..<4).map { UInt8((v >> (8 * $0)) & 0xff) }) }

    func build() -> Data {
        var out = Data()
        var central = Data()
        for item in items {
            let offset = out.count
            let name = Data(item.name.utf8)
            let raw = rawSizes[item.name] ?? item.data.count
            var lh = Data([0x50, 0x4b, 0x03, 0x04])
            lh += le16(20) + le16(0) + le16(Int(item.method)) + le16(0) + le16(0)
            lh += le32(0) + le32(item.data.count) + le32(raw) + le16(name.count) + le16(0)
            out += lh + name + item.data

            var cd = Data([0x50, 0x4b, 0x01, 0x02])
            cd += le16(20) + le16(20) + le16(0) + le16(Int(item.method)) + le16(0) + le16(0)
            cd += le32(0) + le32(item.data.count) + le32(raw)
            cd += le16(name.count) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset)
            central += cd + name
        }
        let cdOffset = out.count
        out += central
        var eocd = Data([0x50, 0x4b, 0x05, 0x06])
        eocd += le16(0) + le16(0) + le16(items.count) + le16(items.count)
        eocd += le32(central.count) + le32(cdOffset) + le16(0)
        return out + eocd
    }
}

private func tarArchive(_ entries: [(name: String, data: Data, type: UInt8)]) -> Data {
    var out = Data()
    for e in entries {
        var header = Data(count: 512)
        let name = Array(e.name.utf8.prefix(100))
        header.replaceSubrange(0..<name.count, with: name)
        let size = Array(String(format: "%011o", e.data.count).utf8) + [0]
        header.replaceSubrange(124..<136, with: size)
        header[156] = e.type
        let magic = Array("ustar\0".utf8)
        header.replaceSubrange(257..<263, with: magic)
        out += header + e.data
        let pad = (512 - e.data.count % 512) % 512
        out += Data(count: pad)
    }
    return out + Data(count: 1024)
}

final class ComicArchiveTests: XCTestCase {

    private var dir: URL!
    private var cleanup: [URL] = []

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("comic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
        for u in cleanup { try? FileManager.default.removeItem(at: u) }
    }

    private func write(_ data: Data, _ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func page(_ n: Int) -> Data { Data("PAGE-\(n)-".utf8) + Data(repeating: UInt8(n & 0xff), count: 300) }

    // MARK: - CBZ

    func testCBZPagesAreNaturallySortedFilteredAndByteExact() throws {
        var zip = ZipBuilder()
        zip.add("page10.jpg", page(10))
        zip.add("page2.JPG", page(2), deflate: true)
        zip.add("page1.png", page(1))
        zip.add("ComicInfo.xml", Data("<x/>".utf8))
        zip.add("__MACOSX/._page1.png", Data([0]))
        zip.add("._page3.jpg", Data([0]))
        zip.add("folder/", Data())
        let url = try write(zip.build(), "book.cbz")

        let (folder, pages) = try CBZArchive.extract(zipURL: url)
        cleanup.append(folder)
        XCTAssertEqual(pages, ["page1.png", "page2.JPG", "page10.jpg"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("page2.JPG")), page(2),
                       "deflated page must inflate byte-exact")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("page10.jpg")), page(10))
    }

    func testCBZChapterFoldersOrderByNumberAndAreFlattened() throws {
        var zip = ZipBuilder()
        zip.add("Ch10/001.jpg", page(3))
        zip.add("Ch2/001.jpg", page(2))
        zip.add("Ch1/002.jpg", page(1))
        let (folder, pages) = try CBZArchive.extract(zipURL: try write(zip.build(), "ch.cbz"))
        cleanup.append(folder)
        XCTAssertEqual(pages, ["Ch1__002.jpg", "Ch2__001.jpg", "Ch10__001.jpg"])
        XCTAssertTrue(pages.allSatisfy { !$0.contains("/") })
    }

    func testCBZEncryptedPagesAreCiphertextOnDisk() throws {
        var zip = ZipBuilder()
        zip.add("p1.jpg", page(1))
        let key = SymmetricKey(size: .bits256)
        let (folder, pages) = try CBZArchive.extract(zipURL: try write(zip.build(), "enc.cbz"), encryptionKey: key)
        cleanup.append(folder)
        let onDisk = try Data(contentsOf: folder.appendingPathComponent(pages[0]))
        XCTAssertNil(onDisk.range(of: Data("PAGE-1-".utf8)), "plaintext must never hit disk")
        XCTAssertEqual(try AES.GCM.open(AES.GCM.SealedBox(combined: onDisk), using: key), page(1))
    }

    func testCBZMalformedInputsThrowInsteadOfCrashing() throws {
        XCTAssertThrowsError(try CBZArchive.extract(zipURL: dir.appendingPathComponent("missing.cbz")))
        XCTAssertThrowsError(try CBZArchive.extract(zipURL: try write(Data(repeating: 7, count: 4096), "noise.cbz")))
        XCTAssertThrowsError(try CBZArchive.extract(zipURL: try write(Data([0x50, 0x4b]), "tiny.cbz")))

        var zip = ZipBuilder()
        zip.add("p1.jpg", page(1))
        zip.add("p2.jpg", page(2))
        let full = zip.build()
        // Chop the middle out: central directory survives but data offsets lie.
        var truncated = full.prefix(40) + full.suffix(full.count - 400)
        XCTAssertThrowsError(try CBZArchive.extract(zipURL: try write(Data(truncated), "trunc.cbz")))
        truncated = full.prefix(full.count - 10)
        XCTAssertThrowsError(try CBZArchive.extract(zipURL: try write(Data(truncated), "cut.cbz")))
    }

    func testCBZUnsupportedCompressionSkipsPageButKeepsOthers() throws {
        var zip = ZipBuilder()
        zip.add("p1.jpg", page(1), method: 99)
        zip.add("p2.jpg", page(2))
        let (folder, pages) = try CBZArchive.extract(zipURL: try write(zip.build(), "mixed.cbz"))
        cleanup.append(folder)
        XCTAssertEqual(pages, ["p2.jpg"])

        var only = ZipBuilder()
        only.add("p1.jpg", page(1), method: 12) // bzip2
        XCTAssertThrowsError(try CBZArchive.extract(zipURL: try write(only.build(), "bz.cbz"))) { err in
            guard case CBZArchive.CBZError.noPagesFound = err else { return XCTFail("\(err)") }
        }
    }

    // MARK: - extractAll (File Requests receiver)

    func testExtractAllBlocksZipSlipAndKeepsStructure() throws {
        var zip = ZipBuilder()
        zip.add("docs/report.pdf", Data("pdf".utf8))
        zip.add("../escape.txt", Data("evil".utf8))
        zip.add("/etc/abs.txt", Data("evil".utf8))
        zip.add("a/../../b.txt", Data("evil".utf8))
        zip.add("__MACOSX/docs/._report.pdf", Data([0]))
        zip.add("notes.txt", Data("hi".utf8), deflate: true)
        let dest = dir.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)

        let written = try CBZArchive.extractAll(zipURL: try write(zip.build(), "upload.zip"), into: dest)

        XCTAssertEqual(Set(written), ["docs/report.pdf", "notes.txt"])
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("notes.txt"), encoding: .utf8), "hi")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escape.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("b.txt").path))
    }

    // MARK: - CBT

    func testCBTOrdersPagesSkipsNonRegularAndJunk() throws {
        let tar = tarArchive([
            ("vol/page10.jpg", page(10), 0x30),
            ("vol/page9.jpg", page(9), 0x30),
            ("vol/", Data(), 0x35),                 // directory
            ("vol/link.jpg", Data(), 0x32),         // symlink — never extracted
            ("vol/._page9.jpg", Data([1]), 0x30),
            ("readme.txt", Data("x".utf8), 0x30),
            ("PaxHeader/page1.jpg", Data([1]), 0x30),
        ])
        let (folder, pages) = try CBTArchive.extract(tarURL: try write(tar, "book.cbt"))
        cleanup.append(folder)
        XCTAssertEqual(pages, ["vol__page9.jpg", "vol__page10.jpg"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("vol__page10.jpg")), page(10))
    }

    func testCBTGNULongNameIsHonoured() throws {
        let long = String(repeating: "chapter-", count: 20) + "/p1.jpg" // > 100 bytes
        let tar = tarArchive([
            ("././@LongLink", Data(long.utf8) + Data([0]), 0x4C),
            ("truncated-name", page(1), 0x30),
        ])
        let (folder, pages) = try CBTArchive.extract(tarURL: try write(tar, "long.cbt"))
        cleanup.append(folder)
        XCTAssertEqual(pages, [long.replacingOccurrences(of: "/", with: "__")])
    }

    func testCBTTruncatedAndEmptyArchivesThrow() throws {
        let tar = tarArchive([("p1.jpg", page(1), 0x30)])
        XCTAssertThrowsError(try CBTArchive.extract(tarURL: try write(tar.prefix(600), "cut.cbt")))
        XCTAssertThrowsError(try CBTArchive.extract(tarURL: try write(Data(count: 2048), "zeros.cbt")))
        XCTAssertThrowsError(try CBTArchive.extract(tarURL: dir.appendingPathComponent("nope.cbt")))
    }
}
