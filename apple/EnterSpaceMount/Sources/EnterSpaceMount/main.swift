//
//  main.swift
//  EnterSpaceMount
//
//  Standalone helper app for Enter Space. Listens on 127.0.0.1 with a
//  dynamically assigned port for TOTP-encrypted JSON requests from the main
//  app. Mounts/unmounts rclone WebDAV/FTP serves as Finder sidebar volumes
//  via NetFSMountURLSync.
//
//  Transport: Length-prefixed frames of AES-256-GCM ciphertext over TCP.
//    Key = HMAC-SHA256(shared_secret, 30-second time step).
//    The first 8 bytes of the payload are the big-endian time step.
//
//  Port discovery: On startup, the helper binds to port 0 (OS-assigned),
//  then writes the actual port to ~/Library/Caches/com.blainemiller.ReSpace/helper.port
//  so the main app can find it.
//
//  Crypto constants MUST match ServeManager.swift in the main app.
//
//  Build:  swift build -c release
//  Run:    .build/release/EnterSpaceMount
//

import Foundation
import CryptoKit
import NetFS
import AppKit
import MountHelperCore

// ---------------------------------------------------------------------------
// MARK: - Logging
// ---------------------------------------------------------------------------

private func log(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    fputs("[\(ts)] [EnterSpaceMount] \(msg)\n", stderr)
}

// ---------------------------------------------------------------------------
// MARK: - Port Discovery
// ---------------------------------------------------------------------------

private let appGroupDir: String = {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let dir = "\(home)/Library/Group Containers/group.com.blainemiller.ReSpace"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}()

private let portFilePath = "\(appGroupDir)/helper.port"
private let pidFilePath = "\(appGroupDir)/helper.pid"

// ---------------------------------------------------------------------------
// MARK: - TOTP Crypto (must mirror ServeManager.swift exactly)
// ---------------------------------------------------------------------------

private enum SharedSecret {
    private static let secretFilePath = "\(appGroupDir)/ipc.secret"

    private static var _cached: SymmetricKey?

    /// Reads the per-installation IPC secret from the app group container.
    /// The main app writes this file; the helper only reads it.
    static var symmetricKey: SymmetricKey {
        if let cached = _cached { return cached }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: secretFilePath)),
           data.count == 32 {
            let key = SymmetricKey(data: data)
            _cached = key
            return key
        }
        log("⚠️ IPC secret not found at \(secretFilePath). Launch Enter Space first.")
        return SymmetricKey(data: Data(repeating: 0, count: 32))
    }
}

private func totpDecrypt(_ data: Data) throws -> Data {
    try HelperFrameCrypto(secret: SharedSecret.symmetricKey).decrypt(data)
}

private func totpEncrypt(_ plain: Data) throws -> Data {
    try HelperFrameCrypto(secret: SharedSecret.symmetricKey).encrypt(plain)
}

// ---------------------------------------------------------------------------
// MARK: - Mount State
// ---------------------------------------------------------------------------

/// Currently mounted volumes keyed by the mount path (also tracked in OS mount table).
/// For NetFS mounts (WebDAV/FTP) the value is the source URL ("http://...").
/// For NFS mounts the value is a sentinel "nfs://127.0.0.1:<port>/" so the
/// shape stays uniform and `findExistingMount` style logic can match by port.
private var mounts: [String: String] = [:]  // mountPath → mountURL
/// Serial queue that protects all mount/unmount state and serializes NetFS calls.
private let mountQueue = DispatchQueue(label: "mount-serial")

/// Root directory for NFS mount points. Chosen over `/Volumes/` because:
///
/// 1. We don't need any privileges to mkdir here (it's the user's own
///    Application Support).
/// 2. Spotlight ignores `~/Library/` by default — critical for a
///    cloud-backed mount, otherwise mds_stores would walk the entire
///    tree on first mount and force every file through the VFS cache.
/// 3. Time Machine excludes `~/Library/Application Support` by default
///    via system rules in `/System/Library/CoreServices/...`. Belt and
///    suspenders: we also set a `com.apple.metadata` exclude xattr on
///    the directory at create time.
/// 4. /Volumes/ entries get auto-added to Finder sidebars and the
///    "Eject" UI in ways we can't control. Custom path = clean UI.
private let nfsMountsRoot: String = {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return "\(home)/Library/Application Support/Enter Space/Mounts"
}()

/// Ensure the NFS mount-points root exists and is excluded from
/// Spotlight / Time Machine indexing. Safe to call repeatedly.
private func ensureNFSMountsRoot() {
    let fm = FileManager.default
    if !fm.fileExists(atPath: nfsMountsRoot) {
        do {
            try fm.createDirectory(atPath: nfsMountsRoot, withIntermediateDirectories: true)
            log("Created NFS mounts root: \(nfsMountsRoot)")
        } catch {
            log("Failed to create NFS mounts root: \(error)")
            return
        }
        // Belt-and-suspenders Spotlight / Time Machine exclusion via xattr.
        // (`~/Library/Application Support` is already excluded by system
        // policy on modern macOS, but setting these is cheap insurance
        // and makes the intent obvious.)
        let url = URL(fileURLWithPath: nfsMountsRoot)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var u = url
        try? u.setResourceValues(values)
        // .metadata_never_index marker tells Spotlight to skip this tree.
        let markerPath = "\(nfsMountsRoot)/.metadata_never_index"
        if !fm.fileExists(atPath: markerPath) {
            fm.createFile(atPath: markerPath, contents: nil)
        }
    }
}

