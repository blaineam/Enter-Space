//
//  WatchSyncTransport.swift
//  WatchSyncKit
//
//  Transport abstraction for the watch media pipeline, plus the
//  CloudKit implementation used in production.
//
//  Everything crossing a transport is ALREADY ciphertext (ESWMED01
//  blobs, sealed manifests) — transports move opaque bytes and never
//  see a key. That keeps the privacy story identical across CloudKit
//  (primary, works phone-free: watch pulls straight from the user's
//  private database) and WatchConnectivity (seed/fallback when the
//  phone is nearby — handled by WatchSyncManager / WatchSyncCoordinator
//  directly since WCSession is delegate-shaped, not request-shaped).
//
//  CloudKit layout (private DB, default zone, existing container
//  iCloud.com.blainemiller.ReSpace):
//    WatchMediaItem  recordName "wm-<itemID>"
//      itemId String · version String · sealedMeta Bytes · blob CKAsset
//    WatchMediaManifest  recordName "watch-media-manifest"
//      rev Int64 · manifestAsset CKAsset
//  All reads are fetch-by-recordID — no CKQuery anywhere, so the
//  schema needs NO queryable indexes (no CloudKit-dashboard setup step;
//  the first dev-environment write auto-creates the record types).
//

import Foundation
#if canImport(CloudKit)
import CloudKit
#endif
#if targetEnvironment(simulator)
import MachO
#endif

// MARK: - Errors

public enum WatchTransportError: Error, LocalizedError {
    /// CloudKit can't be used right now (no entitlement in this build,
    /// or no signed-in iCloud account). Callers fall back to WC.
    case unavailable
    case itemNotFound(String)
    case malformedRecord(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: return "iCloud is not available."
        case .itemNotFound(let id): return "No uploaded copy found for \(id)."
        case .malformedRecord(let id): return "Uploaded record is malformed for \(id)."
        }
    }
}

// MARK: - Protocols

/// Phone side: publish encrypted blobs + manifest.
public protocol WatchSyncUplink {
    func uploadItem(id: String, version: String, sealedMeta: Data, ciphertextFile: URL) async throws
    func deleteItem(id: String) async throws
    func uploadManifest(rev: Int, ciphertext: Data) async throws
}

/// Watch side: fetch the manifest and individual blobs.
public protocol WatchSyncDownlink {
    /// The sealed manifest, or nil when nothing was ever published.
    func fetchManifestCiphertext() async throws -> Data?
    /// Download one item's ciphertext blob to a caller-owned temp URL.
    func fetchItemCiphertext(id: String) async throws -> URL
}

// MARK: - Local-only uplink (CloudKit unavailable)

/// Uplink used when CloudKit is NOT usable (no iCloud account, simulator,
/// missing entitlement). It is a no-op on the network: the engine has
/// ALREADY transcoded, encrypted, and written each blob to the local
/// blob cache (`<id>.esw`) BEFORE calling the uplink, so the watch sync
/// still does real work — the optimized library is built on disk and
/// served to a nearby watch over WatchConnectivity. The CloudKit push is
/// simply skipped; the next pass with iCloud signed in performs it.
///
/// This is the fix for the build-852..855 "Sync to Watch does nothing"
/// regression: `WatchSyncManager.syncNow` used to HARD-RETURN at the
/// CloudKit `isAvailable` gate before any transcoding happened, so on a
/// simulator/device without iCloud the prompt was accepted and then
/// absolutely nothing ran. With this fallback the transcode pipeline
/// always runs and shows progress; only the cloud hop degrades.
public struct LocalOnlyWatchUplink: WatchSyncUplink, @unchecked Sendable {
    public init() {}

    /// Blobs are written to the cache by the engine before this is
    /// called, so there is nothing more to do locally.
    public func uploadItem(id: String, version: String, sealedMeta: Data, ciphertextFile: URL) async throws {}

    /// Cache pruning of deleted items is handled by the engine.
    public func deleteItem(id: String) async throws {}

    /// The manifest is cached locally by WatchSyncManager after the pass;
    /// no remote push.
    public func uploadManifest(rev: Int, ciphertext: Data) async throws {}
}

#if canImport(CloudKit)

// MARK: - CloudKit transport

public final class CloudKitWatchTransport: WatchSyncUplink, WatchSyncDownlink, @unchecked Sendable {

    public init() {}

