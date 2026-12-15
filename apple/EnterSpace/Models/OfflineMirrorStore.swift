//
//  OfflineMirrorStore.swift
//  Enter Space
//
//  Encrypted local mirror container for one offline pin.
//
//  Layout (one directory per pin):
//    <base>/<pin-uuid>/index.sqlite      — EncryptedSQLiteStore index
//    <base>/<pin-uuid>/blobs/<hash>.esblob — encrypted file contents
//
//  Index schema:
//    files(path_hash TEXT PRIMARY KEY, payload BLOB, blob_bytes INTEGER)
//      path_hash  — SHA-256(relative path) hex. Plaintext-opaque key
//                   column (EncryptedSQLiteStore guidance: hash the
//                   natural key when it must be indexed).
//      payload    — AES-GCM({relPath, size, modTime, mimeType}) sealed
//                   under the store DEK.
//      blob_bytes — encrypted blob size on disk, for fast accounting.
//
//  Blob format ("ESMIRR01"): 8-byte magic, then repeated chunks of
//    [UInt32 big-endian sealed-length][AES-GCM combined chunk]
//  Each chunk seals up to 4 MiB of plaintext under the store DEK, so
//  arbitrarily large files stream through bounded memory in both
//  directions and NO plaintext byte of a mirrored file ever rests on
//  disk. The DEK is wrapped under the rotating-password KEK exactly
//  like BandwidthStore — password rotation re-wraps one meta row, never
//  the blobs.
//

import Foundation
import CryptoKit
import SQLite3

/// One mirrored file as recorded in the encrypted index.
struct OfflineMirrorEntry: Codable, Equatable {
    /// Path relative to the pin root ("Reports/2026/q1.pdf").
    let relPath: String
    /// Logical (plaintext) size in bytes, as reported by the remote.
    let size: Int64
    /// Remote modtime string exactly as rclone reported it (ISO 8601).
    let modTime: String
    let mimeType: String
}

enum OfflineMirrorError: Error, LocalizedError {
    case encryptFailed
    case decryptFailed
    case corruptBlob(String)
    case missingFile(String)

    var errorDescription: String? {
        switch self {
        case .encryptFailed: return "Could not encrypt mirrored data."
        case .decryptFailed: return "Could not decrypt mirrored data."
        case .corruptBlob(let p): return "Mirror blob is corrupt for \(p)."
        case .missingFile(let p): return "No offline copy stored for \(p)."
        }
    }
}

final class OfflineMirrorStore: @unchecked Sendable {

    static let blobMagic = Data("ESMIRR01".utf8)
    static let chunkSize = 4 * 1024 * 1024 // 4 MiB plaintext per sealed chunk

    static let indexSchema = """
    CREATE TABLE IF NOT EXISTS files (
        path_hash TEXT PRIMARY KEY,
        payload BLOB NOT NULL,
        blob_bytes INTEGER NOT NULL DEFAULT 0
    );
    """