/// Sanitize a name into a filesystem-safe single path component.
/// Stricter than `sanitizeMountName` (which keeps spaces for /Volumes/
/// display names) — disk-path-safe characters only.
private func sanitizeNFSMountName(_ raw: String) -> String {
    MountNames.sanitizeNFSMountName(raw)
}

/// Query the OS mount table for an existing mount whose "from" field contains the given host:port.
/// Returns the mount path if found, nil otherwise. Survives helper restarts.
private func findExistingMount(host: String, port: String) -> String? {
    var buf: UnsafeMutablePointer<statfs>? = nil
    let count = getmntinfo(&buf, MNT_NOWAIT)
    guard count > 0, let entries = buf else {
        log("findExistingMount: getmntinfo returned 0 entries")
        return nil
    }
    log("findExistingMount: looking for host='\(host)' port='\(port)' in \(count) mount entries")
    for i in 0..<Int(count) {
        let entry = entries[i]
        let mountFrom = withUnsafePointer(to: entry.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        let mountOn = withUnsafePointer(to: entry.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
        // Log any /Volumes/ mount for debugging
        if mountOn.hasPrefix("/Volumes/") {
            log("findExistingMount:   \(mountFrom) → \(mountOn)")
        }
        // WebDAV/FTP mounts show the URL in f_mntfromname (e.g. "http://localhost:49200/")
        // Use :<port>/ or :<port> to avoid substring false positives (e.g. port 80 matching 8080)
        if mountFrom.contains("://") && mountFrom.contains(host) &&
           (mountFrom.contains(":\(port)/") || mountFrom.hasSuffix(":\(port)")) &&
           mountOn.hasPrefix("/Volumes/") {
            log("findExistingMount: MATCH — already mounted at \(mountOn)")
            return mountOn
        }
    }
    log("findExistingMount: no existing mount found")
    return nil
}

/// Like `findExistingMount` but for NFS mounts. NFS shows up in the
/// mount table as `127.0.0.1:/` on `f_mntfromname`, so we have to
/// disambiguate by the mount-point path (must be under `nfsMountsRoot`)
/// and by inspecting the active port via lsof or by trusting the
/// in-memory dict. We use the path-prefix + port-suffix-in-mounts-dict
/// approach: simpler and survives helper restart because we always
/// re-record on first lookup.
private func findExistingNFSMount(port: String, mountPoint: String) -> Bool {
    var buf: UnsafeMutablePointer<statfs>? = nil
    let count = getmntinfo(&buf, MNT_NOWAIT)
    guard count > 0, let entries = buf else { return false }
    for i in 0..<Int(count) {
        let entry = entries[i]
        let mountOn = withUnsafePointer(to: entry.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        let mountFrom = withUnsafePointer(to: entry.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        let fsType = withUnsafePointer(to: entry.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
        }
        if fsType == "nfs" && mountOn == mountPoint {
            // Mount point matches and it's NFS — assume it's ours. We
            // can't reliably read the port from getmntinfo without
            // parsing mount options, but the path-collision check is
            // sufficient because each serve has a unique mount-point
            // name (sanitized + scoped to nfsMountsRoot).
            //
            // Don't filter on host string: a custom hostname like
            // "my-server" would not contain "127.0.0.1" even though it
            // resolves to loopback via our /etc/hosts entry.
            _ = (port, mountFrom) // accepted, kept for future per-port checks
            return true
        }
    }
    return false
}

// ---------------------------------------------------------------------------
// MARK: - NFS Mount / Unmount
// ---------------------------------------------------------------------------

/// Mount an rclone `serve nfs` instance at our user-space mount point.
/// Uses `mount_nfs` directly (setuid root binary) so no password prompt.
/// Returns the mount path on success, or an error dict on failure.
///
/// `host` is the hostname / IP the NFS client connects to. Defaults to
/// "127.0.0.1" — main app may pass a custom hostname (e.g. one it has
/// installed in /etc/hosts via the helper) so the resulting mount-from
/// string (which Finder and `df` display) reads as "my-server:/" rather
/// than the bare loopback IP. Rclone bound the serve to 127.0.0.1
/// regardless, so the hostname must resolve to loopback.
private func doMountNFS(host: String, port: Int, name rawName: String, forceRemount: Bool) -> [String: Any] {
    return mountQueue.sync {
        ensureNFSMountsRoot()
        let safeName = sanitizeNFSMountName(rawName)
        let mountPoint = "\(nfsMountsRoot)/\(safeName)"
        let portStr = String(port)
        let safeHost = host.isEmpty ? "127.0.0.1" : host

        log("doMountNFS: host=\(safeHost) port=\(port) name='\(safeName)' mountPoint='\(mountPoint)' forceRemount=\(forceRemount)")

        // Honor forceRemount — tear down any existing mount at this path
        // so a config rebuild (e.g. enabled-remotes list changed) gets
        // a fresh underlying NFS handle.
        if forceRemount, findExistingNFSMount(port: portStr, mountPoint: mountPoint) {
            log("forceRemount: unmounting existing NFS mount at \(mountPoint)")
            forceUnmountNFS(mountPath: mountPoint)
            mounts.removeValue(forKey: mountPoint)
        }

        // Already mounted? Return the existing mount path.
        if !forceRemount, findExistingNFSMount(port: portStr, mountPoint: mountPoint) {
            let sentinel = "nfs://\(safeHost):\(portStr)/"
            mounts[mountPoint] = sentinel
            log("Already mounted (OS mount table): \(mountPoint)")
            return ["ok": true, "mountPath": mountPoint]
        }

        // mkdir -p the mount point. mount_nfs requires it to exist.
        if !FileManager.default.fileExists(atPath: mountPoint) {
            do {
                try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
            } catch {
                return ["ok": false, "error": "Failed to create mount point: \(error)"]
            }
        }

        // Mount flags rationale:
        //   vers=3                 — rclone serves NFSv3 only; macOS tries v4 first by default
        //   tcp                    — rclone doesn't speak UDP
        //   port=N,mountport=N     — rclone multiplexes mount + NFS on the same port (no portmapper)
        //   nolocks,locallocks     — rclone doesn't implement NLM; use client-side advisory locking
        //   noresvport             — bind from high-port source, no root needed
        //   soft                   — return EIO on timeout instead of hanging forever
        //   rsize/wsize=1MB        — large transfer size; matches our vfs_read_chunk pipeline
        //   readahead=128          — 128 * 32KB = 4MB kernel readahead (NFS client side)
        //   intr                   — interruptible (less relevant on macOS but harmless)
        //   acdirmin/acdirmax=1..3 — directory attribute cache window. macOS
        //                            defaults (5..60s) keep the ROOT listing
        //                            stale after the combine remote changes
        //                            (rclone's root mtime doesn't always move,
        //                            so the kernel never revalidates). A 1-3s
        //                            window makes root changes visible almost
        //                            immediately; cheap over loopback. File
        //                            attr caching (acreg*) stays at defaults.
        let opts = "vers=3,tcp,port=\(portStr),mountport=\(portStr)," +
                   "nolocks,locallocks,noresvport,soft," +
                   "rsize=1048576,wsize=1048576,readahead=128,intr," +
                   "acdirmin=1,acdirmax=3"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/mount_nfs")
        proc.arguments = ["-o", opts, "\(safeHost):/", mountPoint]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        log("mount_nfs -o \(opts) 127.0.0.1:/ \(mountPoint)")
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return ["ok": false, "error": "Failed to launch mount_nfs: \(error)"]
        }

        if proc.terminationStatus == 0 {
            let sentinel = "nfs://127.0.0.1:\(portStr)/"
            mounts[mountPoint] = sentinel
            log("NFS mounted at \(mountPoint)")
            return ["ok": true, "mountPath": mountPoint]
        } else {
            let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(),
                                encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            log("mount_nfs failed (exit \(proc.terminationStatus)): \(stderr)")
            return ["ok": false, "error": "mount_nfs exit \(proc.terminationStatus): \(stderr.isEmpty ? "no output" : stderr)"]
        }
    }
}

/// Synchronous force-unmount for NFS mounts. Caller must hold mountQueue.
/// Unlike `forceUnmount`, this uses `/sbin/umount` directly (NFS mounts
/// don't live under `/Volumes/` so `diskutil unmount` doesn't apply).
private func forceUnmountNFS(mountPath: String) {
    guard mountPath.hasPrefix(nfsMountsRoot), !mountPath.contains("..") else { return }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/sbin/umount")
    proc.arguments = [mountPath]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
    } catch {
        log("/sbin/umount failed for \(mountPath): \(error)")
        return
    }
    if proc.terminationStatus != 0 {
        // Try force unmount as a fallback
        let forced = Process()
        forced.executableURL = URL(fileURLWithPath: "/sbin/umount")
        forced.arguments = ["-f", mountPath]
        forced.standardOutput = FileHandle.nullDevice
        forced.standardError = FileHandle.nullDevice
        try? forced.run()
        forced.waitUntilExit()
    }
}

// ---------------------------------------------------------------------------
// MARK: - FSKit Mount / Unmount
// ---------------------------------------------------------------------------

/// Return the filesystem type currently mounted at `mountPoint`, or nil if
/// nothing is mounted there.
private func mountedFSType(at mountPoint: String) -> String? {
    var buf: UnsafeMutablePointer<statfs>? = nil
    let count = getmntinfo(&buf, MNT_NOWAIT)
    guard count > 0, let entries = buf else { return nil }
    for i in 0..<Int(count) {
        let entry = entries[i]
        let mountOn = withUnsafePointer(to: entry.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        if mountOn == mountPoint {
            return withUnsafePointer(to: entry.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
            }
        }
    }
    return nil
}

/// Mount a remote as a native FSKit volume via `/sbin/mount -F`.
///
/// The EnterSpaceFSKit module (installed alongside the app) provides the
/// `fsName` FSShortName; `resource` is the `host:port` of the in-app
/// `vfsbridge` TCP server the extension connects to. Mounts under the same
/// user-space Mounts root as NFS so we don't pollute `/Volumes/` and stay out
/// of Spotlight. A sandboxed app can't call mount(2); this unsandboxed helper
/// runs `mount -F` on its behalf (migrate to the `fsmount` API later).
private func doMountFSKit(fsName: String, resource: String, name rawName: String, forceRemount: Bool) -> [String: Any] {
    return mountQueue.sync {
        ensureNFSMountsRoot()
        let safeName = sanitizeNFSMountName(rawName)
        let mountPoint = "\(nfsMountsRoot)/\(safeName)"

        // fsName goes on the mount command line — restrict to a bare identifier.
        let safeFsName = fsName.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }
        guard !safeFsName.isEmpty else { return ["ok": false, "error": "Invalid fsName"] }
        // resource is host:port — reject anything with shell-significant chars.
        guard resource.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == ":" || $0 == "-" }),
              !resource.isEmpty else {
            return ["ok": false, "error": "Invalid resource"]
        }

        // Hand mount(8) a real URL, not the bare `host:port`. macOS parses
        // `host:path` as an NFS-style SERVER url, and the extension declares
        // FSSupportsServerURLs=false — so fskitd rejected every attempt before it
        // ever reached us: "Scheme for resource not supported by extension".
        // `enterspace://host:port` is a generic URL, which the extension DOES
        // support, and the scheme is declared in FSSupportedSchemes (Info.plist),
        // mirroring how Apple's own ftp module declares ["ftp"]. The extension
        // ignores the resource string anyway — EnterSpaceFSKitFileSystem reads the
        // live bridge address from the App Group — so only the form matters here.
        let resourceURL = "\(fskitResourceScheme)://\(resource)"

        log("doMountFSKit: fs=\(safeFsName) resource=\(resourceURL) name='\(safeName)' mountPoint='\(mountPoint)' forceRemount=\(forceRemount)")

        if forceRemount {
            if mountedFSType(at: mountPoint) != nil {
                log("forceRemount: unmounting existing FSKit mount at \(mountPoint)")
                forceUnmountNFS(mountPath: mountPoint)
            }
            mounts.removeValue(forKey: mountPoint)
        } else if mountedFSType(at: mountPoint) != nil {
            // Something is already mounted here — assume it's ours.
            mounts[mountPoint] = "fskit://\(resource)"
            log("FSKit already mounted at \(mountPoint)")
            return ["ok": true, "mountPath": mountPoint]
        }

        if !FileManager.default.fileExists(atPath: mountPoint) {
            do {
                try FileManager.default.createDirectory(atPath: mountPoint, withIntermediateDirectories: true)
            } catch {
                return ["ok": false, "error": "Failed to create mount point: \(error)"]
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/mount")
        proc.arguments = ["-F", "-t", safeFsName, resourceURL, mountPoint]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        log("/sbin/mount -F -t \(safeFsName) \(resource) \(mountPoint)")
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return ["ok": false, "error": "Failed to launch mount: \(error)"]
        }

        if proc.terminationStatus == 0 {
            mounts[mountPoint] = "fskit://\(resource)"
            log("FSKit mounted at \(mountPoint)")
            return ["ok": true, "mountPath": mountPoint]
        } else {
            let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(),
                                encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            log("mount -F failed (exit \(proc.terminationStatus)): \(stderr)")
            return ["ok": false, "error": "mount -F exit \(proc.terminationStatus): \(stderr.isEmpty ? "no output" : stderr)"]
        }
    }
}

/// Unmount a native FSKit volume. Reuses the NFS force-unmount path since
/// FSKit volumes live under the same user-space Mounts root and respond to
/// `/sbin/umount`.
private func doUnmountFSKit(mountPath: String) -> [String: Any] {
    return mountQueue.sync {
        guard mountPath.hasPrefix(nfsMountsRoot), !mountPath.contains("..") else {
            return ["ok": false, "error": "Refusing to unmount path outside Mounts root"]
        }
        forceUnmountNFS(mountPath: mountPath)
        mounts.removeValue(forKey: mountPath)
        return ["ok": true]
    }
}

// ---------------------------------------------------------------------------
// MARK: - Mount / Unmount via NetFS
// ---------------------------------------------------------------------------

private func doMount(url urlString: String, name: String, user: String? = nil, pass: String? = nil, allowSelfSignedSSL: Bool = false, forceRemount: Bool = false) -> [String: Any] {
    log("doMount: request received for \(urlString) (forceRemount=\(forceRemount)) — waiting for mount queue...")
    // Serialize ALL mount operations — NetFSMountURLSync is blocking and
    // concurrent calls for the same URL create duplicate /Volumes/ entries.
    return mountQueue.sync {
        log("doMount: mount queue acquired for \(urlString)")
        return doMountLocked(url: urlString, name: name, user: user, pass: pass, allowSelfSignedSSL: allowSelfSignedSSL, forceRemount: forceRemount)
    }
}

/// Sanitize a mount name to prevent path traversal.
/// Strips path separators, dot-components, and limits length.
private func sanitizeMountName(_ name: String) -> String {
    MountNames.sanitizeMountName(name)
}

/// Must be called on mountQueue only.
private func doMountLocked(url urlString: String, name rawName: String, user: String? = nil, pass: String? = nil, allowSelfSignedSSL: Bool = false, forceRemount: Bool = false) -> [String: Any] {
    // Sanitize mount name to prevent path traversal
    let name = sanitizeMountName(rawName)

    // Ensure WebDAV URLs have a trailing slash (macOS WebDAV client requires it)
    var normalizedURL = urlString
    if (normalizedURL.hasPrefix("http://") || normalizedURL.hasPrefix("https://")) && !normalizedURL.hasSuffix("/") {
        normalizedURL += "/"
    }

    guard let mountURL = URL(string: normalizedURL) else {
        return ["ok": false, "error": "Invalid URL: \(normalizedURL)"]
    }

    // Extract host:port for mount table lookup
    let host = mountURL.host ?? "localhost"
    let port = mountURL.port.map(String.init) ?? ""

    // Force-remount path: caller signals that the underlying serve was rebuilt
    // (e.g. enabled-remotes list changed). Tear down any existing mount at this
    // host:port AND any stale /Volumes/<name> so NetFS does a clean fresh mount
    // — otherwise we'd return the stale mount and Finder would keep showing the
    // old combine remote contents.
    if forceRemount {
        if let staleMp = findExistingMount(host: host, port: port) {
            log("forceRemount: tearing down existing mount at \(staleMp)")
            forceUnmount(mountPath: staleMp)
            mounts.removeValue(forKey: staleMp)
        }
        // Also nuke any in-memory entries that pointed at this URL or name
        for (mp, url) in mounts where url == normalizedURL || url == urlString || mp == "/Volumes/\(name)" {
            log("forceRemount: clearing in-memory mount entry \(mp)")
            forceUnmount(mountPath: mp)
            mounts.removeValue(forKey: mp)
        }
    } else {
        // Check the ACTUAL OS mount table — survives helper restarts, can't be fooled
        if let existingMp = findExistingMount(host: host, port: port) {
            log("Already mounted (OS mount table): \(normalizedURL) at \(existingMp)")
            mounts[existingMp] = normalizedURL
            return ["ok": true, "mountPath": existingMp]
        }

        // Also check our in-memory dict (catches mounts from this session)
        if let existingEntry = mounts.first(where: { $0.value == normalizedURL || $0.value == urlString }) {
            if FileManager.default.fileExists(atPath: existingEntry.key) {
                log("Already mounted (in-memory): \(normalizedURL) at \(existingEntry.key)")
                return ["ok": true, "mountPath": existingEntry.key]
            } else {
                log("Stale mount entry for \(normalizedURL) at \(existingEntry.key) — removing")
                mounts.removeValue(forKey: existingEntry.key)
            }
        }
    }

    let hasAuth = user != nil && !user!.isEmpty
    let isFTP = normalizedURL.hasPrefix("ftp://")
    let isHTTPS = normalizedURL.hasPrefix("https://")
    log("Mounting: \(normalizedURL) as \"\(name)\" (auth: \(hasAuth), ftp: \(isFTP), https: \(isHTTPS), selfSignedSSL: \(allowSelfSignedSSL))")

    // Clean up any stale mount at /Volumes/<name> from a previous session
    let stalePath = "/Volumes/\(name)"
    if FileManager.default.fileExists(atPath: stalePath) {
        log("Cleaning up stale mount at \(stalePath)")
        let umount = Process()
        umount.executableURL = URL(fileURLWithPath: "/usr/bin/diskutil")
        umount.arguments = ["unmount", "force", stalePath]
        umount.standardOutput = FileHandle.nullDevice
        umount.standardError = FileHandle.nullDevice
        try? umount.run()
        umount.waitUntilExit()
        try? FileManager.default.removeItem(atPath: stalePath)
    }

    return doMountNetFS(url: mountURL,
                        user: user ?? "", pass: pass ?? "", name: name,
                        allowSelfSignedSSL: allowSelfSignedSSL && isHTTPS)
}

/// Mount via NetFSMountURLSync — handles WebDAV (HTTP/HTTPS) and FTP uniformly.
/// Passes NULL mountpath so the system creates the mount point at /Volumes/<servername>.
private func doMountNetFS(url: URL, user: String, pass: String, name: String, allowSelfSignedSSL: Bool = false) -> [String: Any] {
    log("NetFS: url=\(url.absoluteString) user=\(user.isEmpty ? "(none)" : user) selfSignedSSL=\(allowSelfSignedSSL)")

    let openOpts = NSMutableDictionary()
    openOpts[kNetFSAllowLoopbackKey] = kCFBooleanTrue
    // Allow UI for certificate trust dialogs (required for self-signed certs)
    openOpts[kNAUIOptionKey] = allowSelfSignedSSL ? kNAUIOptionAllowUI : kNAUIOptionNoUI

    let mountOpts = NSMutableDictionary()
    mountOpts[kNetFSSoftMountKey] = kCFBooleanTrue

    var rawMps: Unmanaged<CFArray>? = nil
    log("NetFS: calling NetFSMountURLSync (system-managed mount point)...")
    let status = NetFSMountURLSync(
        url as CFURL,
        nil,                // NULL = let the system create a mount point under /Volumes/
        user as CFString,
        pass as CFString,
        openOpts,
        mountOpts,
        &rawMps
    )

    if status == 0 {
        let mp: String
        if let mps = rawMps?.takeRetainedValue() as? [String], let first = mps.first {
            mp = first
            log("NetFS: mounted at \(mp)")
        } else {
            mp = "/Volumes/\(name)"
            log("NetFS: mounted (no mountpoints returned, assuming \(mp))")
        }
        mounts[mp] = url.absoluteString
        return ["ok": true, "mountPath": mp]
    } else {
        let desc: String
        switch status {
        case 2:    desc = "ENOENT (mount point not found)"
        case 13:   desc = "EACCES (permission denied)"
        case 17:   desc = "EEXIST (already exists)"
        case 22:   desc = "EINVAL (invalid argument)"
        case 47:   desc = "EADDRNOTAVAIL (address not available)"
        case 60:   desc = "ETIMEDOUT (connection timed out)"
        case 61:   desc = "ECONNREFUSED (connection refused)"
        case 65:   desc = "EHOSTUNREACH (no route to host)"
        case -128: desc = "userCanceledErr"
        case -5045: desc = "password needs change"
        case -5998: desc = "no shares available"
        case -6600: desc = "kNetAuthErrorInternal"
        case -6602: desc = "kNetAuthErrorMountFailed"
        default:   desc = "unknown"
        }
        log("NetFS mount FAILED: status \(status) (\(desc))")
        log("NetFS: url=\(url.absoluteString)")
        return ["ok": false, "error": "NetFS status \(status) (\(desc))"]
    }
}

/// Synchronous force-unmount via diskutil. Caller must hold mountQueue.
/// Used both by the unmount RPC and by the forceRemount path during mount.
private func forceUnmount(mountPath: String) {
    guard mountPath.hasPrefix("/Volumes/"), !mountPath.contains("..") else { return }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/diskutil")
    proc.arguments = ["unmount", "force", mountPath]
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
    } catch {
        log("diskutil failed for \(mountPath): \(error)")
    }
    // Some NetFS unmounts leave an empty /Volumes/<name> behind that blocks remounts
    if FileManager.default.fileExists(atPath: mountPath) {
        try? FileManager.default.removeItem(atPath: mountPath)
    }
}