    /// Whether the running binary carries the iCloud container
    /// entitlement. Same rationale as TVUnlockCloudKit:
    /// CKContainer(identifier:) TRAPS when the container isn't in the
    /// binary's entitlements, so never construct it blind. SecTask
    /// introspection is macOS-only; device iOS/watchOS builds always
    /// carry the capability (a profile without it can't install).
    ///
    /// SIMULATOR: screenshot-rig builds compile with
    /// CODE_SIGNING_ALLOWED=NO, which skips entitlement processing
    /// entirely — a manual (non-demo) launch of such an install trapped
    /// here the moment WCSession reachability triggered a refresh.
    /// Xcode embeds the entitlements plist in a __TEXT,__entitlements
    /// section of the sim executable (it's what the sim runtime
    /// enforces against); unsigned builds have no such section, so its
    /// absence is the "no entitlement" signal.
    private static let hasICloudEntitlement: Bool = {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let ids = SecTaskCopyValueForEntitlement(
                  task,
                  "com.apple.developer.icloud-container-identifiers" as CFString,
                  nil
              ) as? [String]
        else { return false }
        return ids.contains(WatchSyncSchema.containerIdentifier)
        #elseif targetEnvironment(simulator)
        for i in 0..<_dyld_image_count() {
            guard let header = _dyld_get_image_header(i),
                  header.pointee.filetype == UInt32(MH_EXECUTE) else { continue }
            var size: UInt = 0
            let bytes = UnsafeRawPointer(header)
                .assumingMemoryBound(to: mach_header_64.self)
            guard let sect = getsectiondata(bytes, "__TEXT", "__entitlements", &size),
                  size > 0,
                  let plist = try? PropertyListSerialization.propertyList(
                      from: Data(bytes: sect, count: Int(size)),
                      options: [], format: nil
                  ) as? [String: Any],
                  let ids = plist["com.apple.developer.icloud-container-identifiers"]
                      as? [String]
            else { return false }
            return ids.contains(WatchSyncSchema.containerIdentifier)
        }
        return false
        #else
        return true
        #endif
    }()

    /// The container, or nil when the entitlement is missing (the only
    /// case where `CKContainer(identifier:)` traps). Crucially this NO
    /// LONGER gates on `FileManager.ubiquityIdentityToken`.
    ///
    /// WATCH ROOT CAUSE (build ≤872): the old gate required
    /// `ubiquityIdentityToken != nil`, but that token is only non-nil when
    /// the app carries an iCloud DRIVE / ubiquity-container (or
    /// ubiquity-kvstore) entitlement. The watch app has ONLY the CloudKit
    /// container entitlement — no ubiquity capability — so the token is
    /// ALWAYS nil on watchOS even with the user fully signed into iCloud.
    /// `privateDB` therefore returned nil on the watch, every CloudKit
    /// fetch threw `.unavailable`, the manifest fell back to
    /// WatchConnectivity, and EVERY blob tap fell to "request from iPhone"
    /// — offline playback was impossible. CloudKit itself needs only the
    /// CloudKit-container entitlement + a signed-in account (checked via
    /// `CKContainer.accountStatus()`), NOT a ubiquity token, so the gate
    /// here is just the entitlement; signed-out is surfaced by the fetch
    /// failing, and `accountAvailable()` exposes it explicitly.
    private var container: CKContainer? {
        guard Self.hasICloudEntitlement else { return nil }
        return CKContainer(identifier: WatchSyncSchema.containerIdentifier)
    }

    private var privateDB: CKDatabase? { container?.privateCloudDatabase }

    /// Synchronous best-effort signal: true when the entitlement is
    /// present. Does NOT block on an account-status round-trip (kept sync
    /// so existing phone-side callers are unchanged). The authoritative
    /// signed-in check is `accountAvailable()`.
    public var isAvailable: Bool { container != nil }

    /// Authoritative async availability: entitlement present AND a
    /// signed-in iCloud account. This is the correct watch-side gate —
    /// it does not depend on any ubiquity entitlement.
    public func accountAvailable() async -> Bool {
        guard let container else { return false }
        let status = try? await container.accountStatus()
        return status == .available
    }

    // MARK: Uplink

    public func uploadItem(id: String, version: String, sealedMeta: Data, ciphertextFile: URL) async throws {
        guard let db = privateDB else { throw WatchTransportError.unavailable }
        let recordID = CKRecord.ID(recordName: WatchSyncSchema.itemRecordName(id))
        let record = CKRecord(recordType: WatchSyncSchema.itemRecordType, recordID: recordID)
        record[WatchSyncSchema.fieldItemId] = id as CKRecordValue
        record[WatchSyncSchema.fieldVersion] = version as CKRecordValue
        record[WatchSyncSchema.fieldSealedMeta] = sealedMeta as CKRecordValue
        record[WatchSyncSchema.fieldBlob] = CKAsset(fileURL: ciphertextFile)
        try await save(record, to: db)
    }

