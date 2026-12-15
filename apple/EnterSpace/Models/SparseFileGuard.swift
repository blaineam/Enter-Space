//
//  SparseFileGuard.swift
//  Enter Space
//
//  Catches files that would transfer far more bytes than they actually contain.
//
//  2026-08-14: a home backup carried Docker Desktop's `Docker.raw` at 3.6 TiB. The file held
//  4.5 GiB. It is a sparse disk image sized to the whole volume at creation, so ~99.9% of it is
//  holes — and a hole reads back as zeros, which means it transfers as zeros. Every layer that
//  asked the filesystem how big the file was got told 3.6 TiB, and every layer was right.
//
//  `DefaultSyncExcludes.virtualMachineDisks` name-excludes the known offenders. This file exists
//  because that list can only ever cover the ones we thought of: sparse files are a filesystem
//  feature, not a Docker feature, and anything can make one. Disk images, database files
//  preallocated to a maximum, CI scratch volumes, `mkfile -n`, a torrent client preallocating a
//  download — all produce a file whose reported size is a promise rather than a measurement.
//
//  So this catches them by MEASURING instead of by name, and reports what it found rather than
//  silently dropping it. See `SyncPreScanResult.sparseFileHits`.
//

import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// Decides whether a file is sparse enough that copying it would move mostly nothing.
///
/// Pure arithmetic, deliberately — the thresholds are the whole design, and they need to be
/// testable without a filesystem. `measure(url:)` is the only part that touches disk.
enum SparseFileGuard {

    // MARK: - Thresholds
    //
    // Two absolute floors and one ratio. All three must trip.
    //
    // The ratio alone is not safe. A ratio test on its own misfires on small files, where a few
    // blocks of overhead swamp the comparison, and it cannot tell a sparse file from a compressed
    // one — both report less allocated than their logical size. So:
    //
    //   - `minimumApparentBytes` keeps small files out entirely. Below a gigabyte the worst case
    //     is a gigabyte, which is not worth the risk of skipping something real.
    //   - `minimumUnwrittenBytes` is the number that actually matters: the bytes we would move for
    //     nothing. A file can be 99% holes and still be irrelevant if it is 4 MB.
    //   - `maximumAllocatedFraction` keeps ordinary large files out. A 100 GB video allocates
    //     ~100 GB and never trips this.
    //
    // Compression is excluded before any of them apply — see `Measurement.isCompressed`.

    /// A file must claim at least this much before it is considered at all. 1 GiB.
    static let minimumApparentBytes: Int64 = 1 << 30

    /// The apparent-minus-allocated gap must be at least this big. 1 GiB.
    ///
    /// This is the real subject of the check: bytes that would cross the network as zeros.
    static let minimumUnwrittenBytes: Int64 = 1 << 30

    /// At most this fraction of the file may actually be on disk. 25%.
    ///
    /// Generous on purpose. `Docker.raw` sat at 0.12%; anything near the boundary is ambiguous
    /// enough that skipping it would be a guess.
    static let maximumAllocatedFraction: Double = 0.25

    // MARK: - Measurement

    /// What the filesystem says about one file's size, and what it actually costs.
    struct Measurement: Equatable {
        /// Logical size — what `ls`, `ncdu`, rclone and every size estimate report.
        var apparentBytes: Int64
        /// Bytes actually allocated on disk.
        var allocatedBytes: Int64
        /// APFS transparent compression (`UF_COMPRESSED`).
        ///
        /// Compressed files also allocate less than their logical size, so without this flag a
        /// well-compressed archive looks exactly like a sparse image and would be skipped. It is
        /// checked first and unconditionally: a compressed file is entirely real data.
        var isCompressed: Bool = false

        /// Bytes that would be read as zeros and transferred for nothing.
        var unwrittenBytes: Int64 { max(0, apparentBytes - allocatedBytes) }

        /// How much of the claimed size is really there, 0...1. Zero-size files count as fully
        /// allocated so they can never trip the ratio.
        var allocatedFraction: Double {
            guard apparentBytes > 0 else { return 1 }
            return Double(allocatedBytes) / Double(apparentBytes)
        }
    }

    /// A file the guard decided to skip, kept so the run can say what it did and why.
    struct Hit: Equatable {
        var relativePath: String
        var measurement: Measurement
    }

    // MARK: - The decision

    /// Would copying this file move overwhelmingly more bytes than it contains?
    static func isWastefullySparse(_ m: Measurement) -> Bool {
        // Real data that merely stores small. Never a candidate.
        guard !m.isCompressed else { return false }
        // A negative or zero gap means it is fully allocated (or over-allocated, which APFS clones
        // and preallocation both do).
        guard m.apparentBytes >= minimumApparentBytes else { return false }
        guard m.unwrittenBytes >= minimumUnwrittenBytes else { return false }
        return m.allocatedFraction <= maximumAllocatedFraction
    }

    /// Cheap first pass, from sizes the directory walk already prefetched in bulk.
    ///
    /// Deliberately ignores compression, because the flag it would need is not available from
    /// `URLResourceValues` and fetching it means a syscall per file. On a home folder that is
    /// millions of syscalls to catch a handful of files. So this runs on the prefetched numbers,
    /// and only the few candidates it lets through pay for `measure(url:)`.
    ///
    /// Every candidate this returns true for is re-checked properly. It may over-select; it must
    /// never under-select, so it applies exactly the size tests and none of the disqualifiers.
    static func couldBeSparse(apparentBytes: Int64, allocatedBytes: Int64) -> Bool {
        isWastefullySparse(Measurement(apparentBytes: apparentBytes,
                                       allocatedBytes: allocatedBytes,
                                       isCompressed: false))
    }

    /// Read the two sizes and the compression flag for a file.
    ///
    /// Uses `lstat` rather than `URLResourceValues` for one reason: `st_flags` carries
    /// `UF_COMPRESSED`, and there is no URL resource key that exposes it. Since we are making a
    /// syscall anyway, `st_size` and `st_blocks` come from the same struct — one call, three
    /// numbers, guaranteed self-consistent.
    ///
    /// Returns nil for anything that is not a regular file, or that cannot be stat'd.
    static func measure(url: URL) -> Measurement? {
        #if canImport(Darwin)
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Measurement(
            apparentBytes: Int64(st.st_size),
            // st_blocks is in 512-byte units by definition, regardless of the volume's block size.
            allocatedBytes: Int64(st.st_blocks) * 512,
            isCompressed: (st.st_flags & UInt32(UF_COMPRESSED)) != 0
        )
        #else
        return nil
        #endif
    }

    /// Measure a file and decide in one step. Nil when it is fine (or unreadable).
    static func inspect(url: URL, relativePath: String) -> Hit? {
        guard let m = measure(url: url), isWastefullySparse(m) else { return nil }
        return Hit(relativePath: relativePath, measurement: m)
    }
}
