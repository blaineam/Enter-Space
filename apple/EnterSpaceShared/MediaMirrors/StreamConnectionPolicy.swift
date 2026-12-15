//
//  StreamConnectionPolicy.swift
//  EnterSpaceShared
//
//  How many connections a video stream should open to one remote at once.
//
//  MediaStream's streaming engine reads a file over several connections in
//  parallel. That suits cloud backends, which answer each request slowly but
//  serve many side by side. A LAN file share is the opposite: SFTP, SMB and
//  FTP answer fast, but every extra connection is another file open (often
//  another SSH or SMB session) on the server, which a NAS that also decrypts
//  (gocryptfs) pays for in CPU. For those, a couple of long reads stream more
//  smoothly than many short ones.
//
//  The remote's type comes from rclone's config (RcloneManager's remotes; this file has no other
//  dependencies so it builds in every target that has RcloneManager),
//  following crypt / alias / chunker / compress / hasher through to the
//  backend that does the I/O, so a crypt over sftp counts as sftp.
//

import Foundation

nonisolated enum StreamConnectionPolicy {

    /// Backends that open a session or file handle per connection on a
    /// server that is usually on the LAN.
    static let fileShareTypes: Set<String> = ["sftp", "smb", "ftp", "local", "nfs"]

    /// Connections per stream position for a file share.
    static let fileShareConnections = 2

    private static let passthroughTypes: Set<String> = ["alias", "crypt", "chunker", "compress", "hasher"]

    private static let lock = NSLock()
    nonisolated(unsafe) private static var effectiveTypes: [String: String] = [:]

    /// Learn the remotes' backends. Called whenever RcloneManager loads them.
    static func update(_ remotes: [(name: String, type: String, target: String?)]) {
        var table: [String: (type: String, target: String?)] = [:]
        for remote in remotes { table[remote.name] = (remote.type.lowercased(), remote.target) }
        var resolved: [String: String] = [:]
        for name in table.keys {
            if let type = effectiveType(of: name, in: table) { resolved[name] = type }
        }
        lock.withLock { effectiveTypes = resolved }
    }

    /// The backend doing the I/O for `remote`, pass-throughs followed; nil
    /// when unknown or circular.
    static func effectiveType(of remote: String,
                              in table: [String: (type: String, target: String?)]) -> String? {
        var name = remote
        var seen = Set<String>()
        while seen.insert(name).inserted {
            guard let entry = table[name] else { return nil }
            guard passthroughTypes.contains(entry.type) else { return entry.type }
            guard let target = entry.target, let colon = target.firstIndex(of: ":") else { return "local" }
            let base = String(target[..<colon])
            guard !base.isEmpty else { return nil }  // on-the-fly remote: unknown
            name = base
        }
        return nil
    }

    /// Connection limit for a stream from `remote`, or nil for the default.
    static func connectionLimit(forRemote remote: String) -> Int? {
        let cleaned = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        guard let type = lock.withLock({ effectiveTypes[cleaned] }) else { return nil }
        return fileShareTypes.contains(type) ? fileShareConnections : nil
    }

    /// Connection limit for a loopback stream URL (`/[remote:]/path`).
    static func connectionLimit(for url: URL) -> Int? {
        let path = url.path
        guard path.hasPrefix("/["), let close = path.range(of: ":]") else { return nil }
        let remote = String(path[path.index(path.startIndex, offsetBy: 2)..<close.lowerBound])
        return remote.isEmpty ? nil : connectionLimit(forRemote: remote)
    }
}
