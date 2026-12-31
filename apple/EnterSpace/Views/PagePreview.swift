//
//  PagePreview.swift
//  EnterSpace
//
//  Web pages in your storage open separately from the rest of the app.
//

import Foundation
import Rclone

enum PagePreview {

    /// The address to open for `filePath` on `remote`, or nil when it can't be
    /// served.
    ///
    /// With `playerDirectory`, the address is that folder's `player.html`, with
    /// the file's address in its `swf` parameter.
    static func url(remote: String, filePath: String, playerDirectory: URL? = nil) async -> URL? {
        // The preview reads through the same config, so wait until it is loaded.
        _ = await Rclone.getInstance().getRcUrl()
        let path = filePath.hasPrefix("/") ? String(filePath.dropFirst()) : filePath
        let player = playerDirectory?.path ?? ""
        let cert = SharedData.sslCertificatePath ?? ""
        let key = SharedData.sslKeyPath ?? ""
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            var err: NSError?
            let page = RcloneStartPreview("\(remote):", path, player, cert, key, &err)
            if let err {
                print("Page preview failed: \(err.localizedDescription)")
                return nil
            }
            return URL(string: page)
        }.value
    }
}

/// The in-app browser's sign-in rule.
enum RCSignIn {

    static func isLoopback(_ host: String?) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    static func isRC(_ url: URL?, rc: URL) -> Bool {
        guard let url, let port = url.port else { return false }
        return isLoopback(url.host) && port == rc.port && url.scheme == rc.scheme
    }

    static func answers(host: String, port: Int, page: URL?, rc: URL) -> Bool {
        isLoopback(host) && port == rc.port && isRC(page, rc: rc)
    }
}
