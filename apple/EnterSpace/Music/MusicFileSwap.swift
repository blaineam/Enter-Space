//
//  MusicFileSwap.swift
//  EnterSpace
//
//  Replaces a music file on a remote with a retagged copy without ever leaving
//  the remote without a complete file. Enter Space owns the remote, so this is
//  the only way tags get written to it:
//
//    1. Check the remote file is still the one the user looked at.
//    2. Download it, write the tags to a copy.
//    3. Upload the copy under a hidden temporary name beside the original and
//       check its size.
//    4. Check the original again, then move it to a holding folder (the
//       original is never deleted here; the user deletes it when satisfied).
//    5. Move the copy into the original's name. If that fails, move the
//       original back.
//
//  The temporary and holding names start with "." so the music scanner, which
//  skips dot-prefixed folders and files, never indexes them.
//
//  This deliberately does not upload straight over the original: a streamed
//  overwrite that fails its check can remove the object it was replacing.
//

import Foundation

nonisolated struct MusicRemoteStat: Equatable, Sendable {
    var size: Int64
    var modified: Date?

    /// Same comparison the scanner's `MusicTrack.version` makes: size, and
    /// modified time to the second.
    func sameFile(as other: MusicRemoteStat) -> Bool {
        size == other.size
            && Int64((modified?.timeIntervalSince1970 ?? 0).rounded())
                == Int64((other.modified?.timeIntervalSince1970 ?? 0).rounded())
    }
}

/// What the swap needs from a remote. The production adapter sits over the
/// rclone interface; tests use an in-memory remote.
nonisolated protocol MusicRemoteFileOps: Sendable {
    /// nil when there is no such file.
    func stat(_ path: String) async throws -> MusicRemoteStat?
    func download(_ path: String, to local: URL) async throws
    func upload(_ local: URL, to path: String) async throws
    /// Moves, creating the destination's folders. Never overwrites.
    func move(_ from: String, to: String) async throws
    func delete(_ path: String) async throws
}

nonisolated enum MusicSwapError: LocalizedError, Equatable {
    case sourceChanged(String)
    case uploadMismatch(expected: Int64, got: Int64?)
    case rollbackFailed(original: String, holding: String)

    var errorDescription: String? {
        switch self {
        case .sourceChanged(let path):
            return "\(path) changed on the remote since it was looked up, so nothing was written. Look it up again."
        case .uploadMismatch(let expected, let got):
            return "The retagged copy did not upload completely (\(got.map(String.init) ?? "missing") of \(expected) bytes). The original is untouched."
        case .rollbackFailed(let original, let holding):
            return "The retagged copy could not be moved into place and the original could not be put back. The original is at \(holding); move it to \(original)."
        }
    }
}

nonisolated struct MusicSwapResult: Equatable, Sendable {
    var path: String
    var newStat: MusicRemoteStat
    /// Where the original was kept.
    var holdingPath: String
}

nonisolated enum MusicFileSwap {

    typealias Transform = @Sendable (_ source: URL, _ destination: URL) async throws -> Void

    /// - Parameters:
    ///   - baseline: the file's stat when the user looked it up.
    ///   - holdingPath: where the original goes, e.g. `<root>/.enterspace-originals/<stamp>/<name>`.
    ///   - transform: writes the retagged copy; production passes `MusicTagWriter.apply`.
    static func replace(
        path: String,
        baseline: MusicRemoteStat,
        holdingPath: String,
        ops: MusicRemoteFileOps,
        workDirectory: URL,
        transform: Transform
    ) async throws -> MusicSwapResult {
        try await requireUnchanged(path, baseline, ops)

        let ext = (path as NSString).pathExtension
        let name = "orig" + (ext.isEmpty ? "" : ".\(ext)")
        let work = workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let original = work.appendingPathComponent(name)
        let retagged = work.appendingPathComponent("new" + (ext.isEmpty ? "" : ".\(ext)"))
        try await ops.download(path, to: original)
        try await transform(original, retagged)
        let size = (try retagged.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

        let directory = (path as NSString).deletingLastPathComponent
        let temp = (directory.isEmpty ? "" : directory + "/")
            + ".es-tmp-\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)")
        try await ops.upload(retagged, to: temp)
        let uploaded = try? await ops.stat(temp)
        guard uploaded?.size == size else {
            try? await ops.delete(temp)
            throw MusicSwapError.uploadMismatch(expected: size, got: uploaded?.size)
        }

        do {
            try await requireUnchanged(path, baseline, ops)
            try await ops.move(path, to: holdingPath)
        } catch {
            try? await ops.delete(temp)
            throw error
        }

        do {
            try await ops.move(temp, to: path)
        } catch {
            do {
                try await ops.move(holdingPath, to: path)
                try? await ops.delete(temp)
            } catch {
                throw MusicSwapError.rollbackFailed(original: path, holding: holdingPath)
            }
            throw error
        }

        let final = try await ops.stat(path) ?? MusicRemoteStat(size: size, modified: nil)
        return MusicSwapResult(path: path, newStat: final, holdingPath: holdingPath)
    }

    private static func requireUnchanged(_ path: String, _ baseline: MusicRemoteStat,
                                         _ ops: MusicRemoteFileOps) async throws {
        guard let now = try await ops.stat(path), now.sameFile(as: baseline) else {
            throw MusicSwapError.sourceChanged(path)
        }
    }

    /// `<root>/.enterspace-originals/<yyyyMMdd-HHmmss>/<path relative to root>`.
    static func holdingPath(for path: String, root: String, at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let trimmedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        var relative = path
        if !trimmedRoot.isEmpty, path.hasPrefix(trimmedRoot + "/") {
            relative = String(path.dropFirst(trimmedRoot.count + 1))
        }
        relative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let base = trimmedRoot.isEmpty ? "" : trimmedRoot + "/"
        return base + ".enterspace-originals/" + formatter.string(from: date) + "/" + relative
    }
}

// MARK: - Creating a new file

extension MusicFileSwap {

    /// Puts `data` at `path`, which must not exist yet: uploaded under a hidden
    /// temporary name, size-checked, then moved into place. Used for sidecar
    /// files (.nfo) where there is no original to keep.
    static func create(path: String, data: Data, ops: MusicRemoteFileOps, workDirectory: URL) async throws {
        if try await ops.stat(path) != nil { throw MusicFileOpsError.destinationExists(path) }
        let work = workDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let local = work.appendingPathComponent("new")
        try data.write(to: local)

        let directory = (path as NSString).deletingLastPathComponent
        let ext = (path as NSString).pathExtension
        let temp = (directory.isEmpty ? "" : directory + "/")
            + ".es-tmp-\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)")
        try await ops.upload(local, to: temp)
        let uploaded = try? await ops.stat(temp)
        guard uploaded?.size == Int64(data.count) else {
            try? await ops.delete(temp)
            throw MusicSwapError.uploadMismatch(expected: Int64(data.count), got: uploaded?.size)
        }
        do { try await ops.move(temp, to: path) }
        catch { try? await ops.delete(temp); throw error }
    }
}
