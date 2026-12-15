//
//  OfflineMirrorReader.swift
//  EnterSpaceShared
//
//  Read-only access to the Keep Offline mirrors for a process that does not
//  own them: the File Provider extension, which serves pinned folders in the
//  Files app and the Finder when the remote cannot be reached.
//
//  The app (OfflinePinManager) owns the pin registry and the mirrors and is the
//  only writer. This type:
//    - opens every store READ-ONLY, uses it, and closes it again. An open WAL
//      connection holds a lock on the -shm file; a process suspended while
//      holding one on a shared-container file is killed (0xdead10cc);
//    - never creates, repairs or migrates anything, and never mints a key;
//    - lists a folder by STREAMING the mirror index (one row decrypted at a
//      time), and writes a file by streaming its sealed chunks, so neither
//      depends on the size of the pin. The extension has ~21 MB on iOS.
//
//  Where the mirrors live is OfflineMirrorLocation's business.
//

import Foundation

// MARK: - Location

nonisolated enum OfflineMirrorLocation {

    /// `<app group>/Library/Application Support/OfflineFiles`: reachable by the
    /// app and by the File Provider extension. nil when this process is not in
    /// the app group.
    static func sharedBaseDirectory() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("Library/Application Support/OfflineFiles", isDirectory: true)
    }

    /// Where builds through 7.7.1 kept the mirrors: the app's own container,
    /// which no extension can read.
    static func legacyBaseDirectory() -> URL {
        let appSupport = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport.appendingPathComponent("Enter Space/OfflineFiles", isDirectory: true)
    }

    static let registryFileName = "pins.sqlite"

    enum Resolution: Equatable {
        /// Use the shared directory (it already held the registry, there was
        /// nothing to move, or the move just succeeded).
        case shared(moved: Bool)
        /// Keep using the legacy directory: the move was refused. The app works
        /// as before; the Files extension cannot serve offline content.
        case legacy(reason: String)
    }

    /// Decide where the app's mirrors live, moving a legacy directory into the
    /// shared container when that is the only copy.
    ///
    /// The move is a single rename(2): atomic, and instant however large the
    /// mirrors are. It is never a copy: a copy of many gigabytes at launch
    /// would be killed by the watchdog halfway, and rename fails cleanly
    /// (EXDEV) where a copy would have been needed. Nothing is ever deleted
    /// here: if both directories hold a registry the shared one is used and the
    /// legacy one is left where it is.
    static func resolve(legacy: URL, shared: URL, fileManager fm: FileManager = .default) -> Resolution {
        let sharedRegistry = shared.appendingPathComponent(registryFileName)
        let legacyRegistry = legacy.appendingPathComponent(registryFileName)
        if fm.fileExists(atPath: sharedRegistry.path) { return .shared(moved: false) }
        guard fm.fileExists(atPath: legacyRegistry.path) else { return .shared(moved: false) }

        do {
            try fm.createDirectory(at: shared.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return .legacy(reason: "could not create the shared folder: \(error.localizedDescription)")
        }
        // An empty leftover (created by an earlier attempt) would block the
        // rename. rmdir only ever removes an EMPTY directory.
        if fm.fileExists(atPath: shared.path), rmdir(shared.path) != 0 {
            return .legacy(reason: "the shared folder exists and is not empty (errno \(errno))")
        }
        guard rename(legacy.path, shared.path) == 0 else {
            return .legacy(reason: "rename failed (errno \(errno))")
        }
        return .shared(moved: true)
    }

    /// The app's base directory, after `resolve`. Under a unit-test host the
    /// legacy directory is returned untouched: a macOS test host runs as the
    /// production app, and moving its mirrors would take them away from the
    /// installed release build.
    static func appBaseDirectory() -> (url: URL, resolution: Resolution) {
        let legacy = legacyBaseDirectory()
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil {
            return (legacy, .legacy(reason: "unit-test host"))
        }
        guard let shared = sharedBaseDirectory() else {
            return (legacy, .legacy(reason: "no app group container"))
        }
        let resolution = resolve(legacy: legacy, shared: shared)
        switch resolution {
        case .shared: return (shared, resolution)
        case .legacy: return (legacy, resolution)
        }
    }
}