private func doUnmount(mountPath: String) -> [String: Any] {
    return mountQueue.sync {
        // Validate the mount path is one we'd ever have created — either
        // a /Volumes/ NetFS mount or a path under our user-space NFS
        // mounts root. Anything else gets rejected so a buggy/hostile
        // caller can't trigger `umount /` style mischief.
        guard !mountPath.contains("..") else {
            log("Rejected unmount of invalid path (contains '..'): \(mountPath)")
            return ["ok": false, "error": "Invalid mount path"]
        }
        if mountPath.hasPrefix(nfsMountsRoot) {
            log("Unmounting NFS: \(mountPath)")
            forceUnmountNFS(mountPath: mountPath)
            mounts.removeValue(forKey: mountPath)
            log("Unmounted")
            return ["ok": true]
        }
        if mountPath.hasPrefix("/Volumes/") {
            log("Unmounting NetFS: \(mountPath)")
            forceUnmount(mountPath: mountPath)
            mounts.removeValue(forKey: mountPath)
            log("Unmounted")
            return ["ok": true]
        }
        log("Rejected unmount of invalid path: \(mountPath)")
        return ["ok": false, "error": "Invalid mount path"]
    }
}

// ---------------------------------------------------------------------------
// MARK: - Request Dispatch
// ---------------------------------------------------------------------------

