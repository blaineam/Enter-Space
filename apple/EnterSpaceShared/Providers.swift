//
//  Providers.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import Foundation
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// Helper to decode mixed-type values (string, array, number, etc.)
struct AnyCodable: Codable {
    let value: Any?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            value = nil
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else if let dictionary = try? container.decode([String: AnyCodable].self) {
            value = dictionary.mapValues { $0.value }
        } else {
            value = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        if let value = value {
            switch value {
            case let bool as Bool:
                try container.encode(bool)
            case let int as Int:
                try container.encode(int)
            case let double as Double:
                try container.encode(double)
            case let string as String:
                try container.encode(string)
            case let array as [Any]:
                try container.encode(array.map { AnyCodable(value: $0) })
            case let dictionary as [String: Any]:
                try container.encode(dictionary.mapValues { AnyCodable(value: $0) })
            default:
                try container.encodeNil()
            }
        } else {
            try container.encodeNil()
        }
    }

    private init(value: Any?) {
        self.value = value
    }
}

struct Providers: Codable {
    let providers: [Provider]
}

struct Provider: Codable {
    let name: String
    let description: String
    let prefix: String
    let options: [ProviderOptions]?

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case description = "Description"
        case prefix = "Prefix"
        case options = "Options"
    }

    /// The rclone.conf `type` key for this backend. rclone's RegInfo
    /// documents "Prefix defaults to Name if not set" — but the JSON
    /// serializer emits the zero value `""` for backends that didn't
    /// set it explicitly (SFTP, FTP, and several others). Use this
    /// computed property everywhere instead of `.prefix` directly so
    /// the lookup never collides under an empty key.
    var typeKey: String {
        prefix.isEmpty ? name : prefix
    }
}

struct ProviderOptions: Codable {
    let name: String
    let fieldName: String
    let help: String
    let defaultValue: AnyCodable?
    let value: AnyCodable?
    let hide: Int
    let optionRequired: Bool
    let isPassword: Bool
    let noPrefix: Bool
    let advanced: Bool
    let exclusive: Bool
    let sensitive: Bool
    let defaultStr: String
    let valueStr: String
    let type: String
    let examples: [Example]?

    enum CodingKeys: String, CodingKey {
        case name = "Name"
        case fieldName = "FieldName"
        case help = "Help"
        case defaultValue = "Default"
        case value = "Value"
        case hide = "Hide"
        case optionRequired = "Required"
        case isPassword = "IsPassword"
        case noPrefix = "NoPrefix"
        case advanced = "Advanced"
        case exclusive = "Exclusive"
        case sensitive = "Sensitive"
        case defaultStr = "DefaultStr"
        case valueStr = "ValueStr"
        case type = "Type"
        case examples = "Examples"
    }

    /// Defensive init that falls back to sensible defaults for missing
    /// keys. rclone /config/providers omits some fields for backends
    /// that don't customize them (e.g. SFTP's `host` option ships with
    /// just Name/Help/Required/Sensitive and inherits everything else as
    /// zero values). The synthesized decoder treated those missing keys
    /// as decode failures, which made the WHOLE provider fail to decode
    /// — that's why SFTP showed up in the picker but came up blank in
    /// the form: the option list was empty because decoding had thrown.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name           = (try? c.decode(String.self, forKey: .name))           ?? ""
        self.fieldName      = (try? c.decode(String.self, forKey: .fieldName))      ?? ""
        self.help           = (try? c.decode(String.self, forKey: .help))           ?? ""
        self.defaultValue   = try? c.decode(AnyCodable.self, forKey: .defaultValue)
        self.value          = try? c.decode(AnyCodable.self, forKey: .value)
        self.hide           = (try? c.decode(Int.self,    forKey: .hide))           ?? 0
        self.optionRequired = (try? c.decode(Bool.self,   forKey: .optionRequired)) ?? false
        self.isPassword     = (try? c.decode(Bool.self,   forKey: .isPassword))     ?? false
        self.noPrefix       = (try? c.decode(Bool.self,   forKey: .noPrefix))       ?? false
        self.advanced       = (try? c.decode(Bool.self,   forKey: .advanced))       ?? false
        self.exclusive      = (try? c.decode(Bool.self,   forKey: .exclusive))      ?? false
        self.sensitive      = (try? c.decode(Bool.self,   forKey: .sensitive))      ?? false
        self.defaultStr     = (try? c.decode(String.self, forKey: .defaultStr))     ?? ""
        self.valueStr       = (try? c.decode(String.self, forKey: .valueStr))       ?? ""
        self.type           = (try? c.decode(String.self, forKey: .type))           ?? "string"
        self.examples       = try? c.decode([Example].self, forKey: .examples)
    }
}

