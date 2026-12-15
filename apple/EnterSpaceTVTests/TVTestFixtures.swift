//
//  TVTestFixtures.swift
//  EnterSpaceTVTests
//
//  In-memory builders for the model types the tvOS views read: rclone
//  providers / options / remotes decoded from JSON exactly as the RC server
//  emits them, and RemoteFile rows. No network, no rclone, no real data.
//

import Foundation
import UIKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import MediaStream
@testable import EnterSpaceTV

@MainActor
enum TVFixtures {

    static func option(
        name: String = "",
        fieldName: String = "",
        help: String = "help",
        required: Bool = false,
        advanced: Bool = false,
        hide: Int = 0,
        password: Bool = false,
        sensitive: Bool = false,
        type: String = "string",
        defaultStr: String = ""
    ) -> ProviderOptions {
        let dict: [String: Any] = [
            "Name": name, "FieldName": fieldName, "Help": help,
            "Required": required, "Advanced": advanced, "Hide": hide,
            "IsPassword": password, "Sensitive": sensitive,
            "Type": type, "DefaultStr": defaultStr,
        ]
        let data = try! JSONSerialization.data(withJSONObject: dict)
        return try! JSONDecoder().decode(ProviderOptions.self, from: data)
    }

    static func provider(name: String, prefix: String = "", description: String,
                         options: [ProviderOptions]) -> Provider {
        let opts = options.map { try! JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
        let dict: [String: Any] = ["Name": name, "Prefix": prefix, "Description": description, "Options": opts]
        let data = try! JSONSerialization.data(withJSONObject: dict)
        return try! JSONDecoder().decode(Provider.self, from: data)
    }

    static func remote(_ name: String, type: String = "sftp") -> Remote {
        var r = try! JSONDecoder().decode(Remote.self, from: Data(#"{"type":"\#(type)"}"#.utf8))
        r.name = name
        return r
    }

    static func file(_ name: String, dir: Bool = false, size: Int64 = 1000,
                     modTime: String = "2026-01-01T00:00:00Z") -> RemoteFile {
        RemoteFile(path: name, name: name, size: size, mimeType: "", modTime: modTime, isDir: dir)
    }

    /// A small SFTP-shaped provider covering required / optional / advanced /
    /// hidden / password / bool / path / remote-location fields.
    static func sampleProvider() -> Provider {
        provider(name: "sftp", description: "SSH/SFTP", options: [
            option(name: "host", fieldName: "Host", required: true),
            option(name: "user", required: true),
            option(name: "pass", password: true),
            option(name: "key_use_agent", type: "bool", defaultStr: "false"),
            option(name: "root_folder", help: "Root folder"),
            option(name: "remote", help: "Remote to wrap"),
            option(name: "token", hide: 2),
            option(name: "idle_timeout", advanced: true, defaultStr: "1m"),
            option(name: "secret", advanced: true, sensitive: true),
        ])
    }

    /// Opaque, encrypted image pages like the comic flow feeds the gallery.
    static func encryptedPages(count: Int, in dir: URL) throws -> [EncryptedComicPageMediaItem] {
        let key = SymmetricKey(size: .bits256)
        return try (0..<count).map { i in
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
            let png = renderer.pngData { ctx in
                UIColor(hue: CGFloat(i) / CGFloat(max(count, 1)), saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            }
            let sealed = try AES.GCM.seal(png, using: key).combined!
            let url = dir.appendingPathComponent("page-\(i).bin")
            try sealed.write(to: url)
            return EncryptedComicPageMediaItem(encryptedURL: url, filename: "page-\(i).png", sessionKey: key)
        }
    }

    /// A two-frame animated GIF, encrypted like a comic page.
    static func encryptedGIF(in dir: URL) throws -> EncryptedComicPageMediaItem {
        let key = SymmetricKey(size: .bits256)
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, 2, nil)!
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for hue in [0.0, 0.5] {
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
            let image = renderer.image { ctx in
                UIColor(hue: hue, saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
            }
            CGImageDestinationAddImage(dest, image.cgImage!, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]
            ] as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(dest))
        let sealed = try AES.GCM.seal(out as Data, using: key).combined!
        let url = dir.appendingPathComponent("anim.bin")
        try sealed.write(to: url)
        return EncryptedComicPageMediaItem(encryptedURL: url, filename: "anim.gif", sessionKey: key)
    }

    static func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TVTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
