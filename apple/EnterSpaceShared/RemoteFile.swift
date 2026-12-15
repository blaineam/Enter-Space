//
//  RemoteFile.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import Foundation

struct RemoteFile: Codable, Equatable, File, Identifiable {
    var id: String { path }
    let path: String
    let name: String
    let size: Int64
    let mimeType: String
    let modTime: String
    let isDir: Bool
    let fileType: fileTypes
    
    enum CodingKeys: String, CodingKey {
        case path = "Path"
        case name = "Name"
        case size = "Size"
        case mimeType = "MimeType"
        case modTime = "ModTime"
        case isDir = "IsDir"
    }
    
    /// Single classification used by both inits. Mime first, URL-extension
    /// fallback second (rclone often reports application/octet-stream).
    private static func classify(mimeType: String, path: String, isDir: Bool) -> fileTypes {
        if isDir { return .directory }
        // Use a FILE url, not URL(string:) — the string initializer returns
        // nil for any path containing a space or other non-percent-encoded
        // character (extremely common in real file names), which silently
        // dropped the extension fallback. rclone frequently reports
        // application/octet-stream for media, so a nil fallback meant those
        // files classified as .unknown and were excluded from Watch sync —
        // the long-standing "Sync to Watch published 0 items" blocker.
        let urlType = URL(fileURLWithPath: path).fileType
        if mimeType.contains("image") || urlType == .image { return .image }
        if mimeType.contains("video") || urlType == .video { return .video }
        if mimeType.contains("audio") || urlType == .audio { return .audio }
        if mimeType.contains("pdf") || mimeType.hasPrefix("text/")
            || mimeType.contains("json") || mimeType.contains("xml")
            || mimeType.contains("javascript") || mimeType.contains("rtf")
            || mimeType.contains("msword") || mimeType.contains("officedocument")
            || urlType == .document { return .document }
        return .unknown
    }

    init(path: String, name: String, size: Int64, mimeType: String, modTime: String, isDir: Bool) {
        self.path = path
        self.name = name
        self.size = size
        self.mimeType = mimeType
        self.modTime = modTime
        self.isDir = isDir
        
        fileType = Self.classify(mimeType: mimeType, path: path, isDir: isDir)
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Decode strings directly
        path = try container.decode(String.self, forKey: .path)
        name = try container.decode(String.self, forKey: .name)
        // rclone omits MimeType entirely when a listing sets `noMimeType` (the
        // search and breadth-first walks do); requiring it failed every one of
        // those listings as "unreachable".
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType) ?? ""
        modTime = try container.decode(String.self, forKey: .modTime)
        
        // Handle size: convert from String to Int64 if needed
        size = try container.decode(Int64.self, forKey: .size)
        
        // Handle isDir: convert from String to Bool if needed
        isDir = try container.decode(Bool.self, forKey: .isDir)
        
        fileType = Self.classify(mimeType: mimeType, path: path, isDir: isDir)
        
    }
}
extension RemoteFile {
    var decodedDisplayName: String {
        Base64FileNameHelper.displayName(for: name, isDir: isDir)
    }

    // MARK: - Visible-equality (Bug B, build-865 device scroll-reset root cause)

    private static let modTimeFormatter = ISO8601DateFormatter()
    private static let modTimeFormatOptions: [ISO8601DateFormatter.Options] = [
        [.withInternetDateTime, .withFractionalSeconds, .withTimeZone],
        [.withInternetDateTime, .withTimeZone],
        [.withInternetDateTime, .withFractionalSeconds],
        [.withInternetDateTime],
    ]

    /// A modTime string reduced to its comparable INSTANT (whole seconds
    /// since epoch), or the raw string when unparseable. rclone backends
    /// re-serialize the same timestamp with different fractional-seconds
    /// precision / timezone formatting between successive listings; comparing
    /// the parsed instant makes that pure formatting drift a no-op.
    static func normalizedModInstant(_ raw: String) -> String {
        for options in modTimeFormatOptions {
            modTimeFormatter.formatOptions = options
            if let date = modTimeFormatter.date(from: raw) {
                return String(Int(date.timeIntervalSince1970))
            }
        }
        return raw
    }

    /// Do two listings represent the SAME visible row? Compares the stable,
    /// display-relevant identity — path (the ForEach id), name, size, isDir —
    /// plus modTime by its parsed INSTANT rather than its raw string. Used by
    /// RemoteFilesView to avoid reassigning the ForEach data (which drops
    /// LazyVStack scroll position and collapses open menus) when only volatile
    /// rclone metadata formatting changed between background refreshes.
    func visiblyEqual(to other: RemoteFile) -> Bool {
        path == other.path
            && name == other.name
            && size == other.size
            && isDir == other.isDir
            && Self.normalizedModInstant(modTime) == Self.normalizedModInstant(other.modTime)
    }

    /// Sequence form: same count, every row visibly equal in order.
    static func listingsVisiblyEqual(_ lhs: [RemoteFile], _ rhs: [RemoteFile]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where !a.visiblyEqual(to: b) { return false }
        return true
    }

    func delete(remote: String?, completion: @escaping (NSError?) -> Void) {
        if let remote = remote {
            // Use JSON body for fs/remote to avoid URL encoding issues with special characters
            let endpoint = "operations/" + (isDir ? "purge" : "deletefile")
            let json: [String: String] = ["fs": remote, "remote": path.precomposedStringWithCanonicalMapping]
            let jsonData = try? JSONSerialization.data(withJSONObject: json)
            Rclone.getInstance().request(queryString: endpoint, jsonData: jsonData, timeout: 30, decodeAs: Empty.self) { (_, error) in
                completion(error as NSError?)
            }
        }
    }
    
    func rename(remote: String?, newName: String, completion: @escaping (NSError?) -> Void) {
        if let remote = remote {
            _ = URL(fileURLWithPath: self.path, isDirectory: self.isDir)
            let json: [String: String] = ["srcFs": remote, "srcRemote": path.precomposedStringWithCanonicalMapping, "dstFs": remote,
                                          "dstRemote": String(path.dropLast(name.count) + newName).precomposedStringWithCanonicalMapping]
            Rclone.getInstance().request(queryString: "operations/movefile",
                           jsonData: try? JSONSerialization.data(withJSONObject: json),
                           timeout: 30,
                           decodeAs: Empty.self) { (_, error) in
                completion(error as NSError?)
            }
        }
    }
}
