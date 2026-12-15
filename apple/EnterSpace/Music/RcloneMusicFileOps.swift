//
//  RcloneMusicFileOps.swift
//  EnterSpace
//
//  `MusicRemoteFileOps` over the in-process rclone interface. Paths are
//  remote-root-relative, like every other path the app hands rclone.
//

import Foundation

struct RcloneMusicFileOps: MusicRemoteFileOps, @unchecked Sendable {

    let remote: String
    private let rclone: DirectRcloneInterface

    init(remote: String, rclone: DirectRcloneInterface = .shared) {
        self.remote = remote
        self.rclone = rclone
    }

    private func clean(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    func stat(_ path: String) async throws -> MusicRemoteStat? {
        let full = clean(path)
        let parent = (full as NSString).deletingLastPathComponent
        let name = (full as NSString).lastPathComponent
        let entries: [DirectRemoteFile] = try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                rclone.listFiles(remote: remote, path: parent) { continuation.resume(with: $0) }
            }
        }
        guard let file = entries.first(where: { !$0.isDirectory && $0.name == name }) else { return nil }
        return MusicRemoteStat(size: file.size, modified: RcloneTheaterListing.parseModified(file.modTime))
    }

    func download(_ path: String, to local: URL) async throws {
        try await rclone.downloadFile(remote: remote, remotePath: clean(path), localPath: local.path)
    }

    func upload(_ local: URL, to path: String) async throws {
        try await rclone.uploadFile(localPath: local.path, remote: remote, remotePath: clean(path))
    }

    /// rclone's move replaces what is at the destination, and this one must
    /// not: a file appearing at the name between the checks and the move is
    /// somebody's, so it is refused.
    func move(_ from: String, to: String) async throws {
        if try await stat(to) != nil {
            throw MusicFileOpsError.destinationExists(clean(to))
        }
        try await rclone.moveServerSide(remote: remote, sourcePath: clean(from), targetPath: clean(to))
    }

    func delete(_ path: String) async throws {
        try await rclone.delete(remote: remote, path: clean(path), isDirectory: false)
    }
}

enum MusicFileOpsError: LocalizedError {
    case destinationExists(String)

    var errorDescription: String? {
        switch self {
        case .destinationExists(let path): return "\(path) already exists on the remote."
        }
    }
}
