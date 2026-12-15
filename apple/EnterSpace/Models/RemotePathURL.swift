//
//  RemotePathURL.swift
//  Enter Space
//
//  Byte-preserving URL helpers for REMOTE paths.
//
//  `URL(fileURLWithPath:)` and `URL.appendingPathComponent(_:)` normalize
//  Unicode to decomposed form (NFC → NFD), silently rewriting the bytes of
//  remote file names — those APIs are meant for local filesystem paths, not
//  for names owned by a cloud remote. Building the URL from a percent-encoded
//  string round-trips the exact bytes, and `NSString.appendingPathComponent`
//  joins without normalizing.
//

import Foundation

extension URL {
    /// A file:// URL whose `.path` returns `remotePath` byte-for-byte.
    /// Use instead of `URL(fileURLWithPath:)` whenever the string is a
    /// remote path rather than a local filesystem path.
    static func remotePath(_ remotePath: String) -> URL {
        let absolute = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        if let encoded = absolute.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let url = URL(string: "file://" + encoded) {
            return url
        }
        return URL(fileURLWithPath: absolute)
    }

    /// Byte-preserving join for URLs that carry remote paths.
    /// Use instead of `appendingPathComponent(_:)`, which decomposes Unicode.
    func appendingRemotePathComponent(_ component: String) -> URL {
        .remotePath((path as NSString).appendingPathComponent(component))
    }
}