struct Example: Codable {
    let value: String?
    let help: String?

    enum CodingKeys: String, CodingKey {
        case value = "Value"
        case help = "Help"
    }
}

// MARK: - Excluded Provider Types

extension Provider {
    /// Provider types that are globally excluded from the app
    /// These are not Tier 1-3 providers and may have compatibility issues
    /// Add new excluded types here (use lowercase rclone prefix names)
    static let excludedProviderTypes: Set<String> = [
        "sia",           // Decentralized storage - limited support
        "sharefile",     // Citrix ShareFile - enterprise only
        "protondrive",   // Proton Drive - requires special auth
        "linkbox",       // Linkbox - limited API
        "iclouddrive",   // iCloud Drive - iOS sandbox restrictions
        "hasher",        // Hasher - utility backend, not a storage provider
        "memory",        // In memory object storage system - utility backend, not a storage provider
        "gphotos",       // Google Photos - read-only, special API
        "filefabric",    // FileFabric - enterprise only
        "compress",      // Compress - utility backend, not a storage provider
        "chunker",       // Chunker - utility backend, not a storage provider
        "cache",         // Cache - deprecated utility backend
    ]

    /// Check if a provider type should be excluded
    /// - Parameter providerPrefix: The rclone prefix/type name (e.g., "sia", "filen")
    /// - Returns: true if the provider should be hidden from the UI
    static func isExcludedProviderType(_ providerPrefix: String) -> Bool {
        return excludedProviderTypes.contains(providerPrefix.lowercased())
    }
}

// MARK: - Provider Icon Support

extension Provider {
    /// Returns the asset name for this provider's icon
    static func iconAsset(for providerName: String) -> String {
        let normalized = providerName.lowercased()

        // Map rclone provider names to our icon asset names
        // Some rclone backends have different names than our icon files
        let mappedName: String
        switch normalized {
        case "netstorage":
            // Akamai NetStorage uses "netstorage" in rclone
            mappedName = "akamai"
        case "googledrive":
            // Alternative name for Google Drive
            mappedName = "drive"
        case "google cloud storage":
            // Space in name - normalize to gcs
            mappedName = "gcs"
        case "googlecloudstorage":
            // No space version
            mappedName = "gcs"
        case "azurefiles":
            // Azure Files uses Azure icon
            mappedName = "azureblob"
        case "pcloud-sftp":
            // The pCloud (SFTP) preset is pCloud to the person adding it
            mappedName = "pcloud"
        case "cloudflare r2", "r2":
            // Cloudflare R2 uses S3 API
            mappedName = "s3"
        case "linode object storage":
            // Linode uses S3 API
            mappedName = "s3"
        case "ionos s3 object storage", "ionoss3":
            // IONOS uses S3 API
            mappedName = "s3"
        case "ibm cos":
            // IBM COS uses S3 API
            mappedName = "s3"
        case "aws":
            // Alternative name for S3
            mappedName = "s3"
        case "spaces":
            // DigitalOcean Spaces alternative name
            mappedName = "digitaloceanspaces"
        case "dos":
            // DigitalOcean Spaces short name
            mappedName = "digitaloceanspaces"
        case "oracle object storage", "oraclecloud":
            // Oracle Cloud alternatives
            mappedName = "oracleobjectstorage"
        case "oos":
            // Oracle Object Storage short name
            mappedName = "oracleobjectstorage"
        case "alibaba", "aliyun", "oss":
            // Alibaba Cloud alternatives
            mappedName = "alibabacloud"
        case "openstack swift", "openstack":
            // OpenStack Swift alternative names
            mappedName = "swift"
        default:
            mappedName = normalized
        }

        // Check if we have a branded icon asset
        let assetName = "provider-\(mappedName)"

        // Return asset name (will fall back to fallback if not found)
        return assetName
    }

