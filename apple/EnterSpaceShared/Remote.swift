//
//  Remote.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/26/25.
//

import Foundation

struct Remote: Decodable, Identifiable {
    var id: UUID { UUID() }
    var name: String?
    var type: String
    var features: [String: Bool] = [:]
    /// For `alias`-type remotes: the value of `remote = …` from rclone.conf
    /// (e.g. `Crypt1:somefolder`). For `crypt`-type remotes: the same field,
    /// which is the underlying remote+path that crypt wraps. nil for any
    /// other type. Populated from config/dump so callers can walk alias →
    /// crypt chains synchronously without an extra RC call.
    var underlyingTarget: String?

    enum CodingKeys: String, CodingKey {
        case type = "type"
        case underlyingTarget = "remote"
    }

    /// Returns the display name for this remote, stripping device prefixes if present
    var displayName: String {
        guard let name = name else { return "" }

        // If this is a device-specific remote for this device, strip the prefix
        if let userVisibleName = DeviceIdentifier.shared.removePrefix(from: name) {
            return userVisibleName
        }

        // Otherwise return the name as-is
        return name
    }
}

struct Failure: Decodable {
}

struct MetadataInfoSytemItem: Decodable, Identifiable {
    var id: UUID { UUID() }
    var help: String
    var type: String
    var example: String
    enum CodingKeys: String, CodingKey {
        case help = "Help"
        case type = "Type"
        case example = "Example"
    }
}

struct MetadataInfo: Decodable, Identifiable {
    var id: UUID { UUID() }
    var system: [String: MetadataInfoSytemItem]?
    var help: String
    enum CodingKeys: String, CodingKey {
        case system = "System"
        case help = "Help"
    }
}

struct FSInfo: Decodable, Identifiable {
    var id: UUID { UUID() }
    var hashes: [String]
    var name: String
    var precision: Int
    var root: String
    var string: String
    var features: [String: Bool]
    var metadataInfo: MetadataInfo?
    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case precision = "Precision"
        case hashes = "Hashes"
        case root = "Root"
        case string = "String"
        case features = "Features"
        case metadataInfo = "MetadataInfo"
    }
}
