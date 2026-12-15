//
//  ESKeychain.swift
//  EnterSpaceShared
//
//  The single choke point for every SecItem* call in the app. In a shipping
//  process each function is a straight pass-through to Security.framework, so
//  production keychain behaviour (service, access group, accessibility, sync
//  flag, data-protection routing) is exactly what the caller's query says.
//
//  Under an XCTest host the calls are served from a process-local in-memory
//  store instead. The unit-test host is the Debug build of the production app
//  (bundle id com.blainemiller.ReSpace); on macOS a Debug code signature is not
//  in the ACL of the owner's real login-keychain items, so any read that falls
//  through to the legacy keychain pops "Enter Space wants to use your
//  confidential information stored in 'com.blainemiller.ReSpace' in your
//  keychain" on the owner's desktop. Tests must never reach the real items.
//

import Foundation
import Security

public nonisolated enum ESKeychain {

    /// True when running inside an XCTest host (unit-test bundle injected).
    public static let isTestProcess: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
    }()

    /// Whether SecItem calls are served from memory. Tests can flip it to
    /// exercise the pass-through predicate; default follows `isTestProcess`.
    nonisolated(unsafe) public static var usesInMemoryStore: Bool = isTestProcess

    /// Number of calls that reached the REAL Security framework in this process.
    /// A test process must keep this at 0.
    public static var realCallCount: Int { lock.withLock { _realCalls } }

    /// Every distinct service the real framework was asked about (test process
    /// diagnostics only; empty in a healthy test run).
    public static var realServicesTouched: Set<String> { lock.withLock { _realServices } }

    /// Drops all in-memory items (test isolation).
    public static func resetInMemoryStore() { lock.withLock { rows.removeAll() } }

    // MARK: - SecItem wrappers

    public static func add(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>? = nil) -> OSStatus {
        if usesInMemoryStore { return memAdd(query as! [String: Any]) }
        noteReal(query)
        return SecItemAdd(query, result)
    }

    public static func copyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        if usesInMemoryStore { return memCopy(query as! [String: Any], result) }
        noteReal(query)
        return SecItemCopyMatching(query, result)
    }

    public static func update(_ query: CFDictionary, _ attrs: CFDictionary) -> OSStatus {
        if usesInMemoryStore { return memUpdate(query as! [String: Any], attrs as! [String: Any]) }
        noteReal(query)
        return SecItemUpdate(query, attrs)
    }

    public static func delete(_ query: CFDictionary) -> OSStatus {
        if usesInMemoryStore { return memDelete(query as! [String: Any]) }
        noteReal(query)
        return SecItemDelete(query)
    }

    // MARK: - Bookkeeping

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _realCalls = 0
    nonisolated(unsafe) private static var _realServices = Set<String>()
    nonisolated(unsafe) private static var rows: [Row] = []

    /// A service no real item can have; the pass-through self-test queries it
    /// and it is not counted as a leak.
    public static let probeService = "com.blainemiller.ReSpace.isolation-probe-nonexistent"
    nonisolated(unsafe) public private(set) static var probeCalls = 0

    private static func noteReal(_ query: CFDictionary) {
        let service = (query as? [String: Any])?[kSecAttrService as String] as? String
        if service == probeService { lock.withLock { probeCalls += 1 }; return }
        lock.withLock {
            _realCalls += 1
            if let service { _realServices.insert(service) }
        }
    }

    private struct Row {
        var service: String
        var account: String
        var group: String
        var sync: Bool
        var dataProtection: Bool
        var data: Data?
        var attrs: [String: Any]
    }

    private static let defaultGroup = "(default)"
    private static func str(_ q: [String: Any], _ k: CFString) -> String? { q[k as String] as? String }

    private static func matches(_ row: Row, _ q: [String: Any]) -> Bool {
        if let s = str(q, kSecAttrService), s != row.service { return false }
        if let a = str(q, kSecAttrAccount), a != row.account { return false }
        if let g = str(q, kSecAttrAccessGroup), g != row.group { return false }
        let dp = (q[kSecUseDataProtectionKeychain as String] as? Bool) ?? false
        if dp != row.dataProtection { return false }
        if let syncValue = q[kSecAttrSynchronizable as String] {
            if let b = syncValue as? Bool {
                // CFBoolean literal vs the kSecAttrSynchronizableAny sentinel
                if b != row.sync { return false }
            }
            // non-Bool (kSecAttrSynchronizableAny) matches both flavours
        } else if row.sync {
            // Absent flag means "not synchronizable" in the real keychain.
            return false
        }
        return true
    }

    private static func isSyncAny(_ q: [String: Any]) -> Bool {
        guard let v = q[kSecAttrSynchronizable as String] else { return false }
        return (v as? Bool) == nil || CFEqual(v as CFTypeRef, kSecAttrSynchronizableAny)
    }

    private static func memMatches(_ row: Row, _ q: [String: Any]) -> Bool {
        if isSyncAny(q) {
            var copy = q
            copy.removeValue(forKey: kSecAttrSynchronizable as String)
            // Any: ignore the sync dimension entirely.
            var r = row
            r.sync = false
            return matches(r, copy)
        }
        return matches(row, q)
    }

    private static func memAdd(_ q: [String: Any]) -> OSStatus {
        guard let service = str(q, kSecAttrService), let account = str(q, kSecAttrAccount) else {
            return errSecParam
        }
        let group = str(q, kSecAttrAccessGroup) ?? defaultGroup
        let sync = (q[kSecAttrSynchronizable as String] as? Bool) ?? false
        let dp = (q[kSecUseDataProtectionKeychain as String] as? Bool) ?? false
        return lock.withLock {
            if rows.contains(where: { $0.service == service && $0.account == account
                                      && $0.group == group && $0.sync == sync && $0.dataProtection == dp }) {
                return errSecDuplicateItem
            }
            var attrs: [String: Any] = [:]
            if let acc = q[kSecAttrAccessible as String] { attrs[kSecAttrAccessible as String] = acc }
            rows.append(Row(service: service, account: account, group: group, sync: sync,
                            dataProtection: dp, data: q[kSecValueData as String] as? Data, attrs: attrs))
            return errSecSuccess
        }
    }

    private static func memCopy(_ q: [String: Any], _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        let hits = lock.withLock { rows.filter { memMatches($0, q) } }
        if hits.isEmpty { return errSecItemNotFound }
        let wantData = (q[kSecReturnData as String] as? Bool) ?? false
        let wantAttrs = (q[kSecReturnAttributes as String] as? Bool) ?? false
        let all = (q[kSecMatchLimit as String] as? String) == (kSecMatchLimitAll as String)

        func render(_ r: Row) -> Any {
            if wantAttrs {
                var d: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: r.service,
                    kSecAttrAccount as String: r.account,
                    kSecAttrAccessGroup as String: r.group,
                    kSecAttrSynchronizable as String: r.sync
                ]
                for (k, v) in r.attrs { d[k] = v }
                if wantData, let data = r.data { d[kSecValueData as String] = data }
                return d
            }
            return r.data ?? Data()
        }
        guard wantData || wantAttrs else { return errSecSuccess }   // existence check
        if all {
            result?.pointee = hits.map(render) as CFArray
        } else if let first = hits.first {
            result?.pointee = render(first) as CFTypeRef
        }
        return errSecSuccess
    }

    private static func memUpdate(_ q: [String: Any], _ attrs: [String: Any]) -> OSStatus {
        lock.withLock {
            var found = false
            for i in rows.indices where memMatches(rows[i], q) {
                found = true
                if let d = attrs[kSecValueData as String] as? Data { rows[i].data = d }
                if let acc = attrs[kSecAttrAccessible as String] { rows[i].attrs[kSecAttrAccessible as String] = acc }
            }
            return found ? errSecSuccess : errSecItemNotFound
        }
    }

    private static func memDelete(_ q: [String: Any]) -> OSStatus {
        lock.withLock {
            let before = rows.count
            rows.removeAll { memMatches($0, q) }
            return rows.count == before ? errSecItemNotFound : errSecSuccess
        }
    }
}