    /// Returns whether this provider has a branded icon that actually exists in the asset catalog
    static func hasBrandedIcon(for providerName: String) -> Bool {
        let assetName = iconAsset(for: providerName)
        #if os(iOS) || os(tvOS)
        return UIImage(named: assetName) != nil
        #elseif os(macOS)
        return NSImage(named: assetName) != nil
        #else
        return false
        #endif
    }

    /// Fallback SF Symbol for providers without branded icons
    static func fallbackIcon(for providerName: String) -> String {
        switch providerName.lowercased() {
        // Local & Network
        case "local": return "internaldrive"
        case "smb", "nfs": return "network"
        case "ftp", "sftp": return "server.rack"
        case "webdav": return "server.rack"
        // Encryption & Virtual
        case "crypt": return "lock.shield"
        case "compress": return "archivebox"
        case "union": return "arrow.triangle.merge"
        case "alias": return "link"
        case "cache": return "arrow.clockwise"
        case "chunker": return "square.split.2x2"
        // Web & HTTP
        case "http", "https": return "globe"
        case "memory": return "memorychip"
        // Major Cloud Providers
        case "s3", "r2", "cloudflare r2", "linode object storage", "ionos s3 object storage", "ionoss3", "ibm cos", "aws": return "cloud"
        case "b2": return "cloud"
        case "gcs", "google cloud storage", "googlecloudstorage": return "cloud"
        case "azureblob", "azurefiles": return "cloud"
        case "swift", "openstack swift", "openstack": return "cloud"
        case "wasabi": return "cloud"
        case "drive", "googledrive", "googlephotos": return "folder.badge.gearshape"
        case "dropbox": return "shippingbox"
        case "onedrive", "sharepoint": return "cloud"
        case "box": return "shippingbox"
        case "mega": return "m.square"
        case "pcloud", "pcloud-sftp": return "cloud"
        case "nextcloud", "owncloud": return "cloud"
        case "seafile": return "fish"
        case "yandex": return "cloud"
        // Akamai NetStorage
        case "netstorage", "akamai": return "cloud"
        // DigitalOcean Spaces
        case "digitaloceanspaces", "spaces", "dos": return "cloud"
        // Oracle Cloud
        case "oracleobjectstorage", "oracle object storage", "oraclecloud", "oos": return "cloud"
        // Alibaba Cloud
        case "alibabacloud", "alibaba", "aliyun", "oss": return "cloud"
        // Additional providers
        case "imagekit": return "photo.on.rectangle"
        case "internetarchive": return "building.columns"
        case "koofr": return "cloud"
        case "drime": return "cloud"
        case "archive": return "archivebox"
        case "shade": return "cloud"
        case "huaweidrive": return "cloud"
        case "dosya": return "cloud"
        case "kdrive": return "cloud"
        case "linkbox": return "link.circle"
        case "opendrive": return "externaldrive"
        case "pixeldrain": return "square.grid.3x3"
        case "sia": return "cube"
        case "storj": return "cube.transparent"
        case "tardigrade": return "cube.transparent"
        case "filefabric": return "folder.badge.gearshape"
        case "fichier": return "doc"
        case "premiumizeme": return "star.circle"
        case "putio": return "tray.and.arrow.down"
        case "qingstor": return "cloud"
        case "sugarsync": return "arrow.triangle.2.circlepath"
        case "uptobox": return "arrow.up.square"
        case "zoho": return "briefcase"
        case "hdfs": return "server.rack"
        case "jottacloud": return "cloud"
        case "mailru": return "envelope"
        case "protondrive": return "lock.shield"
        case "quatrix": return "square.grid.2x2"
        default: return "cloud"
        }
    }