// MARK: - Listing

/// The immediate children of one remote folder, as the mirrors know them.
/// Built by feeding it mirror entries one at a time; pure, so unit tested.
nonisolated struct OfflineMirrorListing {

    struct Item: Equatable {
        var name: String
        var isDir: Bool
        var size: Int64
        var modTime: String
        /// The mirrored file's recorded type ("" for an implied folder).
        var mimeType: String = ""
    }

    /// The modification time given to a folder the mirror only implies (a
    /// mirror records files; folders are the path components above them). Go's
    /// zero time: a stable version, and shown as "no date" rather than a wrong one.
    static let impliedFolderModTime = "0001-01-01T00:00:00Z"

    /// The folder being listed, normalized (no leading/trailing slash, "" = remote root).
    let folder: String
    private(set) var items: [String: Item] = [:]

    init(folderPath: String) {
        folder = OfflinePin.normalize(folderPath)
    }

    var isEmpty: Bool { items.isEmpty }

    /// Sorted by name: a stable order, so a listing can be paged.
    var sorted: [Item] {
        items.values.sorted { $0.name < $1.name }
    }

    /// One mirrored file of a pin whose subtree CONTAINS the folder (the folder
    /// is the pin root or inside it). Adds the file when it sits directly in the
    /// folder, or the subfolder leading to it.
    mutating func add(entry: OfflineMirrorEntry, ofPinAt pinPath: String) {
        let full = pinPath.isEmpty ? entry.relPath : "\(pinPath)/\(entry.relPath)"
        guard let remainder = Self.remainder(of: full, under: folder) else { return }
        let components = remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = components.first else { return }
        let name = String(first)
        if components.count == 1 {
            // A file always wins over a folder implied under the same name.
            items[name] = Item(name: name, isDir: false, size: entry.size, modTime: entry.modTime, mimeType: entry.mimeType)
        } else if items[name] == nil {
            items[name] = Item(name: name, isDir: true, size: 0, modTime: Self.impliedFolderModTime)
        }
    }

    /// A pin that sits strictly BELOW the folder: adds the next path component
    /// toward it, so the pin can be reached by walking down from the remote
    /// root. `singleFile` is the pin's lone entry when the pin is one file
    /// (see `singleFileEntry`); the pin is then shown as that file.
    mutating func add(pinBeneathAt pinPath: String, singleFile: OfflineMirrorEntry?) {
        guard !pinPath.isEmpty, let remainder = Self.remainder(of: pinPath, under: folder) else { return }
        let components = remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = components.first else { return }
        let name = String(first)
        if components.count == 1, let singleFile {
            if items[name] == nil {
                items[name] = Item(name: name, isDir: false, size: singleFile.size, modTime: singleFile.modTime, mimeType: singleFile.mimeType)
            }
        } else if items[name] == nil {
            items[name] = Item(name: name, isDir: true, size: 0, modTime: Self.impliedFolderModTime)
        }
    }

    /// `path` relative to `folder` when it is strictly inside it, else nil.
    /// String comparison is by canonical equivalence, so a composed and a
    /// decomposed spelling of the same folder match.
    static func remainder(of path: String, under folder: String) -> String? {
        if folder.isEmpty { return path.isEmpty ? nil : path }
        guard path.hasPrefix(folder + "/") else { return nil }
        return String(path.dropFirst(folder.count + 1))
    }

    /// Mirror-relative path of `filePath` in a pin, nil when it is not in the
    /// pin. A SINGLE-FILE pin maps its own path to "" (the pin root), but its
    /// mirror stores the file under its own name.
    static func mirrorRelPath(pinPath: String, filePath: String) -> String? {
        let normalized = OfflinePin.normalize(filePath)
        if pinPath.isEmpty { return normalized.isEmpty ? nil : normalized }
        if normalized == pinPath {
            let name = (pinPath as NSString).lastPathComponent
            return name.isEmpty ? nil : name
        }
        return remainder(of: normalized, under: pinPath)
    }
}