    public func deleteItem(id: String) async throws {
        guard let db = privateDB else { throw WatchTransportError.unavailable }
        let recordID = CKRecord.ID(recordName: WatchSyncSchema.itemRecordName(id))
        do {
            _ = try await db.deleteRecord(withID: recordID)
        } catch let error as CKError where error.code == .unknownItem {
            // Already gone — deletion is idempotent.
        }
    }

    public func uploadManifest(rev: Int, ciphertext: Data) async throws {
        guard let db = privateDB else { throw WatchTransportError.unavailable }
        // CKAsset rather than a Bytes field: record payloads cap at
        // ~1 MB and a large library's sealed manifest can exceed that.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wm-manifest-\(UUID().uuidString).esw")
        try ciphertext.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let recordID = CKRecord.ID(recordName: WatchSyncSchema.manifestRecordName)
        let record = CKRecord(recordType: WatchSyncSchema.manifestRecordType, recordID: recordID)
        record[WatchSyncSchema.fieldManifestRev] = rev as CKRecordValue
        record[WatchSyncSchema.fieldManifestAsset] = CKAsset(fileURL: tempURL)
        try await save(record, to: db)
    }

    /// Save with .allKeys overwrite semantics (a newer upload always
    /// supersedes — same policy TVUnlockCloudKit uses), tolerating the
    /// record-exists conflict by re-writing through the server record.
    private func save(_ record: CKRecord, to db: CKDatabase) async throws {
        let op = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: nil)
        op.savePolicy = .allKeys
        op.qualityOfService = .userInitiated
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            op.modifyRecordsResultBlock = { result in
                switch result {
                case .success: cont.resume()
                case .failure(let error): cont.resume(throwing: error)
                }
            }
            db.add(op)
        }
    }

    // MARK: Downlink

    public func fetchManifestCiphertext() async throws -> Data? {
        guard let db = privateDB else { throw WatchTransportError.unavailable }
        let recordID = CKRecord.ID(recordName: WatchSyncSchema.manifestRecordName)
        let record: CKRecord
        do {
            record = try await db.record(for: recordID)
        } catch let error as CKError where error.code == .unknownItem {
            return nil // nothing published yet
        }
        guard let asset = record[WatchSyncSchema.fieldManifestAsset] as? CKAsset,
              let url = asset.fileURL,
              let data = try? Data(contentsOf: url) else {
            throw WatchTransportError.malformedRecord(WatchSyncSchema.manifestRecordName)
        }
        return data
    }

    /// Transient CloudKit conditions that a short backoff can ride out. The
    /// watch downloads many item blobs in parallel, so under load CloudKit will
    /// answer some fetches with `.requestRateLimited` / `.serverRejectedRequest`
    /// (and friends). Treating those as hard failures left a large library stuck
    /// part-way (e.g. 250/1084) because the round loop only retries a handful of
    /// times. Honor CloudKit's own `retryAfterSeconds` and retry instead.
    private static func isTransient(_ error: CKError) -> Bool {
        switch error.code {
        case .requestRateLimited, .serverRejectedRequest, .zoneBusy,
             .serviceUnavailable, .networkFailure, .networkUnavailable:
            return true
        default:
            return false
        }
    }

    /// Fetch a record, backing off on transient/throttling errors. `.unknownItem`
    /// is surfaced immediately (the blob genuinely isn't there → WC fallback).
    private func fetchRecord(_ db: CKDatabase, _ recordID: CKRecord.ID, itemID: String,
                             maxAttempts: Int = 5) async throws -> CKRecord {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await db.record(for: recordID)
            } catch let error as CKError where error.code == .unknownItem {
                throw WatchTransportError.itemNotFound(itemID)
            } catch let error as CKError where Self.isTransient(error) && attempt < maxAttempts {
                // CloudKit's suggested delay if present, else linear backoff; capped.
                let secs = min(error.retryAfterSeconds ?? Double(attempt * 2), 30)
                try? await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            }
        }
    }

    public func fetchItemCiphertext(id: String) async throws -> URL {
        guard let db = privateDB else { throw WatchTransportError.unavailable }
        let recordID = CKRecord.ID(recordName: WatchSyncSchema.itemRecordName(id))
        let record = try await fetchRecord(db, recordID, itemID: id)
        guard let asset = record[WatchSyncSchema.fieldBlob] as? CKAsset,
              let assetURL = asset.fileURL else {
            throw WatchTransportError.malformedRecord(id)
        }
        // CloudKit owns the asset's staging file — copy out to a URL the
        // caller controls before the operation's files are reaped.
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("wm-blob-\(id)-\(UUID().uuidString).esw")
        try FileManager.default.copyItem(at: assetURL, to: dest)
        return dest
    }
}

#endif