private func handleRequest(_ json: [String: Any]) -> [String: Any] {
    guard let action = json["action"] as? String else {
        return ["ok": false, "error": "Missing action"]
    }

    switch action {
    case "ping":
        // Include version so the main app can show "helper update available"
        // when a new feature was shipped (e.g. NFS support added in 5.2.0).
        // Older helpers just return {ok: true} with no version key, which
        // the app can treat as "pre-version-reporting" → assume <5.2.
        let plistVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        return ["ok": true, "version": plistVersion, "features": ["nfs", "fskit"]]

    case "mount":
        guard let url = json["url"] as? String else {
            return ["ok": false, "error": "Missing url"]
        }
        let name = json["name"] as? String ?? "Enter Space"
        let user = json["user"] as? String
        let pass = json["pass"] as? String
        let allowSelfSignedSSL = json["allowSelfSignedSSL"] as? Bool ?? false
        let forceRemount = json["forceRemount"] as? Bool ?? false
        return doMount(url: url, name: name, user: user, pass: pass, allowSelfSignedSSL: allowSelfSignedSSL, forceRemount: forceRemount)

    case "mount-nfs":
        // NFS takes a different code path than NetFS-backed mounts
        // because mount_nfs needs flags (vers=3, port=, mountport=,
        // nolocks, noresvport, ...) that NetFSMountURLSync can't inject.
        // Args: { host: String?, port: Int, name: String, forceRemount: Bool? }
        // `host` defaults to 127.0.0.1 — the main app may pass a custom
        // hostname (already installed in /etc/hosts) so the mount-from
        // string shows the friendly name instead of the loopback IP.
        guard let port = json["port"] as? Int else {
            return ["ok": false, "error": "Missing port"]
        }
        let host = (json["host"] as? String) ?? "127.0.0.1"
        let name = json["name"] as? String ?? "Enter Space"
        let forceRemount = json["forceRemount"] as? Bool ?? false
        return doMountNFS(host: host, port: port, name: name, forceRemount: forceRemount)

    case "unmount":
        guard let mp = json["mountPath"] as? String else {
            return ["ok": false, "error": "Missing mountPath"]
        }
        return doUnmount(mountPath: mp)

    case "mount-fskit":
        // Native FSKit volume backed by the in-app vfsbridge VFS.
        // Args: { fsName: String, resource: String (host:port), name: String, forceRemount: Bool? }
        guard let fsName = json["fsName"] as? String else {
            return ["ok": false, "error": "Missing fsName"]
        }
        guard let resource = json["resource"] as? String else {
            return ["ok": false, "error": "Missing resource"]
        }
        let name = json["name"] as? String ?? "Enter Space"
        let forceRemount = json["forceRemount"] as? Bool ?? false
        return doMountFSKit(fsName: fsName, resource: resource, name: name, forceRemount: forceRemount)

    case "unmount-fskit":
        guard let mp = json["mountPath"] as? String else {
            return ["ok": false, "error": "Missing mountPath"]
        }
        return doUnmountFSKit(mountPath: mp)

    case "open":
        guard let path = json["path"] as? String else {
            return ["ok": false, "error": "Missing path"]
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
        log("Opened \(path) in Finder")
        return ["ok": true]

    case "hostname-status":
        guard let hostname = json["hostname"] as? String else {
            return ["ok": false, "error": "Missing hostname"]
        }
        // Always sanitize to prevent shell injection via runPrivileged
        let resolved = sanitizeHostname(hostname)
        let installed = hostnameInstalled(resolved)
        return ["ok": true, "installed": installed, "hostname": resolved]

    case "setup-hostname":
        guard let hostname = json["hostname"] as? String else {
            return ["ok": false, "error": "Missing hostname"]
        }
        let resolved = sanitizeHostname(hostname)
        return setupHostname(resolved)

    case "remove-hostname":
        guard let hostname = json["hostname"] as? String else {
            return ["ok": false, "error": "Missing hostname"]
        }
        let resolved = sanitizeHostname(hostname)
        return removeHostname(resolved)

    case "status":
        return ["ok": true, "mounts": Array(mounts.keys)]

    default:
        return ["ok": false, "error": "Unknown action: \(action)"]
    }
}

// ---------------------------------------------------------------------------
// MARK: - Local Hostname (/etc/hosts)
// ---------------------------------------------------------------------------

/// URL scheme for the FSKit resource handed to `mount -F`. MUST stay in sync with
/// `FSSupportedSchemes` in EnterSpaceFSKit/Info.plist — fskitd matches the resource's
/// scheme against that array and refuses the mount if it isn't listed.
let fskitResourceScheme = "enterspace"

private let hostsTag = "# enterspace:"

/// Sanitize a name into a valid hostname: lowercase, alphanumeric + hyphens only.
private func sanitizeHostname(_ name: String) -> String {
    MountNames.sanitizeHostname(name)
}

private func hostnameInstalled(_ hostname: String) -> Bool {
    guard let contents = try? String(contentsOfFile: "/etc/hosts", encoding: .utf8) else {
        return false
    }
    return contents.contains("\(hostsTag)\(hostname)")
}

private func runPrivileged(_ shellCmd: String) -> [String: Any] {
    // Write AppleScript to a temp file to avoid shell escaping issues
    let scriptContent = "do shell script \"\(shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" with administrator privileges"
    let tmpScript = "/tmp/enterspace-admin-\(ProcessInfo.processInfo.processIdentifier).scpt"
    do {
        try scriptContent.write(toFile: tmpScript, atomically: true, encoding: .utf8)
    } catch {
        log("runPrivileged: failed to write script: \(error)")
        return ["ok": false, "error": "Failed to write temp script"]
    }
    defer { try? FileManager.default.removeItem(atPath: tmpScript) }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    proc.arguments = [tmpScript]
    proc.standardOutput = Pipe()
    let stderrPipe = Pipe()
    proc.standardError = stderrPipe

    do {
        try proc.run()
        proc.waitUntilExit()
    } catch {
        log("runPrivileged: failed to launch osascript: \(error)")
        return ["ok": false, "error": "Failed to launch osascript: \(error)"]
    }

    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    let errMsg = String(data: stderrData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    if proc.terminationStatus == 0 {
        return ["ok": true]
    } else {
        log("runPrivileged: osascript exit \(proc.terminationStatus): \(errMsg)")
        return ["ok": false, "error": errMsg.isEmpty ? "User cancelled" : errMsg]
    }
}

private func setupHostname(_ hostname: String) -> [String: Any] {
    if hostnameInstalled(hostname) {
        log("Hostname '\(hostname)' already in /etc/hosts")
        return ["ok": true, "hostname": hostname]
    }

    let entry = "127.0.0.1\t\(hostname)\t\(hostsTag)\(hostname)"
    let cmd = "/usr/bin/printf '%s\\n' '\(entry)' >> /etc/hosts"
    log("Running privileged: \(cmd)")
    let result = runPrivileged(cmd)
    if result["ok"] as? Bool == true {
        log("Hostname '\(hostname)' added to /etc/hosts")
    } else {
        log("Hostname setup failed: \(result["error"] ?? "unknown")")
    }
    var resp = result
    resp["hostname"] = hostname
    return resp
}

private func removeHostname(_ hostname: String) -> [String: Any] {
    guard hostnameInstalled(hostname) else {
        return ["ok": true]
    }

    let result = runPrivileged("sed -i '' '/\(hostsTag)\(hostname)/d' /etc/hosts")
    if result["ok"] as? Bool == true {
        log("Hostname '\(hostname)' removed from /etc/hosts")
    }
    return result
}

// ---------------------------------------------------------------------------
// MARK: - TCP Server (dynamic port, length-prefixed frames)
// ---------------------------------------------------------------------------

/// Read exactly `count` bytes from fd. Returns nil on failure.
private func fdReadExact(_ fd: Int32, count: Int) -> Data? {
    var buf = [UInt8](repeating: 0, count: count)
    var offset = 0
    while offset < count {
        let n = read(fd, &buf[offset], count - offset)
        if n <= 0 { return nil }
        offset += n
    }
    return Data(buf)
}

/// Write all bytes of a Data to a file descriptor.
private func fdWrite(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        var written = 0
        while written < data.count {
            let n = write(fd, base + written, data.count - written)
            if n <= 0 { break }
            written += n
        }
    }
}

/// Handle a single connection: read length-prefixed encrypted frame, process, respond.
private func handleConnection(_ fd: Int32) {
    defer { close(fd) }

    // Read 4-byte big-endian length prefix
    guard let lenData = fdReadExact(fd, count: 4) else { return }
    let msgLen = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
    guard HelperFrame.isAcceptableLength(msgLen) else { return }  // sanity check

    // Read the encrypted payload
    guard let encrypted = fdReadExact(fd, count: Int(msgLen)) else { return }

    log("RPC request: \(msgLen) bytes")

    // Decrypt
    let plainReq: Data
    do {
        plainReq = try totpDecrypt(encrypted)
    } catch {
        log("Decrypt failed: \(error)")
        return
    }

    guard let json = try? JSONSerialization.jsonObject(with: plainReq) as? [String: Any] else {
        log("JSON parse failed")
        return
    }

    log("Action: \(json["action"] as? String ?? "?")")

    // Handle the request
    let result = handleRequest(json)

    // Encrypt response
    guard let resultJSON = try? JSONSerialization.data(withJSONObject: result),
          let encResp = try? totpEncrypt(resultJSON) else {
        log("Encrypt response failed")
        return
    }

    // Write 4-byte length prefix + encrypted response
    var respLen = UInt32(encResp.count).bigEndian
    let lenBytes = Data(bytes: &respLen, count: 4)
    fdWrite(fd, lenBytes)
    fdWrite(fd, encResp)
    log("Response sent: \(encResp.count) bytes")
}

private func startServer() -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard fd >= 0 else { log("socket() failed"); exit(1) }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    // Bind to port 0 = let the OS assign a free port
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let bindResult = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0 else {
        log("bind() failed — errno \(errno)")
        close(fd)
        exit(1)
    }

    // Retrieve the assigned port
    var boundAddr = sockaddr_in()
    var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &boundAddr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &boundLen)
        }
    }
    let port = UInt16(bigEndian: boundAddr.sin_port)

    listen(fd, 5)
    log("Listening on 127.0.0.1:\(port)")

    // Accept loop on a background queue
    let queue = DispatchQueue(label: "tcp-accept", qos: .userInitiated)
    queue.async {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &clientLen)
                }
            }
            guard clientFd >= 0 else { continue }
            DispatchQueue.global(qos: .userInitiated).async {
                handleConnection(clientFd)
            }
        }
    }

    return port
}