    /// Human-readable display name for provider types.
    ///
    /// Brand / protocol names (Google Drive, SFTP, …) stay English via the
    /// localization glossary. Generic wrappers (`Alias`, `Local`,
    /// `Crypt (Encrypted)`, …) are real catalog keys so they can translate.
    /// rclone itself does not ship UI strings — every label here is ours.
    static func displayName(for providerType: String) -> String {
        let english: String
        switch providerType.lowercased() {
        // Major Cloud Providers
        case "drive": english = "Google Drive"
        case "dropbox": english = "Dropbox"
        case "onedrive": english = "OneDrive"
        case "sharepoint": english = "SharePoint"
        case "box": english = "Box"
        case "mega": english = "MEGA"
        case "pcloud": english = "pCloud"
        case "pcloud-sftp": english = "pCloud (SFTP)"
        case "s3": english = "Amazon S3"
        case "b2": english = "Backblaze B2"
        case "gcs": english = "Google Cloud Storage"
        case "azureblob": english = "Azure Blob"
        case "swift": english = "OpenStack Swift"
        case "wasabi": english = "Wasabi"
        // Self-hosted
        case "nextcloud": english = "Nextcloud"
        case "owncloud": english = "ownCloud"
        case "seafile": english = "Seafile"
        case "webdav": english = "WebDAV"
        // Protocols
        case "sftp": english = "SFTP"
        case "ftp": english = "FTP"
        case "smb": english = "SMB/CIFS"
        case "nfs": english = "NFS"
        case "http", "https": english = "HTTP"
        // Virtual/Special
        case "crypt": english = "Crypt (Encrypted)"
        case "alias": english = "Alias"
        case "union": english = "Union"
        case "compress": english = "Compress"
        case "chunker": english = "Chunker"
        case "cache": english = "Cache"
        case "local": english = "Local"
        case "memory": english = "Memory"
        // Other providers
        case "yandex": english = "Yandex Disk"
        case "imagekit": english = "ImageKit"
        case "internetarchive": english = "Internet Archive"
        case "koofr": english = "Koofr"
        case "drime": english = "Drime"
        case "archive": english = "Archive (zip, tar)"
        case "shade": english = "Shade"
        case "huaweidrive": english = "Huawei Drive"
        case "dosya": english = "Dosya"
        case "kdrive": english = "Infomaniak kDrive"
        case "linkbox": english = "Linkbox"
        case "opendrive": english = "OpenDrive"
        case "pixeldrain": english = "Pixeldrain"
        case "sia": english = "Sia"
        case "storj": english = "Storj"
        case "filefabric": english = "FileFabric"
        case "fichier": english = "1fichier"
        case "premiumizeme": english = "Premiumize.me"
        case "putio": english = "put.io"
        case "qingstor": english = "QingStor"
        case "sugarsync": english = "SugarSync"
        case "uptobox": english = "Uptobox"
        case "zoho": english = "Zoho WorkDrive"
        case "hdfs": english = "Hadoop HDFS"
        case "jottacloud": english = "Jottacloud"
        case "mailru": english = "Mail.ru Cloud"
        case "protondrive": english = "Proton Drive"
        case "quatrix": english = "Quatrix"
        case "akamai", "netstorage": english = "Akamai NetStorage"
        case "digitaloceanspaces", "spaces", "dos": english = "DigitalOcean Spaces"
        case "oracleobjectstorage", "oos": english = "Oracle Cloud"
        case "alibabacloud", "alibaba", "aliyun", "oss": english = "Alibaba Cloud"
        case "azurefiles": english = "Azure Files"
        case "google photos": english = "Google Photos"
        case "r2": english = "Cloudflare R2"
        default: return providerType
        }
        // Variable-key lookup — brand names fall through as English when
        // the catalog maps them to themselves; wrappers like Alias translate.
        return NSLocalizedString(english, tableName: "Localizable", bundle: .main, value: english, comment: "")
    }
}
