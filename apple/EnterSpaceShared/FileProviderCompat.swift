//
//  FileProviderCompat.swift
//  EnterSpaceShared
//
//  Provides FileProvider compatibility shims for platforms
//  where FileProvider framework is unavailable (tvOS).
//

import Foundation

#if !canImport(FileProvider)

/// Compatibility shim for NSFileProviderError on platforms without FileProvider
public struct NSFileProviderError: Error, CustomNSError {
    public let code: Code

    public enum Code: Int {
        case notAuthenticated = -1000
        case noSuchItem = -1001
        case serverUnreachable = -1002
        case cannotSynchronize = -1003
        case insufficientQuota = -1006
    }

    public init(_ code: Code) {
        self.code = code
    }

    public static var errorDomain: String { "NSFileProviderErrorDomain" }
    public var errorCode: Int { code.rawValue }
    public var errorUserInfo: [String: Any] { [:] }
}

/// Compatibility shim for NSFileProviderItemIdentifier
public struct NSFileProviderItemIdentifier: RawRepresentable, Hashable, Sendable {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public static let rootContainer = NSFileProviderItemIdentifier(rawValue: "NSFileProviderRootContainerItemIdentifier")
    public static let trashContainer = NSFileProviderItemIdentifier(rawValue: "NSFileProviderTrashContainerItemIdentifier")
    public static let workingSet = NSFileProviderItemIdentifier(rawValue: "NSFileProviderWorkingSetContainerItemIdentifier")
}

#endif

// MARK: - Versioning stubs for tvOS
#if os(tvOS)
extension SharedData {
    /// Stub: versioning is never enabled on tvOS (read-only app)
    nonisolated static func isVersioningEnabled(for remote: String) -> Bool {
        return false
    }

    /// Stub: no versioning config on tvOS
    nonisolated static func versioningConfig(for remote: String) -> RemoteVersioningConfig? {
        return nil
    }
}
#endif