    let pinId: UUID
    let directory: URL
    private let blobsDirectory: URL
    private let store: EncryptedSQLiteStore
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Open (or create) the mirror container for `pinId` under `base`.
    ///
    /// `readOnly` is for a process that does not own the mirror (the Files
    /// extension): nothing is created or written, and an absent mirror throws.
    init(pinId: UUID, base: URL, kekSource: EncryptedSQLiteKEKSource, readOnly: Bool = false) throws {
        self.pinId = pinId
        self.directory = base.appendingPathComponent(pinId.uuidString, isDirectory: true)
        self.blobsDirectory = directory.appendingPathComponent("blobs", isDirectory: true)
        if !readOnly {
            try FileManager.default.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)
        }
        self.store = try EncryptedSQLiteStore(
            at: directory.appendingPathComponent("index.sqlite"),
            schema: Self.indexSchema,
            kekSource: kekSource,
            readOnly: readOnly
        )
    }

    // MARK: - Hash helper

    static func pathHash(_ relPath: String) -> String {
        SHA256.hash(data: Data(relPath.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func blobURL(forHash hash: String) -> URL {
        blobsDirectory.appendingPathComponent("\(hash).esblob")
    }

    // MARK: - Index reads

    func entries() -> [OfflineMirrorEntry] {
        lock.lock()
        defer { lock.unlock() }
        var out: [OfflineMirrorEntry] = []
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM files", &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blobPtr = sqlite3_column_blob(stmt, 0) else { continue }
            let n = Int(sqlite3_column_bytes(stmt, 0))
            let sealed = Data(bytes: blobPtr, count: n)
            guard let plain = store.decrypt(sealed),
                  let entry = try? decoder.decode(OfflineMirrorEntry.self, from: plain) else { continue }
            out.append(entry)
        }
        return out
    }

    /// Visit every index entry without holding them all: one row is decrypted,
    /// handed to `body` and dropped. The Files extension lists a folder of a
    /// large mirror this way inside its memory ceiling (`entries()` on a
    /// 50,000-file pin is megabytes it does not have). Return false to stop.
    func forEachEntry(_ body: (OfflineMirrorEntry) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM files", &stmt) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let keepGoing: Bool = autoreleasepool {
                guard let blobPtr = sqlite3_column_blob(stmt, 0) else { return true }
                let n = Int(sqlite3_column_bytes(stmt, 0))
                let sealed = Data(bytes: blobPtr, count: n)
                guard let plain = store.decrypt(sealed),
                      let entry = try? decoder.decode(OfflineMirrorEntry.self, from: plain) else { return true }
                return body(entry)
            }
            if !keepGoing { break }
        }
    }

    func entry(forRelPath relPath: String) -> OfflineMirrorEntry? {
        lock.lock()
        defer { lock.unlock() }
        return lockedEntry(forRelPath: relPath)
    }

    private func lockedEntry(forRelPath relPath: String) -> OfflineMirrorEntry? {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM files WHERE path_hash = ?", &stmt) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, Self.pathHash(relPath), -1, ENC_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let blobPtr = sqlite3_column_blob(stmt, 0) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, 0))
        let sealed = Data(bytes: blobPtr, count: n)
        guard let plain = store.decrypt(sealed) else { return nil }
        return try? decoder.decode(OfflineMirrorEntry.self, from: plain)
    }

    /// Actual encrypted bytes resting on disk for this mirror (sum of
    /// blob_bytes). This is the honest "storage used" number for the UI.
    func encryptedBytesOnDisk() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("SELECT COALESCE(SUM(blob_bytes), 0) FROM files", &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    func fileCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("SELECT COUNT(*) FROM files", &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    // MARK: - Writing (streaming, encrypt-as-it-arrives)

    /// Incremental writer: feed plaintext with `append`, then `finish`
    /// to commit the index row. On any failure call `abort` — the
    /// partial blob is deleted and the index is untouched, so a crashed
    /// download can never leave a half-file marked as mirrored (and the
    /// partial bytes that did land were already ciphertext).
    final class Writer {
        private let mirror: OfflineMirrorStore
        private let entry: OfflineMirrorEntry
        private let hash: String
        private let tempURL: URL
        private var handle: FileHandle?
        private var pending = Data()
        private var sealedBytes: Int64 = 0
        /// Raw bytes queued for disk, flushed in page-aligned blocks so the
        /// F_NOCACHE descriptor actually bypasses the cache (uncached I/O falls
        /// back to the buffer cache on unaligned offsets/lengths).
        private var outBuffer = Data()
        /// Filesystem-block alignment for uncached writes (16 KiB ≥ the 4 KiB
        /// block size and a clean multiple of it).
        private static let writeAlignment = 16 * 1024
        /// Flush the queue once it reaches this size (keeps the in-memory buffer
        /// bounded while writing in big aligned runs).
        private static let flushThreshold = 4 * 1024 * 1024
        /// Page-aligned bounce buffer for the actual write(2) calls. Darwin's
        /// F_NOCACHE only bypasses the cache when the offset, length, AND source
        /// memory buffer are all block-aligned — Data's backing store isn't, so
        /// we copy each aligned run through this aligned buffer before writing.
        private static let scratchSize = 1024 * 1024 // 1 MiB (multiple of alignment)
        private var scratch: UnsafeMutableRawPointer?

        fileprivate init(mirror: OfflineMirrorStore, entry: OfflineMirrorEntry) throws {
            self.mirror = mirror
            self.entry = entry
            self.hash = OfflineMirrorStore.pathHash(entry.relPath)
            self.tempURL = mirror.blobsDirectory.appendingPathComponent("\(hash).esblob.partial")
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tempURL)
            // CRITICAL for large files: bypass the unified buffer cache. Writing
            // a multi-GB blob through the cache piles up file pages that count
            // toward the process's jetsam footprint and grew memory 1:1 with
            // bytes written, OOM-killing the app on a 3.3 GB file. F_NOCACHE only
            // takes effect for block-aligned I/O, so all writes are routed through
            // `outBuffer` and flushed in 16 KiB-aligned runs (see flushAligned).
            _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
            self.handle = handle
            self.scratch = UnsafeMutableRawPointer.allocate(
                byteCount: Self.scratchSize, alignment: Self.writeAlignment)
            outBuffer.append(OfflineMirrorStore.blobMagic)
            sealedBytes = Int64(OfflineMirrorStore.blobMagic.count)
        }

        deinit { scratch?.deallocate() }

        func append(_ data: Data) throws {
            pending.append(data)
            while pending.count >= OfflineMirrorStore.chunkSize {
                let chunk = pending.prefix(OfflineMirrorStore.chunkSize)
                pending.removeFirst(OfflineMirrorStore.chunkSize)
                try writeSealedChunk(Data(chunk))
            }
        }

        private func writeSealedChunk(_ plaintext: Data) throws {
            guard let sealed = mirror.store.encrypt(plaintext) else {
                throw OfflineMirrorError.encryptFailed
            }
            var lengthBE = UInt32(sealed.count).bigEndian
            let header = withUnsafeBytes(of: &lengthBE) { Data($0) }
            outBuffer.append(header)
            outBuffer.append(sealed)
            sealedBytes += Int64(header.count + sealed.count)
            try flushAligned(force: false)
        }

        /// Write queued bytes to disk in block-aligned runs through the aligned
        /// scratch buffer, so the F_NOCACHE descriptor performs truly uncached
        /// I/O (no page-cache pileup → no jetsam-footprint ramp). The
        /// sub-alignment tail is retained for the next flush; on `force` (finish)
        /// the whole remainder is written (one small possibly-unaligned write).
        private func flushAligned(force: Bool) throws {
            guard let handle, let scratch else { throw OfflineMirrorError.encryptFailed }
            let fd = handle.fileDescriptor

            if !force {
                guard outBuffer.count >= Self.flushThreshold else { return }
            }
            // Drain in aligned scratch-sized blocks. On force, the final
            // sub-aligned remainder is written too.
            while true {
                let alignedAvail = (outBuffer.count / Self.writeAlignment) * Self.writeAlignment
                let n = min(Self.scratchSize, alignedAvail)
                if n == 0 { break }
                try writeBlock(fd: fd, scratch: scratch, count: n)
            }
            if force && !outBuffer.isEmpty {
                // Final tail (< one block): write straight from Data. It's a
                // single page at most, so cache impact is negligible. Seek to the
                // end first since the raw write(2) calls advanced the fd offset.
                _ = try? handle.seekToEnd()
                try handle.write(contentsOf: outBuffer)
                outBuffer.removeAll(keepingCapacity: false)
            }
        }

        /// Copy `count` bytes from the front of `outBuffer` into the aligned
        /// scratch buffer and write them, then drop them from `outBuffer`.
        private func writeBlock(fd: Int32, scratch: UnsafeMutableRawPointer, count: Int) throws {
            outBuffer.prefix(count).withUnsafeBytes { src in
                if let base = src.baseAddress { scratch.copyMemory(from: base, byteCount: count) }
            }
            var off = 0
            while off < count {
                let w = write(fd, scratch.advanced(by: off), count - off)
                if w <= 0 { throw OfflineMirrorError.encryptFailed }
                off += w
            }
            outBuffer.removeFirst(count)
        }

        func finish() throws {
            // Flush the tail. Zero-byte files get one empty sealed chunk
            // so the blob still authenticates on read.
            if !pending.isEmpty || sealedBytes == Int64(OfflineMirrorStore.blobMagic.count) {
                try writeSealedChunk(pending)
                pending.removeAll()
            }
            try flushAligned(force: true)
            try handle?.close()
            handle = nil
            let finalURL = mirror.blobURL(forHash: hash)
            let fm = FileManager.default
            if fm.fileExists(atPath: finalURL.path) {
                try fm.removeItem(at: finalURL)
            }
            try fm.moveItem(at: tempURL, to: finalURL)
            try mirror.commitIndexRow(entry: entry, hash: hash, blobBytes: sealedBytes)
        }

        func abort() {
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    func makeWriter(for entry: OfflineMirrorEntry) throws -> Writer {
        try Writer(mirror: self, entry: entry)
    }

    /// Convenience for small payloads and tests: store `data` for
    /// `entry` in one call.
    func storeFile(_ entry: OfflineMirrorEntry, data: Data) throws {
        let writer = try makeWriter(for: entry)
        do {
            try writer.append(data)
            try writer.finish()
        } catch {
            writer.abort()
            throw error
        }
    }

    private func commitIndexRow(entry: OfflineMirrorEntry, hash: String, blobBytes: Int64) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let plain = try? encoder.encode(entry),
              let sealed = store.encrypt(plain) else { throw OfflineMirrorError.encryptFailed }
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO files(path_hash, payload, blob_bytes) VALUES (?, ?, ?)", &stmt) == SQLITE_OK else { throw OfflineMirrorError.encryptFailed }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, hash, -1, ENC_SQLITE_TRANSIENT)
        _ = sealed.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
        }
        sqlite3_bind_int64(stmt, 3, blobBytes)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw OfflineMirrorError.encryptFailed }
    }

    // MARK: - Reading

    // NOTE: deliberately NO whole-file-into-Data convenience here. Reads go
    // through `streamDecrypted` (bounded memory) or `decryptToTemporaryFile`;
    // an accumulate-into-one-Data helper is a multi-GB landmine if wired into
    // a production path. Tests keep a local equivalent in OfflinePinTests.

    /// Decrypt a mirrored file to a plaintext temp file for preview /
    /// open-in. The caller owns the returned URL and deletes it when the
    /// preview closes — identical lifecycle to the QuickLook temp files
    /// the online preview path already writes.
    func decryptToTemporaryFile(relPath: String, suggestedName: String? = nil) throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("es-offline-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = suggestedName ?? (relPath as NSString).lastPathComponent
        let target = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: target.path, contents: nil)
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        do {
            try streamDecrypted(relPath: relPath) { try handle.write(contentsOf: $0) }
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        return target
    }

    /// Stream-decrypt blob chunks for `relPath`, invoking `consumer`
    /// with each plaintext chunk in order. Bounded memory.
    func streamDecrypted(relPath: String, consumer: (Data) throws -> Void) throws {
        let hash = Self.pathHash(relPath)
        let url = blobURL(forHash: hash)
        guard entry(forRelPath: relPath) != nil,
              FileManager.default.fileExists(atPath: url.path) else {
            throw OfflineMirrorError.missingFile(relPath)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        guard let magic = try handle.read(upToCount: Self.blobMagic.count),
              magic == Self.blobMagic else {
            throw OfflineMirrorError.corruptBlob(relPath)
        }
        // Each iteration inside autoreleasepool: FileHandle.read(upToCount:) hands back
        // autorelease-backed Data, and this loop runs synchronously off-main (cooperative pool)
        // where nothing drains between reads — so without the pool, EVERY sealed chunk plus its
        // decrypted copy stays live until the whole file finishes. On a multi-GB original that is
        // the file's full size in transient RAM; jetsam kills it on iOS, but macOS just grows (the
        // 42 GB Watch-optimize run). The mirror DOWNLOAD loop already drains per chunk — this is
        // the same fix on the decrypt side.
        while true {
            let done = try autoreleasepool {
                guard let header = try handle.read(upToCount: 4), !header.isEmpty else { return true }
                guard header.count == 4 else { throw OfflineMirrorError.corruptBlob(relPath) }
                let sealedLength = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.bigEndian
                // Sanity bound: a sealed chunk is plaintext + 28 bytes of
                // nonce/tag. Anything past chunkSize + 1 KiB is corruption.
                guard sealedLength > 0, Int(sealedLength) <= Self.chunkSize + 1024 else {
                    throw OfflineMirrorError.corruptBlob(relPath)
                }
                // The sealed chunk is mapped, not read: a read copies up to 4 MiB
                // onto the heap next to the 4 MiB of plaintext it decrypts to,
                // and the Files extension lives under a 21 MB ceiling on iOS.
                // Mapped file pages are clean and do not count against it.
                let offset = try handle.offset()
                let sealed: Data
                if let mapped = Self.mapChunk(fd: handle.fileDescriptor, offset: offset, length: Int(sealedLength)) {
                    sealed = mapped
                    try handle.seek(toOffset: offset + UInt64(sealedLength))
                } else {
                    guard let read = try handle.read(upToCount: Int(sealedLength)) else {
                        throw OfflineMirrorError.corruptBlob(relPath)
                    }
                    sealed = read
                }
                guard sealed.count == Int(sealedLength),
                      let plain = store.decrypt(sealed) else {
                    throw OfflineMirrorError.corruptBlob(relPath)
                }
                try consumer(plain)
                return false
            }
            if done { break }
        }
    }

    /// `length` bytes of the file at `offset`, mapped read-only (unmapped when
    /// the Data is released). nil when the range runs past the end of the file
    /// or the mapping fails; the caller then reads instead.
    static func mapChunk(fd: Int32, offset: UInt64, length: Int) -> Data? {
        guard length > 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, offset + UInt64(length) <= UInt64(info.st_size) else { return nil }
        let pageSize = UInt64(sysconf(_SC_PAGESIZE))
        let aligned = offset - (offset % pageSize)
        let lead = Int(offset - aligned)
        let mapLength = lead + length
        guard let base = mmap(nil, mapLength, PROT_READ, MAP_PRIVATE, fd, off_t(aligned)), base != MAP_FAILED else {
            return nil
        }
        return Data(bytesNoCopy: base.advanced(by: lead), count: length,
                    deallocator: .custom { _, _ in munmap(base, mapLength) })
    }

    // MARK: - Removal / purge

    func removeFile(relPath: String) {
        let hash = Self.pathHash(relPath)
        lock.lock()
        var stmt: OpaquePointer?
        if store.prepare("DELETE FROM files WHERE path_hash = ?", &stmt) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, hash, -1, ENC_SQLITE_TRANSIENT)
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        lock.unlock()
        try? FileManager.default.removeItem(at: blobURL(forHash: hash))
    }

    /// Unpin teardown: close the index and delete the entire per-pin
    /// directory (index, blobs, partials). Irreversible by design.
    func purge() {
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }

    func close() {
        store.close()
    }
}
