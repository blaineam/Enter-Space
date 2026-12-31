//
//  ConfirmStoredIntents.swift
//  Enter Space
//
//  Lets another app (or a shortcut) ask whether a file is really stored on
//  the remote — not merely present in the File Provider's local replica,
//  which Enter Space uploads from later (createItem/modifyItem). A backup
//  tool that writes through Files must not delete its source on the strength
//  of a local read-back; this answers from the remote itself.
//
//  - Confirm File Stored: stats the file on the source and compares its size
//    (and, when asked, its SHA-256, which rclone computes from the remote's
//    bytes) with what the caller wrote.
//

import Foundation
import AppIntents

// MARK: - Result

enum StoredStatusAppEnum: String, AppEnum {
    /// On the remote with the expected size (and hash, when checked).
    case stored
    /// Not on the remote (yet): the upload hasn't happened or has failed.
    case missing
    /// On the remote, but not what the caller wrote.
    case sizeMismatch
    case hashMismatch
    /// The remote couldn't be reached or didn't answer.
    case unreachable

    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Stored Status")

    static var caseDisplayRepresentations: [StoredStatusAppEnum: DisplayRepresentation] = [
        .stored: "Stored",
        .missing: "Not on the remote",
        .sizeMismatch: "Size doesn't match",
        .hashMismatch: "Checksum doesn't match",
        .unreachable: "Remote unreachable"
    ]
}

/// The decision, separate from the I/O so it can be tested without a remote.
enum StoredConfirmation {
    /// `info` is the remote's stat (nil when the file isn't there);
    /// `remoteSHA256` is only consulted when `expectedSHA256` is given.
    static func evaluate(
        info: (size: Int64, modTime: Date?, isDir: Bool)?,
        expectedBytes: Int64,
        expectedSHA256: String?,
        remoteSHA256: String?
    ) -> StoredStatusAppEnum {
        guard let info, !info.isDir else { return .missing }
        guard info.size == expectedBytes else { return .sizeMismatch }
        if let expectedSHA256, !expectedSHA256.isEmpty {
            guard let remoteSHA256 else { return .unreachable }
            guard remoteSHA256.lowercased() == expectedSHA256.lowercased() else { return .hashMismatch }
        }
        return .stored
    }

    static func check(
        remote: String, path: String, expectedBytes: Int64, expectedSHA256: String?,
        using ops: any IntentFileOperating
    ) async -> StoredStatusAppEnum {
        do {
            try await ops.ensureReady()
            let info = try await ops.fileInfo(remote: remote, path: path)
            // Don't download the file to hash it when it isn't there or is
            // already the wrong size.
            guard let info, !info.isDir, info.size == expectedBytes else {
                return evaluate(info: info, expectedBytes: expectedBytes,
                                expectedSHA256: nil, remoteSHA256: nil)
            }
            var remoteHash: String?
            if let expectedSHA256, !expectedSHA256.isEmpty {
                remoteHash = try await ops.remoteSHA256(remote: remote, path: path)
            }
            return evaluate(info: info, expectedBytes: expectedBytes,
                            expectedSHA256: expectedSHA256, remoteSHA256: remoteHash)
        } catch {
            return .unreachable
        }
    }
}

// MARK: - Confirm File Stored

struct ConfirmFileStoredIntent: AppIntent {
    static var title: LocalizedStringResource = "Confirm File Stored"
    static var description = IntentDescription(
        "Checks that a file is stored on a storage source — not just waiting in the Files app to upload — by comparing its size (and optionally its SHA-256) on the remote with what you wrote. Use it before deleting the original of a backup.",
        categoryName: "Analyze"
    )

    @Parameter(title: "Storage Source")
    var remote: RemoteEntity

    @Parameter(title: "File Path", description: "Path of the file on the source, e.g. Photos/2025/IMG_1.HEIC.")
    var path: String

    @Parameter(title: "Expected Size (bytes)")
    var expectedBytes: Int

    @Parameter(title: "Expected SHA-256", description: "Optional. When set, the remote's copy is hashed and compared. Slower: some sources must send the whole file.")
    var expectedSHA256: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Confirm \(\.$path) is stored on \(\.$remote)") {
            \.$expectedBytes
            \.$expectedSHA256
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<StoredStatusAppEnum> & ProvidesDialog {
        try IntentPlan.require()
        let cleanPath = OfflinePin.normalize(path)
        let status = await StoredConfirmation.check(
            remote: remote.id, path: cleanPath, expectedBytes: Int64(expectedBytes),
            expectedSHA256: expectedSHA256, using: IntentServices.fileOps)
        let dialog: IntentDialog
        switch status {
        case .stored: dialog = "\(cleanPath) is stored on \(remote.displayName)."
        case .missing: dialog = "\(cleanPath) isn't on \(remote.displayName) yet."
        case .sizeMismatch: dialog = "\(cleanPath) is on \(remote.displayName) but its size doesn't match."
        case .hashMismatch: dialog = "\(cleanPath) is on \(remote.displayName) but its checksum doesn't match."
        case .unreachable: dialog = "Couldn't check \(remote.displayName)."
        }
        return .result(value: status, dialog: dialog)
    }
}