// MARK: - Reader

nonisolated final class OfflineMirrorReader: @unchecked Sendable {

    /// The extension's reader: the shared container, and whatever key is
    /// already there (never a new one).
    static let shared = OfflineMirrorReader(
        baseDirectory: OfflineMirrorLocation.sharedBaseDirectory(),
        kekSource: { StableLocalDBKEK.existingKEKSource(for: .offlineFiles) })

    struct File {
        let pin: OfflinePin
        let relPath: String
        let entry: OfflineMirrorEntry
    }

    private let baseDirectory: URL?
    private let kekSource: () -> EncryptedSQLiteKEKSource?
    private let pinCacheLifetime: TimeInterval
    private let lock = NSLock()
    private var cachedPins: [OfflinePin] = []
    private var pinsLoadedAt = Date.distantPast
    /// The key source that opened the registry, kept as long as the pins are:
    /// resolving it asks the Keychain, and item lookups come in bursts.
    private var cachedKEKSource: EncryptedSQLiteKEKSource?
    /// What the registry's files looked like when the pins were read: a change
    /// (the app pinned or unpinned something) re-reads them at once.
    private var registryStamp = ""

    init(baseDirectory: URL?, kekSource: @escaping () -> EncryptedSQLiteKEKSource?, pinCacheLifetime: TimeInterval = 30) {
        self.baseDirectory = baseDirectory
        self.kekSource = kekSource
        self.pinCacheLifetime = pinCacheLifetime
    }

    private var mirrorsDirectory: URL? { baseDirectory?.appendingPathComponent("mirrors", isDirectory: true) }

    // MARK: Pins

    /// The pins, re-read from the registry at most every `pinCacheLifetime`
    /// seconds (they are a handful of small rows; lookups ask on every item).
    /// Empty when nothing is pinned, the registry is not in the shared
    /// container yet, or its key cannot be read (device not unlocked since boot).
    func pins(now: Date = Date()) -> [OfflinePin] {
        lock.lock()
        defer { lock.unlock() }
        let stamp = currentRegistryStamp()
        if stamp == registryStamp, now.timeIntervalSince(pinsLoadedAt) < pinCacheLifetime { return cachedPins }
        registryStamp = stamp
        pinsLoadedAt = now
        cachedPins = []
        cachedKEKSource = nil
        guard let registryURL = baseDirectory?.appendingPathComponent(OfflineMirrorLocation.registryFileName),
              FileManager.default.fileExists(atPath: registryURL.path),
              let source = kekSource(),
              let registry = try? OfflinePinStore(at: registryURL, kekSource: source, readOnly: true) else {
            return []
        }
        cachedPins = registry.loadAll()
        cachedKEKSource = source
        registry.close()
        return cachedPins
    }

    /// Size and modification time of the registry and its write-ahead log.
    private func currentRegistryStamp() -> String {
        guard let registryURL = baseDirectory?.appendingPathComponent(OfflineMirrorLocation.registryFileName) else { return "" }
        return [registryURL.path, registryURL.path + "-wal"].map { path -> String in
            var info = stat()
            guard stat(path, &info) == 0 else { return "-" }
            return "\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }

    /// Forget the cached pins (tests, and after the app says they changed).
    func invalidatePins() {
        lock.lock()
        pinsLoadedAt = .distantPast
        lock.unlock()
    }

    /// The pin whose subtree contains (remote, path). An exact pin wins over an ancestor.
    func pinCovering(remote: String, path: String) -> OfflinePin? {
        pins().filter { $0.covers(remote: remote, path: path) }.max { $0.path.count < $1.path.count }
    }

    /// True when the mirrors could have something for this remote path: a pin
    /// covers it or sits below it. No store is opened.
    func mayServe(remote: String, path: String) -> Bool {
        let folder = OfflinePin.normalize(path)
        return pins().contains { pin in
            pin.remote == remote
                && (pin.covers(remote: remote, path: folder)
                    || OfflineMirrorListing.remainder(of: pin.path, under: folder) != nil)
        }
    }

    private func withMirror<T>(_ pin: OfflinePin, _ body: (OfflineMirrorStore) throws -> T) throws -> T {
        lock.lock()
        let remembered = cachedKEKSource
        lock.unlock()
        guard let mirrorsDirectory, let source = remembered ?? kekSource() else {
            throw OfflineMirrorError.missingFile(pin.locationDescription)
        }
        let mirror = try OfflineMirrorStore(pinId: pin.id, base: mirrorsDirectory, kekSource: source, readOnly: true)
        defer { mirror.close() }
        return try body(mirror)
    }

    // MARK: Listing

    /// The immediate children of (remote, folderPath) according to the mirrors:
    /// the mirrored files of the pin covering the folder, and the path toward
    /// every pin below it. nil when the mirrors have nothing for this folder.
    func listing(remote: String, folderPath: String) -> [OfflineMirrorListing.Item]? {
        var listing = OfflineMirrorListing(folderPath: folderPath)
        let folder = listing.folder
        let pins = self.pins().filter { $0.remote == remote }

        if let covering = pins.filter({ $0.covers(remote: remote, path: folder) }).max(by: { $0.path.count < $1.path.count }) {
            try? withMirror(covering) { mirror in
                mirror.forEachEntry { entry in
                    listing.add(entry: entry, ofPinAt: covering.path)
                    return true
                }
            }
        }
        for pin in pins where OfflineMirrorListing.remainder(of: pin.path, under: folder) != nil {
            listing.add(pinBeneathAt: pin.path, singleFile: singleFileEntry(of: pin))
        }
        return listing.isEmpty ? nil : listing.sorted
    }

    /// The lone mirrored entry of a SINGLE-FILE pin, nil for folder pins. The
    /// pin model does not record file-versus-folder; a file pin's mirror holds
    /// exactly one entry named after the file itself, so that shape is the signal.
    private func singleFileEntry(of pin: OfflinePin) -> OfflineMirrorEntry? {
        guard pin.fileCount == 1, !pin.path.isEmpty else { return nil }
        let name = (pin.path as NSString).lastPathComponent
        return try? withMirror(pin) { $0.entry(forRelPath: name) }
    }

    // MARK: Files

    /// The mirrored file at (remote, path), if there is one.
    func file(remote: String, path: String) -> File? {
        guard let pin = pinCovering(remote: remote, path: path),
              let rel = OfflineMirrorListing.mirrorRelPath(pinPath: pin.path, filePath: path) else { return nil }
        return try? withMirror(pin) { mirror -> File? in
            // The index is keyed by the path's bytes. The identifier may spell a
            // name composed where the mirror recorded it decomposed, or the
            // other way round, so both spellings are tried.
            for candidate in Self.spellings(of: rel) {
                if let entry = mirror.entry(forRelPath: candidate) {
                    return File(pin: pin, relPath: candidate, entry: entry)
                }
            }
            return nil
        }
    }

    static func spellings(of path: String) -> [String] {
        var out = [path]
        for other in [path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping]
        where !out.contains(where: { Array($0.utf8) == Array(other.utf8) }) {
            out.append(other)
        }
        return out
    }

    /// Decrypt a mirrored file into `destination`, chunk by chunk (never the
    /// whole file in memory), and return the number of bytes written. On
    /// failure the partial file is removed. `progress` is called with the
    /// bytes written so far.
    @discardableResult
    func write(_ file: File, to destination: URL, progress: ((Int64) -> Void)? = nil) throws -> Int64 {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            var written: Int64 = 0
            try withMirror(file.pin) { mirror in
                try mirror.streamDecrypted(relPath: file.relPath) { chunk in
                    try handle.write(contentsOf: chunk)
                    written += Int64(chunk.count)
                    progress?(written)
                }
            }
            return written
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }
}