// ---------------------------------------------------------------------------
// MARK: - Cleanup on exit
// ---------------------------------------------------------------------------

private func cleanup() {
    log("Shutting down — unmounting all volumes")
    for mp in mounts.keys {
        _ = doUnmount(mountPath: mp)
    }
    try? FileManager.default.removeItem(atPath: portFilePath)
    try? FileManager.default.removeItem(atPath: pidFilePath)
}

signal(SIGPIPE, SIG_IGN)  // Ignore broken pipe — client may disconnect during long operations
signal(SIGINT) { _ in cleanup(); exit(0) }
signal(SIGTERM) { _ in cleanup(); exit(0) }

// ---------------------------------------------------------------------------
// MARK: - Entry Point
// ---------------------------------------------------------------------------

log("EnterSpaceMount helper started (pid \(ProcessInfo.processInfo.processIdentifier))")

// Check for stale instance via PID file
if let pidStr = try? String(contentsOfFile: pidFilePath, encoding: .utf8),
   let oldPid = Int32(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
    if kill(oldPid, 0) == 0 {
        log("Another instance is running (pid \(oldPid)) — sending SIGTERM")
        kill(oldPid, SIGTERM)
        usleep(500_000)  // 0.5s grace period
    }
}

// Write PID file
try? "\(ProcessInfo.processInfo.processIdentifier)\n".write(toFile: pidFilePath, atomically: true, encoding: .utf8)

let port = startServer()

// Write port file so the main app can discover us
try? "\(port)\n".write(toFile: portFilePath, atomically: true, encoding: .utf8)
log("Port file written: \(portFilePath) → \(port)")

// NSApplication.shared.run() processes Apple Events (reopen, quit, etc.)
// that macOS sends to .app bundles. Without this, macOS considers the app
// "not responding" when the user or system tries to activate it.
// .prohibited keeps us out of the Dock and app switcher.
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.run()
